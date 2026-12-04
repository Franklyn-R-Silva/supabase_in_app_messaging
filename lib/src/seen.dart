// Which campaign a trigger shows, and the caps that decide it. Shared by
// InAppMessaging and FakeInAppMessaging, so the fake shows what the client
// would; not exported.

import 'in_app_message.dart';

/// What one user was shown of one campaign on this device, for its caps.
class Seen {
  /// [impressions] so far, the [last] one at, and whether [clicked].
  Seen(this.impressions, this.last, this.clicked);

  /// Reads what [toJson] wrote; null when [json] is not that.
  static Seen? fromJson(Object? json) => switch (json) {
    {
      'impressions': final int impressions,
      'last': final int last,
      'clicked': final bool clicked,
    } =>
      Seen(impressions, DateTime.fromMillisecondsSinceEpoch(last), clicked),
    _ => null,
  };

  /// How many times it was shown.
  final int impressions;

  /// When the last impression was.
  final DateTime last;

  /// Whether a url button was tapped.
  bool clicked;

  /// For the device's store.
  Map<String, Object?> toJson() => {
    'impressions': impressions,
    'last': last.millisecondsSinceEpoch,
    'clicked': clicked,
  };

  /// Whether [message] has reached its cap. A clock set back counts as time
  /// passed, so it cannot hide a message until the clock catches up.
  bool caps(InAppMessage message, DateTime now) {
    final max = message.maxImpressions;
    final interval = message.minInterval;
    return (max != null && impressions >= max) ||
        (interval != null && now.difference(last).abs() < interval) ||
        (message.stopAfterClick && clicked);
  }
}

/// The first of [messages], in their order, that [event] shows at [now]: one
/// for [event], not past its end, under its caps in [seen], and not refused
/// by [shouldShow].
InAppMessage? firstToShow(
  List<InAppMessage> messages,
  String event,
  DateTime now,
  Map<String, Seen> seen,
  bool Function(InAppMessage message)? shouldShow,
) => messages
    .where(
      (m) =>
          m.triggerEvents.contains(event) &&
          (m.endsAt?.isAfter(now) ?? true) &&
          !(seen[m.id]?.caps(m, now) ?? false) &&
          (shouldShow?.call(m) ?? true),
    )
    .firstOrNull;

/// Counts an event of [kind] (impression, click or dismiss) for
/// [campaignId] in [seen] at [now]. Returns whether [seen] changed: a
/// dismissal counts toward no cap.
bool countSeen(
  Map<String, Seen> seen,
  String campaignId,
  String kind,
  DateTime now,
) {
  final before = seen[campaignId];
  switch (kind) {
    case 'impression':
      seen[campaignId] = Seen(
        (before?.impressions ?? 0) + 1,
        now,
        before?.clicked ?? false,
      );
      return true;
    case 'click' when before != null:
      before.clicked = true;
      return true;
  }
  return false;
}
