# Getting started

## Install

```bash
flutter pub add supabase_in_app_messaging
```

```dart
import 'package:supabase_in_app_messaging/supabase_in_app_messaging.dart';
```

Requires Flutter 3.32 or newer.

## Database setup

The database side is one SQL file,
[`supabase/in_app_messaging.sql`](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/blob/main/supabase/in_app_messaging.sql).
Run it once per Supabase project, either way below. It is re-runnable:
running it again creates what is missing, replaces the functions and keeps
your rows.

Take the file from the release you installed: in the link and the command
below, replace `main` with its tag, such as `v0.1.0`.

**In the SQL editor.** Open the SQL editor in Supabase Studio, paste the whole
file and run it.

**As a Supabase CLI migration.** `supabase migration new` writes what it reads
on stdin into the new migration file:

```bash
curl -fsSL https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_in_app_messaging/main/supabase/in_app_messaging.sql \
  | supabase migration new in_app_messaging
supabase db push           # the linked project
supabase migration up      # or the local database
```

Check it worked in the SQL editor. With no campaigns yet, the result is an
empty array:

```sql
select iam_campaigns_for('{}');
-- []
```

What the file creates:

| Object | What it is |
| --- | --- |
| `iam_campaigns` | One row per campaign: content, buttons, trigger events, schedule, priority, audience, caps and translations. Clients cannot read or write it. |
| `iam_campaigns_for(p_context)` | The campaigns the caller may see right now, highest priority first. Clients, signed in or not, can call it. |
| `iam_events` | What each signed-in user was shown, tapped and dismissed ([frequency caps](frequency-caps.md#iam_events)). Clients cannot read or write it. |
| `iam_track(p_events)` | Records a batch of the caller's events. Only signed-in clients can call it. |
| `iam_campaign_stats` | A view of the events per campaign and day ([metrics](metrics.md)). Clients cannot read it. |
| `iam_prune_events(p_older_than)` | Deletes old events, for `service_role` and `postgres`. |
| `iam_blank(text)`, `iam_buttons_valid(buttons)`, `iam_translations_valid(translations, buttons)` | The checks behind `iam_campaigns.title`, `iam_campaigns.buttons` and `iam_campaigns.translations`. |
| `iam_notify_changed()`, its trigger, and two policies on `realtime.messages` | The [live updates](client-api.md#live-updates) signal, only where the `realtime` schema exists. |

To upgrade, run the file of the new version again, as a new migration.

## Quick start

**1. Add a campaign.** In the SQL editor (or Studio's Table Editor):

```sql
insert into iam_campaigns (layout, title, body, buttons, active)
values (
  'card',
  'Summer sale',
  'Everything 20% off this week.',
  '[{"text": "Shop now", "action": "url", "url": "myapp://store"},
    {"text": "Not now", "action": "dismiss"}]',
  true
);
```

A campaign is off until `active` is true, so nothing reaches an app by
accident.

**2. Show it in the app.** Give `MaterialApp` a navigator key and start the
client with it:

```dart
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:supabase_in_app_messaging/supabase_in_app_messaging.dart';
import 'package:url_launcher/url_launcher.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(
    url: 'https://<project-ref>.supabase.co',
    publishableKey: '<publishable-key>',
  );

  final navigatorKey = GlobalKey<NavigatorState>();
  await InAppMessaging.initialize(
    Supabase.instance.client,
    appVersion: '1.4.0', // from package_info_plus or your build config
    navigatorKey: navigatorKey,
    onUrl: (url) => launchUrl(Uri.parse(url)),
  );

  runApp(MaterialApp(navigatorKey: navigatorKey, home: const HomePage()));
}
```

The campaign's `trigger_events` default to `app_open`, which the client fires
after its first fetch, so the card shows on launch. Keep the `InAppMessaging`
instance to fire your own events with `trigger`
([the client API](client-api.md)).

A runnable app that shows the three layouts without a Supabase project is in
[`example/`](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/blob/main/example/lib/main.dart).
