import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';

import 'in_app_message.dart';
import 'seen.dart';
import 'show_in_app_message.dart';

/// Fetches the campaigns meant for the signed-in user from
/// `iam_campaigns_for` and shows one when the app fires one of its events.
///
/// ```dart
/// final navigatorKey = GlobalKey<NavigatorState>();
/// final messaging = await InAppMessaging.initialize(
///   Supabase.instance.client,
///   appVersion: '1.4.0',
///   navigatorKey: navigatorKey,
///   onUrl: (url) => launchUrl(Uri.parse(url)),
/// );
/// runApp(MaterialApp(navigatorKey: navigatorKey, home: const HomePage()));
///
/// // Later, when something happens in the app:
/// messaging.trigger('purchase_done');
/// ```
class InAppMessaging {
  InAppMessaging._(
    this._client,
    this._appVersion,
    this._navigatorKey,
    this._onUrl,
    this._builder,
    this._shouldShow,
    this._prefs,
  ) : _user = _userOf(_client) {
    _messages = _cachedFor(_user);
    // Shown again after being hidden, not a focus change such as the
    // notification shade.
    _lifecycle = AppLifecycleListener(
      onShow: () {
        trigger('app_open');
        unawaited(_flush());
        // A signal sent while the app was hidden may never have arrived.
        _changed();
      },
    );
    // A client built with `accessToken` has no auth to watch.
    if (_client.accessToken == null) {
      _auth = _client.auth.onAuthStateChange.listen(
        (_) => _authChanged(),
        // Auth errors are the app's to handle.
        onError: (Object _) {},
      );
    }
    var reported = false;
    _channel = _client
        .channel(
          'in_app_messaging',
          opts: const RealtimeChannelConfig(private: true),
        )
        .onBroadcast(event: 'changed', callback: (_) => _changed())
        .subscribe((status, _) {
          final before = reported;
          reported = true;
          // A join after any other status (a join that failed, or a
          // connection that dropped) means the channel was down, and a signal
          // sent meanwhile never arrived. The first join that works is not.
          if (before && status == RealtimeSubscribeStatus.subscribed) {
            _changed();
          }
        });
  }

  // For fetches and sends: a request on a connection a network change left
  // half open may never get an answer.
  static const _timeout = Duration(seconds: 30);
  // The most events kept for one user; the oldest go first.
  static const _maxQueued = 100;

  final SupabaseClient _client;
  final String _appVersion;
  final GlobalKey<NavigatorState> _navigatorKey;
  final ValueChanged<String>? _onUrl;
  final InAppMessageBuilder? _builder;
  final bool Function(InAppMessage message)? _shouldShow;
  // Null when the store could not be read: the caps, the cache and the
  // event queue then hold until the app closes.
  final SharedPreferences? _prefs;
  // Stands in for the store when it cannot be read; static, so that a
  // second instance in the same run finds what the first one kept.
  static final _memory = <String, String>{};
  // What this device saw, per storage key (project and user), per campaign.
  final _seen = <String, Map<String, Seen>>{};
  // The events not sent yet, oldest first, per storage key.
  final _queues = <String, List<Object?>>{};
  late final AppLifecycleListener _lifecycle;
  StreamSubscription<AuthState>? _auth;
  late final RealtimeChannel _channel;
  final _random = Random();
  Timer? _debounce;
  // Whose campaigns these are, as the auth listener last saw it.
  String? _user;
  late List<InAppMessage> _messages;
  Future<void>? _inFlight;
  bool _flushing = false;
  // Whether `app_open` has fired after the first fetch.
  bool _opened = false;
  bool _showing = false;
  bool _disposed = false;

  /// Loads what this device kept for [client]'s signed-in user (the
  /// campaigns last fetched, what was shown, for the frequency caps, and
  /// the events not sent yet), then starts fetching the campaigns in the
  /// background and returns without waiting for the network. When that
  /// first fetch succeeds, `app_open` is triggered; when it fails, as at an
  /// offline launch, `app_open` is triggered on the cached campaigns, if
  /// there are any. It never throws: when the device's store cannot be
  /// read, all of this holds in memory until the app closes.
  ///
  /// [appVersion] is sent to `iam_campaigns_for` with the platform and the
  /// locale, for campaigns that target a minimum or maximum app version or
  /// some platforms.
  ///
  /// Messages are shown on [navigatorKey]'s navigator: pass the same key to
  /// your `MaterialApp`. A url button hands its url to [onUrl], which opens
  /// it, and [builder] replaces the content of any layout, as in
  /// [showInAppMessage].
  ///
  /// [shouldShow] lets the app refuse a message: return false and the
  /// trigger moves on to the next campaign for the event.
  ///
  /// Each sign-in, sign-out or switch to another user swaps the campaigns
  /// for the ones cached for that user, if any, and fetches again: one
  /// user's campaigns are never shown to another.
  ///
  /// Campaigns paused, edited or added in the database reach the running app
  /// within seconds: the client joins the private Realtime channel
  /// `in_app_messaging`, which carries only an empty "changed" signal, and
  /// fetches again after a random 1 to 5 seconds, so that every app does not
  /// fetch at the same moment. It does the same when the app is shown again
  /// after being hidden, and when the channel joins again after a drop, since
  /// a signal may have been missed then. Use one instance per client: the
  /// channel has a fixed name.
  ///
  /// Call [dispose] when done with it.
  static Future<InAppMessaging> initialize(
    SupabaseClient client, {
    required String appVersion,
    required GlobalKey<NavigatorState> navigatorKey,
    ValueChanged<String>? onUrl,
    InAppMessageBuilder? builder,
    bool Function(InAppMessage message)? shouldShow,
  }) async {
    // AppLifecycleListener and the store need it, also before runApp.
    WidgetsFlutterBinding.ensureInitialized();
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (_) {
      // The store keeps the caps across launches; without it they still
      // hold in memory, and messages still show.
    }
    return InAppMessaging._(
      client,
      appVersion,
      navigatorKey,
      onUrl,
      builder,
      shouldShow,
      prefs,
    ).._fetchInBackground();
  }

  /// The signed-in user's id; null when signed out, or for a client built
  /// with `accessToken`, which has no `auth`.
  static String? _userOf(SupabaseClient client) =>
      client.accessToken == null ? client.auth.currentUser?.id : null;

  /// Whether messages are kept off screen, like Firebase's
  /// `setMessagesSuppressed`. Set it on screens that must not be
  /// interrupted, such as checkout or a video, and clear it when leaving
  /// them. A trigger while it is set is dropped, not delayed, and a message
  /// already on screen stays.
  bool messagesSuppressed = false;

  /// Fetches the campaigns for the signed-in user, replaces the ones fetched
  /// before and caches them on the device. Campaigns this version cannot
  /// show are skipped. Then it warms their images and sends the events
  /// waiting to be sent.
  ///
  /// [initialize], every change of user and every change to the campaigns
  /// already fetch, and drop their errors, so call this only to refresh, or
  /// to learn why a fetch failed. A call made while another
  /// is in flight shares its request.
  ///
  /// Throws when the fetch fails, and keeps the campaigns fetched (or
  /// cached) before:
  ///
  /// * a `PostgrestException` when the database rejects the call, for
  ///   example when `iam_campaigns_for` does not exist;
  /// * a network error, such as `ClientException` or `SocketException`;
  /// * an `AuthException` when the session has expired and cannot be
  ///   refreshed, for example offline;
  /// * a [TimeoutException] after 30 seconds;
  /// * a [FormatException] when the response is not a JSON array.
  Future<void> fetch() =>
      _inFlight ??= _fetch().whenComplete(() => _inFlight = null);

  Future<void> _fetch() async {
    final user = _userOf(_client);
    final Object? response;
    try {
      response = await _client
          .rpc(
            'iam_campaigns_for',
            params: {
              'p_context': {
                'platform': kIsWeb
                    ? 'web'
                    : defaultTargetPlatform.name.toLowerCase(),
                'app_version': _appVersion,
                'locale': WidgetsBinding.instance.platformDispatcher.locale
                    .toLanguageTag(),
              },
            },
          )
          .timeout(_timeout);
    } catch (_) {
      if (_disposed || _userOf(_client) == user) rethrow;
      // The new user's fetch shares this call: its failure is not theirs.
      return _fetch();
    }
    if (_disposed) return;
    // Signed in or out during the call: these campaigns are someone else's.
    if (_userOf(_client) != user) return _fetch();
    if (response is! List) {
      throw FormatException(
        'iam_campaigns_for did not return a JSON array',
        response,
      );
    }
    _messages = _parse(response);
    unawaited(
      _write(_keyFor('campaigns', user), {
        'app_version': _appVersion,
        'campaigns': response,
      }),
    );
    _precacheImages();
    unawaited(_flush());
    _open();
  }

  static List<InAppMessage> _parse(Object? json) => [
    if (json is List)
      for (final campaign in json) ?InAppMessage.tryParse(campaign),
  ];

  // The campaigns last fetched for [user] on this device by this version of
  // the app: the server picked them for it, and an update prompt must not
  // outlive the update.
  List<InAppMessage> _cachedFor(String? user) =>
      switch (_read(_keyFor('campaigns', user))) {
        {'app_version': final version, 'campaigns': final campaigns}
            when version == _appVersion =>
          _parse(campaigns),
        _ => const [],
      };

  // shortcut: images are cached in memory only; persist them if a web-safe store appears.
  void _precacheImages() {
    final context = _navigatorKey.currentContext;
    if (context == null) return;
    for (final message in _messages) {
      if (message.imageUrl case final url?) {
        // One that fails to load shows the message without it.
        unawaited(
          precacheImage(NetworkImage(url), context, onError: (_, _) {}),
        );
      }
    }
  }

  // Fires `app_open` once per launch.
  void _open() {
    if (_opened) return;
    _opened = true;
    _openWhenMounted();
  }

  // The first fetch can end before runApp mounts the navigator, or while a
  // splash screen without one is up: wait for the first frame that has it.
  void _openWhenMounted() {
    if (_disposed) return;
    if (_navigatorKey.currentContext != null) {
      trigger('app_open');
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openWhenMounted());
    }
  }

  // Errors are dropped: fetch() reports them, and the next change of user
  // or fetch() tries again. Offline, `app_open` uses the cached campaigns.
  void _fetchInBackground() => unawaited(
    fetch().catchError((Object _) {
      if (_messages.isNotEmpty) _open();
    }),
  );

  // On a "changed" signal, a join after the channel was down, or the app
  // shown again: every app gets the signal at once, so each waits a random 1
  // to 5 seconds before fetching. Signals during the wait share that fetch.
  void _changed() {
    if (_disposed) return;
    _debounce ??= Timer(
      Duration(milliseconds: 1000 + _random.nextInt(4000)),
      () {
        _debounce = null;
        // A fetch still in flight may have read the campaigns before the
        // change: fetch again after it.
        final inFlight = _inFlight;
        if (inFlight == null) {
          _fetchInBackground();
        } else {
          unawaited(
            inFlight.then((_) {}, onError: (Object _) {}).then((_) {
              if (!_disposed) _fetchInBackground();
            }),
          );
        }
      },
    );
  }

  void _authChanged() {
    final user = _userOf(_client);
    // A token refresh, or an event replayed to a new listener.
    if (_disposed || user == _user) return;
    _user = user;
    _messages = _cachedFor(user);
    _fetchInBackground();
  }

  /// Shows the first fetched campaign, in the order `iam_campaigns_for`
  /// returned them (highest priority first), whose trigger events include
  /// [event] and whose end has not passed.
  ///
  /// Nothing is shown, and the event is dropped, when:
  ///
  /// * no campaign has [event], or the campaigns have not arrived yet;
  /// * a message is already on screen: only one shows at a time;
  /// * [messagesSuppressed] is set;
  /// * every campaign for [event] reached its frequency cap;
  /// * the `shouldShow` callback refused every campaign for [event];
  /// * the navigator is not mounted yet.
  ///
  /// The caps count on this device, per user, what was shown and whether a
  /// url button was tapped; the server also leaves out what a signed-in user
  /// has seen enough of, on any device. For a signed-in user, the client
  /// also records each impression, click (a url button) and dismissal (any
  /// other way of closing), with the time it happened, in a queue on the
  /// device, and sends the queue to `iam_track` in one call: after a
  /// fetch, after each event and when the app is shown again. A send that
  /// fails, or gets no answer within 30 seconds, keeps the queue; it holds
  /// that user's newest 100 events.
  ///
  /// `app_open` is triggered for you after the first fetch (once the
  /// navigator is mounted, if the fetch ends first) and each time the app is
  /// shown again after being hidden.
  ///
  /// Triggers are event names only: there is no "on the third launch" or
  /// other count of occurrences. Count on the device and fire your own
  /// event instead, such as `trigger('third_launch')`.
  void trigger(String event) {
    final context = _navigatorKey.currentContext;
    if (context == null || _showing || messagesSuppressed) return;
    // The app's own auth listener can run before this client's.
    _authChanged();
    final user = _userOf(_client);
    final message = firstToShow(
      _messages,
      event,
      DateTime.now(),
      _seenBy(user),
      _shouldShow,
    );
    if (message == null) return;
    _showing = true;
    _record(user, message.id, 'impression');
    unawaited(
      showInAppMessage(context, message, onUrl: _onUrl, builder: _builder)
          .then(
            (button) => _record(
              user,
              message.id,
              button?.url == null ? 'dismiss' : 'click',
            ),
          )
          .whenComplete(() => _showing = false),
    );
  }

  // Per project and user, so that one user's caps, campaigns and events
  // never reach another.
  String _keyFor(String name, String? user) =>
      'supabase_in_app_messaging.$name:${_client.rest.url}:${user ?? ''}';

  // The JSON stored at [key]; null when there is none or it is unreadable,
  // which starts it over.
  Object? _read(String key) {
    try {
      final json = _prefs == null ? _memory[key] : _prefs.getString(key);
      return json == null ? null : jsonDecode(json);
    } catch (_) {
      return null;
    }
  }

  Future<void> _write(String key, Object? value) async {
    try {
      final json = jsonEncode(value);
      if (_prefs == null) {
        _memory[key] = json;
      } else {
        await _prefs.setString(key, json);
      }
    } catch (_) {
      // Best effort: it still holds until the app closes.
    }
  }

  Map<String, Seen> _seenBy(String? user) {
    final key = _keyFor('seen', user);
    return _seen[key] ??= {
      if (_read(key) case final Map<String, Object?> json)
        for (final MapEntry(:key, :value) in json.entries)
          key: ?Seen.fromJson(value),
    };
  }

  List<Object?> _queueOf(String user) {
    final key = _keyFor('events', user);
    return _queues[key] ??= [
      if (_read(key) case final List<Object?> events) ...events,
    ];
  }

  // Counts [kind] for [user]'s caps on this device and, for a signed-in
  // user, queues it for the server. A user who signed out meanwhile gets it
  // at their next sign-in.
  void _record(String? user, String campaignId, String kind) {
    final seen = _seenBy(user);
    if (countSeen(seen, campaignId, kind, DateTime.now())) {
      // shortcut: the counts of campaigns that ended are never removed;
      // prune them if apps run thousands of campaigns.
      unawaited(
        _write(_keyFor('seen', user), {
          for (final MapEntry(:key, :value) in seen.entries)
            key: value.toJson(),
        }),
      );
    }
    if (user == null) return;
    final queue = _queueOf(user)
      ..add({
        'campaign_id': campaignId,
        'kind': kind,
        'at': DateTime.now().millisecondsSinceEpoch,
      });
    if (queue.length > _maxQueued) {
      queue.removeRange(0, queue.length - _maxQueued);
    }
    unawaited(_write(_keyFor('events', user), queue));
    unawaited(_flush());
  }

  // Sends the signed-in user's queue, one flush at a time: a flush already
  // running sends what arrives during its call.
  Future<void> _flush() async {
    if (_flushing) return;
    _flushing = true;
    try {
      while (true) {
        final user = _userOf(_client);
        if (user == null) return;
        final queue = _queueOf(user);
        if (queue.isEmpty) return;
        final batch = List.of(queue);
        try {
          await _client
              .rpc('iam_track', params: {'p_events': batch})
              .timeout(_timeout);
        } catch (_) {
          // Kept for the next flush; the caps on this device still hold.
          return;
        }
        // Not clear(): events queued during the call were not sent.
        queue.removeWhere(batch.contains);
        unawaited(_write(_keyFor('events', user), queue));
      }
    } finally {
      // In the same step as the last check, so no event slips between.
      _flushing = false;
    }
  }

  /// Stops watching sign-ins and the app lifecycle, leaves the Realtime
  /// channel and drops the campaigns. A message already on screen stays
  /// until it is closed.
  void dispose() {
    _disposed = true;
    _messages = const [];
    _debounce?.cancel();
    _lifecycle.dispose();
    unawaited(_auth?.cancel());
    unawaited(_client.removeChannel(_channel));
  }
}
