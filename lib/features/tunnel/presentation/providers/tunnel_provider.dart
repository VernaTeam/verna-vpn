import 'dart:async';

import '../../../settings/data/app_preferences.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../configs/data/config_repository.dart';
import '../../../configs/domain/vpn_config.dart';
import '../../../configs/presentation/providers/configs_provider.dart';
import '../../../configs/presentation/providers/local_test_provider.dart';
import '../../data/candidate_selector.dart';
import '../../data/preferred_country_store.dart';
import '../../data/tunnel_service.dart';
import '../../data/network_status.dart';
import '../../../reports/data/report_queue.dart';
import '../../../telemetry/data/telemetry_sink.dart';
import '../../../subscriptions/presentation/builtin_subscriptions_provider.dart';
import '../../../subscriptions/presentation/source_switches_provider.dart';
import '../../../subscriptions/presentation/user_subscriptions_provider.dart';
import '../../domain/local_test.dart';
import '../../domain/tunnel_snapshot.dart';

final tunnelServiceProvider = Provider<TunnelService>((ref) {
  final service = TunnelService();
  // How the next tunnel is routed, kept current from Settings. Read at each
  // tunnel start, so a change takes effect on the next connect.
  ref.listen<AsyncValue<AppPreferences>>(appPreferencesProvider, (_, next) {
    final prefs = next.valueOrNull;
    if (prefs == null) return;
    service.bypassApps = prefs.bypassApps;
    service.lanDirect = prefs.lanDirect;
  }, fireImmediately: true);
  // A real connection is the strongest evidence the app has about a server,
  // so its outcome is reported like the list's own test (see ReportSink).
  service.onTunnelResult = (config, stage, outcome, ms, asn, failStage) =>
      ref.read(reportSinkProvider).submit(
            results: [(config: config, outcome: outcome, ms: ms)],
            stage: stage,
            asn: asn,
            failStage: failStage,
          );
  // What the connection was like, for the telemetry tables. The service
  // reports facts; the sink knows the transport, the SIM, the country and
  // whether the user agreed to any of it being sent.
  final telemetry = ref.read(telemetrySinkProvider);
  service.onTunnelUp = (facts) => unawaited(telemetry.tunnelUp(facts));
  service.onTunnelDown = (cause) => unawaited(telemetry.tunnelDown(cause));
  service.onTunnelStoppedOutside =
      (cause) => unawaited(telemetry.tunnelStoppedOutside(cause));
  service.onConnectFailed =
      (facts) => unawaited(telemetry.connectFailed(facts));
  ref.onDispose(() {
    service.onTunnelUp = null;
    service.onTunnelDown = null;
    service.onTunnelStoppedOutside = null;
    service.onConnectFailed = null;
  });
  ref.onDispose(service.dispose);
  return service;
});

/// Exit countries that currently have configs verified through a real tunnel,
/// most-populated first.
///
/// autoDispose so reopening the picker asks again: the counts describe a moving
/// window, and a list cached from an hour ago would offer countries that no
/// longer have anything alive behind them.
final verifiedCountriesProvider =
    FutureProvider.autoDispose<List<VerifiedCountry>>((ref) {
  return ref.read(repositoryProvider).getVerifiedCountries();
});

/// Every server the API has in one country, for the country detail screen.
///
/// The screen used to filter the app's own pool, which holds a couple of
/// hundred rows spread across every country. So a row promising "73 verified
/// servers" -- a number that comes from the server -- opened onto four,
/// because four was all of that country the pool happened to be carrying.
/// the owner, 2026-10-13, on Serbia: 73 on the row, 4 inside, none working.
///
/// Fetching the country directly makes the promise true, and it is the same
/// call the connect path makes.
///
/// autoDispose because it is a screen's worth of data, and families keep one
/// entry per country otherwise.
final countryConfigsProvider =
    FutureProvider.autoDispose.family<List<VpnConfig>, String>(
  (ref, code) async {
    final page = await ref.read(repositoryProvider).getVerifiedConfigs(
          country: code,
          maxAgeHours: 24,
          limit: 200,
        );
    final allowed = ref.watch(sourceFilterProvider);
    return [
      for (final c in page.configs)
        if (allowed(c)) c,
    ];
  },
);

/// The country the user asked to exit from, or null for "anywhere".
///
/// A preference, not a filter: a connection in the wrong country still beats
/// no connection, so the selector falls back rather than returning nothing.
final preferredCountryProvider = StateProvider<String?>((_) => null);

/// The server the user picked by hand, or null for automatic.
///
/// Kept beside the snapshot rather than inside it because it outlives a
/// connection: the home screen has to name the chosen server while preparing,
/// while connected, and after a failure. Without it the card read "Automatic"
/// however deliberately a row had been tapped.
final chosenServerProvider = StateProvider<VpnConfig?>((_) => null);

final tunnelSnapshotProvider =
    NotifierProvider<TunnelController, TunnelSnapshot>(TunnelController.new);

class TunnelController extends Notifier<TunnelSnapshot> {
  /// Done once a tunnel left running by an earlier run has been adopted or
  /// ruled out. A connect started before that could tear the live one down.
  Future<void> restored = Future<void>.value();

  static const int _poolSize = 200;

  /// How many of the fetched pool are swept for a TCP answer.
  ///
  /// Deliberately far more than the tunnel will ever get through. The sweep
  /// runs every check in parallel, so a hundred extra candidates cost the
  /// same wall clock as forty -- one timeout -- and buy the only thing that
  /// matters on a blocked network: more servers that actually answer.
  ///
  /// It was 40, and 2026-10-06 showed what that cost. Of 232 failures from 46
  /// installs, 75 were "nothing reachable" reported after **five seconds with
  /// zero candidates tried**: the sweep had looked at forty servers, found
  /// none of them answering from Iran, and given up while a hundred and sixty
  /// fetched ones were never touched. It is also why the app so often worked
  /// on the second try -- by then the device's own test had found a few live
  /// servers, and those go to the front of this list.
  static const int _attempts = 140;

  @override
  TunnelSnapshot build() {
    final service = ref.watch(tunnelServiceProvider);
    final telemetry = ref.read(telemetrySinkProvider);
    final sub = service.updates.listen((snapshot) {
      state = snapshot;
      // Byte totals and the peak rate for the open session, from the same
      // once-a-second stream the speed card reads.
      telemetry.observe(snapshot);
    });
    ref.onDispose(sub.cancel);
    // A restored tunnel that stopped carrying traffic is replaced the way it
    // was made: the hand-picked server again, or a fresh automatic search.
    service.onRestoredTunnelDead =
        (saved) => saved.userChose ? connectTo(saved.config) : connect();
    ref.onDispose(() => service.onRestoredTunnelDead = null);
    // The tunnel can already be up from a previous run of this screen -- or of
    // this process. Ask, rather than assuming a fresh start means disconnected.
    restored = Future.microtask(() async {
      // The country the user picked last time, before anything tries to
      // connect: a restored preference that arrives after the first connect
      // would be a preference the app ignored once and then obeyed.
      final saved = await PreferredCountryStore.load();
      if (saved != null && ref.read(preferredCountryProvider) == null) {
        ref.read(preferredCountryProvider.notifier).state = saved;
      }
      await service.restore();
      // Reports queued in an earlier session go out now if no tunnel is
      // up -- on the phone's own network (see ReportSink.flush).
      await ref.read(reportSinkProvider).flush();
      // A session the last run never got to finish -- Android killed the app
      // while the tunnel was up -- is closed and sent now. Without this the
      // data would only ever contain sessions that ended tidily.
      final telemetry = ref.read(telemetrySinkProvider);
      await telemetry.recoverAbandoned();
      await telemetry.flush();
    });
    return service.snapshot;
  }

  /// Windows to ask the server for, freshest first.
  ///
  /// A config verified in the last two hours is far likelier to still work than
  /// one verified yesterday, but the two-hour list is short. So try the tight
  /// window first and widen only if it comes back too thin to bother trying.
  static const List<int> _freshnessWindows = [2, 6, 24];

  /// Below this, a window is not worth connecting with -- widen instead.
  ///
  /// It is a floor for "did this window return anything at all", **not** a
  /// target. Treating it as a target is what made picking a country so much
  /// worse than automatic: see [_fetchCandidates].
  static const int _minUsable = 8;

  /// Enough candidates that widening the window further buys nothing.
  ///
  /// The connect only ever tries [_attempts] of them, so collecting past that
  /// is a round trip spent on rows that will not be reached.
  static const int _enoughCandidates = _attempts;

  /// Fetch a pool, narrow it to what is worth trying, and hand it to the
  /// tunnel.
  Future<void> connect() async {
    // The automatic path, so it clears any earlier hand-picked server rather
    // than silently keeping it. The home screen's button and "Try again" go
    // through [retry], which only comes here when nothing was picked.
    ref.read(chosenServerProvider.notifier).state = null;
    final service = ref.read(tunnelServiceProvider);
    final repository = ref.read(repositoryProvider);
    final country = ref.read(preferredCountryProvider);

    state = state.copyWith(phase: TunnelPhase.preparing);

    // Before the server list is fetched: offline, that fetch is what took
    // two minutes, working through retries and eight Cloudflare edges to
    // reach an API over a network that was not there.
    if (!await NetworkStatus.hasInternet()) {
      state = state.copyWith(
        phase: TunnelPhase.failed,
        failure: TunnelFailure.noInternet,
      );
      return;
    }

    try {
      // Whatever this device has already proved goes first.
      //
      // Without this the connect button threw away the answer the app had
      // just spent thirty seconds measuring: the list showed thirteen servers
      // confirmed working from this phone, Connect started a fresh search of
      // its own, and reported "none of the 21 servers responded". Two
      // measurements of the same pool minutes apart, and the app believed the
      // one that had not been taken yet.
      // The user's own subscriptions go first: someone who added a link of
      // their own wants it used. And they do not depend on Verna's API -- if
      // the pool cannot be fetched, the user's servers are still worth trying
      // rather than reporting that the list is unreachable.
      final mine = _userCandidates(country);
      final proven = _provenCandidates(country);
      // The verified list is not filtered by source on the server; whatever
      // the user switched off stays off here too. With the main pool off,
      // the lists that are on stand in for it.
      final allowed = ref.read(sourceFilterProvider);
      final poolOn = ref.read(sourceSwitchesProvider).poolOn;
      List<VpnConfig> fromLists(String? code) => poolOn
          ? const []
          : [
              for (final c in ref.read(builtInConfigsProvider))
                if (code == null || code.isEmpty || c.countryCode == code) c,
            ];
      List<VpnConfig> configs;
      try {
        configs = await _fetchCandidates(repository, country);
      } catch (_) {
        if (mine.isEmpty && fromLists(country).isEmpty) rethrow;
        configs = const [];
      }
      final searched = const CandidateSelector().select(
        [
          for (final c in configs)
            if (allowed(c)) c,
          ...fromLists(country),
        ],
        limit: _attempts,
        preferredCountry: country,
      );

      // The searched list still follows, because a proven server can have
      // died since it was measured and the fallback is what makes that
      // survivable.
      final seen = <String>{};
      final candidates = [
        for (final config in [...mine, ...proven, ...searched])
          if (seen.add(config.id)) config,
      ];

      // And behind all of them, when a country was asked for: everywhere
      // else.
      //
      // A chosen country used to be the end of the list. If none of its
      // servers carried traffic the connect failed, while hundreds of working
      // ones sat in other countries -- the same cliff a hand-picked server
      // had before 1.0.6, one level up. the owner asked for this on 2026-10-13
      // after Japan failed, with one condition: say so.
      //
      // Every server in the asked-for country is tried first, all of them, so
      // the preference is honoured rather than approximated. These only come
      // after that is exhausted, and the app says which country it ended up
      // in; it does not pretend the request was met.
      if (country != null && country.isNotEmpty) {
        try {
          final elsewhere = const CandidateSelector().select(
            [
              for (final c in await _fetchCandidates(repository, null))
                if (allowed(c)) c,
              ...fromLists(null),
            ],
            limit: _attempts,
          );
          for (final config in elsewhere) {
            if (seen.add(config.id)) candidates.add(config);
          }
        } catch (_) {
          // The country's own servers are still worth trying without it.
        }
      }
      // The country goes to the service too, not just into the candidate
      // list: the service consults its own memory of what worked on this
      // network first, and that memory has no idea what the user just asked
      // for unless it is told.
      final candidateIds = {for (final c in candidates) c.id};
      await service.connect(
        candidates,
        preferredCountry: country,
        allowRemembered: (c) => candidateIds.contains(c.id) || allowed(c),
      );
      unawaited(ref.read(reportSinkProvider).flush());
    } catch (e) {
      state = state.copyWith(
        phase: TunnelPhase.failed,
        failure: TunnelFailure.fetchFailed,
      );
    }
  }

  /// The user's own servers: those this device found working, fastest
  /// first, then those not tested yet. Tested and broken ones are left out.
  List<VpnConfig> _userCandidates(String? country) {
    final mine = ref.read(userConfigsProvider);
    if (mine.isEmpty) return const [];
    final results = ref.read(localTestResultsProvider);
    final working = <({VpnConfig config, int ms})>[];
    final untested = <VpnConfig>[];
    for (final config in mine) {
      if (country != null &&
          country.isNotEmpty &&
          config.countryCode != country) {
        continue;
      }
      final result = results[config.id];
      if (result == null) {
        untested.add(config);
      } else if (result.works) {
        working.add((config: config, ms: result.milliseconds ?? 1 << 30));
      }
    }
    working.sort((a, b) => a.ms.compareTo(b.ms));
    return [
      for (final entry in working) entry.config,
      ...untested,
    ].take(_attempts).toList();
  }

  /// Configs this device measured as working, fastest first.
  ///
  /// Read from the local test results rather than re-measured: they were taken
  /// on this phone, on this network, which is a stronger claim than anything
  /// the server can make about the same config.
  List<VpnConfig> _provenCandidates(String? country) {
    final results = ref.read(localTestResultsProvider);
    if (results.isEmpty) return const [];

    // Everything this phone has measured, not just the pool. A server proven
    // inside a country's own screen is not a pool row, so it used to be
    // invisible here: the country's row showed its ping and the connect went
    // somewhere else entirely, which is exactly what the owner saw with Armenia
    // on 2026-10-13. The pool still provides the configs tested before this
    // map existed.
    final pool = <String, VpnConfig>{
      for (final config in ref.read(vernaTextConfigsProvider)) config.id: config,
      ...ref.read(localTestResultsProvider.notifier).configById,
    }.values;
    final working = <({VpnConfig config, int ms})>[];
    final allowed = ref.read(sourceFilterProvider);
    for (final config in pool) {
      if (!allowed(config)) continue;
      final result = results[config.id];
      if (result == null || !result.works) continue;
      if (country != null &&
          country.isNotEmpty &&
          config.countryCode != country) {
        continue;
      }
      working.add((config: config, ms: result.milliseconds ?? 1 << 30));
    }
    working.sort((a, b) {
      // Measured dropping concurrent flows: after the rest, however fast.
      final weak = a.config.weakUnderLoad == b.config.weakUnderLoad
          ? 0
          : a.config.weakUnderLoad
              ? 1
              : -1;
      return weak != 0 ? weak : a.ms.compareTo(b.ms);
    });
    return [for (final entry in working.take(_attempts)) entry.config];
  }

  /// Prefers server-verified configs, widening the freshness window until the
  /// list is worth using, and falls back to the raw inventory only if the
  /// verified endpoint has nothing at all.
  ///
  /// The fallback matters: the verification data comes from the bot's intake
  /// pipeline, so a quiet period upstream can leave the recent windows empty.
  /// A blind list is a much worse experience, but it is better than refusing
  /// to connect.
  Future<List<VpnConfig>> _fetchCandidates(
    ConfigRepository repository,
    String? country,
  ) async {
    // Freshest first, then topped up from wider windows -- not "the first
    // window that clears a low bar".
    //
    // It used to return as soon as a window produced [_minUsable] rows, which
    // is eight. With no country that never mattered: the two-hour window
    // comes back full. With a country it was most of the inventory thrown
    // away. Measured 2026-10-13, Japan: the two-hour window held **24**
    // configs and the six-hour window **199**, so the loop stopped at 24 and
    // the connect ran with sixteen candidates after deduplication, against
    // the hundred and forty automatic mode gets. That is the bulk of why
    // choosing a country succeeded 17.6% of the time against automatic's 37%
    // -- not the choice, the starvation behind it.
    //
    // Merging keeps what the windows were for. A config verified in the last
    // two hours is likelier to still work, so it stays at the front; the
    // older ones follow as depth rather than replacing it.
    final merged = <VpnConfig>[];
    final seen = <String>{};
    for (final hours in _freshnessWindows) {
      final page = await repository.getVerifiedConfigs(
        country: country,
        maxAgeHours: hours,
        limit: _poolSize,
      );
      for (final config in page.configs) {
        if (seen.add(config.id)) merged.add(config);
      }
      // One request is still the common case: with no country the first
      // window already answers with more than this.
      if (merged.length >= _enoughCandidates) return merged;
    }
    if (merged.length >= _minUsable) return merged;

    // Every window was thin -- a quiet period upstream, or a country with
    // very few servers. An unverified list is a worse experience than a
    // verified one, and a better one than refusing to connect.
    final page = await repository.getTextConfigs(limit: _poolSize);
    for (final config in page.configs) {
      if (seen.add(config.id)) merged.add(config);
    }
    return merged;
  }

  /// Connect to one config the user picked from the list.
  ///
  /// The chosen server is tried first, alone, and verified the same way as
  /// any other -- but it is no longer the only thing tried.
  ///
  /// It used to be. This passed a list of one, so a pick that did not carry
  /// traffic ended the connect there: measured over four days on 1.0.5,
  /// hand-picked attempts succeeded 8.9% of the time against automatic's 37%,
  /// and the gap was mostly this cliff. The user was shown a failure while a
  /// hundred untried servers sat behind it. Honouring a choice means trying it
  /// first, not refusing to try anything else when it dies -- free servers die
  /// between the moment a row is drawn and the moment it is tapped.
  ///
  /// The rest of the list follows in the normal order, and the service marks
  /// the attempt as widened so the fallback's effect can be measured rather
  /// than assumed.
  Future<void> connectTo(VpnConfig config) async {
    ref.read(chosenServerProvider.notifier).state = config;
    state = state.copyWith(phase: TunnelPhase.preparing);
    final service = ref.read(tunnelServiceProvider);

    // Built the same way [connect] builds its list, so what follows the pick
    // is the same quality of candidate -- just without the fetch, which would
    // put a network round trip between the tap and the server the user asked
    // for.
    final country = ref.read(preferredCountryProvider);
    final seen = <String>{config.id};
    final rest = [
      for (final c in [..._userCandidates(country), ..._provenCandidates(country)])
        if (seen.add(c.id)) c,
    ];
    await service.connect([config, ...rest], userChose: true);
    unawaited(ref.read(reportSinkProvider).flush());

    // A server picked from the list because it tested green, and then carried
    // nothing, must not stay green. Measured on a J7 on 2026-09-13: rows
    // tested minutes earlier failed when chosen -- one had stopped accepting
    // connections, one was too slow to answer in time, and a family of
    // Trojan-REALITY servers passed the probe but carried nothing in the
    // tunnel -- and the list went on inviting a second tap at each of them.
    // Only a failure that is the server's: no internet or a refused VPN
    // permission says nothing about it.
    final after = service.snapshot;
    if (after.phase == TunnelPhase.failed &&
        after.failure == TunnelFailure.noneAnswered) {
      ref
          .read(localTestResultsProvider.notifier)
          .record(config.id, const LocalTest.noTraffic());
    }
  }

  /// Tries again the way the last attempt was made.
  ///
  /// "Try again" and the connect button both called [connect], which clears
  /// the hand-picked server first: a user whose chosen server failed pressed
  /// Try again and got an automatic search instead of a second attempt at the
  /// server they had chosen. The card under the button names the server that
  /// will be used, so the button now uses that one.
  Future<void> retry() {
    final chosen = ref.read(chosenServerProvider);
    return chosen != null ? connectTo(chosen) : connect();
  }

  Future<void> disconnect() async {
    await ref.read(tunnelServiceProvider).disconnect();
    // Reports gathered while connected waited for this.
    unawaited(ref.read(reportSinkProvider).flush());
  }
}
