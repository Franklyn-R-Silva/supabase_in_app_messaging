import 'package:flutter/foundation.dart';

/// Where and how a message is shown.
enum InAppMessageLayout {
  /// A strip at the top of the screen, dismissed by swiping it up.
  banner,

  /// A dialog in the middle of the screen.
  modal,

  /// A card at the bottom of the screen, dismissed by swiping it down.
  card,
}

/// A button on a message.
@immutable
class InAppMessageButton {
  /// Creates a button. Without [url] it only dismisses the message.
  const InAppMessageButton({required this.text, this.url});

  /// The label shown on the button.
  final String text;

  /// The URL or deep link handed to the app when the button is tapped, or
  /// null for a button that only dismisses the message.
  final String? url;
}

/// One campaign, as `iam_campaigns_for` returns it.
@immutable
class InAppMessage {
  /// Creates a message.
  const InAppMessage({
    required this.id,
    required this.layout,
    required this.title,
    this.body = '',
    this.imageUrl,
    this.buttons = const [],
    this.triggerEvents = const ['app_open'],
    this.endsAt,
    this.maxImpressions,
    this.minInterval,
    this.stopAfterClick = false,
  });

  /// Parses one element of the array `iam_campaigns_for` returns.
  ///
  /// Returns null when the message cannot be shown: [json] is not an object,
  /// the id or title is missing, or the layout is one this version does not
  /// know. A malformed button is left out and the rest of the message kept.
  static InAppMessage? tryParse(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final title = json['title'];
    final layout = InAppMessageLayout.values.asNameMap()[json['layout']];
    if (id is! String || title is! String || title.trim().isEmpty) return null;
    if (layout == null) return null;
    final body = json['body'];
    final imageUrl = json['image_url'];
    final buttons = json['buttons'];
    final events = json['trigger_events'];
    final endsAt = json['ends_at'];
    final maxImpressions = json['max_impressions'];
    final minInterval = json['min_interval_seconds'];
    return InAppMessage(
      id: id,
      layout: layout,
      title: title,
      body: body is String ? body : '',
      imageUrl: imageUrl is String && imageUrl.isNotEmpty ? imageUrl : null,
      buttons: [
        if (buttons is List)
          for (final b in buttons) ?_parseButton(b),
      ],
      triggerEvents: events is List
          ? events.whereType<String>().toList()
          : const ['app_open'],
      endsAt: endsAt is String ? DateTime.tryParse(endsAt) : null,
      maxImpressions: maxImpressions is int && maxImpressions > 0
          ? maxImpressions
          : null,
      minInterval: minInterval is num && minInterval.isFinite && minInterval > 0
          // Clamped below the largest int: round() throws on an infinite
          // product.
          ? Duration(microseconds: (minInterval * 1e6).clamp(0, 9e18).round())
          : null,
      stopAfterClick: json['stop_after_click'] == true,
    );
  }

  static InAppMessageButton? _parseButton(Object? json) {
    if (json is! Map) return null;
    final text = json['text'];
    final url = json['url'];
    if (text is! String || text.trim().isEmpty) return null;
    return switch (json['action']) {
      'dismiss' => InAppMessageButton(text: text),
      'url' when url is String && url.trim().isNotEmpty => InAppMessageButton(
        text: text,
        url: url,
      ),
      _ => null,
    };
  }

  /// The campaign id.
  final String id;

  /// Banner, modal or card.
  final InAppMessageLayout layout;

  /// The headline. Screen readers announce it when the message appears.
  final String title;

  /// The text under the title; may be empty.
  final String body;

  /// An image shown with the message, or null. If it fails to load the
  /// message is shown without it.
  final String? imageUrl;

  /// Up to two buttons, in order.
  final List<InAppMessageButton> buttons;

  /// The app events that may show this message.
  final List<String> triggerEvents;

  /// When the campaign ends, or null if it runs until switched off.
  final DateTime? endsAt;

  /// How many times one user may see it, or null for no limit.
  final int? maxImpressions;

  /// The least time between two impressions, or null for none.
  final Duration? minInterval;

  /// Whether it stops showing once a url button of it was tapped.
  final bool stopAfterClick;
}
