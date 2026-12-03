# Widgets

## Reading a campaign

```dart
final message = InAppMessage.tryParse(json);
```

`json` is one element of the array `iam_campaigns_for` returns. It never
throws. It returns null when this version cannot show the message: `json` is
not an object, the `id` or `title` is missing, or the `layout` is one it does
not know — a campaign made for a newer version of the package is skipped, not
shown broken. A malformed button is left out and the rest of the message kept.

`InAppMessage` holds `id`, `layout`, `title`, `body`, `imageUrl`, `buttons`,
`triggerEvents`, `endsAt` and the [frequency caps](frequency-caps.md)
`maxImpressions`, `minInterval` and `stopAfterClick`. You can also build one in
code, for a test or a message that does not come from the database.

## Showing it

```dart
final tapped = await showInAppMessage(
  context,
  message,
  onUrl: (url) => launchUrl(Uri.parse(url)),
);
```

| Layout | Where | Dismissed by |
|---|---|---|
| `banner` | A strip at the top; the screen under it is not dimmed | Swiping up, back, a tap outside |
| `modal` | A dialog in the middle | Back, a tap outside |
| `card` | A card at the bottom | Swiping down, back, a tap outside |

The future completes with the button the user tapped, or with null when they
dismissed the message without one. Any button closes the message; a `url`
button then hands its url to `onUrl`. The package opens nothing itself, so it
needs no `url_launcher` and works with any router.

## Theming

The defaults are Material widgets that follow `Theme.of(context)`:

| What | Comes from |
|---|---|
| Banner and card surface, shape, elevation | `CardTheme` |
| Modal surface and shape | `DialogTheme` |
| The barrier behind a modal or card | `DialogTheme.barrierColor`, else `Colors.black54` |
| Title and body | `TextTheme.titleMedium`, `TextTheme.bodyMedium` |
| Buttons | `TextButtonTheme` |

The image sits above the text in a modal or card (up to 200 high) and as a
48 × 48 square beside the text in a banner. If it fails to load, the message
is shown without it.

## Your own design

`builder` replaces the content of any layout. Return null to keep the default
for a message:

```dart
showInAppMessage(
  context,
  message,
  builder: (context, message, close) =>
      message.layout == InAppMessageLayout.banner
          ? MyBanner(message, onTap: () => close(message.buttons.firstOrNull))
          : null,
);
```

Call `close` with the button the user tapped, or with null to dismiss. A
second call is ignored. The position, safe area, maximum width, swipe and back
dismissal, and the screen-reader announcement stay, whatever the builder
returns.

## Accessibility

- The message's route is named by its title, the way `AlertDialog` does it,
  so TalkBack and VoiceOver announce it when it appears.
- Each button is a `TextButton` labeled with its text. The image is
  decorative and hidden from screen readers.
- Back dismisses every layout, so nobody depends on the swipe.
- The content scrolls instead of overflowing at large text sizes. The tests
  run every layout at 2× text on a 320 × 568 phone, in landscape and on a
  tablet.
- Messages stay inside the safe area, and are at most 560 wide on tablets and
  in landscape.
