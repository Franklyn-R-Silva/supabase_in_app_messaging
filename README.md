# supabase_in_app_messaging

In-app messaging for Flutter on Supabase: campaigns in Postgres, shown as a banner, modal or card on app events, with frequency caps.

> **Status:** planning, not published yet. See the [0.1.0 plan](../../issues/1).

## Widgets

A campaign from `iam_campaigns_for` is shown as a banner (top, swipe up to dismiss), a modal dialog, or a card (bottom, swipe down to dismiss). Back and a tap outside dismiss all three.

```dart
final message = InAppMessage.tryParse(json); // null if this version cannot show it
if (message != null) {
  final tapped = await showInAppMessage(
    context,
    message,
    onUrl: (url) => launchUrl(Uri.parse(url)), // a "url" button; your app opens it
  );
  // tapped: the button the user tapped, or null if they dismissed the message.
}
```

- Colors, shapes and text styles come from your `Theme` (`CardTheme`, `DialogTheme`, `TextTheme`, `TextButtonTheme`).
- `builder:` replaces the content of any layout; return null to keep the default for a message. Position, safe area, dismissal and the screen-reader announcement stay:

  ```dart
  showInAppMessage(
    context,
    message,
    builder: (context, message, close) => message.layout == InAppMessageLayout.banner
        ? MyBanner(message, onTap: () => close(message.buttons.firstOrNull))
        : null,
  );
  ```
- Screen readers announce the title when a message appears, and every button is labeled with its text. Messages scroll instead of overflowing at large text sizes, stay inside the safe area, and are at most 560 wide on tablets and in landscape.

## License

[MIT](LICENSE)
