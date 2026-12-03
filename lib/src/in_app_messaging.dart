import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';

import 'in_app_message.dart';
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
    // Shown again after being hidden, not a focus change such as the
    // notification shade.
    _lifecycle = AppLifecycleListener(onShow: () => trigger('app_open'));
    // A client built with `accessToken` has no auth to watch.
    if (_client.accessToken == null) {
      _auth = _client.auth.onAuthStateChange.listen(
        (_) => _authChanged(),
        // Auth errors are the app's to handle.
        onError: (Object _) {},
      );
    }
  }

  static const _fetchTimeout = Duration(seconds: 30);
  static const _seenKey = 'supabase_in_app_messaging.seen';

  final SupabaseClient _client;
  final String _appVersion;
  final GlobalKey<NavigatorState> _navigatorKey;
  final ValueChanged<String>? _onUrl;
  final InAppMessageBuilder? _builder;
  final bool Function(InAppMessage message)? _shouldShow;
  // Null when the store could not be read: the caps then hold until the app
  // closes.
  final SharedPreferences? _prefs;
  // What this device saw, per storage key (project and user), per campaign.
  final _seen = <String, Map<String, _Seen>>{};
  late final AppLifecycleListener _lifecycle;
  StreamSubscription<AuthState>? _auth;
  // Whose campaigns these are, as the auth listener last saw it.
  String? _user;
  List<InAppMessage> _messages = const [];
  Future<void>? _inFlight;
  // Whether the first successful fetch has fired `app_open`.
  bool _opened = false;
  bool _showing = false;
  bool _disposed = false;

  /// Loads what this device has shown, for the frequency caps, then starts
  /// fetching the campaigns for [client]'s signed-in user in the background
  /// and returns without waiting for the network. When that first fetch
  /// succeeds, `app_open` is triggered. It never throws: when the device's
  /// store cannot be read, the caps on this device hold until the app closes.
  ///
  /// [appVersion] is sent to `iam_campaigns_for` with the platform, for
  /// campaigns that target a minimum app version or some platforms.
  ///
  /// Messages are shown on [navigatorKey]'s navigator: pass the same key to
  /// your `MaterialApp`. A url button hands its url to [onUrl], which opens
  /// it, and [builder] replaces the content of any layout, as in
  /// [showInAppMessage].
  ///
  /// [shouldShow] lets the app refuse a message: return false and the
  /// trigger moves on to the next campaign for the event.
  ///
  /// Each sign-in, sign-out or switch to another user drops the campaigns
  /// fetched so far and fetches again. Call [dispose] when done with it.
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

  /// Fetches the campaigns for the signed-in user and replaces the ones
  /// fetched before. Campaigns this version cannot show are skipped.
  ///
  /// [initialize] and every change of user already fetch, so call this only
  /// to refresh, or to learn why a fetch failed. A call made while another
  /// is in flight shares its request.
  ///
  /// Throws when the fetch fails, and keeps the campaigns fetched before:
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
    final response = await _client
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
        .timeout(_fetchTimeout);
    if (_disposed) return;
    // Signed in or out during the call: these campaigns are someone else's.
    if (_userOf(_client) != user) return _fetch();
    if (response is! List) {
      throw FormatException(
        'iam_campaigns_for did not return a JSON array',
        response,
      );
    }
    _messages = [for (final json in response) ?InAppMessage.tryParse(json)];
    if (!_opened) {
      _opened = true;
      _openWhenMounted();
    }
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
  // or fetch() tries again.
  void _fetchInBackground() => fetch().ignore();

  void _authChanged() {
    final user = _userOf(_client);
    // A token refresh, or an event replayed to a new listener.
    if (user == _user) return;
    _user = user;
    _messages = const [];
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
  /// other way of closing) with `iam_track`.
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
    final now = DateTime.now();
    final user = _userOf(_client);
    final seen = _seenBy(user);
    final message = _messages
        .where(
          (m) =>
              m.triggerEvents.contains(event) &&
              (m.endsAt?.isAfter(now) ?? true) &&
              !(seen[m.id]?.caps(m, now) ?? false) &&
              (_shouldShow?.call(m) ?? true),
        )
        .firstOrNull;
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

  // Per project and user, so that one user's caps never apply to another.
  String _keyFor(String? user) => '$_seenKey:${_client.rest.url}:${user ?? ''}';

  Map<String, _Seen> _seenBy(String? user) {
    final key = _keyFor(user);
    return _seen[key] ??= _load(key);
  }

  Map<String, _Seen> _load(String key) {
    try {
      final json = jsonDecode(_prefs?.getString(key) ?? '{}');
      if (json is Map<String, Object?>) {
        return {
          for (final MapEntry(:key, :value) in json.entries)
            key: ?_Seen.fromJson(value),
        };
      }
    } catch (_) {
      // Unreadable: the caps on this device start over.
    }
    return {};
  }

  // Counts [kind] for [user]'s caps on this device and, when [user] is still
  // the one signed in, on the server.
  void _record(String? user, String campaignId, String kind) {
    final seen = _seenBy(user);
    final before = seen[campaignId];
    if (kind == 'impression') {
      seen[campaignId] = _Seen(
        (before?.impressions ?? 0) + 1,
        DateTime.now(),
        before?.clicked ?? false,
      );
    } else if (kind == 'click') {
      before?.clicked = true;
    }
    if (kind != 'dismiss') unawaited(_save(user));
    if (user != null && user == _userOf(_client)) {
      // Errors are dropped: the caps on this device still hold.
      // shortcut: an event that fails to send is lost; the offline event
      // queue is #8.
      _client
          .rpc(
            'iam_track',
            params: {'p_campaign_id': campaignId, 'p_kind': kind},
          )
          .ignore();
    }
  }

  // shortcut: the counts of campaigns that ended are never removed; prune
  // them if apps run thousands of campaigns.
  Future<void> _save(String? user) async {
    try {
      await _prefs?.setString(
        _keyFor(user),
        jsonEncode({
          for (final MapEntry(:key, :value) in _seenBy(user).entries)
            key: value.toJson(),
        }),
      );
    } catch (_) {
      // Best effort: the caps still hold until the app closes.
    }
  }

  /// Stops watching sign-ins and the app lifecycle and drops the campaigns.
  /// A message already on screen stays until it is closed.
  void dispose() {
    _disposed = true;
    _messages = const [];
    _lifecycle.dispose();
    unawaited(_auth?.cancel());
  }
}

// What this device saw of one campaign, for its frequency cap.
class _Seen {
  _Seen(this.impressions, this.last, this.clicked);

  static _Seen? fromJson(Object? json) => switch (json) {
    {
      'impressions': final int impressions,
      'last': final int last,
      'clicked': final bool clicked,
    } =>
      _Seen(impressions, DateTime.fromMillisecondsSinceEpoch(last), clicked),
    _ => null,
  };

  final int impressions;
  // When the last impression was.
  final DateTime last;
  // Whether a url button was tapped.
  bool clicked;

  Map<String, Object?> toJson() => {
    'impressions': impressions,
    'last': last.millisecondsSinceEpoch,
    'clicked': clicked,
  };

  // Whether [message] has reached its cap. A clock set back counts as time
  // passed, so it cannot hide a message until the clock catches up.
  bool caps(InAppMessage message, DateTime now) {
    final max = message.maxImpressions;
    final interval = message.minInterval;
    return (max != null && impressions >= max) ||
        (interval != null && now.difference(last).abs() < interval) ||
        (message.stopAfterClick && clicked);
  }
}
