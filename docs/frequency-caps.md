# Frequency caps

A campaign for `app_open` shows on every start and resume unless you cap it.
Three columns of `iam_campaigns` do that, alone or together:

| Column | Type | Default | What it does |
|---|---|---|---|
| `max_impressions` | `integer` | null | Shown at most this many times to one user. Above 0; null is no limit |
| `min_interval` | `interval` | null | At least this long between two impressions, such as `'1 day'`. Above 0; null is none |
| `stop_after_click` | `boolean` | `false` | Never shown again once the user tapped one of its url buttons |

```sql
-- Once a day, at most three times, and never again after "Shop now".
update iam_campaigns
   set max_impressions = 3, min_interval = '1 day', stop_after_click = true
 where title = 'Summer sale';
```

## What counts

- **Impression:** the message appeared on screen. A trigger that shows
  nothing (suppressed, vetoed, another message up) is not one.
- **Click:** the user tapped a `url` button.
- **Dismissal:** the message closed any other way: a `dismiss` button, a
  swipe, the back button or a tap outside it.

Only impressions count toward `max_impressions` and `min_interval`, and only
clicks toward `stop_after_click`. Dismissals are recorded for the metrics
([#7](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues/7)) and cap nothing.

## Where the caps hold

**On the server, for signed-in users.** The client sends each impression,
click and dismissal to `iam_track`, which stores it in `iam_events` with the
caller's `auth.uid()`. `iam_campaigns_for` leaves out every campaign the
caller has reached the cap of, so the cap holds on every device of that user
and after a reinstall.

**On the device, for everyone.** The client also counts, per campaign, the
impressions, the last impression and whether it was clicked, and keeps them
with `shared_preferences`, per Supabase project and per user. `trigger` skips
a campaign capped here. This is what caps:

- a signed-out user, who sends nothing to the server;
- the campaigns already fetched, between two fetches (the app may resume
  many times between them);
- a device that is offline.

Another user who signs in on the same device starts from their own counts:
one user's caps never apply to another.

`iam_campaigns_for` returns the three caps with each campaign, the interval
in seconds:

```json
{"max_impressions": 3, "min_interval_seconds": 86400, "stop_after_click": true}
```

`InAppMessage` holds them as `maxImpressions`, `minInterval` (a `Duration`)
and `stopAfterClick`.

## iam_events

| Column | Type | What it is |
|---|---|---|
| `id` | `uuid` | Random |
| `campaign_id` | `uuid` | The campaign; deleting it deletes its events |
| `user_id` | `uuid` | The user, from `auth.uid()`; deleting the user deletes their events |
| `kind` | `text` | `impression`, `click` or `dismiss` |
| `created_at` | `timestamptz` | When it was recorded |

Like `iam_campaigns`, it has row level security on, no policies and no grants
to `anon` or `authenticated`: apps can neither read it nor insert into it.
They write through `iam_track(p_campaign_id uuid, p_kind text)`, which only
`authenticated` may call. An unknown campaign records nothing; an unknown
kind raises.

## Limits

- **Signed-out users are capped on the device only.** Clearing the app's
  data, or another device, starts them over. A client built with
  `accessToken` counts as signed out.
- **Between fetches a device counts only its own impressions.** A user who
  saw a campaign on another device in the meantime may see it again here
  until the next fetch (start, sign-in or `fetch()`) leaves it out.
- **An event that fails to send is lost.** Offline, the device still caps;
  the server learns nothing of it. Queuing events offline is
  [#8](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues/8).
- **A device clock set back** counts as time passed, so it cannot hide a
  campaign until the clock catches up.
- **When the device's store cannot be read or written**, the caps hold in
  memory until the app closes, and messages still show.
- **No rate limit on `iam_track` and no retention for `iam_events` yet.**
  A signed-in client can only add events as itself, which caps itself and
  can skew the metrics. Both are [#7](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues/7).
