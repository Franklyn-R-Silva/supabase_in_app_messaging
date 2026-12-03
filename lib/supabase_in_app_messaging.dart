/// In-app messaging for Flutter on Supabase: campaigns stored in Postgres and
/// shown inside the running app as a banner, modal or card.
///
/// ```dart
/// final messaging = await InAppMessaging.initialize(
///   Supabase.instance.client,
///   appVersion: '1.4.0',
///   navigatorKey: navigatorKey, // the key your MaterialApp uses
///   onUrl: (url) => launchUrl(Uri.parse(url)),
/// );
/// messaging.trigger('purchase_done');
/// ```
library;

export 'src/in_app_message.dart';
export 'src/in_app_messaging.dart';
export 'src/show_in_app_message.dart';
