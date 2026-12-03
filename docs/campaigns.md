# Campaigns

A campaign is one row of `iam_campaigns`. Edit it in Supabase Studio's Table
Editor, in the SQL editor, or as `service_role` from a script. Apps never read
the table: they call `iam_campaigns_for` and get back only what they may show.

## Columns

| Column | Type | Default | What it is |
|---|---|---|---|
| `id` | `uuid` | random | The campaign id the app receives |
| `layout` | `text` | *required* | `banner`, `modal` or `card` |
| `title` | `text` | *required* | The headline; screen readers announce it. Not blank |
| `body` | `text` | `''` | The text under the title |
| `image_url` | `text` | null | An `http://` or `https://` URL, such as a public Storage bucket's |
| `buttons` | `jsonb` | `[]` | Up to two buttons, in order (below) |
| `trigger_events` | `text[]` | `{app_open}` | The app events that may show it. Not empty |
| `priority` | `integer` | `0` | Higher shows first |
| `starts_at` | `timestamptz` | `now()` | Hidden before this |
| `ends_at` | `timestamptz` | null | Hidden from this on; null runs until switched off. After `starts_at` |
| `active` | `boolean` | `false` | The switch. A new campaign is off |
| `audience` | `text` | `everyone` | `everyone`, `signed_in` or `users` |
| `user_ids` | `uuid[]` | null | Who sees it, when `audience` is `users`; set only then |
| `platforms` | `text[]` | null | Any of `android`, `ios`, `web`, `macos`, `windows`, `linux`; null is all |
| `min_app_version` | `text` | null | `major.minor.patch`; null is every version |
| `max_app_version` | `text` | null | `major.minor.patch`, exclusive: shown below it. Above `min_app_version` when both are set |
| `max_impressions` | `integer` | null | Shown at most this many times to one user; null is no limit ([frequency caps](frequency-caps.md)) |
| `min_interval` | `interval` | null | At least this long between two impressions, such as `'1 day'`; null is none |
| `stop_after_click` | `boolean` | `false` | Never shown again once the user tapped one of its url buttons |

Check constraints reject a value the app could not show — an unknown layout, a
blank title, a third button, a `users` audience with no users — when you save
it, not on the device.

## Buttons

Each button is one of:

```json
{"text": "Shop now", "action": "url", "url": "myapp://store"}
{"text": "Not now", "action": "dismiss"}
```

Any button closes the message. A `url` button then hands its url to the app,
which opens it: a deep link, a route of your router, or a web page. An unknown
key or action is rejected, because a typo would show a button that does
nothing.

## Who sees a campaign

`iam_campaigns_for(p_context)` returns a campaign when all of these hold:

- `active` is true, `starts_at` has passed, and `ends_at` is null or still
  ahead.
- The audience matches: `everyone` always; `signed_in` when the caller has a
  session; `users` when the caller's `auth.uid()` is in `user_ids`.
- `platforms` is null, or lists the `platform` the context sends.
- The signed-in caller has not reached its frequency cap, counting what
  `iam_track` recorded on any device.
- `min_app_version` is null, or the context's `app_version` is that version or
  later; and `max_app_version` is null, or the version is below it. Versions compare as numbers, so `2.10.0` is after `2.9.0`; a
  pre-release or build suffix is ignored (`2.10.0-beta` counts as `2.10.0`).

A campaign that targets a platform or a version is left out when the context
does not say it matches — a missing or malformed version satisfies no minimum
and no maximum.

The audience comes from the JWT and cannot be claimed. Platform and version
come from the app, so they target; they do not protect
([security model](security.md)).

## What the app receives

A JSON array, highest `priority` first (then the latest `starts_at`), with only
what it needs to render:

```sql
select iam_campaigns_for('{"platform": "android", "app_version": "2.10.0"}');
```

```json
[
  {
    "id": "6f1c2a54-2d0e-4a39-9a51-8f0b1d6e7c10",
    "layout": "card",
    "title": "Summer sale",
    "body": "Everything 20% off this week.",
    "image_url": "https://example.com/sale.png",
    "buttons": [
      {"text": "Shop now", "action": "url", "url": "myapp://store"},
      {"text": "Not now", "action": "dismiss"}
    ],
    "trigger_events": ["app_open", "purchase_done"],
    "ends_at": "2026-12-31T23:59:59+00:00",
    "max_impressions": 3,
    "min_interval_seconds": 86400,
    "stop_after_click": true
  }
]
```

The audience, `starts_at`, `priority` and `active` stay on the server; the
order of the list carries the priority. The caps are sent so that the device
enforces them between fetches and for signed-out users. `ends_at` is sent so that a copy cached
on the device stops showing the campaign offline.

## Recipe: an update prompt

Android users below 2.10.0 see this modal on app open until they update:

```sql
insert into iam_campaigns (layout, title, body, buttons, platforms, max_app_version, priority, active)
values (
  'modal',
  'Update available',
  'This version will stop working soon. Update to keep going.',
  '[{"text": "Update", "action": "url", "url": "https://play.google.com/store/apps/details?id=com.example.app"},
    {"text": "Not now", "action": "dismiss"}]',
  '{android}',
  '2.10.0',
  100,
  true
);
```

Add the same row with `'{ios}'` and the App Store link for iOS. A high
`priority` puts it before any other `app_open` campaign.
