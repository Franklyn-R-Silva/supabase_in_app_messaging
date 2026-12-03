-- Tests for supabase/in_app_messaging.sql on a plain Postgres. Run it with
-- tool/test_sql.sh. The first part stands in for what a Supabase project
-- already has; it is not part of what users install.

set client_min_messages = warning;

-- =============================================================================
-- Supabase stand-ins
-- =============================================================================

create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;

create schema auth;
grant usage on schema auth to anon, authenticated, service_role;
create function auth.uid() returns uuid language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
$$;

-- What a Supabase project grants on new objects in public, so the script's
-- revokes are really exercised.
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;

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
  perform set_config('request.jwt.claim.sub', coalesce(p_user::text, ''), true);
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

-- The titles iam_campaigns_for gives the current role, in its order.
create function test.titles(p_context jsonb default '{}') returns text[] language sql as $$
  select coalesce(array_agg(e ->> 'title' order by n), '{}')
    from jsonb_array_elements(public.iam_campaigns_for(p_context)) with ordinality as t(e, n)
$$;

do $$
begin
  assert (select count(*) from pg_proc
           where pronamespace = 'public'::regnamespace and proname like 'iam\_%') = 2,
         'two functions, no duplicates';
  assert (select relrowsecurity from pg_class where oid = 'public.iam_campaigns'::regclass),
         'RLS on campaigns';
  assert (select count(*) from pg_policies where tablename = 'iam_campaigns') = 0,
         'no policy on campaigns';
  assert (select prosecdef and 'search_path=""' = any (proconfig) from pg_proc
           where oid = 'public.iam_campaigns_for(jsonb)'::regprocedure),
         'iam_campaigns_for is security definer with an empty search_path';
  assert has_function_privilege('anon', 'public.iam_campaigns_for(jsonb)', 'execute')
         and has_function_privilege('authenticated', 'public.iam_campaigns_for(jsonb)', 'execute'),
         'anon and authenticated may call iam_campaigns_for';
  assert not has_table_privilege('anon', 'public.iam_campaigns', 'select, insert, update, delete, truncate, references, trigger')
         and not has_table_privilege('authenticated', 'public.iam_campaigns', 'select, insert, update, delete, truncate, references, trigger'),
         'anon and authenticated have no privilege on campaigns';
end
$$;

-- =============================================================================
-- The table is closed
-- =============================================================================

\echo '== anon and authenticated cannot read or write the table'
do $$
declare
  v_role text;
begin
  insert into public.iam_campaigns (layout, title, active) values ('modal', 'Hidden', true);
  foreach v_role in array array['anon', 'authenticated'] loop
    perform test.act_as(v_role, case when v_role = 'authenticated' then md5('alice')::uuid end);
    perform test.expect_error('select * from public.iam_campaigns', '42501');
    perform test.expect_error($q$insert into public.iam_campaigns (layout, title) values ('modal', 'x')$q$, '42501');
    perform test.expect_error('update public.iam_campaigns set active = false', '42501');
    perform test.expect_error('delete from public.iam_campaigns', '42501');
    perform test.act_as('postgres');
  end loop;
  assert (select count(*) from public.iam_campaigns where active) = 1, 'the campaign is untouched';
  truncate public.iam_campaigns;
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
                                    max_app_version)
  values ('card', 'New feature', 'Try it', 'https://example.com/a.png',
          '[{"text": "Open", "action": "url", "url": "myapp://feature"}, {"text": "Later", "action": "dismiss"}]',
          '{app_open,purchase_done}', 3, now() - interval '1 day', now() + interval '1 day', true,
          'users', array[md5('alice')::uuid], '{android,ios}', '2.10.0', '3.0.0');
  insert into public.iam_campaigns (layout, title) values ('banner', 'Defaults');
  -- As text, '2.10.0' < '2.9.0'.
  insert into public.iam_campaigns (layout, title, min_app_version, max_app_version) values ('modal', 'Range', '2.9.0', '2.10.0');
  insert into public.iam_campaigns (layout, title, max_app_version) values ('modal', 'Max only', '2.0.0');

  assert (select buttons = '[]' and trigger_events = '{app_open}' and priority = 0 and not active
                 and audience = 'everyone' and user_ids is null and platforms is null and min_app_version is null
                 and max_app_version is null
            from public.iam_campaigns where title = 'Defaults'),
         'defaults: no buttons, app_open, priority 0, off, everyone, any platform and version';
  truncate public.iam_campaigns;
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

  foreach v_bad in array array[
    '{}',                                                                   -- not an array
    'null',
    '[{"text": "a", "action": "dismiss"}, {"text": "b", "action": "dismiss"}, {"text": "c", "action": "dismiss"}]',
    '["Open"]',                                                             -- not an object
    '[{"action": "dismiss"}]',                                              -- no text
    '[{"text": "", "action": "dismiss"}]',
    '[{"text": 1, "action": "dismiss"}]',
    '[{"text": "Open"}]',                                                   -- no action
    '[{"text": "Open", "action": "call"}]',                                 -- unknown action
    '[{"text": "Open", "action": "url"}]',                                  -- url action without url
    '[{"text": "Open", "action": "url", "url": ""}]',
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

  assert (select count(*) from public.iam_campaigns) = 0, 'nothing was stored';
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
  truncate public.iam_campaigns;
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
  truncate public.iam_campaigns;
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
  truncate public.iam_campaigns;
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
  truncate public.iam_campaigns;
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
  truncate public.iam_campaigns;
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
  truncate public.iam_campaigns;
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
  truncate public.iam_campaigns;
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
  truncate public.iam_campaigns;
end
$$;

\echo '== only what the app needs to render'
do $$
declare
  v_one jsonb;
begin
  insert into public.iam_campaigns (layout, title, body, image_url, buttons, trigger_events, active,
                                    ends_at, audience, platforms, min_app_version)
  values ('card', 'Sale', 'Half price', 'https://example.com/sale.png',
          '[{"text": "Shop", "action": "url", "url": "myapp://store"}]', '{purchase_done}', true,
          now() + interval '1 day', 'signed_in', '{android}', '1.0.0');

  perform test.act_as('authenticated', md5('alice')::uuid);
  v_one := public.iam_campaigns_for('{"platform": "android", "app_version": "1.0.0"}') -> 0;
  perform test.act_as('postgres');

  assert (select array_agg(k order by k) from jsonb_object_keys(v_one) k)
         = array['body', 'buttons', 'ends_at', 'id', 'image_url', 'layout', 'title', 'trigger_events'],
         'content, triggers and end only: no audience, schedule start, priority or active';
  assert v_one ->> 'id' = (select id::text from public.iam_campaigns), 'the id';
  assert v_one ->> 'layout' = 'card' and v_one ->> 'title' = 'Sale' and v_one ->> 'body' = 'Half price'
         and v_one ->> 'image_url' = 'https://example.com/sale.png', 'the content';
  assert v_one -> 'buttons' = '[{"text": "Shop", "action": "url", "url": "myapp://store"}]', 'the buttons';
  assert v_one -> 'trigger_events' = '["purchase_done"]', 'the trigger events';
  assert (v_one ->> 'ends_at')::timestamptz = (select ends_at from public.iam_campaigns), 'the end';

  perform test.act_as('anon');
  assert public.iam_campaigns_for() = '[]', 'an empty array, not null, when nothing applies';
  perform test.act_as('postgres');
  truncate public.iam_campaigns;
end
$$;

\echo 'All SQL tests passed.'
