# Changelog

## Unreleased

- Campaign schema: `iam_campaigns` (layout, content, buttons, trigger events, schedule, priority and audience) and `iam_campaigns_for`, which returns the campaigns eligible for the caller (#2).
- Widgets: `InAppMessage.tryParse` reads a campaign from `iam_campaigns_for`, and `showInAppMessage` shows it as a banner, modal or card themed from `Theme`, with a builder to replace any layout, swipe, back and tap-outside dismissal, and screen-reader, large-text, safe-area and tablet support (#4).
