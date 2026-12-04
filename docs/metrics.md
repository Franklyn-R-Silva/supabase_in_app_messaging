# Metrics

Every impression, click and dismissal of a signed-in user lands in
`iam_events`, and the `iam_campaign_stats` view sums them per campaign and
day.

## iam_campaign_stats

```sql
select c.title, s.*
  from iam_campaign_stats s
  join iam_campaigns c on c.id = s.campaign_id
 where s.day > current_date - 30
 order by s.day desc, c.title;
```

| Column | Type | What it is |
|---|---|---|
| `campaign_id` | `uuid` | The campaign |
| `day` | `date` | The UTC day the events happened |
| `impressions` | `bigint` | Times it was shown |
| `clicks` | `bigint` | Taps on one of its url buttons |
| `click_through_rate` | `numeric` | `clicks / impressions`, to 4 places (`0.1250` is 12.5%); null on a day without impressions |
| `dismissals` | `bigint` | Times it was closed any other way: a dismiss button, a swipe, back or a tap outside |
| `unique_users` | `bigint` | Users who were shown it that day |

A campaign has no row on a day without events. Sum the columns over a range
of days for totals, except `unique_users`: a user shown a campaign on two
days counts on both. For unique users over a range, count `iam_events`:

```sql
select count(distinct user_id)
  from iam_events
 where campaign_id = '<campaign id>'
   and kind = 'impression'
   and created_at > now() - interval '30 days';
```

`iam_events` has an index on `(campaign_id, created_at)` for these queries.

**Only signed-in users are counted.** Signed-out users send no events, so a
campaign whose audience is `everyone` is shown more often than its numbers
say.

**Apps cannot read it.** The view is `security_invoker`, so it reads
`iam_events` with the caller's rights, and `anon` and `authenticated` have no
grant on it. Read it in Studio, in the SQL editor, or with `service_role`
from a server.

## How events arrive

The client queues each event on the device and sends the queue in one call,
as the signed-in user (see [Offline](offline.md#events)). In the SQL editor,
where nobody is signed in, the same call fails on the null `user_id`:

```sql
select iam_track('[
  {"campaign_id": "<campaign id>", "kind": "impression", "at": 1764756000000},
  {"campaign_id": "<campaign id>", "kind": "click", "at": 1764756004000}
]');
```

- `kind` is `impression`, `click` or `dismiss`. `at` is when it happened, in
  milliseconds since the Unix epoch.
- **The time comes from the device.** Events can wait offline for days, so
  `iam_track` keeps the device's time, clamped to the last 7 days and never
  in the future. A wrong clock moves only that user's own caps and metrics.
  `created_at` holds this time, and `received_at` when the server got it.
- **A bad element is skipped, not raised:** one that is not an object, lacks
  a valid `campaign_id`, `kind` or numeric `at`, or names a campaign that
  does not exist. The rest of the batch is recorded.
- **At most 300 events per user in any rolling hour** are kept, counted by
  `received_at`; the rest are dropped silently, so one client cannot flood
  the table or skew the metrics. A dropped event neither counts here nor caps
  on the server. A person who sees a message a minute stays far below it.

Only `authenticated` may call `iam_track`, and only as itself: the user is
`auth.uid()`.

## Retention

`iam_events` grows with every message shown. `iam_prune_events` deletes the
events that happened longer ago than an interval, 180 days by default, and
returns how many it deleted:

```sql
select iam_prune_events();                    -- older than 180 days
select iam_prune_events(interval '90 days');
```

Only `service_role` and `postgres` may call it.

To run it every night, enable the `pg_cron` extension (Database → Extensions
in the dashboard) and schedule it:

```sql
select cron.schedule('iam-prune-events', '30 3 * * *', 'select public.iam_prune_events()');
```

`pg_cron` is optional: you can call `iam_prune_events` by hand or from any job
that holds the `service_role` key.

**Pruning resets caps.** `max_impressions` counts a user's impressions in
`iam_events`, so once old impressions are pruned they stop counting, and that
user can be shown the campaign again. The same goes for a pruned click and
`stop_after_click`. The device keeps its own counts, which are never pruned,
so the same device still caps it. Keep the interval longer than any capped
campaign runs.
