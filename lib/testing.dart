/// An in-memory [InAppMessaging] for tests of apps that show messages.
///
/// ```dart
/// final messaging = FakeInAppMessaging(
///   navigatorKey: navigatorKey,
///   messages: [InAppMessage(id: 'sale', layout: InAppMessageLayout.modal, title: 'Sale')],
/// );
/// ```
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import 'src/seen.dart';
import 'supabase_in_app_messaging.dart';

/// An [InAppMessaging] whose campaigns are a list in memory, for widget
/// tests of an app's screens and button callbacks, without Supabase.
///
/// It goes where app code takes an [InAppMessaging]. [trigger] shows the
/// same campaign the real client would, with the same rules (the event, the
/// end date, the frequency caps, [messagesSuppressed], `shouldShow`, one
/// message at a time), through the same [showInAppMessage], and records the
/// impression, click or dismissal in [events] instead of sending it:
///
/// ```dart
/// messaging.trigger('purchase_done');
/// await tester.pumpAndSettle();
/// await tester.tap(find.text('Rate us'));
/// await tester.pumpAndSettle();
/// expect(messaging.events, [
///   (campaignId: 'rate', kind: 'impression'),
///   (campaignId: 'rate', kind: 'click'),
/// ]);
/// ```
///
/// Nothing fires by itself: call `trigger('app_open')` where the real
/// client would, after the first fetch and when the app is shown again.
class FakeInAppMessaging implements InAppMessaging {
  /// Shows [messages], highest priority first, on [navigatorKey]'s
  /// navigator, as [InAppMessaging.initialize] does with what it fetched.
  FakeInAppMessaging({
    required GlobalKey<NavigatorState> navigatorKey,
    this.messages = const [],
    ValueChanged<String>? onUrl,
    InAppMessageBuilder? builder,
    bool Function(InAppMessage message)? shouldShow,
  }) : _navigatorKey = navigatorKey,
       _onUrl = onUrl,
       _builder = builder,
       _shouldShow = shouldShow;

  final GlobalKey<NavigatorState> _navigatorKey;
  final ValueChanged<String>? _onUrl;
  final InAppMessageBuilder? _builder;
  final bool Function(InAppMessage message)? _shouldShow;
  final _seen = <String, Seen>{};
  bool _showing = false;

  /// The campaigns, as if fetched, highest priority first. Set it to
  /// pretend the server's campaigns changed.
  List<InAppMessage> messages;

  /// What was recorded, oldest first: `impression` when a message is shown,
  /// then `click` when a url button closes it, or `dismiss` when anything
  /// else does. The real client sends these to `iam_track` for a signed-in
  /// user.
  final events = <({String campaignId, String kind})>[];

  @override
  bool messagesSuppressed = false;

  /// Does nothing: there is no server, and [messages] is what was fetched.
  @override
  Future<void> fetch() async {}

  /// Like [InAppMessaging.trigger].
  @override
  void trigger(String event) {
    final context = _navigatorKey.currentContext;
    if (context == null || _showing || messagesSuppressed) return;
    final message = firstToShow(
      messages,
      event,
      DateTime.now(),
      _seen,
      _shouldShow,
    );
    if (message == null) return;
    _showing = true;
    _record(message.id, 'impression');
    unawaited(
      showInAppMessage(context, message, onUrl: _onUrl, builder: _builder)
          .then(
            (button) =>
                _record(message.id, button?.url == null ? 'dismiss' : 'click'),
          )
          .whenComplete(() => _showing = false),
    );
  }

  void _record(String campaignId, String kind) {
    countSeen(_seen, campaignId, kind, DateTime.now());
    events.add((campaignId: campaignId, kind: kind));
  }

  /// Drops the campaigns, as [InAppMessaging.dispose] does. A message
  /// already on screen stays until it is closed.
  @override
  void dispose() => messages = const [];
}
