// material_ui needs Flutter 3.47; material.dart stays while the floor is 3.32.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_in_app_messaging/supabase_in_app_messaging.dart';

InAppMessage messageWith(
  InAppMessageLayout layout, {
  String body = 'Everything 20% off this week.',
  String? imageUrl,
}) => InAppMessage(
  id: 'sale',
  layout: layout,
  title: 'Summer sale',
  body: body,
  imageUrl: imageUrl,
  buttons: const [
    InAppMessageButton(text: 'Shop now', url: 'myapp://store'),
    InAppMessageButton(text: 'Not now'),
  ],
);

final routeName = find.byWidgetPredicate(
  (w) => w is Semantics && w.properties.namesRoute == true,
);

void main() {
  late Future<InAppMessageButton?> result;
  late List<String> opened;

  Future<void> show(
    WidgetTester tester,
    InAppMessage message, {
    InAppMessageBuilder? builder,
    double textScale = 1,
  }) async {
    opened = [];
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
        home: const Scaffold(body: Text('home')),
      ),
    );
    result = showInAppMessage(
      tester.element(find.text('home')),
      message,
      onUrl: opened.add,
      builder: builder,
    );
    await tester.pumpAndSettle();
  }

  for (final layout in InAppMessageLayout.values) {
    group(layout.name, () {
      testWidgets('shows the title, body and buttons, and announces it', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        await show(tester, messageWith(layout));
        expect(find.text('Summer sale'), findsOneWidget);
        expect(find.text('Everything 20% off this week.'), findsOneWidget);
        expect(
          tester.getSemantics(routeName),
          // isSemantics is 3.41+; this matches the same way on the 3.32 floor.
          // ignore: deprecated_member_use
          containsSemantics(
            label: 'Summer sale',
            namesRoute: true,
            scopesRoute: true,
          ),
        );
        for (final text in ['Shop now', 'Not now']) {
          expect(
            tester.getSemantics(find.widgetWithText(TextButton, text)),
            // ignore: deprecated_member_use
            containsSemantics(label: text, isButton: true, hasTapAction: true),
          );
        }
        semantics.dispose();
      });

      testWidgets('a url button closes it and hands the url to the app', (
        tester,
      ) async {
        await show(tester, messageWith(layout));
        await tester.tap(find.text('Shop now'));
        await tester.pumpAndSettle();
        expect(find.text('Summer sale'), findsNothing);
        expect((await result)?.text, 'Shop now');
        expect(opened, ['myapp://store']);
      });

      testWidgets('a dismiss button closes it', (tester) async {
        await show(tester, messageWith(layout));
        await tester.tap(find.text('Not now'));
        await tester.pumpAndSettle();
        expect(find.text('Summer sale'), findsNothing);
        expect((await result)?.text, 'Not now');
        expect(opened, isEmpty);
      });

      testWidgets('back dismisses it', (tester) async {
        await show(tester, messageWith(layout));
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('Summer sale'), findsNothing);
        expect(find.text('home'), findsOneWidget);
        expect(await result, isNull);
      });

      testWidgets('a tap outside dismisses it', (tester) async {
        await show(tester, messageWith(layout));
        // The default test screen is 800x600; the banner is at the top.
        await tester.tapAt(
          layout == InAppMessageLayout.banner
              ? const Offset(10, 590)
              : const Offset(10, 10),
        );
        await tester.pumpAndSettle();
        expect(find.text('Summer sale'), findsNothing);
        expect(await result, isNull);
      });

      testWidgets('an image that fails to load is left out', (tester) async {
        await show(
          tester,
          messageWith(layout, imageUrl: 'https://example.invalid/x.png'),
        );
        expect(tester.takeException(), isNull);
        expect(find.text('Summer sale'), findsOneWidget);
      });

      testWidgets('fits 2x text on phones, landscape and tablets', (
        tester,
      ) async {
        addTearDown(tester.view.reset);
        tester.view.devicePixelRatio = 1;
        tester.view.padding = const FakeViewPadding(top: 24, bottom: 16);
        for (final size in const [
          Size(320, 568),
          Size(568, 320),
          Size(1024, 768),
        ]) {
          tester.view.physicalSize = size;
          await show(
            tester,
            messageWith(layout, body: 'Everything 20% off. ' * 40),
            textScale: 2,
          );
          expect(tester.takeException(), isNull, reason: '$size');
          final rect = tester.getRect(routeName);
          expect(rect.width, lessThanOrEqualTo(560), reason: '$size');
          expect(rect.top, greaterThanOrEqualTo(24), reason: '$size');
          expect(rect.bottom, lessThanOrEqualTo(size.height - 16));
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
        }
      });
    });
  }

  testWidgets('swiping a banner up dismisses it', (tester) async {
    await show(tester, messageWith(InAppMessageLayout.banner));
    await tester.drag(find.byType(Card), const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(find.text('Summer sale'), findsNothing);
    expect(await result, isNull);
  });

  testWidgets('swiping a card down dismisses it', (tester) async {
    await show(tester, messageWith(InAppMessageLayout.card));
    await tester.drag(find.byType(Card), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(find.text('Summer sale'), findsNothing);
    expect(await result, isNull);
  });

  testWidgets('a builder replaces a layout and closes it', (tester) async {
    Widget? builder(
      BuildContext context,
      InAppMessage message,
      void Function(InAppMessageButton?) close,
    ) => message.layout == InAppMessageLayout.banner
        ? ElevatedButton(
            onPressed: () {
              close(message.buttons.first);
              // Ignored: the message is already closing.
              close(null);
            },
            child: Text('My ${message.title}'),
          )
        : null;

    await show(
      tester,
      messageWith(InAppMessageLayout.banner),
      builder: builder,
    );
    expect(find.byType(Card), findsNothing);
    await tester.tap(find.text('My Summer sale'));
    await tester.pumpAndSettle();
    expect((await result)?.text, 'Shop now');
    expect(opened, ['myapp://store']);
    expect(find.text('home'), findsOneWidget);

    // Null from the builder keeps the default.
    await show(tester, messageWith(InAppMessageLayout.modal), builder: builder);
    expect(find.byType(Dialog), findsOneWidget);
  });

  testWidgets('a builder\'s close called after the message is gone is '
      'ignored', (tester) async {
    late void Function(InAppMessageButton?) closeLater;
    await show(
      tester,
      messageWith(InAppMessageLayout.banner),
      builder: (context, message, close) {
        closeLater = close;
        return null;
      },
    );
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect((await result)?.text, 'Not now');

    // As an auto-dismiss timer the user beat to it does.
    closeLater(null);
    await tester.pumpAndSettle();
    expect(find.text('home'), findsOneWidget);
  });
}
