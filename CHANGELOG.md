# Changelog

## 0.1.0-dev (unreleased)

- Campaign schema: `iam_campaigns` (layout, content, buttons, trigger events, schedule, priority and audience) and `iam_campaigns_for`, which returns the campaigns eligible for the caller (#2).
- Widgets: `InAppMessage.tryParse` reads a campaign from `iam_campaigns_for`, and `showInAppMessage` shows it as a banner, modal or card themed from `Theme`, with a builder to replace any layout, swipe, back and tap-outside dismissal, and screen-reader, large-text, safe-area and tablet support (#4).
- Campaigns: `max_app_version` shows a campaign only below that version (exclusive), for an update prompt; it must be above `min_app_version` when both are set (#11).
