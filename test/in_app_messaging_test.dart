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
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The iam_campaigns_for calls and the bodies of the iam_track calls, which
  // get what respond and respondTrack return. Other calls, such as the
  // sign-out, succeed with an empty response.
  final requests = <http.Request>[];
  final tracked = <Object?>[];
  late FutureOr<http.Response> Function() respond;
  late FutureOr<http.Response> Function() respondTrack;
  final httpClient = MockClient((request) async {
    if (!request.url.path.endsWith('/rpc/iam_campaigns_for') &&
        !request.url.path.endsWith('/rpc/iam_track')) {
      return http.Response('', 204, request: request);
    }
    final track = request.url.path.endsWith('/rpc/iam_track');
    if (track) {
      tracked.add(jsonDecode(request.body));
    } else {
      requests.add(request);
    }
    final response = await (track ? respondTrack() : respond());
    // postgrest reads response.request, which a bare Response lacks.
    return http.Response(
      response.body,
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  });
  // One client for every test: disposing one inside a widget test's fake
  // async zone never completes. Its Realtime channel does nothing; the live
  // updates tests use liveClient.
  final client = _QuietClient(httpClient);
  tearDownAll(client.dispose);

  // What the clients liveClient made wrote to their Realtime sockets, and
  // the last of those sockets.
  final sent = <String>[];
  _FakeSocket? socket;

  // A client whose Realtime socket opens at once and replies "ok" to
  // everything, like a server that lets the client join, except the first
  // [failJoins] joins, which get no reply and time out.
  SupabaseClient liveClient({
    int failJoins = 0,
    Future<String> Function()? accessToken,
  }) {
    final live = SupabaseClient(
      'https://project.supabase.co',
      'anon-key',
      httpClient: httpClient,
      accessToken: accessToken,
      realtimeClientOptions: RealtimeClientOptions(
        transport: (url, headers) =>
            socket = _FakeSocket(sent, failJoins: failJoins),
      ),
    );
    addTearDown(live.dispose);
    return live;
  }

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

  // Where the device keeps [name] for [user] ('' when signed out) of a
  // project.
  String keyOf(String name, String user, {String project = 'project'}) =>
      'supabase_in_app_messaging.$name:https://$project.supabase.co/rest/v1:$user';

  // The campaign cache as the app at [version] writes it.
  Map<String, Object?> cached(
    List<Object?> campaigns, {
    String version = '1.2.3',
  }) => {'app_version': version, 'campaigns': campaigns};

  // What is stored at [key], decoded.
  Future<Object?> stored(String key) async {
    final json = (await SharedPreferences.getInstance()).getString(key);
    return json == null ? null : jsonDecode(json);
  }

  setUp(() async {
    requests.clear();
    tracked.clear();
    sent.clear();
    socket = null;
    respond = respondTrack = () => throw http.ClientException('offline');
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

    testWidgets('a sign-in, a sign-out or another user swaps in that user\'s '
        'cached campaigns, never the last user\'s, and fetches again', (
      tester,
    ) async {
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
      await expectLater(
        messaging.fetch(),
        throwsA(isA<http.ClientException>()),
      );
      await expectShown('anon');

      await signIn('user-a');
      await tester.pumpAndSettle();
      expect(requests, hasLength(3));
      await expectShown(null);

      respond = () => json([
        campaign('b', events: ['promo']),
      ]);
      await signIn('user-b');
      await tester.pumpAndSettle();
      expect(requests, hasLength(4));
      await expectShown('b');

      respond = () => throw http.ClientException('offline');
      await client.auth.signOut();
      await tester.pumpAndSettle();
      expect(requests, hasLength(5));
      await expectShown('anon');

      expect(
        await stored(keyOf('campaigns', '')),
        cached([
          campaign('anon', events: ['promo']),
        ]),
      );
      expect(await stored(keyOf('campaigns', 'user-a')), isNull);
      expect(
        await stored(keyOf('campaigns', 'user-b')),
        cached([
          campaign('b', events: ['promo']),
        ]),
      );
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

    testWidgets('a fetch that fails after a change of user fetches again for '
        'the new user', (tester) async {
      final first = Completer<http.Response>();
      respond = () => first.future;
      await start(tester);

      respond = () => json([campaign('mine')]);
      await signIn('user-b');
      await tester.pump();
      first.completeError(http.ClientException('timed out'));
      await tester.pumpAndSettle();

      expect(find.text('Message mine'), findsOneWidget);
      expect(requests, hasLength(2));
    });

    testWidgets('a trigger before the client hears of a change of user never '
        'shows the last user\'s campaigns', (tester) async {
      respond = () => json([
        campaign('anon', events: ['promo']),
      ]);
      // The app's own listener, which hears of the sign-in first.
      InAppMessaging? messaging;
      final appListener = client.auth.onAuthStateChange.listen((state) {
        if (state.session?.user.id == 'user-b') messaging?.trigger('promo');
      });
      addTearDown(appListener.cancel);
      messaging = await start(tester);

      respond = () => throw http.ClientException('offline');
      await signIn('user-b');
      await tester.pumpAndSettle();

      expect(message, findsNothing);
      expect(await stored(keyOf('seen', 'user-b')), isNull);
    });

    test('a client built with accessToken fetches without auth', () async {
      final thirdParty = liveClient(
        accessToken: () async => 'third-party-token',
      );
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

    testWidgets('a message whose navigator went away does not hold back the '
        'next', (tester) async {
      respond = () => json([campaign('a')]);
      final messaging = await start(tester);
      expect(message, findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        MaterialApp(navigatorKey: navigatorKey, home: const Text('home')),
      );
      messaging.trigger('app_open');
      await tester.pumpAndSettle();

      expect(message, findsOneWidget);
    });

    testWidgets('a trigger during a build, as from initState, shows the '
        'message once the frame is done', (tester) async {
      respond = () => json([
        campaign('a', events: ['page_shown']),
      ]);
      final messaging = await start(tester);

      unawaited(
        navigatorKey.currentState!.push(
          MaterialPageRoute<void>(
            // Runs during the build, as a page's initState does.
            builder: (_) {
              messaging.trigger('page_shown');
              return const Text('page');
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Message a'), findsOneWidget);
    });

    testWidgets('a trigger while the app first mounts, as from the first '
        'screen\'s initState, shows the message once it is up', (tester) async {
      SharedPreferences.setMockInitialValues({
        keyOf('campaigns', ''): jsonEncode(
          cached([
            campaign('a', events: ['home_shown']),
          ]),
        ),
      });
      final messaging = await init(key: navigatorKey);
      var fired = false;
      // As runApp does, and pumpWidget does not: outside a frame.
      final binding = tester.binding;
      binding.attachRootWidget(
        binding.wrapWithDefaultView(
          MaterialApp(
            navigatorKey: navigatorKey,
            home: Builder(
              builder: (_) {
                if (!fired) messaging.trigger('home_shown');
                fired = true;
                return const Text('home');
              },
            ),
          ),
        ),
      );
      binding.buildOwner!.buildScope(binding.rootElement!);
      await tester.pumpAndSettle();

      expect(find.text('Message a'), findsOneWidget);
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

    testWidgets('app_open fires again, and the campaigns are fetched again '
        'after 1 to 5 seconds, when the app is shown after being hidden, not '
        'on a focus change', (tester) async {
      // The states the engine reports, one at a time, as in the app.
      void lifecycle(List<AppLifecycleState> states) =>
          states.forEach(tester.binding.handleAppLifecycleStateChanged);
      lifecycle([AppLifecycleState.resumed]);
      respond = () => json([campaign('a')]);
      await start(tester);
      await close(tester);

      lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      expect(message, findsNothing, reason: 'it was never hidden');
      expect(requests, hasLength(1));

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
      // A signal sent while the app was hidden may never have arrived.
      await tester.pump(const Duration(seconds: 5));
      expect(requests, hasLength(2));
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
    String seenKey(String user, {String project = 'project'}) =>
        keyOf('seen', user, project: project);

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
        seenKey(''): seenOnce({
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

    testWidgets('an onUrl that throws still counts the click', (tester) async {
      respond = () => json([
        {
          ...campaign('a', events: ['promo'], buttons: buttons),
          'stop_after_click': true,
        },
      ]);
      final messaging = await start(
        tester,
        onUrl: (_) => throw const FormatException('bad url'),
      );
      messaging.trigger('promo');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isFormatException, reason: 'reported');
      await expectShown(tester, messaging, null);
    });

    testWidgets('counts per project and user, on disk', (tester) async {
      SharedPreferences.setMockInitialValues({
        seenKey('', project: 'other'): seenOnce({'a': Duration.zero}),
        seenKey('user-b'): seenOnce({'a': Duration.zero}),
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
      expect(prefs.getKeys().where((key) => key.contains('.seen:')), {
        seenKey('', project: 'other'),
        seenKey('user-b'),
        seenKey(''),
        seenKey('user-a'),
      });
      expect(jsonDecode(prefs.getString(seenKey('user-a'))!), {
        'a': {'impressions': 1, 'last': isA<int>(), 'clicked': false},
      });
    });

    testWidgets('sends no events when signed out', (tester) async {
      respond = () => json([campaign('a')]);
      await start(tester);
      await close(tester);

      expect(tracked, isEmpty);
      expect(await stored(keyOf('events', '')), isNull);
      expect(await stored(seenKey('')), isNotNull, reason: 'counted here');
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

    testWidgets('a store that cannot be read holds the cache, the caps and '
        'the queue for a second initialize in the same run', (tester) async {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = _FailingStore(reads: true);
      await signIn('user-memory');
      respond = () => json([
        {...campaign('a'), 'max_impressions': 1},
        campaign('b', events: ['promo']),
      ]);
      await tester.pumpWidget(
        MaterialApp(navigatorKey: navigatorKey, home: const Text('home')),
      );
      final first = await InAppMessaging.initialize(
        client,
        appVersion: '1.2.3',
        navigatorKey: navigatorKey,
      );
      await tester.pumpAndSettle();
      await close(tester);
      first.dispose();

      respond = () => throw http.ClientException('offline');
      respondTrack = () => http.Response('', 204);
      tracked.clear();
      final second = await init(key: navigatorKey);
      await tester.pumpAndSettle();
      expect(message, findsNothing, reason: 'a reached its cap');
      await expectShown(tester, second, 'b');

      expect(
        [
          for (final event in (tracked.first! as Map)['p_events'] as List)
            (event['campaign_id'], event['kind']),
        ],
        [('a', 'impression'), ('a', 'dismiss'), ('b', 'impression')],
      );
    });
  });

  group('offline cache', () {
    testWidgets('a launch with the network down shows the cached app_open '
        'campaign, skipping one that ended or is capped', (tester) async {
      SharedPreferences.setMockInitialValues({
        keyOf('campaigns', ''): jsonEncode(
          cached([
            campaign('ended', endsAt: '2000-01-01T00:00:00Z'),
            {...campaign('capped'), 'max_impressions': 1},
            campaign('a'),
          ]),
        ),
        keyOf('seen', ''): jsonEncode({
          'capped': {'impressions': 1, 'last': 0, 'clicked': false},
        }),
        keyOf('campaigns', '', project: 'other'): jsonEncode(
          cached([campaign('other')]),
        ),
      });
      await start(tester);

      expect(requests, hasLength(1), reason: 'the fetch failed');
      expect(find.text('Message a'), findsOneWidget);
    });

    testWidgets('campaigns cached by another app version are not shown: an '
        'update prompt would outlive the update', (tester) async {
      SharedPreferences.setMockInitialValues({
        keyOf('campaigns', ''): jsonEncode(
          cached([campaign('update')], version: '1.2.2'),
        ),
      });
      await start(tester);

      expect(requests, hasLength(1), reason: 'the fetch failed');
      expect(message, findsNothing);
    });

    testWidgets('with nothing cached, app_open waits for a fetch that '
        'succeeds', (tester) async {
      final messaging = await start(tester);
      expect(message, findsNothing);

      respond = () => json([campaign('a')]);
      await messaging.fetch();
      await tester.pumpAndSettle();

      expect(find.text('Message a'), findsOneWidget);
    });

    testWidgets('a fetch warms each image, quietly when it fails to load', (
      tester,
    ) async {
      const url = 'https://example.invalid/a.png';
      respond = () => json([
        {
          ...campaign('a', events: ['promo']),
          'image_url': url,
        },
      ]);
      await tester.pumpWidget(
        MaterialApp(navigatorKey: navigatorKey, home: const Text('home')),
      );
      await (await init(key: navigatorKey)).fetch();

      expect(imageCache.statusForKey(const NetworkImage(url)).pending, isTrue);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('event queue', () {
    // An event as queued and sent; at any time unless [at] is given.
    Map<String, Object?> event(String id, String kind, [Object? at]) => {
      'campaign_id': id,
      'kind': kind,
      'at': at ?? isA<int>(),
    };
    final ok = http.Response('', 204);

    testWidgets('events wait on disk while offline, with their time, and go '
        'in one batch when the app is shown again', (tester) async {
      void lifecycle(List<AppLifecycleState> states) =>
          states.forEach(tester.binding.handleAppLifecycleStateChanged);
      lifecycle([AppLifecycleState.resumed]);
      await signIn('user-a');
      respond = () => json([
        campaign(
          'a',
          events: ['promo'],
          buttons: [
            {'text': 'Open', 'action': 'url', 'url': 'myapp://store'},
            {'text': 'Later', 'action': 'dismiss'},
          ],
        ),
      ]);
      final messaging = await start(tester);
      final before = DateTime.now().millisecondsSinceEpoch;
      for (final close in [
        () => tester.tap(find.text('Open')),
        () => tester.tap(find.text('Later')),
        () async => navigatorKey.currentState!.pop(),
      ]) {
        messaging.trigger('promo');
        await tester.pumpAndSettle();
        await close();
        await tester.pumpAndSettle();
      }
      final at = inInclusiveRange(
        before,
        DateTime.now().millisecondsSinceEpoch,
      );
      final queued = [
        for (final kind in [
          'impression',
          'click',
          'impression',
          'dismiss',
          'impression',
          'dismiss',
        ])
          event('a', kind, at),
      ];
      expect(await stored(keyOf('events', 'user-a')), queued);
      expect(tracked.last, {'p_events': queued}, reason: 'each send failed');

      tracked.clear();
      respondTrack = () => ok;
      lifecycle([
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
      await tester.pumpAndSettle();

      expect(tracked, [
        {'p_events': queued},
      ]);
      expect(await stored(keyOf('events', 'user-a')), isEmpty);
      // Runs the fetch that showing the app again starts.
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('the queue survives a restart and goes after the first '
        'fetch', (tester) async {
      await signIn('user-a');
      respond = () => json([campaign('a')]);
      await tester.pumpWidget(
        MaterialApp(navigatorKey: navigatorKey, home: const Text('home')),
      );
      final first = await InAppMessaging.initialize(
        client,
        appVersion: '1.2.3',
        navigatorKey: navigatorKey,
      );
      await tester.pumpAndSettle();
      await close(tester);
      first.dispose();

      // A new launch reads the store again.
      SharedPreferences.resetStatic();
      tracked.clear();
      respond = () => json([]);
      respondTrack = () => ok;
      await init(key: navigatorKey);
      await tester.pumpAndSettle();

      expect(tracked, [
        {
          'p_events': [event('a', 'impression'), event('a', 'dismiss')],
        },
      ]);
      expect(await stored(keyOf('events', 'user-a')), isEmpty);
    });

    testWidgets('keeps the newest 100 events', (tester) async {
      SharedPreferences.setMockInitialValues({
        keyOf('events', 'user-a'): jsonEncode([
          for (var i = 0; i < 100; i++) event('old', 'impression', i),
        ]),
      });
      await signIn('user-a');
      respond = () => json([campaign('a')]);
      await start(tester);

      final queue = await stored(keyOf('events', 'user-a')) as List<Object?>;
      expect(queue, hasLength(100));
      expect(queue.first, event('old', 'impression', 1));
      expect(queue.last, event('a', 'impression'));
    });

    testWidgets('one send at a time; events queued during it go next', (
      tester,
    ) async {
      final reply = Completer<http.Response>();
      respondTrack = () => reply.future;
      await signIn('user-a');
      respond = () => json([campaign('a')]);
      await start(tester);
      await close(tester);
      expect(tracked, [
        {
          'p_events': [event('a', 'impression')],
        },
      ]);

      respondTrack = () => ok;
      reply.complete(ok);
      await tester.pumpAndSettle();

      expect(tracked, [
        {
          'p_events': [event('a', 'impression')],
        },
        {
          'p_events': [event('a', 'dismiss')],
        },
      ]);
      expect(await stored(keyOf('events', 'user-a')), isEmpty);
    });

    testWidgets('a send that gets no answer gives up after 30 seconds and '
        'the next one carries the queue', (tester) async {
      respondTrack = () => Completer<http.Response>().future;
      await signIn('user-a');
      respond = () => json([campaign('a')]);
      final messaging = await start(tester);
      await close(tester);
      expect(tracked, hasLength(1));

      await tester.pump(const Duration(seconds: 30));
      respondTrack = () => ok;
      await messaging.fetch();
      await tester.pumpAndSettle();

      expect(tracked.last, {
        'p_events': [event('a', 'impression'), event('a', 'dismiss')],
      });
      expect(await stored(keyOf('events', 'user-a')), isEmpty);
    });
  });

  group('live updates', () {
    final joins = sent.where((m) => m.contains('phx_join'));
    final leaves = sent.where((m) => m.contains('phx_leave'));
    const wait = Duration(seconds: 5);

    // Starts a client on [on] in fake time, after its first fetch and join,
    // with requests cleared. Dispose it in fake time too.
    InAppMessaging startLive(FakeAsync async, SupabaseClient on) {
      respond = () => json([]);
      late InAppMessaging messaging;
      unawaited(
        InAppMessaging.initialize(
          on,
          appVersion: '1.2.3',
          navigatorKey: GlobalKey(),
        ).then((m) => messaging = m),
      );
      async.flushMicrotasks();
      requests.clear();
      return messaging;
    }

    for (final thirdParty in [false, true]) {
      test('joins the private channel and leaves it on dispose'
          '${thirdParty ? ', with a client built with accessToken' : ''}', () {
        final on = liveClient(
          accessToken: thirdParty ? () async => 'third-party-token' : null,
        );
        fakeAsync((async) {
          final messaging = startLive(async, on);
          expect(joins, hasLength(1));
          expect(joins.single, contains('"realtime:in_app_messaging"'));
          expect(joins.single, contains('"private":true'));
          async.elapse(wait * 2);
          expect(requests, isEmpty, reason: 'the first join is not a rejoin');
          expect(leaves, isEmpty);

          messaging.dispose();
          async.flushMicrotasks();
          expect(leaves, hasLength(1));
        });
      });
    }

    test('a signal fetches after 1 to 5 seconds, signals during the wait '
        'share that fetch, and a failed fetch is dropped', () {
      final on = liveClient();
      fakeAsync((async) {
        final messaging = startLive(async, on);
        socket!.signal();
        async.elapse(const Duration(milliseconds: 999));
        expect(requests, isEmpty, reason: 'it waits at least a second');
        socket!.signal();
        async.elapse(const Duration(seconds: 4, milliseconds: 1));
        expect(requests, hasLength(1), reason: 'and at most five seconds');
        async.elapse(wait);
        expect(requests, hasLength(1), reason: 'one fetch for both signals');

        respond = () => throw http.ClientException('offline');
        socket!.signal();
        async.elapse(wait);
        expect(requests, hasLength(2));

        messaging.dispose();
        socket!.signal();
        async.elapse(wait);
        expect(requests, hasLength(2), reason: 'nothing after dispose');
      });
    });

    test('a signal whose wait ends during an older fetch fetches again '
        'after it', () {
      final on = liveClient();
      fakeAsync((async) {
        final messaging = startLive(async, on);
        final slow = Completer<http.Response>();
        respond = () => slow.future;
        unawaited(messaging.fetch());
        async.flushMicrotasks();
        expect(requests, hasLength(1));

        socket!.signal();
        async.elapse(wait);
        expect(requests, hasLength(1), reason: 'it waits for that fetch');
        respond = () => json([]);
        slow.complete(json([]));
        async.flushMicrotasks();
        expect(requests, hasLength(2), reason: 'it may predate the change');
        messaging.dispose();
      });
    });

    test('a join after the channel was down fetches', () {
      final on = liveClient(failJoins: 1);
      fakeAsync((async) {
        final messaging = startLive(async, on);
        async.elapse(wait * 6);
        expect(joins, hasLength(2), reason: 'the first join timed out');
        expect(requests, hasLength(1), reason: 'a signal may have been lost');

        socket!.failChannel();
        async.elapse(wait * 6);
        expect(joins, hasLength(3), reason: 'the channel joined again');
        expect(requests, hasLength(2));
        messaging.dispose();
      });
    });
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

/// A client whose Realtime channel does nothing: a real one leaves timers
/// pending, which fails a widget test, and dials the network.
class _QuietClient extends SupabaseClient {
  _QuietClient(http.Client httpClient)
    : super('https://project.supabase.co', 'anon-key', httpClient: httpClient);

  @override
  RealtimeChannel channel(
    String name, {
    RealtimeChannelConfig opts = const RealtimeChannelConfig(),
  }) => _QuietChannel();

  @override
  Future<String> removeChannel(RealtimeChannel channel) async => 'ok';
}

class _QuietChannel implements RealtimeChannel {
  // onBroadcast and subscribe return the channel.
  @override
  dynamic noSuchMethod(Invocation invocation) => this;
}

/// A WebSocket that is open from the start, keeps what is written to it in
/// [sent] and replies "ok" to every message but the first [failJoins] joins.
class _FakeSocket implements WebSocketChannel {
  _FakeSocket(this.sent, {this.failJoins = 0});

  final List<String> sent;
  final int failJoins;
  var _joins = 0;
  final _incoming = StreamController<Object?>();
  List<Object?>? _lastJoin;

  /// Sends the "changed" signal, as the database trigger does.
  void signal() => _incoming.add(
    jsonEncode([
      null,
      null,
      'realtime:in_app_messaging',
      'broadcast',
      {'type': 'broadcast', 'event': 'changed', 'payload': {}},
    ]),
  );

  /// Fails the last channel joined, as the server does when it drops it.
  void failChannel() {
    final [joinRef, _, topic, _, _] = _lastJoin!;
    _incoming.add(jsonEncode([joinRef, null, topic, 'phx_error', {}]));
  }

  void _written(String message) {
    sent.add(message);
    // Realtime protocol 2.0.0: [join_ref, ref, topic, event, payload].
    final frame = jsonDecode(message) as List;
    final [joinRef, ref, topic, event, _] = frame;
    if (event == 'phx_join') _lastJoin = frame;
    if (event == 'phx_join' && ++_joins <= failJoins) return;
    _incoming.add(
      jsonEncode([
        joinRef,
        ref,
        topic,
        'phx_reply',
        {'status': 'ok', 'response': <String, Object?>{}},
      ]),
    );
  }

  @override
  String? get protocol => null;

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  Future<void> get ready => Future.value();

  @override
  Stream<Object?> get stream => _incoming.stream;

  @override
  late final WebSocketSink sink = _FakeSink(_written);

  // The rest of StreamChannel, which the client does not use.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSink implements WebSocketSink {
  _FakeSink(this.written);

  final void Function(String) written;

  @override
  void add(Object? data) => written(data as String);

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<Object?> stream) => stream.drain<void>();

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}

  @override
  Future<void> get done => Completer<void>().future;
}
