-- supabase_in_app_messaging: the database side.
--
-- Run this whole file in the SQL editor or as a migration. It is re-runnable:
-- running it again changes nothing that is already right.
--
-- How to use:
--   - Edit campaigns in Supabase Studio (or as service_role) in
--     iam_campaigns. A new campaign is off: set active to show it.
--   - The app never reads the table. It asks for what it may show:
--       select iam_campaigns_for('{"platform": "android", "app_version": "2.10.0"}');
--     and gets a JSON array of the campaigns that are active, inside their
--     schedule and meant for the caller, highest priority first. The audience
--     rules stay on the server.
--   - Platform and app version come from the app, so they target, they do not
--     protect: a client can claim any of them. Who the user is (signed_in,
--     users) comes from the JWT and cannot be claimed.
--   - The app records what it shows with iam_track, for signed-in users, and
--     iam_campaigns_for leaves out the campaigns the caller has seen as often
--     as their frequency cap allows.
--   - iam_campaign_stats sums those events per campaign and day, for you in
--     Studio; apps cannot read it. iam_prune_events deletes old ones.
--   - Where Realtime is installed, each change to iam_campaigns sends an
--     empty signal, and running apps fetch again (see Live updates).

-- =============================================================================
-- Campaigns
-- =============================================================================

-- Whether p_text is empty or only whitespace as Dart's String.trim sees it
-- (tabs, line breaks, no-break and other Unicode spaces), so that a title or
-- button the app would drop as blank is rejected on save instead.
create or replace function public.iam_blank(p_text text)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select p_text !~ '[^\t\n\v\f\r \u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]'
$$;

-- Up to two buttons, in order, each one of:
--   {"text": "Shop now", "action": "url", "url": "myapp://store"}  hands the url to the app
--   {"text": "Not now", "action": "dismiss"}                         closes the message
-- Nothing else: an unknown key or action is a typo that would show a dead button.
create or replace function public.iam_buttons_valid(p_buttons jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  -- case, not and/or: Postgres may evaluate either side of an and first, and
  -- jsonb_array_elements and "-" raise on the wrong type.
  select case
    when jsonb_typeof(p_buttons) is distinct from 'array' or jsonb_array_length(p_buttons) > 2 then false
    else not exists (
      select 1
        from jsonb_array_elements(p_buttons) b
       where case
         when jsonb_typeof(b) <> 'object' then true
         else jsonb_typeof(b -> 'text') is distinct from 'string'
           or public.iam_blank(b ->> 'text')
           or b - array['text', 'action', 'url'] <> '{}'
           or case b ->> 'action'
                when 'dismiss' then b ? 'url'
                when 'url' then jsonb_typeof(b -> 'url') is distinct from 'string' or public.iam_blank(b ->> 'url')
                else true
              end
       end
    )
  end
$$;

-- The text per locale, keyed by BCP 47 tag (pt, pt-BR, zh-Hant-TW), one entry
-- per tag whatever its case:
--   {"pt-BR": {"title": "Promoção", "body": "...", "buttons": ["Comprar", "Agora não"]}}
-- Each entry may set a title (not blank), a body, and the text of every
-- button, in order; actions and urls are the campaign's. Nothing else: an
-- unknown key or a missing button text is a typo that would show the default.
create or replace function public.iam_translations_valid(p_translations jsonb, p_buttons jsonb)
returns boolean
language sql
immutable
set search_path = ''
as $$
  -- case, not and/or, as in iam_buttons_valid.
  select case
    when jsonb_typeof(p_translations) is distinct from 'object' then false
    -- pt-BR and pt-br would both match the same caller.
    when (select count(distinct lower(k)) <> count(*) from jsonb_object_keys(p_translations) k) then false
    else not exists (
      select 1
        from jsonb_each(p_translations) t
       where t.key !~ '^[A-Za-z]{2,3}(-[A-Za-z0-9]{1,8})*$'
          or case
               when jsonb_typeof(t.value) <> 'object' then true
               -- A missing title or body is null here, which is valid.
               else t.value - array['title', 'body', 'buttons'] <> '{}'
                 or jsonb_typeof(t.value -> 'title') <> 'string'
                 or public.iam_blank(t.value ->> 'title')
                 or jsonb_typeof(t.value -> 'body') <> 'string'
                 or case
                      when not t.value ? 'buttons' then false
                      when jsonb_typeof(t.value -> 'buttons') <> 'array'
                           or jsonb_typeof(p_buttons) is distinct from 'array' then true
                      else jsonb_array_length(t.value -> 'buttons') <> jsonb_array_length(p_buttons)
                        or exists (select 1
                                     from jsonb_array_elements(t.value -> 'buttons') b
                                    where jsonb_typeof(b) <> 'string' or public.iam_blank(b #>> '{}'))
                    end
             end
    )
  end
$$;

create table if not exists public.iam_campaigns (
  id              uuid primary key default gen_random_uuid(),
  layout          text not null check (layout in ('banner', 'modal', 'card')),
  -- Not blank: iam_campaigns_title_check, below.
  title           text not null,
  body            text not null default '',
  image_url       text check (image_url ~ '^https?://\S+$'),
  buttons         jsonb not null default '[]' check (public.iam_buttons_valid(buttons)),
  -- Events the app fires that may show it; the app fires app_open by itself.
  trigger_events  text[] not null default '{app_open}'
                  check (cardinality(trigger_events) > 0
                         and array_position(trigger_events, null) is null
                         and '' <> all (trigger_events)),
  -- Higher shows first.
  priority        integer not null default 0,
  starts_at       timestamptz not null default now(),
  -- Null runs until switched off.
  ends_at         timestamptz check (ends_at > starts_at),
  -- Off by default: a new campaign goes live only when you switch it on.
  active          boolean not null default false,

  -- Audience. everyone: signed in or not; signed_in: any signed-in user;
  -- users: only the users in user_ids.
  audience        text not null default 'everyone' check (audience in ('everyone', 'signed_in', 'users')),
  -- shortcut: the list lives on the row; fine for thousands of users, move it
  -- to a table of its own if segments get bigger.
  user_ids        uuid[],
  -- Null is every platform.
  platforms       text[] check (cardinality(platforms) > 0
                                and platforms <@ array['android', 'ios', 'web', 'macos', 'windows', 'linux']),
  -- Null is every version. major.minor.patch, compared as numbers.
  min_app_version text check (min_app_version ~ '^\d{1,9}\.\d{1,9}\.\d{1,9}$'),

  constraint iam_campaigns_user_ids_iff_users
    check ((audience = 'users') = (coalesce(cardinality(user_ids), 0) > 0))
);

-- Columns added after the first version go here, not in create table, so that
-- running this file again upgrades a table an earlier version made.

-- Dropped first, so that running this file again replaces the btrim check of
-- earlier versions, which let a title of only a tab or a no-break space in.
alter table public.iam_campaigns
  drop constraint if exists iam_campaigns_title_check,
  add constraint iam_campaigns_title_check check (not public.iam_blank(title));

-- Null is every version. Exclusive: shown below it, as an update prompt.
alter table public.iam_campaigns
  add column if not exists max_app_version text check (max_app_version ~ '^\d{1,9}\.\d{1,9}\.\d{1,9}$');
-- Postgres runs check constraints in name order, so this one, after the
-- *_app_version_check ones, never casts a malformed version.
alter table public.iam_campaigns
  drop constraint if exists iam_campaigns_versions_ordered,
  add constraint iam_campaigns_versions_ordered
    check (string_to_array(min_app_version, '.')::int[] < string_to_array(max_app_version, '.')::int[]);

-- Frequency caps, per signed-in user (on the server) and per device (in the
-- app). Null is no cap.
alter table public.iam_campaigns
  add column if not exists max_impressions integer check (max_impressions > 0),
  -- The least time between two impressions.
  add column if not exists min_interval interval check (min_interval > interval '0'),
  -- Never again once a url button of it was tapped.
  add column if not exists stop_after_click boolean not null default false;

-- The text per locale (iam_translations_valid); iam_campaigns_for picks the
-- caller's. Empty: every caller gets title, body and buttons as they are.
alter table public.iam_campaigns
  add column if not exists translations jsonb not null default '{}';
-- Dropped first, so that running this file again adds it again.
alter table public.iam_campaigns
  drop constraint if exists iam_campaigns_translations_valid,
  add constraint iam_campaigns_translations_valid
    check (public.iam_translations_valid(translations, buttons));

-- A null in user_ids is no user: '{NULL}' would pass as a users audience
-- that reaches nobody.
alter table public.iam_campaigns
  drop constraint if exists iam_campaigns_user_ids_no_nulls,
  add constraint iam_campaigns_user_ids_no_nulls check (array_position(user_ids, null) is null);

-- No policies on purpose: only iam_campaigns_for reads this table for apps.
-- service_role (server code with the secret key) manages it.
alter table public.iam_campaigns enable row level security;
revoke all on table public.iam_campaigns from public, anon, authenticated, service_role;
grant select, insert, update, delete on table public.iam_campaigns to service_role;

-- =============================================================================
-- Events
-- =============================================================================

-- What each signed-in user was shown and did, for the frequency caps and the
-- metrics. Signed-out users send nothing: their caps live on the device only.
create table if not exists public.iam_events (
  id          uuid primary key default gen_random_uuid(),
  campaign_id uuid not null references public.iam_campaigns (id) on delete cascade,
  -- Deleting a user deletes what they were shown.
  user_id     uuid not null references auth.users (id) on delete cascade,
  kind        text not null check (kind in ('impression', 'click', 'dismiss')),
  -- When it happened, as the app says (see iam_track).
  created_at  timestamptz not null default now()
);
create index if not exists iam_events_user_campaign on public.iam_events (user_id, campaign_id);

-- When the server got it, for the rate limit: a client could dodge a limit on
-- created_at by backdating. Older rows get the time this column was added.
alter table public.iam_events
  add column if not exists received_at timestamptz not null default now();
create index if not exists iam_events_user_received on public.iam_events (user_id, received_at);
-- For iam_campaign_stats, and for deleting a campaign.
create index if not exists iam_events_campaign_created on public.iam_events (campaign_id, created_at);

-- No policies on purpose: only iam_track writes it, and only
-- iam_campaigns_for and iam_campaign_stats read it.
alter table public.iam_events enable row level security;
-- service_role reads them and deletes old ones, and does no more.
revoke all on table public.iam_events from public, anon, authenticated, service_role;
grant select, delete on table public.iam_events to service_role;

-- The one-event version that the batch below replaced.
drop function if exists public.iam_track(uuid, text);

-- Records a batch of the caller's events, oldest first:
--   [{"campaign_id": "<uuid>", "kind": "impression", "at": 1764756000000}, ...]
-- kind is 'impression' (shown), 'click' (a url button tapped) or 'dismiss'
-- (closed any other way); at is when, in milliseconds since the Unix epoch.
-- The app keeps events while offline, so at comes from its clock: it is
-- clamped to the last 7 days, never the future, and moves only the caller's
-- own caps and metrics.
-- An element that is malformed or names an unknown campaign is skipped; the
-- rest are recorded. At most 300 events per user are kept in any rolling
-- hour; the rest are dropped silently.
create or replace function public.iam_track(p_events jsonb)
returns void
language sql
security definer
set search_path = ''
as $$
  -- One call per user at a time, so parallel calls cannot pass the limit together.
  select pg_advisory_xact_lock(hashtextextended('iam_track ' || auth.uid(), 0));

  insert into public.iam_events (campaign_id, user_id, kind, created_at)
  select c.id, auth.uid(), e.kind,
         now() - make_interval(secs => least(greatest(extract(epoch from now()) - e.at_ms / 1000, 0),
                                             extract(epoch from interval '7 days'))::float8)
    from (select t.n,
                 t.e ->> 'kind' as kind,
                 -- case, not and: the casts raise on what the checks keep out.
                 case when t.e ->> 'campaign_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                      then (t.e ->> 'campaign_id')::uuid end as campaign_id,
                 case when jsonb_typeof(t.e -> 'at') = 'number' then (t.e -> 'at')::numeric end as at_ms
            from jsonb_array_elements(case when jsonb_typeof(p_events) = 'array' then p_events else '[]' end)
                 with ordinality as t(e, n)) e
    join public.iam_campaigns c on c.id = e.campaign_id
   where e.kind in ('impression', 'click', 'dismiss')
     and e.at_ms is not null
   order by e.n
   limit greatest(300 - (select count(*) from public.iam_events
                          where user_id = auth.uid() and received_at > now() - interval '1 hour'), 0)
$$;

-- Deletes the events that happened more than p_older_than ago and returns how
-- many, for a scheduled job. Pruned impressions stop counting toward
-- max_impressions. For service_role and postgres only.
create or replace function public.iam_prune_events(p_older_than interval default '180 days')
returns bigint
language sql
set search_path = ''
as $$
  with pruned as (
    delete from public.iam_events where created_at < now() - p_older_than returning 1
  )
  select count(*) from pruned
$$;

-- =============================================================================
-- Metrics
-- =============================================================================

-- Per campaign and UTC day. security_invoker and no grants to anon or
-- authenticated: apps can never read it; Studio and service_role can.
-- unique_users counts the users who were shown it that day.
create or replace view public.iam_campaign_stats
with (security_invoker = true)
as
select campaign_id,
       (created_at at time zone 'UTC')::date as day,
       count(*) filter (where kind = 'impression') as impressions,
       count(*) filter (where kind = 'click') as clicks,
       -- Clicks per impression; null on a day without impressions.
       round(count(*) filter (where kind = 'click')::numeric
             / nullif(count(*) filter (where kind = 'impression'), 0), 4) as click_through_rate,
       count(*) filter (where kind = 'dismiss') as dismissals,
       count(distinct user_id) filter (where kind = 'impression') as unique_users
  from public.iam_events
 group by campaign_id, day;
revoke all on table public.iam_campaign_stats from public, anon, authenticated, service_role;
grant select on table public.iam_campaign_stats to service_role;

-- =============================================================================
-- What the caller may see
-- =============================================================================

-- The campaigns the caller may see right now, as a JSON array ordered by
-- priority, highest first. p_context is what the app says about itself:
-- {"platform": "android" | "ios" | "web" | "macos" | "windows" | "linux",
--  "app_version": "2.10.0", "locale": "pt-BR"}. A campaign that targets a
-- platform or a minimum or maximum version is left out when the context does
-- not say it matches. So is a campaign the signed-in caller has reached the
-- frequency cap of. Title, body and button texts come from the campaign's
-- translation for the locale (pt-BR, then pt), each field on its own, and
-- default to the campaign's own; the translations themselves are not sent.
create or replace function public.iam_campaigns_for(p_context jsonb default '{}')
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', c.id,
           'layout', c.layout,
           'title', coalesce(tr.exact ->> 'title', tr.lang ->> 'title', c.title),
           'body', coalesce(tr.exact ->> 'body', tr.lang ->> 'body', c.body),
           'image_url', c.image_url,
           'buttons', (select coalesce(jsonb_agg(b || jsonb_build_object('text', coalesce(tr.exact -> 'buttons' -> (n::int - 1),
                                                                                         tr.lang -> 'buttons' -> (n::int - 1),
                                                                                         b -> 'text'))
                                                 order by n), '[]')
                         from jsonb_array_elements(c.buttons) with ordinality as x(b, n)),
           'trigger_events', c.trigger_events,
           -- So a cached copy stops showing it offline.
           'ends_at', c.ends_at,
           -- So the device caps it between fetches, and when signed out.
           'max_impressions', c.max_impressions,
           'min_interval_seconds', extract(epoch from c.min_interval)::float8,
           'stop_after_click', c.stop_after_click
         ) order by c.priority desc, c.starts_at desc, c.id), '[]')
    from public.iam_campaigns c,
         -- The caller; null when signed out. A third-party sign-in whose user id
         -- is not a uuid (Firebase Auth, Clerk, Auth0) counts as signed out:
         -- auth.uid() raises on it.
         (select case when auth.jwt() ->> 'sub' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                      then auth.uid() end as id) me,
         -- shortcut: a pre-release or build suffix is ignored (2.10.0-beta counts
         -- as 2.10.0); compare pre-release tags if a campaign ever targets betas.
         -- Null when missing or malformed, which meets no minimum or maximum.
         (select (regexp_match(p_context ->> 'app_version', '^(\d{1,9})\.(\d{1,9})\.(\d{1,9})(?:[-+]|$)'))::int[] as version) app,
         -- The translation for the caller's locale and for its language alone
         -- (pt-BR and pt); null when there is none. Case and _ or - do not matter.
         lateral (select (select t.value from jsonb_each(c.translations) t where lower(t.key) = l.tag) as exact,
                         (select t.value from jsonb_each(c.translations) t where lower(t.key) = split_part(l.tag, '-', 1)) as lang
                    from (select lower(replace(p_context ->> 'locale', '_', '-')) as tag) l) tr,
         -- What the caller was shown; nothing when signed out.
         lateral (select count(*) filter (where e.kind = 'impression') as impressions,
                         max(e.created_at) filter (where e.kind = 'impression') as last_impression,
                         coalesce(bool_or(e.kind = 'click'), false) as clicked
                    from public.iam_events e
                   where e.user_id = me.id and e.campaign_id = c.id) seen
   where c.active
     and c.starts_at <= now()
     and (c.ends_at is null or c.ends_at > now())
     and case c.audience
           when 'everyone' then true
           when 'signed_in' then me.id is not null
           when 'users' then me.id = any (c.user_ids)
         end
     and (c.platforms is null or p_context ->> 'platform' = any (c.platforms))
     and (c.min_app_version is null or app.version >= string_to_array(c.min_app_version, '.')::int[])
     and (c.max_app_version is null or app.version < string_to_array(c.max_app_version, '.')::int[])
     and (c.max_impressions is null or seen.impressions < c.max_impressions)
     -- In seconds, as min_interval_seconds on the device: now() - min_interval
     -- counts calendar days of the session's time zone (23 hours on a DST
     -- day) and raises past 4713 BC.
     and (c.min_interval is null or seen.last_impression is null
          or extract(epoch from now() - seen.last_impression) >= extract(epoch from c.min_interval))
     and not (c.stop_after_click and seen.clicked)
$$;

-- =============================================================================
-- Live updates
-- =============================================================================

-- Where the realtime schema exists (Supabase projects have it), every
-- statement that changes iam_campaigns sends an empty private broadcast, event
-- 'changed' on topic 'in_app_messaging'. Running apps fetch again; no campaign
-- travels over the socket. Clients can receive on that topic and cannot send
-- on it, so no one can fake the signal and make every app fetch at once.
-- Plain Postgres has no realtime schema: run this file again after enabling it.
-- An older Realtime without realtime.send or realtime.topic gets nothing
-- either: a trigger calling a missing send would make every campaign edit fail.
do $install$
begin
  if to_regclass('realtime.messages') is null
     or to_regprocedure('realtime.send(jsonb,text,text,boolean)') is null
     or to_regprocedure('realtime.topic()') is null then
    return;
  end if;

  -- security definer, so the signal does not depend on what the writer may do
  -- in the realtime schema. Statement level: a bulk edit sends one message.
  create or replace function public.iam_notify_changed()
  returns trigger
  language plpgsql
  security definer
  set search_path = ''
  as $fn$
  begin
    perform realtime.send('{}'::jsonb, 'changed', 'in_app_messaging', true);
    return null;
  end;
  $fn$;
  revoke all on function public.iam_notify_changed() from public, anon, authenticated, service_role;

  -- Never on iam_events: apps write it, and each write would make every app
  -- fetch again.
  drop trigger if exists iam_campaigns_changed on public.iam_campaigns;
  create trigger iam_campaigns_changed
    after insert or update or delete or truncate on public.iam_campaigns
    for each statement execute function public.iam_notify_changed();

  -- Realtime Authorization: a private channel joins only if a policy lets
  -- the role select on its topic.
  drop policy if exists "in_app_messaging: clients receive changes" on realtime.messages;
  create policy "in_app_messaging: clients receive changes"
    on realtime.messages for select to anon, authenticated
    using ((select realtime.topic()) = 'in_app_messaging' and realtime.messages.extension = 'broadcast');
  -- And sends only if one lets it insert. Restrictive, so that a policy of
  -- the app's own that lets clients send on any topic does not cover this one.
  drop policy if exists "in_app_messaging: clients cannot send" on realtime.messages;
  create policy "in_app_messaging: clients cannot send"
    on realtime.messages as restrictive for insert to anon, authenticated
    with check ((select realtime.topic()) is distinct from 'in_app_messaging'
                and realtime.messages.topic is distinct from 'in_app_messaging');
end
$install$;

-- =============================================================================
-- Who may call what
-- =============================================================================

-- Older Supabase projects grant execute on new functions to anon,
-- authenticated and service_role by default, so revoking from public alone is
-- not enough. service_role too: the grants below give back what it needs, so
-- it has the same in a project with default grants and in one without.
revoke all on function
  public.iam_blank(text),
  public.iam_buttons_valid(jsonb),
  public.iam_translations_valid(jsonb, jsonb),
  public.iam_campaigns_for(jsonb),
  public.iam_track(jsonb),
  public.iam_prune_events(interval)
  from public, anon, authenticated, service_role;
-- The check constraints run these as whoever writes a campaign.
grant execute on function
  public.iam_blank(text), public.iam_buttons_valid(jsonb), public.iam_translations_valid(jsonb, jsonb)
  to service_role;
grant execute on function public.iam_campaigns_for(jsonb) to anon, authenticated, service_role;
-- Signed-out users send no events.
grant execute on function public.iam_track(jsonb) to authenticated;
-- For a scheduled job, not for apps.
grant execute on function public.iam_prune_events(interval) to service_role;
