import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../configs/domain/vpn_config.dart';
import 'builtin_subscriptions_provider.dart';

/// The switches the built-in lists did not cover: Verna's main pool and each
/// of the user's own subscriptions.
///
/// Before these, switching every list off still left the pool's few hundred
/// servers and every personal subscription in the test, which is what a user
/// reported in December 2026: "it tests all of them even with the switch
/// off". The point of a switch is a shorter test.
class SourceSwitches {
  const SourceSwitches({this.poolOn = true, this.userOff = const {}});

  final bool poolOn;

  /// Ids of the user's subscriptions that are switched off.
  final Set<String> userOff;

  SourceSwitches copyWith({bool? poolOn, Set<String>? userOff}) =>
      SourceSwitches(
        poolOn: poolOn ?? this.poolOn,
        userOff: userOff ?? this.userOff,
      );
}

final sourceSwitchesProvider =
    NotifierProvider<SourceSwitchesController, SourceSwitches>(
        SourceSwitchesController.new);

class SourceSwitchesController extends Notifier<SourceSwitches> {
  static const String _poolKey = 'source_pool_on_v1';
  static const String _userOffKey = 'source_user_off_v1';

  @override
  SourceSwitches build() {
    Future.microtask(_load);
    return const SourceSwitches();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      state = SourceSwitches(
        poolOn: prefs.getBool(_poolKey) ?? true,
        userOff: (prefs.getStringList(_userOffKey) ?? const <String>[]).toSet(),
      );
    } catch (_) {
      // Everything on, as before these switches existed.
    }
  }

  Future<void> setPool(bool on) async {
    state = state.copyWith(poolOn: on);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_poolKey, on);
    } catch (_) {}
  }

  Future<void> setUser(String id, bool on) async {
    final next = {...state.userOff};
    on ? next.remove(id) : next.add(id);
    state = state.copyWith(userOff: next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_userOffKey, next.toList());
    } catch (_) {}
  }
}

/// Whether [config] comes from a source that is switched on. Pure, so the
/// rule is testable without a phone.
///
/// A row of the user's own carries its subscription in its id
/// (`sub:<id>:<hash>`); a row of a built-in list carries the list's id; any
/// other row is the main pool's.
bool sourceAllowed(
  VpnConfig config, {
  required bool poolOn,
  required Set<int> listsOff,
  required Set<String> userOff,
}) {
  final id = config.id;
  if (id.startsWith('sub:')) {
    final parts = id.split(':');
    return parts.length < 2 || !userOff.contains(parts[1]);
  }
  final list = config.builtInSubId;
  if (list != null) return !listsOff.contains(list);
  return poolOn;
}

/// [sourceAllowed] with the current switches filled in.
final sourceFilterProvider = Provider<bool Function(VpnConfig)>((ref) {
  final switches = ref.watch(sourceSwitchesProvider);
  final listsOff =
      ref.watch(builtInSubscriptionsProvider.select((s) => s.disabled));
  return (config) => sourceAllowed(
        config,
        poolOn: switches.poolOn,
        listsOff: listsOff,
        userOff: switches.userOff,
      );
});
