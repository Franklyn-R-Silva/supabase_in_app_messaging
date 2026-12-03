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

-- =============================================================================
-- Campaigns
-- =============================================================================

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
           or btrim(b ->> 'text') = ''
           or b - array['text', 'action', 'url'] <> '{}'
           or case b ->> 'action'
                when 'dismiss' then b ? 'url'
                when 'url' then jsonb_typeof(b -> 'url') is distinct from 'string' or btrim(b ->> 'url') = ''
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
                 or btrim(t.value ->> 'title') = ''
                 or jsonb_typeof(t.value -> 'body') <> 'string'
                 or case
                      when not t.value ? 'buttons' then false
                      when jsonb_typeof(t.value -> 'buttons') <> 'array'
                           or jsonb_typeof(p_buttons) is distinct from 'array' then true
                      else jsonb_array_length(t.value -> 'buttons') <> jsonb_array_length(p_buttons)
                        or exists (select 1
                                     from jsonb_array_elements(t.value -> 'buttons') b
                                    where jsonb_typeof(b) <> 'string' or btrim(b #>> '{}') = '')
                    end
             end
    )
  end
$$;

create table if not exists public.iam_campaigns (
  id              uuid primary key default gen_random_uuid(),
  layout          text not null check (layout in ('banner', 'modal', 'card')),
  title           text not null check (btrim(title) <> ''),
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

-- No policies on purpose: only iam_campaigns_for reads this table.
alter table public.iam_campaigns enable row level security;
revoke all on table public.iam_campaigns from public, anon, authenticated;

-- =============================================================================
-- Events
-- =============================================================================

-- What each signed-in user was shown and did, for the frequency caps.
-- Signed-out users send nothing: their caps live on the device only.
-- shortcut: no rate limit and no retention yet; both are #7.
create table if not exists public.iam_events (
  id          uuid primary key default gen_random_uuid(),
  campaign_id uuid not null references public.iam_campaigns (id) on delete cascade,
  -- Deleting a user deletes what they were shown.
  user_id     uuid not null references auth.users (id) on delete cascade,
  kind        text not null check (kind in ('impression', 'click', 'dismiss')),
  created_at  timestamptz not null default now()
);
create index if not exists iam_events_user_campaign on public.iam_events (user_id, campaign_id);

-- No policies on purpose: only iam_track writes it and only
-- iam_campaigns_for reads it.
alter table public.iam_events enable row level security;
revoke all on table public.iam_events from public, anon, authenticated;

-- Records that the caller was shown a campaign ('impression'), tapped a url
-- button of it ('click') or closed it otherwise ('dismiss'). An unknown
-- campaign records nothing; an unknown kind raises.
create or replace function public.iam_track(p_campaign_id uuid, p_kind text)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into public.iam_events (campaign_id, user_id, kind)
  select c.id, auth.uid(), p_kind
    from public.iam_campaigns c
   where c.id = p_campaign_id
$$;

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
                   where e.user_id = auth.uid() and e.campaign_id = c.id) seen
   where c.active
     and c.starts_at <= now()
     and (c.ends_at is null or c.ends_at > now())
     and case c.audience
           when 'everyone' then true
           when 'signed_in' then auth.uid() is not null
           when 'users' then auth.uid() = any (c.user_ids)
         end
     and (c.platforms is null or p_context ->> 'platform' = any (c.platforms))
     and (c.min_app_version is null or app.version >= string_to_array(c.min_app_version, '.')::int[])
     and (c.max_app_version is null or app.version < string_to_array(c.max_app_version, '.')::int[])
     and (c.max_impressions is null or seen.impressions < c.max_impressions)
     and (c.min_interval is null or seen.last_impression is null or seen.last_impression <= now() - c.min_interval)
     and not (c.stop_after_click and seen.clicked)
$$;

-- =============================================================================
-- Who may call what
-- =============================================================================

-- Supabase grants execute on new functions to anon and authenticated by
-- default, so revoking from public alone is not enough. iam_buttons_valid and
-- iam_translations_valid keep their grants: the check constraints run them as
-- whoever writes a campaign.
revoke all on function public.iam_campaigns_for(jsonb) from public, anon, authenticated;
grant execute on function public.iam_campaigns_for(jsonb) to anon, authenticated;
-- Signed-out users send no events.
revoke all on function public.iam_track(uuid, text) from public, anon, authenticated;
grant execute on function public.iam_track(uuid, text) to authenticated;
