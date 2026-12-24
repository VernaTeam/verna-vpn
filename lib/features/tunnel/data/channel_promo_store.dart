import 'package:shared_preferences/shared_preferences.dart';

/// When to offer the Telegram channel in a popup at launch.
///
/// Opened several times a day, a VPN app that greets every launch with the
/// same popup wears people out, and the app cannot tell who already joined.
/// So: on the first launch, then at most once every [gap], at most [maxShows]
/// times in all, and never again once "Join" has been tapped.
class ChannelPromoStore {
  const ChannelPromoStore._();

  static const String _joinedKey = 'channel_promo_joined_v2';
  static const String _countKey = 'channel_promo_count_v2';
  static const String _lastKey = 'channel_promo_last_ms_v2';

  static const Duration gap = Duration(days: 3);
  static const int maxShows = 5;

  /// Pure, so the rule can be tested without a phone.
  static bool isDue({
    required bool joined,
    required int shown,
    required DateTime? last,
    required DateTime now,
  }) {
    if (joined || shown >= maxShows) return false;
    if (last == null) return true;
    final since = now.difference(last);
    // A clock set backwards counts as "not yet", not as "long ago".
    return !since.isNegative && since >= gap;
  }

  static Future<bool> due() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastMs = prefs.getInt(_lastKey);
      return isDue(
        joined: prefs.getBool(_joinedKey) ?? false,
        shown: prefs.getInt(_countKey) ?? 0,
        last: lastMs == null ? null : DateTime.fromMillisecondsSinceEpoch(lastMs),
        now: DateTime.now(),
      );
    } catch (_) {
      return false; // unreadable: stay out of the way
    }
  }

  static Future<void> markShown() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_countKey, (prefs.getInt(_countKey) ?? 0) + 1);
      await prefs.setInt(_lastKey, DateTime.now().millisecondsSinceEpoch);
    } catch (_) {
      // Shown again sooner at worst.
    }
  }

  static Future<void> markJoined() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_joinedKey, true);
    } catch (_) {
      // Offered again in three days at worst.
    }
  }
}
