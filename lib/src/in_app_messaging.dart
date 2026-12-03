import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:supabase/supabase.dart';

import 'in_app_message.dart';
import 'show_in_app_message.dart';

/// Fetches the campaigns meant for the signed-in user from
/// `iam_campaigns_for` and shows one when the app fires one of its events.
///
/// ```dart
/// final navigatorKey = GlobalKey<NavigatorState>();
/// final messaging = InAppMessaging.initialize(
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

  final SupabaseClient _client;
  final String _appVersion;
  final GlobalKey<NavigatorState> _navigatorKey;
  final ValueChanged<String>? _onUrl;
  final InAppMessageBuilder? _builder;
  final bool Function(InAppMessage message)? _shouldShow;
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

  /// Starts fetching the campaigns for [client]'s signed-in user in the
  /// background and returns at once. When that first fetch succeeds,
  /// `app_open` is triggered.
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
  static InAppMessaging initialize(
    SupabaseClient client, {
    required String appVersion,
    required GlobalKey<NavigatorState> navigatorKey,
    ValueChanged<String>? onUrl,
    InAppMessageBuilder? builder,
    bool Function(InAppMessage message)? shouldShow,
  }) {
    // AppLifecycleListener needs it, also before runApp.
    WidgetsFlutterBinding.ensureInitialized();
    return InAppMessaging._(
      client,
      appVersion,
      navigatorKey,
      onUrl,
      builder,
      shouldShow,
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
  /// * the `shouldShow` callback refused every campaign for [event];
  /// * the navigator is not mounted yet.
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
    final message = _messages
        .where(
          (m) =>
              m.triggerEvents.contains(event) &&
              (m.endsAt?.isAfter(now) ?? true) &&
              (_shouldShow?.call(m) ?? true),
        )
        .firstOrNull;
    if (message == null) return;
    _showing = true;
    unawaited(
      showInAppMessage(
        context,
        message,
        onUrl: _onUrl,
        builder: _builder,
      ).whenComplete(() => _showing = false),
    );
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
