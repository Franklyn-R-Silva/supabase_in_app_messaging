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
| `iam_campaigns` | One row per campaign: content, buttons, trigger events, schedule, priority and audience. Clients cannot read or write it. |
| `iam_campaigns_for(p_context)` | The campaigns the caller may see right now, highest priority first. The only object clients can call. |
| `iam_buttons_valid(buttons)` | The check behind `iam_campaigns.buttons`. |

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

**2. Show it in the app.**

```dart
final campaigns = await Supabase.instance.client.rpc(
  'iam_campaigns_for',
  params: {
    'p_context': {'platform': 'android', 'app_version': '1.4.0'},
  },
);
final message =
    (campaigns as List).map(InAppMessage.tryParse).nonNulls.firstOrNull;
if (message != null && context.mounted) {
  await showInAppMessage(
    context,
    message,
    onUrl: (url) => launchUrl(Uri.parse(url)), // url_launcher, or your router
  );
}
```

The list comes highest priority first, and `InAppMessage.tryParse` returns
null for anything this version cannot show, so `.nonNulls.firstOrNull` is the
message to show. A runnable app that shows the three layouts is in
[`example/`](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/blob/main/example/lib/main.dart).

The client in [#19](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues/19) and the triggers in
[#3](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues/3) replace step 2 with one call when an event happens.
