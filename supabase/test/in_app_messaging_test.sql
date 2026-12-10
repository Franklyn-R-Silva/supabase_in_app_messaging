-- Tests for supabase/in_app_messaging.sql on a plain Postgres. Run it with
-- tool/test_sql.sh, which runs it twice, each time in a new database: with
-- default_grants on, then off. The first part stands in for what a Supabase
-- project already has; it is not part of what users install.

set client_min_messages = warning;
\echo '== default grants:' :default_grants

-- =============================================================================
-- Supabase stand-ins
-- =============================================================================

-- Roles belong to the cluster: the second pass finds them already there.
select not exists (select from pg_roles where rolname = 'anon') as create_roles \gset
\if :create_roles
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
\endif

create schema auth;
grant usage on schema auth to anon, authenticated, service_role;
-- As Supabase defines them, on the claims PostgREST sets from the JWT.
create function auth.jwt() returns jsonb language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claim', true), ''),
                  nullif(current_setting('request.jwt.claims', true), ''))::jsonb
$$;
create function auth.uid() returns uuid language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claim.sub', true), ''),
                  (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'))::uuid
$$;
create table auth.users (id uuid primary key);
insert into auth.users (id) values (md5('alice')::uuid), (md5('bob')::uuid);

-- What an older Supabase project grants on new objects in public, so the
-- script's revokes are really exercised. New projects grant nothing, so the
-- pass without them exercises the script's own grants.
\if :default_grants
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
\endif

-- =============================================================================
-- Helpers
-- =============================================================================

create schema test;
grant usage on schema test to public;

-- Acts as p_role (signed in as p_user, if given) until the transaction ends.
create function test.act_as(p_role text, p_user uuid default null)
returns void language plpgsql as $$
begin
  perform set_config('role', p_role, true);
  perform set_config('request.jwt.claims', jsonb_build_object('role', p_role, 'sub', p_user)::text, true);
end
$$;

create function test.expect_error(p_sql text, p_state text) returns void language plpgsql as $$
declare
  v_state text;
begin
  begin
    execute p_sql;
  exception when others then
    v_state := sqlstate;
  end;
  if v_state is distinct from p_state then
    raise exception 'expected % but got % from: %', p_state, coalesce(v_state, 'no error'), p_sql;
  end if;
end
$$;

-- =============================================================================
-- The script, twice
-- =============================================================================

\echo '== install the script, then install it again'
\ir ../in_app_messaging.sql
\ir ../in_app_messaging.sql

\echo '== upgrade a table made before max_app_version'
-- Drops its checks too: what a database that ran the first version has.
alter table public.iam_campaigns drop column max_app_version;
\ir ../in_app_messaging.sql
do $$
begin
  assert (select count(*) from pg_constraint
           where conrelid = 'public.iam_campaigns'::regclass
             and conname in ('iam_campaigns_max_app_version_check', 'iam_campaigns_versions_ordered')) = 2,
         'running the script again adds max_app_version and its checks';
end
$$;

\echo '== upgrade a table made before frequency caps'
alter table public.iam_campaigns drop column max_impressions, drop column min_interval, drop column stop_after_click;
\ir ../in_app_messaging.sql
do $$
begin
  assert (select count(*) from information_schema.columns
           where table_schema = 'public' and table_name = 'iam_campaigns'
             and column_name in ('max_impressions', 'min_interval', 'stop_after_click')) = 3,
         'running the script again adds the cap columns';
  assert (select count(*) from pg_constraint
           where conrelid = 'public.iam_campaigns'::regclass
             and conname in ('iam_campaigns_max_impressions_check', 'iam_campaigns_min_interval_check')) = 2,
         'and their checks';
end
$$;

\echo '== upgrade from the one-event iam_track'
-- What a database that ran the frequency-caps version has.
alter table public.iam_events drop column received_at;
create function public.iam_track(p_campaign_id uuid, p_kind text) returns void language sql as $$ $$;
\ir ../in_app_messaging.sql
do $$
begin
  assert to_regprocedure('public.iam_track(uuid, text)') is null, 'the one-event iam_track is gone';
  assert to_regprocedure('public.iam_track(jsonb)') is not null, 'the batch one is there';
  assert exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'iam_events' and column_name = 'received_at'),
         'received_at is added';
end
$$;

\echo '== upgrade a table made before translations'
-- Drops its check too.
alter table public.iam_campaigns drop column translations;
\ir ../in_app_messaging.sql
do $$
begin
  assert (select is_nullable = 'NO' and column_default = '''{}''::jsonb' from information_schema.columns
           where table_schema = 'public' and table_name = 'iam_campaigns' and column_name = 'translations'),
         'running the script again adds translations, not null, empty by default';
  assert exists (select 1 from pg_constraint
                  where conrelid = 'public.iam_campaigns'::regclass and conname = 'iam_campaigns_translations_valid'),
         'and its check';
end
$$;

-- The titles iam_campaigns_for gives the current role, in its order.
create function test.titles(p_context jsonb default '{}') returns text[] language sql as $$
  select coalesce(array_agg(e ->> 'title' order by n), '{}')
    from jsonb_array_elements(public.iam_campaigns_for(p_context)) with ordinality as t(e, n)
$$;

-- Milliseconds since the Unix epoch, as the app sends at.
create function test.ms(p_at timestamptz default now()) returns numeric language sql as $$
  select extract(epoch from p_at) * 1000
$$;

-- Sends one event, as it happens, with iam_track.
create function test.track(p_campaign_id uuid, p_kind text) returns void language sql as $$
  select public.iam_track(jsonb_build_array(
           jsonb_build_object('campaign_id', p_campaign_id, 'kind', p_kind, 'at', test.ms())))
$$;

do $$
declare
  v_all text := 'select, insert, update, delete, truncate, references, trigger';
begin
  assert (select count(*) from pg_proc
           where pronamespace = 'public'::regnamespace and proname like 'iam\_%') = 6,
         'six functions, no duplicates';
  assert (select bool_and(relrowsecurity) from pg_class
           where oid in ('public.iam_campaigns'::regclass, 'public.iam_events'::regclass)),
         'RLS on campaigns and events';
  assert (select count(*) from pg_policies where tablename in ('iam_campaigns', 'iam_events')) = 0,
         'no policy on campaigns or events';
  assert (select bool_and(prosecdef and 'search_path=""' = any (proconfig)) from pg_proc
           where oid in ('public.iam_campaigns_for(jsonb)'::regprocedure, 'public.iam_track(jsonb)'::regprocedure)),
         'iam_campaigns_for and iam_track are security definer with an empty search_path';
  assert (select not prosecdef and 'search_path=""' = any (proconfig) from pg_proc
           where oid = 'public.iam_prune_events(interval)'::regprocedure),
         'iam_prune_events runs as its caller, with an empty search_path';
  assert has_function_privilege('anon', 'public.iam_campaigns_for(jsonb)', 'execute')
         and has_function_privilege('authenticated', 'public.iam_campaigns_for(jsonb)', 'execute'),
         'anon and authenticated may call iam_campaigns_for';
  assert not has_function_privilege('anon', 'public.iam_track(jsonb)', 'execute')
         and has_function_privilege('authenticated', 'public.iam_track(jsonb)', 'execute'),
         'only authenticated may call iam_track';
  assert not has_function_privilege('anon', 'public.iam_prune_events(interval)', 'execute')
         and not has_function_privilege('authenticated', 'public.iam_prune_events(interval)', 'execute')
         and has_function_privilege('service_role', 'public.iam_prune_events(interval)', 'execute'),
         'only service_role (and postgres) may call iam_prune_events';
  assert not has_table_privilege('anon', 'public.iam_campaigns', v_all)
         and not has_table_privilege('authenticated', 'public.iam_campaigns', v_all)
         and not has_table_privilege('anon', 'public.iam_events', v_all)
         and not has_table_privilege('authenticated', 'public.iam_events', v_all)
         and not has_table_privilege('anon', 'public.iam_campaign_stats', v_all)
         and not has_table_privilege('authenticated', 'public.iam_campaign_stats', v_all),
         'anon and authenticated have no privilege on campaigns, events or stats';
  -- The same in both passes: what server code needs, no more.
  assert (select string_agg(c.relname || ':' || a.privilege_type, ' ' order by c.relname, a.privilege_type)
            from pg_class c, aclexplode(c.relacl) a
           where c.oid in ('public.iam_campaigns'::regclass, 'public.iam_events'::regclass,
                           'public.iam_campaign_stats'::regclass)
             and a.grantee = 'service_role'::regrole)
         = 'iam_campaign_stats:SELECT iam_campaigns:DELETE iam_campaigns:INSERT iam_campaigns:SELECT '
           'iam_campaigns:UPDATE iam_events:DELETE iam_events:SELECT',
         'service_role manages campaigns, reads and deletes events, and reads stats';
  assert (select string_agg(proname, ' ' order by proname) from pg_proc
           where pronamespace = 'public'::regnamespace and proname like 'iam\_%'
             and has_function_privilege('service_role', oid, 'execute'))
         = 'iam_blank iam_buttons_valid iam_campaigns_for iam_prune_events iam_translations_valid',
         'service_role may call every function but iam_track';
  assert (select 'security_invoker=true' = any (reloptions) from pg_class
           where oid = 'public.iam_campaign_stats'::regclass),
         'iam_campaign_stats reads as its caller';
  assert (select count(*) from pg_indexes
           where tablename = 'iam_events' and indexdef like '%(campaign_id, created_at)') = 1,
         'an index led by campaign_id';
end
$$;

-- =============================================================================
-- The table is closed
-- =============================================================================

\echo '== anon and authenticated cannot read or write the tables'
do $$
declare
  v_role text;
  v_id uuid;
begin
  insert into public.iam_campaigns (layout, title, active) values ('modal', 'Hidden', true) returning id into v_id;
  insert into public.iam_events (campaign_id, user_id, kind) values (v_id, md5('alice')::uuid, 'impression');
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role, case when v_role = 'authenticated' then md5('alice')::uuid end);
    perform test.expect_error('select * from public.iam_campaigns', '42501');
    perform test.expect_error($q$insert into public.iam_campaigns (layout, title) values ('modal', 'x')$q$, '42501');
    perform test.expect_error('update public.iam_campaigns set active = false', '42501');
    perform test.expect_error('delete from public.iam_campaigns', '42501');
    perform test.expect_error('select * from public.iam_events', '42501');
    perform test.expect_error(
      format($q$insert into public.iam_events (campaign_id, user_id, kind) values (%L, %L, 'click')$q$, v_id, md5('alice')),
      '42501');
    perform test.expect_error($q$update public.iam_events set kind = 'click'$q$, '42501');
    perform test.expect_error('delete from public.iam_events', '42501');
    perform test.expect_error('select * from public.iam_campaign_stats', '42501');
    perform test.act_as('postgres');
  end loop;
  assert (select count(*) from public.iam_campaigns where active) = 1, 'the campaign is untouched';
  assert (select count(*) from public.iam_events where kind = 'impression') = 1, 'the event is untouched';
  truncate public.iam_campaigns cascade;
end
$$;

-- =============================================================================
-- iam_track
-- =============================================================================

\echo '== iam_track records a batch for the signed-in caller, skipping bad elements'
do $$
declare
  v_id uuid;
  v_ok jsonb;
  v_bad jsonb;
begin
  insert into public.iam_campaigns (layout, title, active) values ('modal', 'Tracked', true) returning id into v_id;
  v_ok := jsonb_build_object('campaign_id', v_id, 'kind', 'impression', 'at', test.ms());

  perform test.act_as('anon');
  perform test.expect_error(format($q$select public.iam_track(%L)$q$, jsonb_build_array(v_ok)), '42501');
  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.iam_track(jsonb_build_array(
    v_ok,
    v_ok || '{"kind": "click"}',
    v_ok || '{"kind": "dismiss"}',
    v_ok || jsonb_build_object('campaign_id', upper(v_id::text)),     -- a uuid in capitals is still one
    v_ok || jsonb_build_object('campaign_id', gen_random_uuid()),     -- an unknown campaign
    v_ok || '{"kind": "view"}',
    v_ok || '{"kind": null}',
    v_ok - 'kind',
    v_ok || '{"campaign_id": "not-a-uuid"}',
    v_ok || '{"campaign_id": 5}',
    v_ok - 'campaign_id',
    v_ok || '{"at": "2026-01-01T00:00:00Z"}',                         -- not milliseconds
    v_ok || '{"at": null}',
    v_ok - 'at',
    '"impression"'::jsonb, '5'::jsonb, 'null'::jsonb, '[]'::jsonb, '{}'::jsonb
  ));
  foreach v_bad in array array['{}', '"x"', 'null', '[]']::jsonb[] loop
    perform public.iam_track(v_bad);
  end loop;
  perform public.iam_track(null);
  perform test.act_as('postgres');

  assert (select array_agg(kind order by kind) from public.iam_events
           where campaign_id = v_id and user_id = md5('alice')::uuid)
         = array['click', 'dismiss', 'impression', 'impression'],
         'the good elements, as alice';
  assert (select count(*) from public.iam_events) = 4,
         'nothing for anon, an unknown campaign or a malformed element';
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== iam_track keeps the app''s time within the last 7 days'
do $$
declare
  v_id uuid;
begin
  insert into public.iam_campaigns (layout, title, active) values ('modal', 'Timed', true) returning id into v_id;

  perform test.act_as('authenticated', md5('alice')::uuid);
  perform public.iam_track((select jsonb_agg(jsonb_build_object('campaign_id', v_id, 'kind', kind, 'at', at)
                                             order by n)
                              from (values (1, 'impression', test.ms(now() - interval '1 hour')),
                                           (2, 'click', test.ms(now() - interval '30 days')),
                                           (3, 'dismiss', test.ms(now() + interval '1 day')),
                                           (4, 'impression', -1e30),
                                           (5, 'click', 1e30)) t(n, kind, at)));
  perform test.act_as('postgres');

  assert (select count(*) from public.iam_events) = 5, 'all five recorded';
  assert (select abs(extract(epoch from created_at - (now() - interval '1 hour'))) < 0.001
            from public.iam_events where kind = 'impression' and created_at > now() - interval '1 day'),
         'an hour ago stays an hour ago';
  assert (select count(*) from public.iam_events where created_at = now() - interval '7 days') = 2,
         '30 days ago and the distant past count as 7 days ago';
  assert (select count(*) from public.iam_events where created_at = now()) = 2,
         'tomorrow and the distant future count as now';
  assert (select bool_and(received_at = now()) from public.iam_events), 'received now';
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== iam_track keeps at most 300 events per user in a rolling hour'
do $$
declare
  v_id uuid;
begin
  insert into public.iam_campaigns (layout, title, active) values ('modal', 'Busy', true) returning id into v_id;

  perform test.act_as('authenticated', md5('alice')::uuid);
  for i in 1..250 loop
    perform test.track(v_id, 'impression');
  end loop;
  -- Backdated, as a client dodging the limit would send them.
  perform public.iam_track((select jsonb_agg(jsonb_build_object('campaign_id', v_id, 'kind', 'click',
                                                                'at', test.ms(now() - interval '2 days')))
                              from generate_series(1, 100)));
  perform test.act_as('authenticated', md5('bob')::uuid);
  perform test.track(v_id, 'impression');
  perform test.act_as('postgres');

  assert (select count(*) from public.iam_events where user_id = md5('alice')::uuid) = 300,
         'alice''s first 300, in the order sent';
  assert (select count(*) from public.iam_events where user_id = md5('alice')::uuid and kind = 'click') = 50,
         'the first 50 of the last batch';
  assert (select count(*) from public.iam_events where user_id = md5('bob')::uuid) = 1, 'bob has his own limit';

  update public.iam_events set received_at = now() - interval '61 minutes'
   where user_id = md5('alice')::uuid and kind = 'impression';
  perform test.act_as('authenticated', md5('alice')::uuid);
  for i in 1..260 loop
    perform test.track(v_id, 'dismiss');
  end loop;
  perform test.act_as('postgres');
  assert (select count(*) from public.iam_events where user_id = md5('alice')::uuid and kind = 'dismiss') = 250,
         'events received over an hour ago free their room';
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== service_role manages campaigns'
do $$
declare
  v_id uuid;
begin
  perform test.act_as('service_role');
  -- The check constraints call iam_buttons_valid and iam_translations_valid
  -- as service_role.
  insert into public.iam_campaigns (layout, title, buttons, translations)
    values ('modal', 'Hi', '[{"text": "OK", "action": "dismiss"}]',
            '{"pt": {"title": "Oi", "buttons": ["Ok"]}}')
    returning id into v_id;
  update public.iam_campaigns set active = true where id = v_id;
  assert (select active from public.iam_campaigns where id = v_id), 'reads campaigns';
  assert (select count(*) from public.iam_events) = 0, 'reads events';
  delete from public.iam_campaigns where id = v_id;
  perform test.act_as('postgres');
end
$$;

\echo '== iam_prune_events deletes old events, for service_role'
do $$
declare
  v_id uuid;
  v_alice uuid := md5('alice')::uuid;
begin
  insert into public.iam_campaigns (layout, title, active) values ('modal', 'Old', true) returning id into v_id;
  insert into public.iam_events (campaign_id, user_id, kind, created_at) values
    (v_id, v_alice, 'impression', now() - interval '200 days'),
    (v_id, v_alice, 'impression', now() - interval '10 days'),
    (v_id, v_alice, 'impression', now() - interval '1 day');

  perform test.act_as('anon');
  perform test.expect_error('select public.iam_prune_events()', '42501');
  perform test.act_as('authenticated', v_alice);
  perform test.expect_error('select public.iam_prune_events()', '42501');
  perform test.act_as('service_role');
  assert public.iam_prune_events() = 1, '180 days by default';
  perform test.act_as('postgres');
  assert public.iam_prune_events('5 days') = 1, 'or any age';
  assert public.iam_prune_events() = 0, 'nothing left that old';
  assert (select count(*) from public.iam_events) = 1, 'the newest is kept';
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== iam_campaign_stats sums events per campaign and UTC day'
do $$
declare
  v_a uuid;
  v_b uuid;
  v_alice uuid := md5('alice')::uuid;
  v_bob uuid := md5('bob')::uuid;
  v_rows jsonb;
begin
  insert into public.iam_campaigns (layout, title) values ('modal', 'A') returning id into v_a;
  insert into public.iam_campaigns (layout, title) values ('modal', 'B') returning id into v_b;
  insert into public.iam_events (campaign_id, user_id, kind, created_at) values
    (v_a, v_alice, 'impression', '2026-03-01 00:10+00'),
    (v_a, v_alice, 'impression', '2026-03-01 12:00+00'),
    (v_a, v_alice, 'click',      '2026-03-01 12:01+00'),
    (v_a, v_bob,   'impression', '2026-03-01 20:00-03'), -- 23:00 UTC
    (v_a, v_bob,   'dismiss',    '2026-03-01 21:30-03'), -- 00:30 UTC, the next day
    (v_b, v_bob,   'impression', '2026-03-01 08:00+00');

  select jsonb_agg(to_jsonb(s) - 'campaign_id' || jsonb_build_object('title', c.title) order by c.title, s.day)
    into v_rows
    from public.iam_campaign_stats s join public.iam_campaigns c on c.id = s.campaign_id;
  assert v_rows = '[
    {"title": "A", "day": "2026-03-01", "impressions": 3, "clicks": 1, "click_through_rate": 0.3333, "dismissals": 0, "unique_users": 2},
    {"title": "A", "day": "2026-03-02", "impressions": 0, "clicks": 0, "click_through_rate": null, "dismissals": 1, "unique_users": 0},
    {"title": "B", "day": "2026-03-01", "impressions": 1, "clicks": 0, "click_through_rate": 0.0000, "dismissals": 0, "unique_users": 1}
  ]'::jsonb, format('per campaign and UTC day, got %s', v_rows);

  perform test.act_as('service_role');
  assert (select count(*) from public.iam_campaign_stats) = 3, 'service_role reads it';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

-- =============================================================================
-- What a campaign may hold
-- =============================================================================

\echo '== valid campaigns are accepted'
do $$
begin
  insert into public.iam_campaigns (layout, title, body, image_url, buttons, trigger_events, priority,
                                    starts_at, ends_at, active, audience, user_ids, platforms, min_app_version,
                                    max_app_version, max_impressions, min_interval, stop_after_click)
  values ('card', 'New feature', 'Try it', 'https://example.com/a.png',
          '[{"text": "Open", "action": "url", "url": "myapp://feature"}, {"text": "Later", "action": "dismiss"}]',
          '{app_open,purchase_done}', 3, now() - interval '1 day', now() + interval '1 day', true,
          'users', array[md5('alice')::uuid], '{android,ios}', '2.10.0', '3.0.0', 3, '1 day', true);
  insert into public.iam_campaigns (layout, title) values ('banner', 'Defaults');
  -- As text, '2.10.0' < '2.9.0'.
  insert into public.iam_campaigns (layout, title, min_app_version, max_app_version) values ('modal', 'Range', '2.9.0', '2.10.0');
  insert into public.iam_campaigns (layout, title, max_app_version) values ('modal', 'Max only', '2.0.0');

  assert (select buttons = '[]' and trigger_events = '{app_open}' and priority = 0 and not active
                 and audience = 'everyone' and user_ids is null and platforms is null and min_app_version is null
                 and max_app_version is null and max_impressions is null and min_interval is null
                 and not stop_after_click
            from public.iam_campaigns where title = 'Defaults'),
         'defaults: no buttons, app_open, priority 0, off, everyone, any platform and version, no cap';
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== an invalid layout, button or audience is rejected'
do $$
declare
  v_bad text;
begin
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title) values ('popup', 'x')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title) values (null, 'x')$q$, '23502');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title) values ('modal', ' ')$q$, '23514');
  -- Blank as Dart's trim sees it, which the app would drop.
  foreach v_bad in array array[E'\t\n', chr(11), chr(160), chr(12288) || chr(65279), chr(8192) || chr(8202)] loop
    perform test.expect_error(
      format($q$insert into public.iam_campaigns (layout, title) values ('modal', %L)$q$, v_bad), '23514');
  end loop;
  assert not public.iam_blank(chr(160) || 'Hi' || chr(9)), 'text inside the spaces is not blank';

  foreach v_bad in array array[
    '{}',                                                                   -- not an array
    'null',
    '[{"text": "a", "action": "dismiss"}, {"text": "b", "action": "dismiss"}, {"text": "c", "action": "dismiss"}]',
    '["Open"]',                                                             -- not an object
    '[{"action": "dismiss"}]',                                              -- no text
    '[{"text": "", "action": "dismiss"}]',
    '[{"text": "\u00a0", "action": "dismiss"}]',
    '[{"text": 1, "action": "dismiss"}]',
    '[{"text": "Open"}]',                                                   -- no action
    '[{"text": "Open", "action": "call"}]',                                 -- unknown action
    '[{"text": "Open", "action": "url"}]',                                  -- url action without url
    '[{"text": "Open", "action": "url", "url": ""}]',
    '[{"text": "Open", "action": "url", "url": "\t"}]',
    '[{"text": "Open", "action": "url", "url": 5}]',
    '[{"text": "Close", "action": "dismiss", "url": "myapp://x"}]',         -- dismiss with a url
    '[{"text": "Open", "action": "url", "url": "myapp://x", "color": "red"}]' -- unknown key
  ] loop
    perform test.expect_error(
      format($q$insert into public.iam_campaigns (layout, title, buttons) values ('modal', 'x', %L)$q$, v_bad),
      '23514');
  end loop;

  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, image_url) values ('card', 'x', 'example.com/a.png')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, trigger_events) values ('modal', 'x', '{}')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, trigger_events) values ('modal', 'x', '{""}')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, trigger_events) values ('modal', 'x', array['a', null])$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, starts_at, ends_at) values ('modal', 'x', now(), now())$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, audience) values ('modal', 'x', 'admins')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, audience) values ('modal', 'x', 'users')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, audience, user_ids) values ('modal', 'x', 'users', '{}')$q$, '23514');
  -- A null is no user.
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, audience, user_ids) values ('modal', 'x', 'users', '{NULL}')$q$, '23514');
  perform test.expect_error(format($q$insert into public.iam_campaigns (layout, title, audience, user_ids) values ('modal', 'x', 'users', array[%L::uuid, null])$q$, md5('alice')), '23514');
  perform test.expect_error(format($q$insert into public.iam_campaigns (layout, title, user_ids) values ('modal', 'x', array[%L::uuid])$q$, md5('alice')), '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, platforms) values ('modal', 'x', '{iOS}')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, platforms) values ('modal', 'x', '{}')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, min_app_version) values ('modal', 'x', '2.10')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, min_app_version) values ('modal', 'x', '2.10.0-beta')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, max_app_version) values ('modal', 'x', '2.10')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, max_app_version) values ('modal', 'x', '2.10.0-beta')$q$, '23514');
  -- A malformed version fails its format check, not the cast in the range check.
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, min_app_version, max_app_version) values ('modal', 'x', '1.0.0', 'abc')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, min_app_version, max_app_version) values ('modal', 'x', 'abc', '1.0.0')$q$, '23514');
  -- The minimum must be below the maximum, compared as numbers.
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, min_app_version, max_app_version) values ('modal', 'x', '2.0.0', '2.0.0')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, min_app_version, max_app_version) values ('modal', 'x', '2.10.0', '2.9.0')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, max_impressions) values ('modal', 'x', 0)$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, min_interval) values ('modal', 'x', '0')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, min_interval) values ('modal', 'x', '-1 hour')$q$, '23514');
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, stop_after_click) values ('modal', 'x', null)$q$, '23502');

  assert (select count(*) from public.iam_campaigns) = 0, 'nothing was stored';
end
$$;

\echo '== translations: valid ones are accepted, a typo is rejected'
do $$
declare
  v_buttons constant jsonb := '[{"text": "Shop", "action": "url", "url": "myapp://store"}, {"text": "Not now", "action": "dismiss"}]';
  v_bad text;
begin
  insert into public.iam_campaigns (layout, title) values ('modal', 'Default');
  assert (select translations = '{}' from public.iam_campaigns), 'none by default';
  perform test.expect_error($q$insert into public.iam_campaigns (layout, title, translations) values ('modal', 'x', null)$q$, '23502');

  insert into public.iam_campaigns (layout, title, buttons, translations) values
    ('modal', 'Every field', v_buttons,
     '{"pt-BR": {"title": "Oi", "body": "", "buttons": ["Comprar", "Agora não"]}, "pt": {}, "es-419": {"body": "Hola"},
       "zh-Hant-TW": {"title": "你好"}, "fil": {"buttons": ["Bilhin", "Hindi ngayon"]}}');
  insert into public.iam_campaigns (layout, title, translations) values
    ('modal', 'No buttons', '{"en": {"title": "Hi", "buttons": []}}');

  foreach v_bad in array array[
    '[]',                                                           -- not an object
    'null',
    '{"pt_BR": {"title": "Oi"}}',                                   -- not a BCP 47 tag
    '{"portuguese": {"title": "Oi"}}',
    '{"p": {"title": "Oi"}}',
    '{"": {"title": "Oi"}}',
    '{"pt-": {"title": "Oi"}}',
    '{"pt-BR": {"title": "Oi"}, "pt-br": {"title": "Olá"}}',        -- the same tag twice
    '{"pt": "Oi"}',                                                 -- not an object
    '{"pt": {"titel": "Oi"}}',                                      -- unknown field
    '{"pt": {"image_url": "https://example.com/pt.png"}}',
    '{"pt": {"title": ""}}',                                        -- blank title
    '{"pt": {"title": " "}}',
    '{"pt": {"title": "\u3000"}}',
    '{"pt": {"title": null}}',
    '{"pt": {"title": 1}}',
    '{"pt": {"body": null}}',
    '{"pt": {"body": 1}}',
    '{"pt": {"buttons": ["Comprar"]}}',                             -- one text for two buttons
    '{"pt": {"buttons": ["Comprar", "Agora não", "Mais"]}}',
    '{"pt": {"buttons": ["Comprar", ""]}}',
    '{"pt": {"buttons": ["Comprar", "\u00a0"]}}',
    '{"pt": {"buttons": ["Comprar", null]}}',
    '{"pt": {"buttons": ["Comprar", 1]}}',
    '{"pt": {"buttons": [{"text": "Comprar"}, {"text": "Agora não"}]}}',
    '{"pt": {"buttons": "Comprar"}}',
    '{"pt": {"buttons": null}}'
  ] loop
    perform test.expect_error(
      format($q$insert into public.iam_campaigns (layout, title, buttons, translations) values ('modal', 'x', %L, %L)$q$,
             v_buttons, v_bad),
      '23514');
  end loop;

  -- The texts must follow the buttons.
  perform test.expect_error(
    $q$update public.iam_campaigns set buttons = '[{"text": "Shop", "action": "url", "url": "myapp://store"}]'
        where title = 'Every field'$q$,
    '23514');
  perform test.expect_error(
    $q$update public.iam_campaigns set buttons = '[{"text": "Shop", "action": "dismiss"}]' where title = 'No buttons'$q$,
    '23514');

  assert (select count(*) from public.iam_campaigns) = 3, 'only the valid ones were stored';
  truncate public.iam_campaigns cascade;
end
$$;

-- =============================================================================
-- iam_campaigns_for
-- =============================================================================

\echo '== only active campaigns inside their schedule are returned'
do $$
begin
  insert into public.iam_campaigns (layout, title, active, starts_at, ends_at, priority) values
    ('modal', 'Running',     true,  now() - interval '1 day',  now() + interval '1 day',    3),
    ('modal', 'Open-ended',  true,  now() - interval '1 day',  null,                        2),
    ('modal', 'Starts now',  true,  now(),                     null,                        1),
    ('modal', 'Future',      true,  now() + interval '1 hour', null,                        0),
    ('modal', 'Ended',       true,  now() - interval '1 day',  now() - interval '1 minute', 0),
    ('modal', 'Inactive',    false, now() - interval '1 day',  null,                        0);

  perform test.act_as('anon');
  assert test.titles() = array['Running', 'Open-ended', 'Starts now'],
         'running, open-ended and just-started campaigns; not future, ended or inactive';
  perform test.act_as('postgres');

  update public.iam_campaigns set active = false where title = 'Running';
  perform test.act_as('anon');
  assert test.titles() = array['Open-ended', 'Starts now'], 'switching a campaign off hides it';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== audience: everyone, signed in, a user list'
do $$
begin
  insert into public.iam_campaigns (layout, title, active, priority, audience, user_ids) values
    ('modal', 'Everyone',  true, 3, 'everyone',  null),
    ('modal', 'Signed in', true, 2, 'signed_in', null),
    ('modal', 'Listed',    true, 1, 'users',     array[md5('alice')::uuid, md5('carol')::uuid]);

  perform test.act_as('anon');
  assert test.titles() = array['Everyone'], 'anon sees only the everyone campaign';
  perform test.act_as('authenticated', md5('bob')::uuid);
  assert test.titles() = array['Everyone', 'Signed in'], 'bob is signed in but not listed';
  perform test.act_as('authenticated', md5('alice')::uuid);
  assert test.titles() = array['Everyone', 'Signed in', 'Listed'], 'alice is listed';
  perform test.act_as('authenticated', md5('carol')::uuid);
  assert test.titles() = array['Everyone', 'Signed in', 'Listed'], 'carol is listed';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== a third-party sign-in whose user id is not a uuid counts as signed out'
do $$
declare
  v_sub text;
begin
  insert into public.iam_campaigns (layout, title, active, priority, audience, user_ids) values
    ('modal', 'Everyone',  true, 3, 'everyone',  null),
    ('modal', 'Signed in', true, 2, 'signed_in', null),
    ('modal', 'Listed',    true, 1, 'users',     array[md5('alice')::uuid]);

  -- Firebase Auth, Clerk and Auth0 user ids, on which auth.uid() raises.
  foreach v_sub in array array['kOg4M9H2oYbX1cQwE3rTz8uVnP52', 'user_2abcDEF', 'auth0|65f1c2d3e4'] loop
    perform test.act_as('authenticated');
    perform set_config('request.jwt.claims', jsonb_build_object('role', 'authenticated', 'sub', v_sub)::text, true);
    assert test.titles() = array['Everyone'], format('%s sees what anon sees', v_sub);
  end loop;
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== platform'
do $$
begin
  insert into public.iam_campaigns (layout, title, active, priority, platforms) values
    ('modal', 'Any',        true, 2, null),
    ('modal', 'iOS or web', true, 1, '{ios,web}');

  perform test.act_as('anon');
  assert test.titles('{"platform": "ios"}') = array['Any', 'iOS or web'], 'ios matches';
  assert test.titles('{"platform": "web"}') = array['Any', 'iOS or web'], 'web matches';
  assert test.titles('{"platform": "android"}') = array['Any'], 'android does not';
  assert test.titles('{"platform": "iOS"}') = array['Any'], 'names are lower case';
  assert test.titles('{}') = array['Any'], 'no platform matches no targeted campaign';
  assert test.titles(null) = array['Any'], 'nor does a null context';
  assert test.titles('[]') = array['Any'], 'nor one that is not an object';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== minimum app version is compared as numbers'
do $$
declare
  v_seen text;
  v_hidden text;
begin
  insert into public.iam_campaigns (layout, title, active, min_app_version) values
    ('modal', 'From 2.10.0', true, '2.10.0');

  perform test.act_as('anon');
  foreach v_seen in array array['2.10.0', '2.10.1', '2.11.0', '3.0.0', '10.0.0', '2.10.0+42', '2.10.0-beta.1'] loop
    assert test.titles(jsonb_build_object('app_version', v_seen)) = array['From 2.10.0'],
           format('%s is at least 2.10.0', v_seen);
  end loop;
  foreach v_hidden in array array['2.9.0', '2.9.99', '1.99.99', '2.10', '2', '', 'abc', 'v2.10.0', '2.10.0.1', '99999999999.0.0'] loop
    assert test.titles(jsonb_build_object('app_version', v_hidden)) = '{}',
           format('%s is not', v_hidden);
  end loop;
  assert test.titles('{}') = '{}', 'no version is not';
  assert test.titles('{"app_version": 3}') = '{}', 'nor a number';
  perform test.act_as('postgres');

  -- As text, '2.10.0' < '2.9.0'.
  update public.iam_campaigns set min_app_version = '2.9.0', title = 'From 2.9.0';
  perform test.act_as('anon');
  assert test.titles('{"app_version": "2.10.0"}') = array['From 2.9.0'], '2.10.0 > 2.9.0';
  assert test.titles('{"app_version": "2.8.10"}') = '{}', '2.8.10 < 2.9.0';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== maximum app version is exclusive, compared as numbers'
do $$
declare
  v_seen text;
  v_hidden text;
begin
  insert into public.iam_campaigns (layout, title, active, max_app_version) values
    ('modal', 'Below 2.10.0', true, '2.10.0');

  perform test.act_as('anon');
  foreach v_seen in array array['2.9.99', '2.9.0', '1.99.99', '0.0.0', '2.9.0+42', '2.9.99-beta.1'] loop
    assert test.titles(jsonb_build_object('app_version', v_seen)) = array['Below 2.10.0'],
           format('%s is below 2.10.0', v_seen);
  end loop;
  -- 2.10.0-beta.1 counts as 2.10.0 (the suffix is ignored), so it is not below.
  foreach v_hidden in array array['2.10.0', '2.10.1', '2.11.0', '3.0.0', '10.0.0', '2.10.0+42', '2.10.0-beta.1',
                                  '2.9', '2', '', 'abc', 'v2.9.0', '2.9.0.1', '99999999999.0.0'] loop
    assert test.titles(jsonb_build_object('app_version', v_hidden)) = '{}',
           format('%s is not', v_hidden);
  end loop;
  assert test.titles('{}') = '{}', 'no version is not';
  assert test.titles('{"app_version": 2}') = '{}', 'nor a number';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== minimum and maximum together'
do $$
declare
  v_seen text;
  v_hidden text;
begin
  insert into public.iam_campaigns (layout, title, active, min_app_version, max_app_version) values
    ('modal', 'From 2.9.0 below 2.10.0', true, '2.9.0', '2.10.0');

  perform test.act_as('anon');
  foreach v_seen in array array['2.9.0', '2.9.1', '2.9.99'] loop
    assert test.titles(jsonb_build_object('app_version', v_seen)) = array['From 2.9.0 below 2.10.0'],
           format('%s is in the range', v_seen);
  end loop;
  foreach v_hidden in array array['2.8.99', '2.10.0', '2.10.1', '3.0.0'] loop
    assert test.titles(jsonb_build_object('app_version', v_hidden)) = '{}',
           format('%s is not', v_hidden);
  end loop;
  assert test.titles('{}') = '{}', 'no version is not';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== every rule at once'
do $$
begin
  insert into public.iam_campaigns (layout, title, active, audience, user_ids, platforms, min_app_version) values
    ('modal', 'Targeted', true, 'users', array[md5('alice')::uuid], '{android}', '2.0.0');

  perform test.act_as('authenticated', md5('alice')::uuid);
  assert test.titles('{"platform": "android", "app_version": "2.0.0"}') = array['Targeted'], 'alice on android 2.0.0';
  assert test.titles('{"platform": "ios", "app_version": "2.0.0"}') = '{}', 'not on ios';
  assert test.titles('{"platform": "android", "app_version": "1.9.9"}') = '{}', 'not on 1.9.9';
  perform test.act_as('authenticated', md5('bob')::uuid);
  assert test.titles('{"platform": "android", "app_version": "2.0.0"}') = '{}', 'not for bob';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== ordered by priority, highest first'
do $$
begin
  insert into public.iam_campaigns (layout, title, active, priority, starts_at) values
    ('modal', 'Five',      true,  5, now() - interval '3 days'),
    ('modal', 'Ten',       true, 10, now() - interval '2 days'),
    ('modal', 'Minus one', true, -1, now() - interval '1 day'),
    ('modal', 'Five, newer', true, 5, now() - interval '1 hour');

  perform test.act_as('anon');
  assert test.titles() = array['Ten', 'Five, newer', 'Five', 'Minus one'],
         'by priority, then the newer start first';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== only what the app needs to render'
do $$
declare
  v_one jsonb;
begin
  insert into public.iam_campaigns (layout, title, body, image_url, buttons, trigger_events, active,
                                    ends_at, audience, platforms, min_app_version, max_impressions, min_interval,
                                    stop_after_click)
  values ('card', 'Sale', 'Half price', 'https://example.com/sale.png',
          '[{"text": "Shop", "action": "url", "url": "myapp://store"}]', '{purchase_done}', true,
          now() + interval '1 day', 'signed_in', '{android}', '1.0.0', 3, '1 day 2 hours', true);

  perform test.act_as('authenticated', md5('alice')::uuid);
  v_one := public.iam_campaigns_for('{"platform": "android", "app_version": "1.0.0"}') -> 0;
  perform test.act_as('postgres');

  assert (select array_agg(k order by k) from jsonb_object_keys(v_one) k)
         = array['body', 'buttons', 'ends_at', 'id', 'image_url', 'layout', 'max_impressions',
                 'min_interval_seconds', 'stop_after_click', 'title', 'trigger_events'],
         'content, triggers, end and caps only: no audience, schedule start, priority or active';
  assert v_one ->> 'id' = (select id::text from public.iam_campaigns), 'the id';
  assert v_one ->> 'layout' = 'card' and v_one ->> 'title' = 'Sale' and v_one ->> 'body' = 'Half price'
         and v_one ->> 'image_url' = 'https://example.com/sale.png', 'the content';
  assert v_one -> 'buttons' = '[{"text": "Shop", "action": "url", "url": "myapp://store"}]', 'the buttons';
  assert v_one -> 'trigger_events' = '["purchase_done"]', 'the trigger events';
  assert (v_one ->> 'ends_at')::timestamptz = (select ends_at from public.iam_campaigns), 'the end';
  assert v_one -> 'max_impressions' = '3' and v_one -> 'min_interval_seconds' = '93600'
         and v_one -> 'stop_after_click' = 'true', 'the caps, the interval in seconds';

  perform test.act_as('anon');
  assert public.iam_campaigns_for() = '[]', 'an empty array, not null, when nothing applies';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

-- The title, body and button texts of the first campaign iam_campaigns_for
-- gives the current role.
create function test.texts(p_context jsonb) returns text[] language sql as $$
  select array[e ->> 'title', e ->> 'body']
         || array(select b ->> 'text' from jsonb_array_elements(e -> 'buttons') with ordinality as x(b, n) order by n)
    from (select public.iam_campaigns_for(p_context) -> 0 as e) first
$$;

\echo '== translations: the exact locale, then its language, then the campaign''s own, per field'
do $$
declare
  v_default constant text[] := array['Sale', 'Half price', 'Shop', 'Not now'];
  v_odd jsonb;
  v_one jsonb;
begin
  insert into public.iam_campaigns (layout, title, body, buttons, active, priority, translations) values
    ('modal', 'Sale', 'Half price',
     '[{"text": "Shop", "action": "url", "url": "myapp://store"}, {"text": "Not now", "action": "dismiss"}]', true, 1,
     '{"pt-BR": {"title": "Promoção", "buttons": ["Comprar", "Agora não"]},
       "pt": {"title": "Saldos", "body": "Metade do preço"},
       "es": {"title": "Oferta", "body": "Mitad de precio", "buttons": ["Comprar", "Ahora no"]},
       "zh-Hant-TW": {"title": "特價"}}');
  insert into public.iam_campaigns (layout, title, active) values ('modal', 'Untranslated', true);

  perform test.act_as('anon');
  assert test.texts('{"locale": "pt-BR"}') = array['Promoção', 'Metade do preço', 'Comprar', 'Agora não'],
         'pt-BR: its title and buttons, and the body of pt';
  assert test.texts('{"locale": "pt_br"}') = test.texts('{"locale": "pt-BR"}')
         and test.texts('{"locale": "PT-br"}') = test.texts('{"locale": "pt-BR"}'),
         'an underscore or another case is the same locale';
  assert test.texts('{"locale": "pt-PT"}') = array['Saldos', 'Metade do preço', 'Shop', 'Not now'],
         'pt-PT has none: pt, with the campaign''s buttons';
  assert test.texts('{"locale": "pt"}') = test.texts('{"locale": "pt-PT"}'), 'pt itself';
  assert test.texts('{"locale": "es-MX"}') = array['Oferta', 'Mitad de precio', 'Comprar', 'Ahora no'], 'es-MX: es';
  assert test.texts('{"locale": "zh-Hant-TW"}') = array['特價', 'Half price', 'Shop', 'Not now'],
         'zh-Hant-TW: its title, the campaign''s body and buttons';
  assert test.texts('{"locale": "zh-Hans-CN"}') = v_default, 'zh-Hans-CN: no zh, the campaign''s own';
  assert test.texts('{"locale": "en-US"}') = v_default, 'en-US: the campaign''s own';
  foreach v_odd in array array['{}', '[]', '{"locale": null}', '{"locale": ""}', '{"locale": "-"}', '{"locale": "-BR"}',
                               '{"locale": 5}', '{"locale": ["pt-BR"]}', '{"locale": "Português"}']::jsonb[] loop
    assert test.texts(v_odd) = v_default, format('%s: the campaign''s own', v_odd);
  end loop;
  assert test.texts(null) = v_default, 'a null context: the campaign''s own';

  v_one := public.iam_campaigns_for('{"locale": "pt-BR"}') -> 0;
  assert v_one -> 'buttons' = '[{"text": "Comprar", "action": "url", "url": "myapp://store"},
                                {"text": "Agora não", "action": "dismiss"}]',
         'the actions and urls are the campaign''s';
  assert not v_one ? 'translations', 'the translations are not sent';
  assert public.iam_campaigns_for('{"locale": "pt-BR"}') -> 1 ->> 'title' = 'Untranslated'
         and public.iam_campaigns_for('{"locale": "pt-BR"}') -> 1 -> 'buttons' = '[]',
         'a campaign without translations as it is';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== frequency caps count the caller''s own events'
do $$
declare
  v_alice uuid := md5('alice')::uuid;
  v_twice uuid;
  v_hourly uuid;
  v_click uuid;
  v_free uuid;
begin
  insert into public.iam_campaigns (layout, title, active, priority, max_impressions) values
    ('modal', 'Twice', true, 4, 2) returning id into v_twice;
  insert into public.iam_campaigns (layout, title, active, priority, min_interval) values
    ('modal', 'Hourly', true, 3, '1 hour') returning id into v_hourly;
  insert into public.iam_campaigns (layout, title, active, priority, stop_after_click) values
    ('modal', 'Until click', true, 2, true) returning id into v_click;
  insert into public.iam_campaigns (layout, title, active, priority) values
    ('modal', 'Uncapped', true, 1) returning id into v_free;

  perform test.act_as('authenticated', v_alice);
  assert test.titles() = array['Twice', 'Hourly', 'Until click', 'Uncapped'], 'nothing seen yet';
  perform test.track(v_twice, 'impression');
  perform test.track(v_twice, 'click');
  perform test.track(v_hourly, 'impression');
  perform test.track(v_click, 'impression');
  perform test.track(v_click, 'dismiss');
  perform test.track(v_free, 'impression');
  perform test.track(v_free, 'click');
  assert test.titles() = array['Twice', 'Until click', 'Uncapped'],
         'one impression of two (a click is not one); hourly just seen; a dismiss is not a click';
  perform test.track(v_twice, 'impression');
  perform test.track(v_click, 'click');
  assert test.titles() = array['Uncapped'], 'two impressions of two; clicked';

  perform test.act_as('postgres');
  update public.iam_events set created_at = now() - interval '59 minutes' where campaign_id = v_hourly;
  perform test.act_as('authenticated', v_alice);
  assert test.titles() = array['Uncapped'], 'seen 59 minutes ago';
  perform test.act_as('postgres');
  update public.iam_events set created_at = now() - interval '1 hour' where campaign_id = v_hourly;
  perform test.act_as('authenticated', v_alice);
  assert test.titles() = array['Hourly', 'Uncapped'], 'seen an hour ago';

  perform test.act_as('authenticated', md5('bob')::uuid);
  assert test.titles() = array['Twice', 'Hourly', 'Until click', 'Uncapped'], 'alice''s events do not cap bob';
  perform test.act_as('anon');
  assert test.titles() = array['Twice', 'Hourly', 'Until click', 'Uncapped'], 'nor anon';
  perform test.act_as('postgres');

  -- The last impression counts, not the first.
  insert into public.iam_events (campaign_id, user_id, kind, created_at)
    values (v_hourly, v_alice, 'impression', now() - interval '10 minutes');
  perform test.act_as('authenticated', v_alice);
  assert test.titles() = array['Uncapped'], 'seen again 10 minutes ago';
  perform test.act_as('postgres');

  delete from public.iam_campaigns where id = v_twice;
  assert not exists (select 1 from public.iam_events where campaign_id = v_twice),
         'deleting a campaign deletes its events';
  delete from auth.users where id = v_alice;
  assert not exists (select 1 from public.iam_events), 'deleting a user deletes theirs';
  truncate public.iam_campaigns cascade;
end
$$;

\echo '== min_interval lasts the seconds the device gets, in any time zone'
do $$
declare
  v_bob uuid := md5('bob')::uuid;
  v_daily uuid;
  v_ages uuid;
  -- 12 hours ago, when the clocks of the zone below went forward an hour.
  v_dst timestamp := (now() - interval '12 hours') at time zone 'UTC';
begin
  insert into public.iam_campaigns (layout, title, active, priority, min_interval) values
    ('modal', 'Daily', true, 3, '1 day') returning id into v_daily;
  insert into public.iam_campaigns (layout, title, active, priority, min_interval) values
    ('modal', 'Once in ages', true, 2, '10000 years') returning id into v_ages;
  insert into public.iam_campaigns (layout, title, active, priority) values ('modal', 'Uncapped', true, 1);
  insert into public.iam_events (campaign_id, user_id, kind, created_at) values
    (v_daily, v_bob, 'impression', now() - interval '23 hours 30 minutes'),
    (v_ages, v_bob, 'impression', now() - interval '1 day');

  -- A POSIX zone at UTC+0 that went to UTC+1 at v_dst, so its last calendar day lasted 23 hours.
  perform set_config('timezone', format('XXX0YYY,%s/%s,%s/0', extract(doy from v_dst)::int - 1,
                                        to_char(v_dst, 'HH24:MI:SS'), (extract(doy from v_dst)::int + 180) % 365), true);
  assert now() - (now() - interval '1 day') = interval '23 hours', 'the zone''s last day lasted 23 hours';
  perform test.act_as('authenticated', v_bob);
  assert test.titles() = array['Uncapped'],
         'seen 23.5 hours ago is under 86400 seconds; 10000 years is a long time, not an error';
  perform test.act_as('postgres');
  truncate public.iam_campaigns cascade;
end
$$;

-- =============================================================================
-- Live updates
-- =============================================================================

\echo '== without realtime, as on plain Postgres, nothing about live updates is installed'
do $$
begin
  assert to_regclass('realtime.messages') is null, 'the test starts without realtime';
  assert to_regprocedure('public.iam_notify_changed()') is null, 'no trigger function without realtime';
  assert not exists (select from pg_trigger where tgname = 'iam_campaigns_changed'), 'no trigger without realtime';
end
$$;

-- Rolled back at the end, realtime and all.
begin;

-- Supabase's realtime schema, cut down to what the script touches. Like
-- there, anon and authenticated hold every privilege on messages and RLS is
-- on, so only the policies decide; service_role holds none, so a write by it
-- only sends the signal because the trigger function is security definer.
create schema realtime;
grant usage on schema realtime to anon, authenticated, service_role;
create table realtime.messages (
  id        bigint generated always as identity primary key,
  topic     text not null,
  extension text not null,
  payload   jsonb,
  event     text,
  private   boolean not null default false
);
alter table realtime.messages enable row level security;
grant all on realtime.messages to anon, authenticated;

\echo '== realtime.messages without realtime.send and realtime.topic, as in an older Realtime, installs nothing about live updates'
\ir ../in_app_messaging.sql
do $$
declare
  v_id uuid;
begin
  assert to_regprocedure('public.iam_notify_changed()') is null, 'no trigger function';
  assert not exists (select from pg_trigger where tgname = 'iam_campaigns_changed'), 'no trigger';
  insert into public.iam_campaigns (layout, title) values ('modal', 'Still editable') returning id into v_id;
  delete from public.iam_campaigns where id = v_id;
end
$$;

-- The topic the channel joined, which Realtime sets on the connection.
create function realtime.topic() returns text language sql stable as $$
  select nullif(current_setting('realtime.topic', true), '')
$$;
create function realtime.send(payload jsonb, event text, topic text, private boolean default true)
  returns void language sql as $$
  insert into realtime.messages (topic, extension, payload, event, private)
  values (topic, 'broadcast', payload, event, private)
$$;

\echo '== install the script where realtime exists, then install it again'
\ir ../in_app_messaging.sql
\ir ../in_app_messaging.sql

-- How many messages the statement sends.
create function test.messages_sent_by(p_sql text) returns bigint language plpgsql as $$
begin
  truncate realtime.messages;
  execute p_sql;
  return (select count(*) from realtime.messages);
end
$$;

\echo '== a statement that changes iam_campaigns sends one empty private broadcast'
do $$
declare
  v_id uuid;
begin
  assert (select count(*) from pg_trigger where tgname = 'iam_campaigns_changed') = 1,
         'one trigger, however often the script runs';
  assert (select count(*) from pg_policies where schemaname = 'realtime' and tablename = 'messages') = 2,
         'two policies on realtime.messages, however often the script runs';
  assert (select prosecdef and 'search_path=""' = any (proconfig) from pg_proc
           where oid = 'public.iam_notify_changed()'::regprocedure),
         'the trigger function is security definer with an empty search_path';
  assert not has_function_privilege('anon', 'public.iam_notify_changed()', 'execute')
         and not has_function_privilege('authenticated', 'public.iam_notify_changed()', 'execute')
         and not has_function_privilege('service_role', 'public.iam_notify_changed()', 'execute'),
         'nobody may call the trigger function';

  -- Two rows, one message.
  assert test.messages_sent_by($q$insert into public.iam_campaigns (layout, title) values ('modal', 'A'), ('modal', 'B')$q$) = 1,
         'insert';
  assert (select jsonb_agg(to_jsonb(m) - 'id') from realtime.messages m)
       = '[{"topic": "in_app_messaging", "extension": "broadcast", "payload": {}, "event": "changed", "private": true}]',
         'an empty private broadcast on in_app_messaging';
  assert test.messages_sent_by($q$update public.iam_campaigns set active = true$q$) = 1, 'update';

  -- What apps do sends nothing.
  select id into v_id from public.iam_campaigns where title = 'A';
  truncate realtime.messages;
  perform test.act_as('authenticated', md5('bob')::uuid);
  perform test.track(v_id, 'impression');
  perform public.iam_campaigns_for();
  perform test.act_as('postgres');
  assert (select count(*) from realtime.messages) = 0, 'an event or a fetch sends nothing';

  -- The cascade into iam_events sends nothing more.
  assert test.messages_sent_by($q$delete from public.iam_campaigns where title = 'A'$q$) = 1, 'delete';

  truncate realtime.messages;
  perform test.act_as('service_role');
  update public.iam_campaigns set priority = 1;
  perform test.act_as('postgres');
  assert (select count(*) from realtime.messages) = 1, 'a write by service_role sends too';

  assert test.messages_sent_by($q$truncate public.iam_campaigns cascade$q$) = 1, 'truncate';
end
$$;

\echo '== anon and authenticated receive on in_app_messaging only, and cannot send'
do $$
declare
  v_role text;
begin
  truncate realtime.messages;
  insert into public.iam_campaigns (layout, title) values ('modal', 'Signal');
  -- Not a broadcast, so the policy does not cover it.
  insert into realtime.messages (topic, extension, payload, event, private)
    values ('in_app_messaging', 'presence', '{}', 'sync', true);
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role);
    perform set_config('realtime.topic', 'in_app_messaging', true);
    assert (select count(*) from realtime.messages) = 1, format('%s receives the broadcast on in_app_messaging', v_role);
    perform set_config('realtime.topic', 'other', true);
    assert (select count(*) from realtime.messages) = 0, format('%s receives nothing on another topic', v_role);
    perform set_config('realtime.topic', '', true);
    assert (select count(*) from realtime.messages) = 0, format('%s receives nothing without a topic', v_role);
    perform test.expect_error($q$insert into realtime.messages (topic, extension, payload, event, private)
                                 values ('in_app_messaging', 'broadcast', '{}', 'changed', true)$q$, '42501');
    perform test.act_as('postgres');
  end loop;
end
$$;

\echo '== a project that lets clients send on its own topics still keeps them off in_app_messaging'
do $$
declare
  v_role text;
begin
  -- As in Supabase's Realtime guide: clients may send on any topic.
  create policy "app: clients send" on realtime.messages for insert to anon, authenticated with check (true);
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role);
    perform set_config('realtime.topic', 'room:1', true);
    insert into realtime.messages (topic, extension, payload, event, private)
      values ('room:1', 'broadcast', '{}', 'chat', true);
    perform set_config('realtime.topic', 'in_app_messaging', true);
    perform test.expect_error($q$insert into realtime.messages (topic, extension, payload, event, private)
                                 values ('in_app_messaging', 'broadcast', '{}', 'changed', true)$q$, '42501');
    perform test.act_as('postgres');
  end loop;
  drop policy "app: clients send" on realtime.messages;
end
$$;

rollback;

\echo 'All SQL tests passed.'
