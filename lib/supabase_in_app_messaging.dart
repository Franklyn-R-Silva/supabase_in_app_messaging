/// In-app messaging for Flutter on Supabase: campaigns stored in Postgres and
/// shown inside the running app as a banner, modal or card.
///
/// ```dart
/// final message = InAppMessage.tryParse(json);
/// if (message != null) {
///   final tapped = await showInAppMessage(
///     context,
///     message,
///     onUrl: (url) => launchUrl(Uri.parse(url)),
///   );
/// }
/// ```
library;

export 'src/in_app_message.dart';
export 'src/show_in_app_message.dart';
