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
clicks toward `stop_after_click`. Dismissals are recorded for the
[metrics](metrics.md) and cap nothing.

## Where the caps hold

**On the server, for signed-in users.** The client queues each impression,
click and dismissal on the device, with the time it happened, and sends the
queue to `iam_track` in one call ([Offline](offline.md#events)).
`iam_track` stores the events in `iam_events` with the caller's
`auth.uid()`. `iam_campaigns_for` leaves out every campaign the caller has
reached the cap of, so the cap holds on every device of that user and after
a reinstall.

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
| `created_at` | `timestamptz` | When it happened, by the device's clock, within the last 7 days |
| `received_at` | `timestamptz` | When the server got it, for the rate limit |

Like `iam_campaigns`, it has row level security on, no policies and no grants
to `anon` or `authenticated`: apps can neither read it nor insert into it.
They write through `iam_track(p_events jsonb)`, a batch that only
`authenticated` may call. A malformed element or an unknown campaign is
skipped. See [Metrics](metrics.md#how-events-arrive) for the format, the
clamp on the time and the rate limit.

## Limits

- **Signed-out users are capped on the device only.** Clearing the app's
  data, or another device, starts them over. A client built with
  `accessToken` counts as signed out.
- **Between fetches a device counts only its own impressions.** A user who
  saw a campaign on another device in the meantime may see it again here
  until the next fetch leaves it out (a start, a sign-in, a return to the
  app, a change to the campaigns or `fetch()`; see
  [Fetching](client-api.md#fetching)).
- **Events sent late count late elsewhere.** Offline, the device still caps,
  and its events wait in a queue (the user's newest 100) until the network
  is back. Until then, the user's other devices do not count them.
- **A device clock set back** counts as time passed, so it cannot hide a
  campaign until the clock catches up.
- **When the device's store cannot be read or written**, the caps hold in
  memory until the app closes, and messages still show.
- **Past 300 events per user in an hour, `iam_track` drops the rest.** A
  dropped impression does not cap on the server. See
  [Metrics](metrics.md#how-events-arrive).
- **Pruning old events resets the caps** they counted toward on the server.
  See [Retention](metrics.md#retention).
