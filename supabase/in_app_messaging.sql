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

-- No policies on purpose: only iam_campaigns_for reads this table.
alter table public.iam_campaigns enable row level security;
revoke all on table public.iam_campaigns from public, anon, authenticated;

-- The campaigns the caller may see right now, as a JSON array ordered by
-- priority, highest first. p_context is what the app says about itself:
-- {"platform": "android" | "ios" | "web" | "macos" | "windows" | "linux",
--  "app_version": "2.10.0"}. A campaign that targets a platform or a minimum
-- or maximum version is left out when the context does not say it matches.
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
           'title', c.title,
           'body', c.body,
           'image_url', c.image_url,
           'buttons', c.buttons,
           'trigger_events', c.trigger_events,
           -- So a cached copy stops showing it offline.
           'ends_at', c.ends_at
         ) order by c.priority desc, c.starts_at desc, c.id), '[]')
    from public.iam_campaigns c,
         -- shortcut: a pre-release or build suffix is ignored (2.10.0-beta counts
         -- as 2.10.0); compare pre-release tags if a campaign ever targets betas.
         -- Null when missing or malformed, which meets no minimum or maximum.
         (select (regexp_match(p_context ->> 'app_version', '^(\d{1,9})\.(\d{1,9})\.(\d{1,9})(?:[-+]|$)'))::int[] as version) app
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
$$;

-- =============================================================================
-- Who may call what
-- =============================================================================

-- Supabase grants execute on new functions to anon and authenticated by
-- default, so revoking from public alone is not enough. iam_buttons_valid
-- keeps its grants: the check constraint runs it as whoever writes a campaign.
revoke all on function public.iam_campaigns_for(jsonb) from public, anon, authenticated;
grant execute on function public.iam_campaigns_for(jsonb) to anon, authenticated;
