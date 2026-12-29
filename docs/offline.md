# Offline

The client keeps three things on the device with `shared_preferences`. Each
is stored per Supabase project and per user, so on a shared device one
user's data never reaches another:

| What | Written | Read |
|---|---|---|
| The campaigns last fetched | After each successful fetch | By `initialize`, and on each sign-in, sign-out or switch of user |
| What was shown, for the [frequency caps](frequency-caps.md) | After each impression and click | When a trigger first needs it |
| The events not sent yet | After each event and each send | When the queue is next sent |

## Launching offline

`initialize` loads the campaigns cached for the signed-in user (or for
nobody signed in) and starts the first fetch. Then:

- **The fetch succeeds:** the fresh campaigns replace the cached ones, are
  cached in turn, and `app_open` fires on them.
- **The fetch fails** (offline, a timeout, a server error): the cached
  campaigns stay, and `app_open` fires on them if there are any. If there
  are none, `app_open` waits for the first fetch that succeeds.

`trigger` treats cached campaigns like fetched ones: a campaign whose
`ends_at` has passed is skipped, and the frequency caps on the device still
apply. What the cache cannot know is what changed on the server since the
last fetch: a campaign switched off or edited since then still shows from
the cache until a fetch succeeds.

The cache belongs to the `appVersion` that fetched it: after an app update it
starts empty until a fetch succeeds, so an update prompt (`max_app_version`)
cached by the old version does not show in the new one.

A failed fetch never clears the cache. A sign-in, sign-out or switch of user
swaps in that user's own cached campaigns (none, the first time) before it
fetches: the previous user's campaigns are never shown to the next one.

## Images

After each successful fetch that ends with your navigator mounted, the
client warms each campaign's image with Flutter's `precacheImage`, so the
message shows it at once later, even if the network has dropped since. A
fetch that ends before the navigator is mounted warms nothing; the image then
loads when the message shows.

The images are kept **in memory only**, until the app closes. At a cold
launch offline, a cached message shows without its image: the widgets leave
out an image that fails to load.

Why not on disk: a disk cache needs a directory for its files, which means
`path_provider`, and `path_provider` has no web implementation. It would cost
the package its web support and its pub.dev score. If your app already
caches images on disk, render the message with your own image widget through
the [`builder`](widgets.md#your-own-design).

## Events

Each impression, click and dismissal of a signed-in user goes into a queue on
the device, with the time it happened. The queue goes to the server in one
`iam_track` call:

- after each successful fetch;
- after each new event;
- when the app is shown again after being hidden.

One send runs at a time; events that arrive during it go in the next call. A
send that fails, or gets no answer within 30 seconds, keeps the queue for the
next one. The queue is per user: the events of a user who signed out wait for
their next sign-in, and are never sent as someone else.

The queue holds each user's newest 100 events; past that, the oldest are
dropped. The server keeps the time each event happened, within the last 7
days, so caps and metrics count it when it happened, not when it arrived:
see [Metrics](metrics.md#how-events-arrive).

Signed-out users queue nothing: they send no events, and their caps live on
the device only.

## When the store fails

When `shared_preferences` cannot be read (blocked web storage, a corrupt
file), the cache, the caps and the queue start empty and hold in memory until
the app closes. When it cannot be written, they hold in memory from then on.
Messages still show either way.
