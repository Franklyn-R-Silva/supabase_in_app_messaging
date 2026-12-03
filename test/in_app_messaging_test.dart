import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
// material_ui needs Flutter 3.47; material.dart stays while the floor is 3.32.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_in_app_messaging/supabase_in_app_messaging.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The iam_campaigns_for calls, and the bodies of the iam_track calls,
  // which always fail as if offline. Other calls, such as the sign-out,
  // succeed with an empty response.
  final requests = <http.Request>[];
  final tracked = <Object?>[];
  late FutureOr<http.Response> Function() respond;
  final httpClient = MockClient((request) async {
    if (request.url.path.endsWith('/rpc/iam_track')) {
      tracked.add(jsonDecode(request.body));
      throw http.ClientException('offline');
    }
    if (!request.url.path.endsWith('/rpc/iam_campaigns_for')) {
      return http.Response('', 204, request: request);
    }
    requests.add(request);
    final response = await respond();
    // postgrest reads response.request, which a bare Response lacks.
    return http.Response(
      response.body,
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  });
  // One client for every test: disposing one inside a widget test's fake
  // async zone never completes.
  final client = SupabaseClient(
    'https://project.supabase.co',
    'anon-key',
    httpClient: httpClient,
  );
  tearDownAll(client.dispose);

  // Signs [id] in without the network: a token with no expiry is never
  // refreshed.
  Future<void> signIn(String id) => client.auth.recoverSession(
    jsonEncode({
      'access_token': 'token-$id',
      'token_type': 'bearer',
      'user': {'id': id, 'aud': 'authenticated'},
    }),
  );

  http.Response json(Object? body) => http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json'},
  );

  // One element of what iam_campaigns_for returns.
  Map<String, Object?> campaign(
    String id, {
    List<String> events = const ['app_open'],
    String? endsAt,
    List<Object?> buttons = const [],
  }) => {
    'id': id,
    'layout': 'modal',
    'title': 'Message $id',
    'body': '',
    'image_url': null,
    'buttons': buttons,
    'trigger_events': events,
    'ends_at': endsAt,
  };

  final navigatorKey = GlobalKey<NavigatorState>();

  Future<InAppMessaging> init({
    SupabaseClient? on,
    GlobalKey<NavigatorState>? key,
    ValueChanged<String>? onUrl,
    InAppMessageBuilder? builder,
    bool Function(InAppMessage message)? shouldShow,
  }) async {
    final messaging = await InAppMessaging.initialize(
      on ?? client,
      appVersion: '1.2.3',
      navigatorKey: key ?? GlobalKey(),
      onUrl: onUrl,
      builder: builder,
      shouldShow: shouldShow,
    );
    addTearDown(messaging.dispose);
    return messaging;
  }

  // Mounts an app on navigatorKey and starts a client on it. Its first fetch
  // shows the first app_open campaign, if any.
  Future<InAppMessaging> start(
    WidgetTester tester, {
    ValueChanged<String>? onUrl,
    InAppMessageBuilder? builder,
    bool Function(InAppMessage message)? shouldShow,
  }) async {
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigatorKey, home: const Text('home')),
    );
    final messaging = await init(
      key: navigatorKey,
      onUrl: onUrl,
      builder: builder,
      shouldShow: shouldShow,
    );
    await tester.pumpAndSettle();
    return messaging;
  }

  Future<void> close(WidgetTester tester) async {
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
  }

  final message = find.byType(Dialog);

  setUp(() async {
    requests.clear();
    tracked.clear();
    respond = () => throw http.ClientException('offline');
    SharedPreferences.setMockInitialValues({});
    await client.auth.signOut();
  });

  group('fetch', () {
    test('calls iam_campaigns_for with the platform, app version and '
        'locale', () async {
      final dispatcher = TestWidgetsFlutterBinding.instance.platformDispatcher;
      addTearDown(dispatcher.clearLocaleTestValue);
      respond = () => json([]);
      final messaging = await init();
      await messaging.fetch();
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      dispatcher.localeTestValue = const Locale('pt', 'BR');
      await messaging.fetch();
      debugDefaultTargetPlatformOverride = null;

      expect(requests, hasLength(2), reason: 'initialize shares the first');
      expect(requests.first.method, 'POST');
      expect(
        requests.first.url.toString(),
        'https://project.supabase.co/rest/v1/rpc/iam_campaigns_for',
      );
      expect(jsonDecode(requests.first.body), {
        'p_context': {
          'platform': 'android',
          'app_version': '1.2.3',
          'locale': 'en-US',
        },
      });
      expect((jsonDecode(requests.last.body) as Map)['p_context'], {
        'platform': 'ios',
        'app_version': '1.2.3',
        'locale': 'pt-BR',
      });
    });

    testWidgets('reads each campaign with InAppMessage.tryParse and skips '
        'what it cannot show', (tester) async {
      respond = () => json([
        null,
        'not an object',
        {'id': 'no-title', 'layout': 'modal'},
        {'id': 'unknown-layout', 'layout': 'popup', 'title': 'Popup'},
        campaign('a', events: ['promo']),
        campaign('b'),
      ]);
      final messaging = await start(tester);

      expect(find.text('Message b'), findsOneWidget);
      await close(tester);
      messaging.trigger('promo');
      await tester.pumpAndSettle();
      expect(find.text('Message a'), findsOneWidget);
    });

    test('overlapping fetches share one request', () async {
      final reply = Completer<http.Response>();
      respond = () => reply.future;
      final messaging = await init();

      final first = messaging.fetch();
      final second = messaging.fetch();
      reply.complete(json([]));
      await Future.wait([first, second]);

      expect(requests, hasLength(1));
    });

    test('a fetch slower than 30 seconds throws a TimeoutException', () {
      fakeAsync((async) {
        respond = () => Completer<http.Response>().future;
        Object? error;
        unawaited(
          init().then((messaging) => messaging.fetch()).catchError((Object e) {
            error = e;
          }),
        );
        async.flushMicrotasks();

        async.elapse(const Duration(seconds: 29));
        expect(error, isNull);
        async.elapse(const Duration(seconds: 1));
        expect(error, isA<TimeoutException>());
      });
    });

    test('a response that is not a JSON array throws', () async {
      respond = () => json({'id': 'a'});

      await expectLater((await init()).fetch(), throwsFormatException);
    });

    testWidgets('a sign-in, a sign-out or another user drops the campaigns '
        'and fetches again', (tester) async {
      respond = () => json([
        campaign('anon', events: ['promo']),
      ]);
      final messaging = await start(tester);
      Future<void> expectShown(String? id) async {
        messaging.trigger('promo');
        await tester.pumpAndSettle();
        if (id == null) {
          expect(message, findsNothing);
        } else {
          expect(find.text('Message $id'), findsOneWidget);
          await close(tester);
        }
      }

      await expectShown('anon');

      respond = () => throw http.ClientException('offline');
      await signIn('user-a');
      await tester.pumpAndSettle();
      expect(requests, hasLength(2));
      await expectShown(null);

      respond = () => json([
        campaign('b', events: ['promo']),
      ]);
      await signIn('user-b');
      await tester.pumpAndSettle();
      expect(requests, hasLength(3));
      await expectShown('b');

      respond = () => throw http.ClientException('offline');
      await client.auth.signOut();
      await tester.pumpAndSettle();
      expect(requests, hasLength(4));
      await expectShown(null);
    });

    testWidgets('a fetch that ends after a change of user fetches again for '
        'the new user', (tester) async {
      final first = Completer<http.Response>();
      respond = () => first.future;
      await start(tester);

      respond = () => json([campaign('mine')]);
      await signIn('user-b');
      await tester.pump();
      first.complete(json([campaign('theirs')]));
      await tester.pumpAndSettle();

      expect(find.text('Message mine'), findsOneWidget);
      expect(find.text('Message theirs'), findsNothing);
      expect(requests, hasLength(2));
    });

    test('a client built with accessToken fetches without auth', () async {
      final thirdParty = SupabaseClient(
        'https://project.supabase.co',
        'anon-key',
        httpClient: httpClient,
        accessToken: () async => 'third-party-token',
      );
      addTearDown(thirdParty.dispose);
      respond = () => json([]);

      await (await init(on: thirdParty)).fetch();

      expect(requests, hasLength(1));
    });
  });

  group('trigger', () {
    testWidgets('app_open shows the first campaign for it after the first '
        'fetch', (tester) async {
      respond = () => json([
        campaign('a', events: ['promo']),
        campaign('b'),
        campaign('c'),
      ]);
      await start(tester);

      expect(message, findsOneWidget);
      expect(find.text('Message b'), findsOneWidget);
    });

    testWidgets('app_open waits for the navigator when the first fetch ends '
        'before the app is mounted', (tester) async {
      respond = () => json([campaign('a')]);
      await init(key: navigatorKey);
      await tester.pumpAndSettle();
      expect(requests, hasLength(1));

      await tester.pumpWidget(
        MaterialApp(navigatorKey: navigatorKey, home: const Text('home')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Message a'), findsOneWidget);
    });

    testWidgets('shows the first campaign for the event, in server order', (
      tester,
    ) async {
      respond = () => json([
        campaign('a', events: ['other']),
        campaign('b', events: ['other', 'promo']),
        campaign('c', events: ['promo']),
      ]);
      final messaging = await start(tester);

      messaging.trigger('promo');
      await tester.pumpAndSettle();

      expect(find.text('Message b'), findsOneWidget);
    });

    testWidgets('skips a campaign whose end has passed', (tester) async {
      respond = () => json([
        campaign('old', events: ['promo'], endsAt: '2000-01-01T00:00:00Z'),
        campaign('new', events: ['promo'], endsAt: '2999-01-01T00:00:00Z'),
      ]);
      final messaging = await start(tester);

      messaging.trigger('promo');
      await tester.pumpAndSettle();

      expect(find.text('Message new'), findsOneWidget);
    });

    testWidgets('an unknown event shows nothing', (tester) async {
      respond = () => json([
        campaign('a', events: ['promo']),
      ]);
      final messaging = await start(tester);

      messaging.trigger('checkout');
      await tester.pumpAndSettle();

      expect(message, findsNothing);
    });

    testWidgets('shows one message at a time and drops triggers meanwhile', (
      tester,
    ) async {
      respond = () => json([
        campaign('a'),
        campaign('b', events: ['promo']),
      ]);
      final messaging = await start(tester);

      messaging
        ..trigger('promo')
        ..trigger('app_open');
      await tester.pumpAndSettle();
      expect(message, findsOneWidget);
      expect(find.text('Message a'), findsOneWidget);

      await close(tester);
      expect(message, findsNothing, reason: 'dropped, not queued');
      messaging.trigger('promo');
      await tester.pumpAndSettle();
      expect(find.text('Message b'), findsOneWidget);
    });

    testWidgets('shows nothing while messages are suppressed', (tester) async {
      respond = () => json([
        campaign('a', events: ['promo']),
      ]);
      final messaging = await start(tester);

      messaging
        ..messagesSuppressed = true
        ..trigger('promo');
      await tester.pumpAndSettle();
      expect(message, findsNothing);

      messaging
        ..messagesSuppressed = false
        ..trigger('promo');
      await tester.pumpAndSettle();
      expect(find.text('Message a'), findsOneWidget);
    });

    testWidgets('skips a campaign that shouldShow refuses', (tester) async {
      final asked = <String>[];
      respond = () => json([
        campaign('a', events: ['promo']),
        campaign('b', events: ['promo']),
      ]);
      final messaging = await start(
        tester,
        shouldShow: (message) {
          asked.add(message.id);
          return message.id != 'a';
        },
      );

      messaging.trigger('promo');
      await tester.pumpAndSettle();

      expect(find.text('Message b'), findsOneWidget);
      expect(asked, ['a', 'b']);
    });

    testWidgets('app_open fires again when the app is shown after being '
        'hidden, not on a focus change', (tester) async {
      // The states the engine reports, one at a time, as in the app.
      void lifecycle(List<AppLifecycleState> states) =>
          states.forEach(tester.binding.handleAppLifecycleStateChanged);
      lifecycle([AppLifecycleState.resumed]);
      respond = () => json([campaign('a')]);
      await start(tester);
      await close(tester);

      lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await tester.pumpAndSettle();
      expect(message, findsNothing, reason: 'it was never hidden');

      lifecycle([
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
      await tester.pumpAndSettle();
      expect(find.text('Message a'), findsOneWidget);
    });

    testWidgets('passes onUrl and builder to showInAppMessage', (tester) async {
      final opened = <String>[];
      respond = () => json([
        campaign(
          'a',
          buttons: [
            {'text': 'Open', 'action': 'url', 'url': 'myapp://store'},
          ],
        ),
      ]);
      await start(
        tester,
        onUrl: opened.add,
        builder: (context, message, close) => TextButton(
          onPressed: () => close(message.buttons.first),
          child: Text('custom ${message.id}'),
        ),
      );

      await tester.tap(find.text('custom a'));
      await tester.pumpAndSettle();

      expect(opened, ['myapp://store']);
    });
  });

  group('frequency caps', () {
    // What the device keeps for [user] ('' when signed out) of a project.
    String keyOf(String user, {String project = 'project'}) =>
        'supabase_in_app_messaging.seen:https://$project.supabase.co/rest/v1:$user';

    // The stored counts of campaigns seen once, each [ago] ago.
    String seenOnce(Map<String, Duration> ago) => jsonEncode({
      for (final MapEntry(:key, :value) in ago.entries)
        key: {
          'impressions': 1,
          'last': DateTime.now().subtract(value).millisecondsSinceEpoch,
          'clicked': false,
        },
    });

    // Fires [event] and expects campaign [id] on screen, then closes it; or
    // with null, expects nothing.
    Future<void> expectShown(
      WidgetTester tester,
      InAppMessaging messaging,
      String? id, {
      String event = 'promo',
    }) async {
      messaging.trigger(event);
      await tester.pumpAndSettle();
      if (id == null) {
        expect(message, findsNothing);
      } else {
        expect(find.text('Message $id'), findsOneWidget);
        await close(tester);
      }
    }

    final buttons = [
      {'text': 'Open', 'action': 'url', 'url': 'myapp://store'},
      {'text': 'Later', 'action': 'dismiss'},
    ];

    testWidgets('max_impressions: shown that many times, then the next '
        'campaign is', (tester) async {
      respond = () => json([
        {
          ...campaign('a', events: ['promo']),
          'max_impressions': 2,
        },
        campaign('b', events: ['promo']),
      ]);
      final messaging = await start(tester);

      await expectShown(tester, messaging, 'a');
      await expectShown(tester, messaging, 'a');
      await expectShown(tester, messaging, 'b');
    });

    testWidgets('min_interval: not again until that long after the last '
        'impression', (tester) async {
      SharedPreferences.setMockInitialValues({
        keyOf(''): seenOnce({
          'recent': const Duration(minutes: 59),
          'old': const Duration(minutes: 61),
        }),
      });
      respond = () => json([
        for (final id in ['recent', 'old', 'new'])
          {
            ...campaign(id, events: ['promo']),
            'min_interval_seconds': 3600,
          },
      ]);
      final messaging = await start(tester);

      await expectShown(tester, messaging, 'old');
      await expectShown(tester, messaging, 'new');
      await expectShown(tester, messaging, null);
    });

    testWidgets('stop_after_click: a url button stops it, a dismiss button '
        'does not', (tester) async {
      respond = () => json([
        {
          ...campaign('a', events: ['promo'], buttons: buttons),
          'stop_after_click': true,
        },
      ]);
      final messaging = await start(tester);
      Future<void> showAndTap(String button) async {
        messaging.trigger('promo');
        await tester.pumpAndSettle();
        await tester.tap(find.text(button));
        await tester.pumpAndSettle();
      }

      await showAndTap('Later');
      await showAndTap('Open');
      await expectShown(tester, messaging, null);
    });

    testWidgets('counts per project and user, on disk', (tester) async {
      SharedPreferences.setMockInitialValues({
        keyOf('', project: 'other'): seenOnce({'a': Duration.zero}),
        keyOf('user-b'): seenOnce({'a': Duration.zero}),
      });
      respond = () => json([
        {...campaign('a'), 'max_impressions': 1},
      ]);
      final messaging = await start(tester);
      expect(
        find.text('Message a'),
        findsOneWidget,
        reason: 'not capped by another project or user',
      );
      await close(tester);

      await signIn('user-b');
      await tester.pumpAndSettle();
      await expectShown(tester, messaging, null, event: 'app_open');
      await signIn('user-a');
      await tester.pumpAndSettle();
      await expectShown(tester, messaging, 'a', event: 'app_open');
      await client.auth.signOut();
      await tester.pumpAndSettle();
      await expectShown(tester, messaging, null, event: 'app_open');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), {
        keyOf('', project: 'other'),
        keyOf('user-b'),
        keyOf(''),
        keyOf('user-a'),
      });
      expect(jsonDecode(prefs.getString(keyOf('user-a'))!), {
        'a': {'impressions': 1, 'last': isA<int>(), 'clicked': false},
      });
    });

    testWidgets('records impressions, clicks and dismissals with iam_track '
        'when signed in, and drops its errors', (tester) async {
      await signIn('user-a');
      respond = () => json([
        campaign('a', events: ['promo'], buttons: buttons),
      ]);
      final messaging = await start(tester);
      Future<void> showAnd(Future<void> Function() close) async {
        messaging.trigger('promo');
        await tester.pumpAndSettle();
        await close();
        await tester.pumpAndSettle();
      }

      await showAnd(() => tester.tap(find.text('Open')));
      await showAnd(() => tester.tap(find.text('Later')));
      await showAnd(() async => navigatorKey.currentState!.pop());

      expect(tracked, [
        for (final kind in [
          'impression',
          'click',
          'impression',
          'dismiss',
          'impression',
          'dismiss',
        ])
          {'p_campaign_id': 'a', 'p_kind': kind},
      ]);
    });

    testWidgets('sends no events when signed out', (tester) async {
      respond = () => json([campaign('a')]);
      await start(tester);
      await close(tester);

      expect(tracked, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(keyOf('')), isNotNull, reason: 'counted here');
    });

    for (final reads in [true, false]) {
      testWidgets('a store whose ${reads ? 'reads' : 'writes'} fail still '
          'shows messages and caps them until the app closes', (tester) async {
        SharedPreferences.resetStatic();
        SharedPreferencesStorePlatform.instance = _FailingStore(reads: reads);
        respond = () => json([
          {...campaign('a'), 'max_impressions': 1},
        ]);
        final messaging = await start(tester);

        expect(find.text('Message a'), findsOneWidget);
        await close(tester);
        await expectShown(tester, messaging, null, event: 'app_open');
      });
    }
  });

  testWidgets('dispose stops watching sign-ins and the lifecycle, and drops '
      'a fetch in flight', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final reply = Completer<http.Response>();
    respond = () => reply.future;
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigatorKey, home: const Text('home')),
    );
    (await InAppMessaging.initialize(
      client,
      appVersion: '1.2.3',
      navigatorKey: navigatorKey,
    )).dispose();

    reply.complete(json([campaign('a')]));
    await tester.pumpAndSettle();
    expect(message, findsNothing);

    respond = () => json([campaign('a')]);
    await signIn('user-a');
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pumpAndSettle();

    expect(requests, hasLength(1));
    expect(message, findsNothing);
  });
}

/// A store whose writes fail, and its reads too when [reads] is set, as a
/// full or blocked web localStorage or a corrupt preferences file does.
class _FailingStore extends InMemorySharedPreferencesStore {
  _FailingStore({required this.reads}) : super.empty();

  final bool reads;

  @override
  Future<Map<String, Object>> getAll() => reads
      ? Future.error(PlatformException(code: 'SecurityError'))
      : super.getAll();

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      Future.error(PlatformException(code: 'QuotaExceededError'));
}
