# supabase_in_app_messaging

In-app messaging for Flutter on Supabase: campaigns in Postgres, shown as a banner, modal or card on app events, with frequency caps.

> **Status:** planning, not published yet. See the [0.1.0 plan](../../issues/1).

## Database

Run [`supabase/in_app_messaging.sql`](supabase/in_app_messaging.sql) in the SQL editor or as a migration. It is re-runnable and adds:

| Object | What it is |
| --- | --- |
| `iam_campaigns` | One row per campaign: layout (`banner`, `modal`, `card`), title, body, image URL, up to two buttons, trigger events, priority, `starts_at`/`ends_at`, `active`, and the audience (`everyone`, `signed_in`, or a list of user ids; platforms; minimum app version). Edit it in Supabase Studio. RLS is on and `anon` and `authenticated` have no grants on it. |
| `iam_campaigns_for(p_context jsonb)` | What the app calls. Returns, as a JSON array with the highest priority first, the campaigns that are active, inside their schedule and meant for `auth.uid()` and the context, e.g. `{"platform": "android", "app_version": "2.10.0"}`. Only the fields needed to render are returned, never the audience rules. Callable by `anon` and `authenticated`. |
| `iam_buttons_valid(jsonb)` | The check behind `iam_campaigns.buttons`: each button is `{"text", "action": "dismiss"}` or `{"text", "action": "url", "url"}`. |

Test it on a throwaway Postgres in Docker with `tool/test_sql.sh`.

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
