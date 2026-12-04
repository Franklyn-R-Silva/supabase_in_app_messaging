# supabase_in_app_messaging documentation

The [README](../README.md) is the tour. These pages are the reference: every
column, rule and option, and the reasoning behind the defaults.

| Page | What it covers |
|---|---|
| [Getting started](getting-started.md) | Installing, running the SQL in the SQL editor or as a migration, the first campaign on screen |
| [The client API](client-api.md) | `InAppMessaging.initialize`, fetching, live updates, triggers, `app_open`, suppressing and vetoing messages, testing with `FakeInAppMessaging` |
| [Frequency caps](frequency-caps.md) | `max_impressions`, `min_interval`, `stop_after_click`, where they are counted, `iam_events` |
| [Offline](offline.md) | What the device caches per project and user, an offline launch, images, the event queue |
| [Metrics](metrics.md) | `iam_campaign_stats`, how events arrive through `iam_track`, retention with `iam_prune_events` |
| [Campaigns](campaigns.md) | Every column, the audience, schedule and priority, buttons, trigger events, translations, what `iam_campaigns_for` returns |
| [Recipes](recipes.md) | An onboarding tip, a rating prompt, a new feature announcement and an update prompt, as SQL and Dart to copy |
| [Widgets](widgets.md) | `InAppMessage.tryParse`, `showInAppMessage`, the three layouts, theming, the builder, accessibility |
| [Security model](security.md) | What clients can and cannot do, the claimed context, the Realtime signal, `service_role` |
| [Coming from Firebase In-App Messaging](migrating-from-firebase.md) | The API and the console side by side, layouts, caps, targeting, analytics, how to switch |

Something missing or wrong? [Open an issue](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues)
— a page that says the wrong thing is a bug like any other.
