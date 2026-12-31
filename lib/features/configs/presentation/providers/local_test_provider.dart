import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../diagnostics/data/app_log.dart';
import '../../../reports/data/measurement_report.dart';
import '../../../reports/data/report_queue.dart';
import '../../../tunnel/data/network_status.dart';
import '../../../tunnel/domain/local_test.dart';
import '../../../tunnel/presentation/providers/tunnel_provider.dart';
import '../../domain/vpn_config.dart';
import 'configs_provider.dart';

/// Results of testing list entries from this device, keyed by config id.
///
/// Kept separate from the configs themselves: the config is what the server
/// said, this is what the phone found, and merging them would lose track of
/// which claim came from where.
final localTestResultsProvider =
    NotifierProvider<LocalTestController, Map<String, LocalTest>>(
        LocalTestController.new);

final localTestProgressProvider =
    NotifierProvider<LocalTestProgressController, LocalTestProgress>(
        LocalTestProgressController.new);

class LocalTestProgressController extends Notifier<LocalTestProgress> {
  @override
  LocalTestProgress build() => const LocalTestProgress();

  void set(LocalTestProgress next) => state = next;
}

class LocalTestController extends Notifier<Map<String, LocalTest>> {
  /// Upper bound on one run.
  ///
  /// Was 48, from when each batch of eight meant its own core start. sing-box
  /// measures a whole group in parallel -- 13 outbounds took 1.4s on the
  /// Galaxy J7 -- so the cap now only exists to bound a pathologically large
  /// inventory. It matters because every row the run does not reach shows
  /// "Not tested" beside rows that have a ping, which reads as a broken test:
  /// with 260 rows in the list, 212 of them said exactly that.
  static const int _limit = 400;

  /// Which country each tested config belongs to.
  ///
  /// Results are keyed by config id, and the country used to be looked up in
  /// the app's own pool. That broke the moment a country's detail screen
  /// started fetching its own servers (2026-10-13): those configs are not in
  /// the pool, so the countries list could not see their results. France
  /// showed no ping outside and two inside -- the owner spotted it immediately.
  ///
  /// Keeping the country beside the result makes the two screens agree
  /// whatever path measured the row.
  final Map<String, String> _countryOf = {};

  /// Country code per tested config id, for anything aggregating results.
  /// Read, never mutated, by whoever needs it.
  Map<String, String> get countryById => Map.unmodifiable(_countryOf);

  /// The configs this run measured, by id.
  ///
  /// A result is keyed by id, and until now anything wanting the config
  /// itself looked it up in the app's pool. A country's detail screen fetches
  /// its own servers, so a row proven *there* was not in the pool and could
  /// not be found -- which meant the connect never promoted it.
  ///
  /// the owner, 2026-10-13: Armenia showed a ping under 200 ms, connecting went
  /// to Canada, and only a manual test inside the country made it work. The
  /// number on the row came from a server the connect could not see.
  final Map<String, VpnConfig> _testedConfigs = {};

  /// Every config this phone has measured, by id, whatever screen measured
  /// it. The pool is no longer the limit of what can be promoted.
  Map<String, VpnConfig> get configById => Map.unmodifiable(_testedConfigs);

  @override
  Map<String, LocalTest> build() => const {};

  Future<void> run(List<VpnConfig> configs) async {
    final service = ref.read(tunnelServiceProvider);
    final progress = ref.read(localTestProgressProvider.notifier);
    // Only what the tunnel could actually carry. An MTProto proxy is handed to
    // Telegram, never run here, so testing one would mark it broken and the
    // filtered view below would then hide the very rows the Telegram filter
    // exists to show.
    final subject = configs
        .where((c) => tunnelableTypes.contains(c.type))
        .take(_limit)
        .toList();
    if (subject.isEmpty) return;
    AppLog.instance
        .info('Test run requested', detail: '${subject.length} rows');
    for (final config in subject) {
      if (config.countryCode.isNotEmpty) {
        _countryOf[config.id] = config.countryCode;
      }
      _testedConfigs[config.id] = config;
    }

    // Asked before the run: testCandidates refuses while this app's tunnel is
    // up, so any VPN now is another app's, and every probe goes through it.
    // Found on an A54 with HyperTunnel connected (2026-09-14): the results
    // are still shown, but they describe that VPN's path, not this network.
    final foreignVpn = await NetworkStatus.vpnActive() == true &&
        // ...and it is not the VPN network this app's own core left behind a
        // moment ago, which Android reports for several seconds after a
        // teardown.
        !service.justStopped;

    progress.set(LocalTestProgress(running: true, total: subject.length));
    final results = await service.testCandidates(
      subject,
      onProgress: (done, total, working) => progress.set(
        LocalTestProgress(
            running: true, done: done, total: total, working: working),
      ),
      // Published as each batch lands so the list reorders while the run is
      // still going. Waiting for the end meant staring at a stale order for
      // minutes and then watching it jump.
      onBatch: (partial) => state = {...state, ...partial},
    );

    // Merge rather than replace: a row tested in an earlier run keeps its
    // result until it is tested again.
    state = {...state, ...results};

    // Shared as reports when the user allows it (see ReportSink): which of
    // Verna's servers answered from this phone, on this network.
    if (foreignVpn) {
      AppLog.instance.info('Reports skipped',
          detail: 'another VPN was up; results describe its path');
    } else {
      unawaited(ref.read(reportSinkProvider).submit(
        results: [
          for (final config in subject)
            if (results[config.id] case final LocalTest test)
              (
                config: config,
                outcome: test.works
                    ? ReportOutcome.alive
                    : test.reachable
                        ? ReportOutcome.noTraffic
                        : ReportOutcome.unreachable,
                ms: test.milliseconds,
              ),
        ],
        stage: ReportStage.probe,
        asn: service.lastAsn,
      ));
    }
    progress.set(LocalTestProgress(
      done: subject.length,
      total: subject.length,
      working: results.values.where((r) => r.works).length,
    ));
  }

  /// Replaces one row's result with what a real connection just found.
  ///
  /// A connection is a stronger test than the list's probe, and a newer one.
  void record(String id, LocalTest result) => state = {...state, id: result};

  void clear() {
    state = const {};
    _countryOf.clear();
    _testedConfigs.clear();
    ref.read(localTestProgressProvider.notifier).set(const LocalTestProgress());
  }
}

/// The list as the user should see it once the phone has had its say.
///
/// Three rules, in order:
///   - anything this device tested and found broken is dropped. Showing a row
///     with a 24ms badge that cannot pass a byte is worse than showing nothing,
///     and the whole point of testing here was to stop doing that.
///   - what works is sorted by the latency measured here, fastest first.
///   - rows the run never reached keep their place underneath. They are
///     unknown, not condemned.
final visibleConfigsProvider = Provider<List<VpnConfig>>((ref) {
  final configs = ref.watch(filteredConfigsProvider);
  // Re-sorted as each batch lands, which moves rows under a finger. The list
  // screen guards taps against that (see ConfigCard.tapGuard) rather than
  // freezing the order: frozen, a first run after launch kept the servers
  // that had just failed at the top for minutes, and the working ones
  // scattered below them.
  final results = ref.watch(localTestResultsProvider);
  if (results.isEmpty) return configs;

  // Two groups, each ordered the same way: the user's own subscriptions
  // first, then Verna's pool. Sorting them together would scatter a user's
  // servers through a list of hundreds and hide the ones they added on purpose.
  final mineWorking = <VpnConfig>[];
  final mineUntested = <VpnConfig>[];
  final working = <VpnConfig>[];
  final untested = <VpnConfig>[];
  for (final config in configs) {
    final mine = config.isFromUserSubscription;
    // Handoff rows are never tested and never hidden: whether Telegram can use
    // a proxy is Telegram's business, and this device cannot find out.
    if (handoffTypes.contains(config.type)) {
      (mine ? mineUntested : untested).add(config);
      continue;
    }
    final result = results[config.id];
    if (result == null) {
      (mine ? mineUntested : untested).add(config);
    } else if (result.works) {
      (mine ? mineWorking : working).add(config);
    }
    // Tested and broken: deliberately dropped.
  }

  int byLatency(VpnConfig a, VpnConfig b) {
    // Servers that drop concurrent flows sort after the rest, whatever
    // their single-request latency says.
    if (a.weakUnderLoad != b.weakUnderLoad) return a.weakUnderLoad ? 1 : -1;
    final left = results[a.id]?.milliseconds ?? 1 << 30;
    final right = results[b.id]?.milliseconds ?? 1 << 30;
    return left.compareTo(right);
  }

  mineWorking.sort(byLatency);
  working.sort(byLatency);

  return [...mineWorking, ...mineUntested, ...working, ...untested];
});
