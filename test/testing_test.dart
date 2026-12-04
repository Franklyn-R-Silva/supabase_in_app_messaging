// material_ui needs Flutter 3.47; material.dart stays while the floor is 3.32.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_in_app_messaging/supabase_in_app_messaging.dart';
import 'package:supabase_in_app_messaging/testing.dart';

void main() {
  const ok = InAppMessageButton(text: 'OK');

  InAppMessage message(
    String id, {
    String event = 'x',
    List<InAppMessageButton> buttons = const [ok],
    int? maxImpressions,
  }) => InAppMessage(
    id: id,
    layout: InAppMessageLayout.modal,
    title: 'Title $id',
    buttons: buttons,
    triggerEvents: [event],
    maxImpressions: maxImpressions,
  );

  Future<GlobalKey<NavigatorState>> pumpApp(WidgetTester tester) async {
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigatorKey, home: const Text('home')),
    );
    return navigatorKey;
  }

  testWidgets('trigger shows the first campaign for the event, and records '
      'the impression and the click', (tester) async {
    final opened = <String>[];
    final fake = FakeInAppMessaging(
      navigatorKey: await pumpApp(tester),
      messages: [
        message('welcome', event: 'app_open'),
        message(
          'rate',
          event: 'purchase_done',
          buttons: const [
            InAppMessageButton(text: 'Rate', url: 'store://rate'),
            InAppMessageButton(text: 'Not now'),
          ],
        ),
        message('later', event: 'purchase_done'),
      ],
      onUrl: opened.add,
    );
    // Where app code takes the real one.
    final InAppMessaging messaging = fake;

    messaging.trigger('purchase_done');
    await tester.pumpAndSettle();
    expect(find.text('Title rate'), findsOneWidget);
    expect(find.text('Title welcome'), findsNothing);

    await tester.tap(find.text('Rate'));
    await tester.pumpAndSettle();
    expect(find.text('Title rate'), findsNothing);
    expect(opened, ['store://rate']);
    expect(fake.events, [
      (campaignId: 'rate', kind: 'impression'),
      (campaignId: 'rate', kind: 'click'),
    ]);
  });

  testWidgets('the same rules as the client: suppression, shouldShow, one at '
      'a time, caps, new campaigns and dispose', (tester) async {
    final fake = FakeInAppMessaging(
      navigatorKey: await pumpApp(tester),
      messages: [message('vetoed'), message('once', maxImpressions: 1)],
      shouldShow: (m) => m.id != 'vetoed',
    );

    fake
      ..messagesSuppressed = true
      ..trigger('x');
    await tester.pumpAndSettle();
    expect(fake.events, isEmpty, reason: 'suppressed');

    fake
      ..messagesSuppressed = false
      ..trigger('x')
      ..trigger('x');
    await tester.pumpAndSettle();
    expect(
      find.text('Title once'),
      findsOneWidget,
      reason: 'vetoed is skipped',
    );
    expect(fake.events, [(campaignId: 'once', kind: 'impression')]);

    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(fake.events.last, (campaignId: 'once', kind: 'dismiss'));

    fake.trigger('x');
    await tester.pumpAndSettle();
    expect(fake.events, hasLength(2), reason: 'capped at one impression');

    fake
      ..messages = [message('new')]
      ..trigger('x');
    await tester.pumpAndSettle();
    expect(find.text('Title new'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    fake
      ..dispose()
      ..trigger('x');
    await tester.pumpAndSettle();
    expect(find.text('Title new'), findsNothing);
    expect(fake.events, hasLength(4));
  });
}
