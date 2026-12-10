# Security model

What clients can and cannot do, with the anon or authenticated key:

- **They cannot read or write `iam_campaigns`.** Row level security is on
  with no policies, and `anon` and `authenticated` have no privileges on it.
  Nobody can list other people's campaigns, read an audience, or create or
  change a campaign from an app.
- **They cannot read or write `iam_events`** either: it is closed the same
  way.
- **They can call `iam_campaigns_for`**, and get the campaigns they may see
  right now.
- **Signed-in users can call `iam_track`**, which records a batch of
  impressions, clicks and dismissals as their own `auth.uid()`. Nobody can
  record an event for someone else or read one back. It keeps at most 300
  events per user in any rolling hour and drops the rest silently, so one
  client cannot flood the table. The time of each event comes from the
  device, clamped to the last 7 days, and moves only that user's own caps
  and [metrics](metrics.md).
- **They cannot read `iam_campaign_stats`**, the metrics view: it reads with
  the caller's rights (`security_invoker`) and `anon` and `authenticated`
  have no grant on it. **Nor can they call `iam_prune_events`**, which only
  `service_role` and `postgres` may.
- **They can receive the "changed" signal and cannot send it.** For
  [live updates](client-api.md#live-updates), a Realtime policy on
  `realtime.messages` lets `anon` and `authenticated` listen on the private
  `in_app_messaging` topic, and a restrictive one keeps them from sending
  on it, even where a policy of your own lets them send on other topics, so
  no one can fake the signal and make every app fetch at once. It is empty: no
  campaign travels over the socket.

Nothing else.

`iam_campaigns_for` is a `security definer` function: it runs as its owner so
it can read the table the caller cannot. Supabase's Security Advisor flags it
as a security definer function that `anon` and `authenticated` can execute.
That is expected: it is the only way in, its only input is the context, and it
returns only the fields a message needs. It runs with an empty `search_path`,
so objects a caller creates cannot stand in for the ones it reads.
`iam_track` works the same way to write `iam_events`, for `authenticated`
only, and the Advisor flags it for `authenticated` the same way. The trigger function
that sends the signal, `iam_notify_changed`, is `security definer` too, so a
change by any writer sends it, and nobody may call it.

**Who the user is comes from the JWT.** The `signed_in` and `users` audiences
read `auth.uid()`, which a client cannot fake. A campaign meant for a list of
users reaches only them.

**The context is claimed by the client.** Platform and app version come from
the device, and anyone with your anon key, which ships inside the app, can
call the function with any context. So:

- A platform or version decides who is shown a campaign; it does not hide
  it. Treat the content of every campaign whose audience is `everyone` or
  `signed_in` as readable by anyone.
- Never put a secret, a coupon meant for one person or a private URL in a
  campaign whose audience is not `users`.

**The device caches what it fetched.** The campaigns, and the events not
sent yet, are stored unencrypted in `shared_preferences`, per project and
per user ([Offline](offline.md)). They are never shown to another user, but
anyone with access to the device's files can read them.

**`service_role` gets what server code needs**, for seeding scripts, CI and
edge functions: it reads and writes `iam_campaigns`, reads and deletes
`iam_events`, reads `iam_campaign_stats`, and calls `iam_campaigns_for` and
`iam_prune_events`. The script grants these by name, so a newer project
without Supabase's default grants on `public` has the same as an older one.
Its key bypasses row level security, so it must never ship in an app.

Report a vulnerability privately, as
[SECURITY.md](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/blob/main/SECURITY.md)
explains, not in a public issue.
