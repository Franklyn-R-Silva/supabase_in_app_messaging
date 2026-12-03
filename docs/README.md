# supabase_in_app_messaging documentation

The [README](../README.md) is the tour. These pages are the reference: every
column, rule and option, and the reasoning behind the defaults.

| Page | What it covers |
|---|---|
| [Getting started](getting-started.md) | Installing, running the SQL in the SQL editor or as a migration, the first campaign on screen |
| [The client API](client-api.md) | `InAppMessaging.initialize`, fetching, triggers, `app_open`, suppressing and vetoing messages |
| [Frequency caps](frequency-caps.md) | `max_impressions`, `min_interval`, `stop_after_click`, where they are counted, `iam_events` |
| [Campaigns](campaigns.md) | Every column, the audience, schedule and priority, buttons, trigger events, what `iam_campaigns_for` returns |
| [Widgets](widgets.md) | `InAppMessage.tryParse`, `showInAppMessage`, the three layouts, theming, the builder, accessibility |
| [Security model](security.md) | What clients can and cannot do, the claimed context, `service_role` |

Something missing or wrong? [Open an issue](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues)
— a page that says the wrong thing is a bug like any other.
