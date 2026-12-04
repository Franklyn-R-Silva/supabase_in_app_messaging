# The client API

## InAppMessaging.initialize

```dart
final navigatorKey = GlobalKey<NavigatorState>();

final messaging = await InAppMessaging.initialize(
  Supabase.instance.client,
  appVersion: '1.4.0',
  navigatorKey: navigatorKey,
  onUrl: (url) => launchUrl(Uri.parse(url)),
);

runApp(MaterialApp(navigatorKey: navigatorKey, home: const HomePage()));
```

| Parameter | Type | Default | Description |
| --- | --- | --- | --- |
| `client` | `SupabaseClient` | *required* | The client that calls `iam_campaigns_for`. Its signed-in user decides which campaigns come back. |
| `appVersion` | `String` | *required* | Sent to the database as `app_version`, for campaigns with a minimum or maximum app version. From `package_info_plus` or your build config. |
| `navigatorKey` | `GlobalKey<NavigatorState>` | *required* | The key your `MaterialApp` uses. Messages are shown on its navigator. |
| `onUrl` | `ValueChanged<String>?` | `null` | Called with the url of a url button the user tapped. Your app opens it. |
| `builder` | `InAppMessageBuilder?` | `null` | Replaces the content of any layout, as in `showInAppMessage`. Return null to keep the default for a message. |
| `shouldShow` | `bool Function(InAppMessage)?` | `null` | Return false to refuse a message. See [Vetoing a message](#vetoing-a-message). |

`initialize` is async: it loads what this device kept for the signed-in user
from `shared_preferences` (the campaigns last fetched, what was shown, for
the [frequency caps](frequency-caps.md), and the events not sent yet; see
[Offline](offline.md)), then starts the first fetch in the background and
returns without waiting for the network. It never throws: when the device's
store cannot be read, all of this holds in memory until the app closes. Call
it in an async `main` before `runApp`.
`InAppMessaging` is a plain class, not a singleton: keep the instance it
returns and pass it where you need it.

## InAppMessaging

| Member | Returns | Description |
| --- | --- | --- |
| `fetch()` | `Future<void>` | Fetches the campaigns again. See [Fetching](#fetching). |
| `trigger(event)` | `void` | Shows the campaign for `event`, if there is one. See [Triggers](#triggers). |
| `messagesSuppressed` | `bool` | While true, nothing is shown. See [Suppressing messages](#suppressing-messages). |
| `dispose()` | `void` | Stops watching sign-ins and the app lifecycle, leaves the Realtime channel, and drops the campaigns. |

## Fetching

`fetch()` calls `iam_campaigns_for` with this context and keeps the campaigns
in memory, in the order it returns them, which is the priority order. It also
caches them on the device, warms their images in memory and sends the
[events waiting](offline.md#events) to be sent:

```json
{"platform": "android", "app_version": "1.4.0", "locale": "pt-BR"}
```

`platform` is one of `android`, `ios`, `web`, `macos`, `windows` and `linux`.
`locale` is the device's locale as a language tag, read on each fetch; the
server answers with each campaign's [translation](campaigns.md#translations)
for it. A change of the device's language shows from the next fetch.
Each element is read with `InAppMessage.tryParse`, and what this version
cannot show (an unknown layout, a missing title) is skipped.

You rarely call it yourself. The client fetches:

- right after `initialize`;
- after each sign-in, sign-out or switch to another user. The previous
  user's campaigns are first swapped for the ones cached for the new user
  (none, the first time), so they are never shown to the next one, even
  when the new fetch fails;
- a few seconds after a campaign changes in the database, and after the app
  is shown again. See [Live updates](#live-updates).

Call `fetch()` to refresh, or to find out why a fetch failed. Calls that
overlap share one request, so a call right after `initialize` costs
nothing extra. It throws when the fetch fails, and keeps the campaigns
fetched or cached before:

- a `PostgrestException` when the database rejects the call, for example
  when `iam_campaigns_for` does not exist;
- a network error, such as `ClientException` or `SocketException`;
- an `AuthException` when the session has expired and cannot be refreshed,
  for example offline;
- a `TimeoutException` after 30 seconds;
- a `FormatException` when the response is not a JSON array.

The fetches the client starts on its own drop their errors: the next change
of user, change signal or `fetch()` tries again.

### Live updates

Pausing a broken campaign in Studio reaches running apps within seconds, with
nothing to set up in the app. Where Realtime is enabled, every statement that
changes `iam_campaigns` sends an empty "changed" broadcast on the private
Realtime topic `in_app_messaging`. The client joins that channel in
`initialize`, and on the signal it waits a random 1 to 5 seconds, so that
every app does not fetch at the same moment, then fetches. Signals during the
wait share that one fetch, and a fetch already in flight is shared too.

The signal says that something changed, never what: no campaign travels over
the socket, and apps cannot send it ([Security model](security.md)). A signal
sent while the app was hidden, or while the connection was down, never
arrives, so the client fetches the same way when the app is shown again after
being hidden and when the channel joins again after a drop.

The database side is the Live updates section of
`supabase/in_app_messaging.sql`, installed only where the `realtime` schema
exists. Run the file again after enabling Realtime. Use one `InAppMessaging`
per `SupabaseClient`: the channel has a fixed name. `dispose()` leaves it.

## Triggers

```dart
messaging.trigger('purchase_done');
```

`trigger(event)` shows the first campaign, in priority order, whose trigger
events include `event` and whose `ends_at` has not passed, with
`showInAppMessage` on your navigator.

`app_open` is triggered for you after the first fetch (as soon as your
navigator is mounted, if the fetch ends first, for example behind a splash
screen): on the fetched campaigns when it succeeds, and on the cached ones
when it fails, as at an [offline launch](offline.md#launching-offline). With
nothing cached, it waits for the first fetch that succeeds. It is also
triggered each time the app is shown again after being hidden (not on a
focus change such as pulling down the notification shade).

Nothing is shown, and the event is dropped rather than queued, when:

- no campaign has the event, or the campaigns have not arrived yet;
- a message is already on screen: at most one shows at a time;
- `messagesSuppressed` is true;
- every campaign for the event reached its frequency cap;
- `shouldShow` refused every campaign for the event;
- the navigator is not mounted yet.

Triggers are event names only. There is no "on the third launch" or other
count of occurrences: count on the device and fire your own event, such as
`trigger('third_launch')`.

A campaign for `app_open` shows on every start and resume unless it has a
[frequency cap](frequency-caps.md). The client counts each impression and
url-button click on the device, per user, and skips a campaign that reached
its cap; for a signed-in user it also queues each impression, click and
dismissal and sends them to `iam_track` in batches, so the cap holds on
every device and the [metrics](metrics.md) count them. A campaign the cap
skips is not offered to `shouldShow`.

### Suppressing messages

Like Firebase's `setMessagesSuppressed`, set `messagesSuppressed` on screens
that must not be interrupted, such as checkout or a video, and clear it when
leaving them:

```dart
@override
void initState() {
  super.initState();
  messaging.messagesSuppressed = true;
}

@override
void dispose() {
  messaging.messagesSuppressed = false;
  super.dispose();
}
```

A message already on screen stays.

### Vetoing a message

`shouldShow` is called with each campaign that matches the event, in
priority order, until one is accepted. Return false to refuse a message, for
example an upgrade offer to someone who already upgraded:

```dart
shouldShow: (message) => !(isPro && message.id == upgradeCampaignId),
```

A refused campaign is skipped, and the next one for the event is offered.

## Testing

`package:supabase_in_app_messaging/testing.dart` has `FakeInAppMessaging`,
an `InAppMessaging` whose campaigns are a list in memory. Pass it where your
app takes an `InAppMessaging`, and a widget test can show a message, tap its
buttons and check what was recorded, without Supabase. It does not export the
main library, so import both:

```dart
import 'package:supabase_in_app_messaging/supabase_in_app_messaging.dart';
import 'package:supabase_in_app_messaging/testing.dart';

testWidgets('a purchase asks for a rating', (tester) async {
  final navigatorKey = GlobalKey<NavigatorState>();
  final opened = <String>[];
  final messaging = FakeInAppMessaging(
    navigatorKey: navigatorKey,
    onUrl: opened.add,
    messages: const [
      InAppMessage(
        id: 'rate',
        layout: InAppMessageLayout.modal,
        title: 'Enjoying it?',
        buttons: [InAppMessageButton(text: 'Rate', url: 'store://rate')],
        triggerEvents: ['purchase_done'],
      ),
    ],
  );
  await tester.pumpWidget(MyApp(messaging: messaging, navigatorKey: navigatorKey));

  messaging.trigger('purchase_done');
  await tester.pumpAndSettle();
  await tester.tap(find.text('Rate'));
  await tester.pumpAndSettle();

  expect(opened, ['store://rate']);
  expect(messaging.events, [
    (campaignId: 'rate', kind: 'impression'),
    (campaignId: 'rate', kind: 'click'),
  ]);
});
```

`trigger` picks the campaign with the same rules as the real client: the
event, the end date, the frequency caps, `messagesSuppressed`, `shouldShow`
and one message at a time. It shows it with the same `showInAppMessage`,
`onUrl` and `builder`. Set `messages` to change the campaigns mid-test.
`fetch` does nothing, and nothing fires by itself: call `trigger('app_open')`
where the real client would.
