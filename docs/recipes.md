# Recipes

Short, copy-pasteable campaigns. Each one is an insert for the SQL editor plus
the Dart that shows it. They assume the
[database setup](getting-started.md#database-setup) is done and `messaging` is
the `InAppMessaging` you got from `initialize`.

The texts, events and links are yours to change. A url button hands its url
to your `onUrl`, which opens it.

- [An onboarding tip](#an-onboarding-tip)
- [A rating prompt](#a-rating-prompt)
- [A new feature announcement](#a-new-feature-announcement)
- [An update prompt](#an-update-prompt)

## An onboarding tip

Shown once, on the first screen.

```sql
insert into iam_campaigns (layout, title, body, buttons, trigger_events, max_impressions, active)
values (
  'banner',
  'Swipe to finish a task',
  'Swipe a task to the left to mark it done.',
  '[{"text": "Got it", "action": "dismiss"}]',
  '{home_shown}',
  1,
  true
);
```

The first screen fires its own event, so the tip never shows on another
screen the way an `app_open` one could after a resume:

```dart
class _HomePageState extends State<HomePage> {
  @override
  void initState() {
    super.initState();
    // On the very first launch the campaigns may still be on their way, and a
    // trigger before they arrive is dropped. fetch() shares the request
    // initialize started.
    messaging.fetch().whenComplete(() {
      if (mounted) messaging.trigger('home_shown');
    }).ignore();
  }

  // ...
}
```

Only one message shows at a time: when an `app_open` campaign comes up first,
the tip waits for the next launch. `max_impressions` counts per user, so
someone who saw the tip signed out sees it once more after signing in; after
that it is capped on every device
([where the caps hold](frequency-caps.md#where-the-caps-hold)).

## A rating prompt

After a purchase, at most every 30 days, and never again once the user tapped
"Rate it".

```sql
insert into iam_campaigns
  (layout, title, body, buttons, trigger_events, min_interval, stop_after_click, active)
values (
  'modal',
  'Enjoying the app?',
  'A rating helps other people find it.',
  '[{"text": "Rate it", "action": "url", "url": "myapp://rate"},
    {"text": "Not now", "action": "dismiss"}]',
  '{purchase_done}',
  '30 days',
  true,
  true
);
```

Fire the event once the purchase went through. A trigger while
`messagesSuppressed` is set is dropped, so a checkout screen that suppresses
messages lets this one through first:

```dart
await placeOrder();
messaging.messagesSuppressed = false; // the order is done
messaging.trigger('purchase_done');
```

```dart
// In initialize:
onUrl: (url) {
  if (url == 'myapp://rate') {
    openStoreReview(); // for example with the in_app_review package
  } else {
    launchUrl(Uri.parse(url));
  }
},
```

"Not now" is a dismissal, not a click, so the prompt can come back after 30
days. Only "Rate it" stops it for good.

## A new feature announcement

On app open, to the versions that have the feature, once, until the end of
January.

```sql
insert into iam_campaigns
  (layout, title, body, image_url, buttons, min_app_version, max_app_version, max_impressions, ends_at, active)
values (
  'card',
  'New: dark mode',
  'Turn it on in Settings, Appearance.',
  'https://<project-ref>.supabase.co/storage/v1/object/public/iam/dark-mode.png',
  '[{"text": "Try it", "action": "url", "url": "myapp://settings/appearance"},
    {"text": "Later", "action": "dismiss"}]',
  '2.10.0',
  '3.0.0',
  1,
  '2027-02-01',
  true
);
```

Below 2.10.0 the feature does not exist; from 3.0.0 on (`max_app_version` is
exclusive) it is not new any more. `trigger_events` defaults to `app_open`,
which fires by itself after the first fetch and on every resume, so the app
needs nothing beyond `initialize` with its real version:

```dart
final info = await PackageInfo.fromPlatform(); // package_info_plus
final messaging = await InAppMessaging.initialize(
  Supabase.instance.client,
  appVersion: info.version,
  navigatorKey: navigatorKey,
  onUrl: openUrl,
);
```

From `ends_at` on, the server stops returning it, and the client stops showing
a copy it fetched before.

## An update prompt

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

```dart
// In initialize:
appVersion: info.version, // from package_info_plus, as above
onUrl: (url) => launchUrl(Uri.parse(url)),
```

Add the same row with `'{ios}'` and the App Store link for iOS. A high
`priority` puts it before any other `app_open` campaign. It shows on every
start and resume; set `min_interval = '1 day'` to ask at most once a day.
