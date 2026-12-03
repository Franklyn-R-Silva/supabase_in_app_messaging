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
- **Signed-in users can call `iam_track`**, which records an impression,
  click or dismissal of a campaign as their own `auth.uid()`. Nobody can
  record an event for someone else or read one back. There is no rate limit
  on it yet
  ([#7](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues/7)).

Nothing else.

`iam_campaigns_for` is a `security definer` function: it runs as its owner so
it can read the table the caller cannot. Supabase's Security Advisor flags it
as a security definer function that `anon` can execute. That is expected: it
is the only way in, its only input is the context, and it returns only the
fields a message needs. It runs with an empty `search_path`, so objects a
caller creates cannot stand in for the ones it reads. `iam_track` works the
same way to write `iam_events`, for `authenticated` only.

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

**`service_role` keeps full access** to the table, for seeding scripts, CI and
edge functions. Its key bypasses row level security, so it must never ship in
an app.

Report a vulnerability privately, as
[SECURITY.md](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/blob/main/SECURITY.md)
explains, not in a public issue.
