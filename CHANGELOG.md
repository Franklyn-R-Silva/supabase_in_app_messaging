# Changelog

## 0.1.0-dev (unreleased)

- Campaign schema: `iam_campaigns` (layout, content, buttons, trigger events, schedule, priority and audience) and `iam_campaigns_for`, which returns the campaigns eligible for the caller (#2).
- Widgets: `InAppMessage.tryParse` reads a campaign from `iam_campaigns_for`, and `showInAppMessage` shows it as a banner, modal or card themed from `Theme`, with a builder to replace any layout, swipe, back and tap-outside dismissal, and screen-reader, large-text, safe-area and tablet support (#4).
- An example app in `example/` that shows a campaign as a banner, a modal and a card, and a README with the reference in `docs/` (#20).
- Client: `InAppMessaging.initialize` fetches the campaigns for the signed-in user from `iam_campaigns_for`, again on every sign-in, sign-out or user switch, and `trigger(event)` shows the highest-priority one for the event, with `app_open` on start and resume, one message at a time, `messagesSuppressed` and a `shouldShow` veto (#19, #3).
- Campaigns: `max_app_version` shows a campaign only below that version (exclusive), for an update prompt; it must be above `min_app_version` when both are set (#11).
- Frequency caps: `max_impressions`, `min_interval` and `stop_after_click` per campaign, held on the server for signed-in users through `iam_events` and `iam_track`, and on the device per project and user; `InAppMessaging.initialize` is now async (#5).
