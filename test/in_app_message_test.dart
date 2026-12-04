import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_in_app_messaging/supabase_in_app_messaging.dart';

/// One element of what `iam_campaigns_for` returns.
const campaign = <String, Object?>{
  'id': '6f1c2a54-2d0e-4a39-9a51-8f0b1d6e7c10',
  'layout': 'card',
  'title': 'Summer sale',
  'body': 'Everything 20% off this week.',
  'image_url': 'https://example.com/sale.png',
  'buttons': [
    {'text': 'Shop now', 'action': 'url', 'url': 'myapp://store'},
    {'text': 'Not now', 'action': 'dismiss'},
  ],
  'trigger_events': ['app_open', 'purchase_done'],
  'ends_at': '2026-12-31T23:59:59+00:00',
  'max_impressions': 3,
  'min_interval_seconds': 86400.5,
  'stop_after_click': true,
};

void main() {
  test('parses a campaign', () {
    final message = InAppMessage.tryParse(campaign)!;
    expect(message.id, '6f1c2a54-2d0e-4a39-9a51-8f0b1d6e7c10');
    expect(message.layout, InAppMessageLayout.card);
    expect(message.title, 'Summer sale');
    expect(message.body, 'Everything 20% off this week.');
    expect(message.imageUrl, 'https://example.com/sale.png');
    expect(message.buttons.map((b) => (b.text, b.url)), [
      ('Shop now', 'myapp://store'),
      ('Not now', null),
    ]);
    expect(message.triggerEvents, ['app_open', 'purchase_done']);
    expect(message.endsAt, DateTime.utc(2026, 12, 31, 23, 59, 59));
    expect(message.maxImpressions, 3);
    expect(message.minInterval, const Duration(days: 1, milliseconds: 500));
    expect(message.stopAfterClick, isTrue);
  });

  test('fills in what may be null or missing', () {
    final message = InAppMessage.tryParse({
      ...campaign,
      'body': null,
      'image_url': null,
      'buttons': null,
      'trigger_events': null,
      'ends_at': null,
      'max_impressions': null,
      'min_interval_seconds': null,
      'stop_after_click': null,
    })!;
    expect(message.body, '');
    expect(message.imageUrl, isNull);
    expect(message.buttons, isEmpty);
    expect(message.triggerEvents, ['app_open']);
    expect(message.endsAt, isNull);
    expect(message.maxImpressions, isNull);
    expect(message.minInterval, isNull);
    expect(message.stopAfterClick, isFalse);
  });

  test('reads a cap it cannot use as no cap', () {
    for (final (max, interval) in [
      (0, 0),
      (-1, -1),
      ('3', '60'),
      (2.5, double.infinity),
    ]) {
      final message = InAppMessage.tryParse({
        ...campaign,
        'max_impressions': max,
        'min_interval_seconds': interval,
        'stop_after_click': 'true',
      })!;
      expect(message.maxImpressions, isNull, reason: '$max');
      expect(message.minInterval, isNull, reason: '$interval');
      expect(message.stopAfterClick, isFalse);
    }
  });

  test('reads a min_interval_seconds too long for a Duration as the '
      'longest, without throwing', () {
    final message = InAppMessage.tryParse({
      ...campaign,
      'min_interval_seconds': 1e303,
    });
    expect(message?.minInterval, greaterThan(const Duration(days: 1000000)));
  });

  test('leaves out malformed buttons and keeps the rest', () {
    final message = InAppMessage.tryParse({
      ...campaign,
      'buttons': [
        'Shop now',
        null,
        {'action': 'dismiss'},
        {'text': ' ', 'action': 'dismiss'},
        {'text': 'Open', 'action': 'url'},
        {'text': 'Open', 'action': 'url', 'url': ''},
        {'text': 'Share', 'action': 'share'},
        {'text': 7, 'action': 'dismiss'},
        {'text': 'Not now', 'action': 'dismiss'},
      ],
    })!;
    expect(message.buttons.single.text, 'Not now');
  });

  test('returns null for what it cannot show', () {
    for (final json in <Object?>[
      null,
      'campaign',
      [campaign],
      {...campaign, 'layout': 'popup'},
      {...campaign, 'layout': null},
      {...campaign, 'id': null},
      {...campaign, 'id': 42},
      {...campaign, 'title': ''},
      {...campaign, 'title': null},
    ]) {
      expect(InAppMessage.tryParse(json), isNull, reason: '$json');
    }
  });
}
