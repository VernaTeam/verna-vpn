import 'package:flutter_test/flutter_test.dart';
import 'package:verna_vpn/features/tunnel/data/channel_promo_store.dart';

void main() {
  final now = DateTime(2026, 12, 18, 12);

  bool due({bool joined = false, int shown = 0, DateTime? last}) =>
      ChannelPromoStore.isDue(joined: joined, shown: shown, last: last, now: now);

  test('first launch shows it', () {
    expect(due(), isTrue);
  });

  test('waits three days between shows', () {
    expect(due(shown: 1, last: now.subtract(const Duration(days: 2))), isFalse);
    expect(due(shown: 1, last: now.subtract(const Duration(days: 3))), isTrue);
  });

  test('stops after five shows', () {
    final old = now.subtract(const Duration(days: 30));
    expect(due(shown: 4, last: old), isTrue);
    expect(due(shown: 5, last: old), isFalse);
  });

  test('never again after joining', () {
    expect(due(joined: true), isFalse);
  });

  test('a clock set backwards does not trigger it', () {
    expect(due(shown: 1, last: now.add(const Duration(days: 10))), isFalse);
  });
}
