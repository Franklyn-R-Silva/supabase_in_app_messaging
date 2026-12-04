# Coming from Firebase In-App Messaging

The model is the same: a campaign has content, an audience, a schedule,
trigger events and a frequency limit, and shows inside the running app. What
moves is where it lives, from the Firebase console to rows of `iam_campaigns`
in your Supabase Postgres, and who draws it: Flutter widgets that follow your
`Theme`.

What this page says about Firebase was checked against the
[Firebase In-App Messaging docs](https://firebase.google.com/docs/in-app-messaging)
and [`firebase_in_app_messaging` 0.10.2](https://pub.dev/packages/firebase_in_app_messaging)
in December 2026.

## The API, side by side

| `firebase_in_app_messaging` | `supabase_in_app_messaging` |
|---|---|
| `FirebaseInAppMessaging.instance` | `await InAppMessaging.initialize(Supabase.instance.client, appVersion: ..., navigatorKey: ...)`, an instance you keep and pass around; the same `navigatorKey` goes to `MaterialApp` |
| `triggerEvent('purchase_done')`, a `Future<void>` | `trigger('purchase_done')`, `void` |
| Google Analytics events trigger campaigns too | Only `trigger` does: logging an analytics event shows nothing |
| The `app_launch` event and the app-foreground trigger | `app_open`, fired after the first fetch and each time the app comes back to the foreground |
| `setMessagesSuppressed(true)` | `messagesSuppressed = true` |
| Native templates, or `setCustomDisplayEnabled(true)` and your own widget on `onMessageDisplay`, which reports `impress()`, `click()` and `dismiss()` | Flutter widgets by default; `builder:` replaces the content of any layout, and impressions, clicks and dismissals are recorded for you |
| `onMessageClicked` | `onUrl:` gets the url of the button that was tapped |
| `onMessageImpression`, `onMessageDismissed` | No stream: signed-in users' impressions and dismissals land in [`iam_events`](frequency-caps.md#iam_events) |
| `setAutomaticDataCollectionEnabled(false)` | No switch: events go only to your own database, and only for signed-in users |
| The `InAppMessage` your custom display receives | `InAppMessage`, the same name: while both packages are in the app, import one of them with a prefix |

## Triggers: `triggerEvent` and `trigger`

In Firebase a campaign shows on an event: a default one such as `app_launch`,
an event the app logs with Google Analytics, or a name passed to
`triggerEvent`. Here, only `trigger` shows a campaign, and `app_open` is the
one event fired for you:

```dart
// Firebase
await FirebaseInAppMessaging.instance.triggerEvent('purchase_done');

// supabase_in_app_messaging
messaging.trigger('purchase_done');
```

A campaign that relied on an analytics event the app already logs needs a
`trigger` call next to that log. `trigger` shows the highest-priority
campaign for the event (the `priority` column), at most one message at a
time; a trigger while a message is up, or before the campaigns arrived, is
dropped, not queued ([the client API](client-api.md#triggers)).

## Suppressing: `setMessagesSuppressed` and `messagesSuppressed`

```dart
// Firebase
await FirebaseInAppMessaging.instance.setMessagesSuppressed(true);

// supabase_in_app_messaging
messaging.messagesSuppressed = true;
```

Both drop what is triggered while messages are suppressed, rather than
showing it later, and both start unsuppressed on every launch. A message
already on screen stays. `shouldShow:` in `initialize` goes further: it
vetoes one campaign and the next one for the event is offered
([vetoing a message](client-api.md#vetoing-a-message)).

## Campaigns: the console and table rows

A campaign you composed in the Firebase console becomes one insert into
`iam_campaigns`, written in Supabase Studio's Table Editor, the SQL editor or
a migration ([every column](campaigns.md#columns)):

| Firebase console | `iam_campaigns` |
|---|---|
| Template: Card, Modal, Banner | `layout`: `card`, `modal`, `banner` |
| Template: Image only | No equivalent (below) |
| Title, body, image URL or upload | `title` (required), `body`, `image_url` (any `http://` or `https://` URL, such as a public Storage bucket's) |
| A card's primary and secondary action; one action on the others | `buttons`: up to two on any layout, each a `url` or a `dismiss` |
| Colors per message | Your `Theme`, or a `builder` |
| Custom key/value data | No column: branch on `message.id` in `builder` or `shouldShow` |
| Publishing it | `active = true`; a new row is off |
| Start and end | `starts_at`, `ends_at`; null runs until switched off |
| Trigger events | `trigger_events`, `app_open` by default |
| Frequency limit | `max_impressions`, `min_interval`, `stop_after_click` (below) |
| Conversion events | Not built in: join `iam_events` with your own tables (below) |
| Translations | `translations`, per BCP 47 tag, picked from the device's locale ([campaigns](campaigns.md#translations)) |

### Layouts

`banner` is a strip at the top, `modal` a dialog in the middle and `card` a
card at the bottom ([widgets](widgets.md)). **Firebase's image-only layout has
no equivalent:** every message here has a title. The closest is a `modal`
with an `image_url` and a short title, or a `builder` that draws only the
image; the title then still names the message for screen readers.

### Targeting

Firebase targets with Google Analytics: app version, Analytics audiences and
user properties, imported segments, country, language, first open and last
engagement. Here a campaign targets:

| Column | Picks |
|---|---|
| `audience`, `user_ids` | `everyone`, `signed_in`, or the users in `user_ids`, read from the JWT |
| `platforms` | `android`, `ios`, `web`, `macos`, `windows`, `linux` |
| `min_app_version`, `max_app_version` | A version range; the maximum is exclusive |

There are no audiences built from analytics. Build the segment in SQL from
your own tables instead, for example the users with an order this month:

```sql
update iam_campaigns
   set audience = 'users',
       user_ids = (select array_agg(distinct user_id) from orders
                    where created_at >= date_trunc('month', now()))
 where title = 'Thanks for shopping';
```

The list is a snapshot: run the update again to refresh it. An empty one is
rejected, since a `users` audience needs at least one user. Country,
language, first open and last engagement are not targeted. For the last two,
count in the app and fire your own event, such as `trigger('day_7')`.

### Frequency limits and caps

Firebase's limit is per device: by default a campaign is not shown again after
one impression, or it shows at most once every N days. Here there is **no cap
by default**: a campaign for `app_open` shows on every start and resume until
you add one ([frequency caps](frequency-caps.md)):

| Firebase | `iam_campaigns` |
|---|---|
| Once (the default) | `max_impressions = 1` |
| Once every N days | `min_interval = 'N days'` |
| Not available | `max_impressions = 3`: N times in all |
| Not available | `stop_after_click = true`: never again after a url button |

The caps hold per user: on the server across devices for a signed-in user,
and on the device for everyone, including signed-out users.

### Analytics and `iam_events`

Firebase reports impressions, clicks and conversions in its console, through
the Google Analytics SDK it requires. Here, the client records each
impression, click and dismissal of a signed-in user in `iam_events`, in your
database. Read it in the SQL editor or as `service_role`:

```sql
select c.title,
       count(e.id) filter (where e.kind = 'impression') as impressions,
       count(e.id) filter (where e.kind = 'click') as clicks,
       count(e.id) filter (where e.kind = 'dismiss') as dismissals
  from iam_campaigns c
  left join iam_events e on e.campaign_id = c.id
 group by c.id, c.title
 order by impressions desc;
```

A conversion is a join with your own tables, such as orders placed after a
click. Signed-out users send no events, so they are not counted. The
`iam_campaign_stats` view sums the events per campaign and day, with the
click-through rate and unique users, and `iam_prune_events` deletes old ones
([metrics](metrics.md)).

## Switching

1. Run [`supabase/in_app_messaging.sql`](getting-started.md#database-setup)
   in your project.
2. Recreate each running campaign as a row, with the tables above. Firebase
   shows a campaign once by default, so add `max_impressions = 1` to keep
   that.
3. Replace `FirebaseInAppMessaging.instance` with the instance
   `InAppMessaging.initialize` returns, and give `MaterialApp` the same
   `navigatorKey`.
4. Replace each `triggerEvent(event)` with `trigger(event)`, and add a
   `trigger` call where a campaign relied on an analytics event.
5. Replace `setMessagesSuppressed(value)` with
   `messagesSuppressed = value`.
6. With a custom display, move your widget into `builder:` and drop the
   `impress()`, `click()` and `dismiss()` calls.
7. Remove `firebase_in_app_messaging` once no campaign runs there. Until then,
   import one of the two packages with a prefix (`as fiam`): both export
   `InAppMessage`.

## Compared

Firebase In-App Messaging is the more complete product. This package covers
its core, in your own database:

| | Firebase In-App Messaging | supabase_in_app_messaging |
| --- | --- | --- |
| Where campaigns live | A Firebase project | `iam_campaigns` in your Supabase Postgres |
| Where you edit them | The Firebase console | Supabase Studio, SQL or a migration |
| Flutter platforms | Android and iOS | Android, iOS, web, macOS, Windows, Linux |
| Layouts | Card, modal, banner, image only | Card, modal, banner |
| Drawn by | Native templates; Flutter with a custom display (0.10.0 and later) | Flutter widgets that follow your `Theme`, or your `builder` |
| Triggers | Default events, Analytics events, `triggerEvent` | `trigger`, and `app_open` on launch and resume |
| Targeting | Version, Analytics audiences and user properties, imported segments, country, language, first open, last engagement | Everyone, signed in, or a list of users; platforms; a version range |
| Frequency | Per device: once by default, or every N days | Per user and per device: N times, an interval, until clicked; none by default |
| Metrics | Impressions, clicks and conversions in the console | Impressions, clicks and dismissals of signed-in users in `iam_events`, summed per day by `iam_campaign_stats`, read with SQL |
| A/B tests | Yes, with Firebase A/B Testing | No |
| Translations | Yes | Title, body and button texts per locale |
| Depends on | The Google Analytics SDK | `supabase` and `shared_preferences` |

Choose this package when your app already runs on Supabase, or when you want
the campaigns in your own database, drawn in your theme, on every Flutter
platform. Choose Firebase when you need audiences built from Google Analytics,
A/B tests or an image-only message today.
