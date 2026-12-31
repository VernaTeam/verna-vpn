import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_singbox_client/flutter_singbox_client.dart';
// For re-running the engine's setup, which the public client memoizes: the
// only way to move the core's command port or re-attach to a running core.
// ignore: implementation_imports
import 'package:flutter_singbox_client/src/platform/singbox_platform_interface.dart';
import 'package:path_provider/path_provider.dart';

import '../../configs/domain/vpn_config.dart';
import '../../diagnostics/data/app_log.dart';
import '../../reports/data/measurement_report.dart';
import '../../telemetry/domain/telemetry_records.dart';
import '../../telemetry/domain/tunnel_facts.dart';
import '../domain/local_test.dart';
import '../domain/tunnel_snapshot.dart';
import 'candidate_selector.dart';
import 'active_session_store.dart';
import 'known_good_store.dart';
import 'network_status.dart';
import 'network_watcher.dart';
import 'notification_permission.dart';
import 'outside_stop.dart';
import 'singbox_outbound.dart';

/// Owns the tunnel: picks a config that actually works, brings it up, and
/// reports what it is doing.
///
/// The rule this service exists to enforce: **a tunnel is not working until
/// traffic has been observed leaving through it.** Measured on a Galaxy A54 on
/// 2026-08-20, a config passed a latency probe at 2090ms, the service reported
/// CONNECTED, Android showed the VPN key icon -- and not one byte moved. Every
/// signal short of a completed request through the tunnel can say yes to a
/// tunnel that carries nothing, so every connection here ends with a request.
///
/// Runs on sing-box. The previous core (flutter_v2ray/Xray) was abandoned
/// eighteen months ago, shipped 4 KB-aligned libraries that Google Play
/// rejects, could not run hysteria2, and needed three separate workarounds for
/// its own bugs -- a descriptor race that killed the process, a connection mode
/// that only ever switched one way, and a notification that outlived its
/// service. All three are gone with it: the code below asks the core for its
/// state, its notification, and its latency tests instead of reproducing them.
class TunnelService {
  TunnelService();

  final SingboxClient _client = SingboxClient();
  final StreamController<TunnelSnapshot> _controller =
      StreamController<TunnelSnapshot>.broadcast();
  final AppLog _log = AppLog.instance;

  // Attached in _ensureInitialized, not in the constructor: every member of
  // SingboxClient -- streams included -- reads a platform instance that only
  // exists after initialize() has run, so touching one earlier throws
  // "SingboxPlatformInterface not initialized" and takes the first frame with
  // it.
  StreamSubscription<ServiceState>? _serviceStateSub;
  StreamSubscription<TrafficStats>? _trafficSub;
  StreamSubscription<List<OutboundGroup>>? _groupSub;
  StreamSubscription<String>? _faultSub;
  StreamSubscription<List<LogEntry>>? _coreLogSub;

  TunnelSnapshot _snapshot = const TunnelSnapshot();
  ServiceState _state = ServiceState.stopped;
  bool _initialized = false;
  bool _cancelled = false;
  bool _testing = false;
  bool _testCancelled = false;
  DateTime? _connectedAt;

  /// When the core last reported itself stopped, from any path -- a probe
  /// ending, a tunnel torn down, the notification's stop button.
  DateTime? _stoppedAt;

  /// Counts connects, so a wait can tell whether one started during it even if
  /// it has already finished or failed.
  int _connects = 0;

  final NetworkWatcher _network = NetworkWatcher();
  StreamSubscription<NetworkChange>? _networkSub;

  /// What the last connect() was asked to choose from.
  ///
  /// Kept so a tunnel that dies with the network can be rebuilt from the same
  /// intent -- including whether the user had picked a server by hand, which
  /// must survive a reconnection or the app would quietly move them somewhere
  /// else while their back was turned.
  List<VpnConfig> _lastCandidates = const [];
  bool _lastUserChose = false;

  /// The country the last connect was asked for, so a tunnel rebuilt after a
  /// network change comes back in the same place the user chose.
  String? _lastPreferredCountry;
  bool _recovering = false;
  bool _adopting = false;

  /// Told the outcome of every real connection attempt, and of servers that
  /// refused one while others accepted -- for the anonymous reports. Set by
  /// the provider; the service itself knows nothing about sending them.
  void Function(
    VpnConfig config,
    ReportStage stage,
    ReportOutcome outcome,
    int? ms,
    String? asn,
    FailStage? failStage,
  )? onTunnelResult;

  /// Told what a connection was like, so the telemetry layer can record it.
  ///
  /// Facts only: which server, how long it took, what was measured. What
  /// transport carried it, which SIM was in the phone and whether the user
  /// agreed to share any of it are not this layer's business -- see
  /// TelemetrySink.
  void Function(TunnelUpFacts facts)? onTunnelUp;
  void Function(EndedBy cause)? onTunnelDown;

  /// The tunnel ended and not by this app's hand. The cause takes a while to
  /// establish, so it arrives as a future: the session's end is now, and the
  /// screen does not wait for the answer.
  void Function(Future<EndedBy> cause)? onTunnelStoppedOutside;
  void Function(TunnelFailedFacts facts)? onConnectFailed;

  /// When the current connect began, and how many servers it has tried.
  /// Both describe the attempt as a whole, which is what a user experiences --
  /// not the candidate that happened to succeed.
  DateTime? _connectStartedAt;
  int _attemptsMade = 0;

  /// The network (ASN) the phone was last measured on outside the tunnel,
  /// for labelling the list's own test results.
  String? lastAsn;

  /// Which network the phone's own memory of good servers is filed under.
  ///
  /// Not the same thing as the ASN sent with a report, and deliberately so.
  /// A report must carry only a measured network or none at all (§40: an
  /// Iranian SIM filed as OVH France 440 times, because the reading had
  /// travelled through the tunnel that was being replaced). This key never
  /// leaves the phone, so it may fall back to the last network that *was*
  /// measured.
  ///
  /// Why it has to: right after a disconnect, Android keeps the old VPN
  /// network alive for seconds, so the pre-connect reading is skipped and the
  /// network reads as `unknown`. [KnownGoodStore] matches the key exactly, so
  /// the reconnect found nothing remembered, skipped the shortcut, and picked
  /// from a cold sweep -- which is how "the first connection is fast and the
  /// one after a disconnect is slow" happened.
  ///
  /// **It is no longer the ASN alone** (the owner, 2026-10-07: rank by operator).
  /// An ASN comes back empty from most Iranian networks -- that is why reports
  /// carry MCC+MNC at all -- so the key fell to `unknown` for exactly the
  /// users the app exists for, and Irancell, MCI and a home Wi-Fi all shared
  /// one list of six remembered servers. A server proven on Irancell was
  /// being offered first on MCI, where it may well be blocked, and the two
  /// kept evicting each other's entries. See [_memoryKeyFor].
  String? _lastMeasuredNetwork;
  String _memoryKey = 'unknown';

  /// What the current attempt had to work with, for the failure report.
  ///
  /// The 1.0.5 review could not explain its own central number -- failures
  /// averaged 2.1 candidates tried -- because nothing recorded whether the
  /// shortlist held two servers or eighty of which two answered. Those are
  /// opposite problems. These three are the funnel: reachable, answered,
  /// tried.
  int _shortlistCount = 0;
  int _probeAnswered = 0;

  /// Whether a server this phone had already carried traffic through led the
  /// attempt. 1.0.5 changed how that memory is filed and shipped with no way
  /// to tell whether it helps.
  bool _usedMemory = false;

  /// Whether a hand-picked server failed and the attempt carried on past it.
  bool _widened = false;

  /// The protocol of the last server tried, so a failure can say which one
  /// it was. Sessions have always carried this; failures never did.
  String? _lastProtocol;

  /// Latest urltest results, keyed by outbound tag. Only delays above zero:
  /// the core reports 0 for an outbound it could not reach.
  final Map<String, int> _delays = {};

  /// Every tag the core has finished testing, reachable or not.
  ///
  /// Separate from [_delays] because "tested and dead" and "not tested yet"
  /// have to be told apart -- treating them alike is what made a whole batch
  /// look broken the moment the first result landed.
  final Set<String> _tested = {};

  /// Which bucket this phone's remembered servers belong to right now.
  ///
  /// The strongest identifier the phone can actually get, and never one that
  /// merges two different ways of reaching the internet:
  ///
  ///  * on mobile data, the operator's MCC+MNC (`op:43235`). It comes from
  ///    the OS, costs nothing and -- unlike an ASN -- is readable from every
  ///    Iranian network, including when no egress reading could be taken at
  ///    all, which is the state every reconnect starts in.
  ///  * on Wi-Fi, the ASN when one was read (`wifi:AS31549`), else just
  ///    `wifi`. A SIM's operator says nothing about a connection it did not
  ///    carry, so it is deliberately not used here.
  ///  * anything else, the ASN or `unknown`.
  ///
  /// This never leaves the phone -- the key filed with a *report* is still the
  /// measured ASN or nothing at all (see [_lastMeasuredNetwork]).
  ///
  /// Changing the spelling retires the entries stored under the old one. They
  /// expire after twelve hours anyway, so the cost is at most one cold start
  /// per network, once.
  static Future<String> _memoryKeyFor(String? asn) async {
    final transport = await NetworkStatus.transport();
    if (transport == 'cellular') {
      final operator = await NetworkStatus.mobileOperator();
      if (operator != null) return 'op:$operator';
      return asn != null ? 'cell:$asn' : 'cell';
    }
    if (transport == 'wifi') return asn != null ? 'wifi:$asn' : 'wifi';
    return asn != null ? 'as:$asn' : 'unknown';
  }

  Stream<TunnelSnapshot> get updates => _controller.stream;
  TunnelSnapshot get snapshot => _snapshot;

  /// Where to ask "what is my exit IP", once traffic is flowing.
  ///
  /// A list because each can fail for its own reason: 1.1.1.1 is blocked from
  /// Iran outright, and hostname probes stop resolving if DNS does not survive
  /// the tunnel. Whichever answers first is used.
  static const List<String> _egressProbes = [
    // Country first, address second. ipify was first and answers with the
    // address alone, so every verification logged "(?)" for the country and
    // fell back to comparing addresses -- which is what let an Iranian exit
    // pass as a working tunnel. The check is only as good as what it is given.
    'http://ip-api.com/json',
    'https://1.1.1.1/cdn-cgi/trace',
    'https://api.ipify.org?format=json',
  ];

  /// Tag of the group the core measures latency across.
  static const String _groupTag = 'auto';

  /// Local port the proxy-mode session listens on while testing.
  ///
  /// Moved, with the command port, when a core left behind is still holding
  /// them -- see [_movePortsIfHeld].
  int _probePort = 21080;

  /// The core's control port, 10086 until something is found sitting on it.
  int _commandPort = 10086;

  /// Set by a start that failed to bind: the next start moves to free ports.
  bool _portsHeld = false;

  /// Apps that go around the tunnel, from Settings. Read at each tunnel start.
  List<String> bypassApps = const [];

  /// Whether private addresses are reached directly, from Settings.
  bool lanDirect = false;

  /// The home network's private ranges, minus the tunnel's own 172.19/16.
  ///
  /// 172.16.0.0/12 whole would include the tunnel's address and its DNS peer
  /// at 172.19.0.2, and every name lookup would then leave by Wi-Fi instead
  /// of the tunnel -- nothing would resolve. So that block is cut around it.
  static const List<String> _lanRanges = [
    '10.0.0.0/8',
    '172.16.0.0/15',
    '172.18.0.0/16',
    '172.20.0.0/14',
    '172.24.0.0/13',
    '192.168.0.0/16',
    '169.254.0.0/16',
  ];

  /// Candidates in one measured group.
  ///
  /// The core tests these itself, in parallel, on one service start, so a
  /// larger batch finishes a long list in fewer core starts. It is not free
  /// though: every member of the group races for the same radio at the same
  /// moment, and on a Galaxy J7 sixty-four simultaneous handshakes made
  /// working servers look slow and slow servers look dead.
  ///
  /// Twenty is the compromise -- few enough that the measurement is of the
  /// server rather than of the queue behind it, large enough that a 200-row
  /// list is ten core starts and not thirty.
  static const int _batchSize = 20;

  /// How many candidates one connection attempt will consider.
  ///
  /// Deliberately not [_batchSize]: that bounds a single measurement, this
  /// bounds the search. They were the same number once, so narrowing the
  /// measurement narrowed the search with it -- a connect attempt on Irancell
  /// tried twenty servers, failed all twenty, and reported no tunnel on a
  /// network where the list finds dozens that work.
  ///
  /// The shortlist is probed in batches regardless, so a longer one costs
  /// probing time rather than memory or sockets.
  static const int _shortlistSize = 80;

  /// How many candidates to try without a probe result behind them.
  ///
  /// The probe can be wrong -- a one-member group reports nothing at all -- so
  /// a few are still tried when it comes back empty. It is not wrong forty
  /// times in a row: on RighTel the app tried all forty, fourteen seconds
  /// each, and spent ten minutes reaching the answer the probe gave in
  /// thirty-five seconds.
  static const int _blindAttempts = 4;

  /// Protocols that listen on UDP, which a TCP connect cannot test.
  ///
  /// Hysteria and TUIC ride on QUIC, so their port refuses a TCP handshake
  /// whether the server works or not. The reachability sweep used to drop
  /// them for exactly that reason; they now pass through to the core's probe,
  /// which speaks their protocol.
  static const Set<VpnConfigType> _udpTypes = {
    VpnConfigType.hysteria,
    VpnConfigType.tuic,
  };

  /// What the latency measurement fetches through the finished tunnel.
  ///
  /// Plain HTTP and an empty body, so the timing is one request and one
  /// response rather than a TLS handshake or a download.
  static const String _latencyProbe = 'http://cp.cloudflare.com/generate_204';

  /// How long a probe waits with no new result before calling it finished.
  static const Duration _settleWindow = Duration(seconds: 4);

  /// How long to let the core finish letting go of its port after a stop.
  ///
  /// Measured rather than picked: with no wait at all the next start failed
  /// with "address already in use" within the same second, and a second of
  /// grace was enough for every start that followed to succeed.
  static const Duration _teardownSettle = Duration(milliseconds: 900);

  /// The shortest a probe may take, however finished the core claims to be.
  ///
  /// The core stamps `urlTestTime` on the whole group at once, so counting
  /// stamped entries said "64 of 64 tested" about 1.1s after the request --
  /// before a single TLS handshake could have completed. Everything still
  /// being measured was then recorded as dead. A floor costs a few seconds per
  /// batch and is the difference between a measurement and a coin toss.
  ///
  /// It has to outlast the core's own probe window, or the run gives up on
  /// exactly the servers the floor exists to wait for.
  static const Duration _probeFloor = Duration(seconds: 8);

  /// How many times a group is measured before its members are believed.
  ///
  /// sing-box gives each outbound a fixed window to fetch the probe URL and
  /// exposes no setting for it, so the only way to be fairer to a slow server
  /// is to ask again. Measured on the J7 on 2026-09-01: of 313 servers, 191
  /// accepted a TCP connection -- the network was not refusing them -- and the
  /// app reported 7 carrying traffic. A single race, run by forty outbounds at
  /// once over one radio, is not a measurement of any of them.
  ///
  /// A second pass costs a few seconds and can only add: a delay is recorded
  /// when it arrives and never withdrawn, so a server that lost the first race
  /// gets counted on the second, and one that already answered is unaffected.
  static const int _probePasses = 2;

  /// Hard ceiling on one probe, however slowly results arrive.
  static const Duration _probeCeiling = Duration(seconds: 45);

  /// How long to let a freshly started tunnel settle before asking it to
  /// carry anything.
  ///
  /// The core reporting `started` means its service is running, not that the
  /// route is installed and the outbound has completed its handshake -- and
  /// the first request pays for both.
  static const Duration _tunnelSettle = Duration(milliseconds: 1200);

  /// How long the verification request may take through a new tunnel.
  ///
  /// Generous on purpose, and measured rather than picked: on Irancell the
  /// device test clocked working servers between 250ms and 3.5s for one small
  /// fetch through a warm session. A cold tunnel to the same server is slower
  /// still, so a five-second budget was rejecting servers for being ordinary.
  static const Duration _verifyBudget = Duration(seconds: 12);

  // -- lifecycle -----------------------------------------------------------

  Future<void> _ensureInitialized() async {
    if (_initialized) return;
    await _client.initialize();
    _initialized = true;
    _serviceStateSub = _client.serviceStateStream.listen(_onServiceState);
    _trafficSub = _client.trafficStatsStream.listen(_onTraffic);
    _groupSub = _client.outboundGroupStream.listen(_onGroups);
    // The core reports a failed start here and nowhere else: connect() returns
    // normally and the service simply never reaches started, so without this a
    // rejected config looks identical to a slow one.
    _faultSub = _client.faultStream.listen((fault) {
      _log.error('Core fault', detail: fault);
      if (fault.contains('address already in use')) _portsHeld = true;
    });

    _network.start();
    _networkSub ??= _network.changes.listen(_onNetworkChange);

    // The core's own log, in debug builds only.
    //
    // Added while chasing a tunnel that carried bytes but resolved no names.
    // Every guess about the DNS block cost a build, an install and a
    // reconnection; the core had been explaining itself the whole time and
    // nobody was listening. Filtered to DNS and errors, because the full
    // stream is far too chatty to read.
    assert(() {
      _coreLogSub = _client.coreLogStream.listen((entries) {
        for (final entry in entries) {
          final line = entry.toString();
          final lower = line.toLowerCase();
          if (lower.contains('dns') ||
              lower.contains('error') ||
              lower.contains('fail')) {
            _log.info('core', detail: line);
          }
        }
      });
      return true;
    }());
  }

  void _emit(TunnelSnapshot next) {
    _snapshot = next;
    if (!_controller.isClosed) _controller.add(next);
  }

  void _onServiceState(ServiceState state) {
    final previous = _state;
    _state = state;
    if (state == ServiceState.stopped) _stoppedAt = DateTime.now();

    // The tunnel can end without this app asking: the notification's stop
    // button, Android reclaiming the service, the core failing. Nothing else
    // watches for that, so a screen saying Connected could outlive the tunnel.
    // Not after disconnect(): it sets _cancelled before stopping, and without
    // that check every tap on the orb was logged as a stop from outside (seen
    // on the A54, 2026-09-14).
    if (state == ServiceState.stopped &&
        previous != ServiceState.stopped &&
        _snapshot.phase == TunnelPhase.connected &&
        !_cancelled) {
      unawaited(_confirmOutsideStop());
    }

    // And the other way: a running service can surface late, after this
    // screen already decided nothing was up (see restore). Adopting it here
    // is what keeps the screen from saying OFF over a live tunnel. Not while
    // the device test runs -- its proxy-mode core starts the service too.
    _onServiceStarted(state, previous);
  }

  /// A "stopped" from the plugin while connected, checked with Android first.
  ///
  /// The plugin says stopped whenever its control link to the core drops, and
  /// that link can drop under a tunnel that is still running. Taken at its
  /// word, the screen went idle over a live VPN, the session was recorded as
  /// ended, and the next Connect started a second core into the first one's
  /// ports -- the stuck state that only clearing the app's data cured.
  Future<void> _confirmOutsideStop() async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    bool? running = await NetworkStatus.coreRunning(vpnOnly: true);
    while (running == true && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      running = await NetworkStatus.coreRunning(vpnOnly: true);
    }
    // Something else moved on in the meantime: a disconnect, a new connect.
    if (_state != ServiceState.stopped ||
        _snapshot.phase != TunnelPhase.connected ||
        _cancelled) {
      return;
    }
    if (running == true) {
      _log.warn('Lost the link to the core',
          detail: 'the tunnel is still running; re-attaching');
      await _reinitEngine();
      return;
    }
    _log.info('Tunnel ended', detail: 'stopped outside the app');
    final connects = _connects;
    onTunnelStoppedOutside?.call(classifyOutsideStop(
      vpnActive: NetworkStatus.vpnActive,
      superseded: () =>
          _connects != connects || _snapshot.phase != TunnelPhase.idle,
    ));
    _connectedAt = null;
    unawaited(ActiveSessionStore.clear());
    _emit(const TunnelSnapshot(phase: TunnelPhase.idle));
  }

  /// Runs the engine's setup again, with [_commandPort].
  ///
  /// The plugin re-reads the port and re-attaches its control link to a core
  /// that is running, which is what both callers need. Same paths as the
  /// client's own first setup, or the core would move its working files.
  Future<void> _reinitEngine() async {
    try {
      final cache = await getApplicationCacheDirectory();
      final temp = await getTemporaryDirectory();
      final root = '${cache.path}/flutter_singbox_client_engine';
      await SingboxPlatformInterface.instance.initialize(
        EngineOptions(commandServerPort: _commandPort).withPaths(
          basePath: root,
          workingPath: '$root/working',
          tempPath: temp.path,
        ),
      );
    } catch (e) {
      _log.warn('Engine setup failed', detail: '$e');
    }
  }

  void _onServiceStarted(ServiceState state, ServiceState previous) {
    if (state == ServiceState.started &&
        previous != ServiceState.started &&
        _snapshot.phase == TunnelPhase.idle &&
        !_testing) {
      // Unless the user just switched it off.
      //
      // Reported on 2026-09-29: "sometimes I press disconnect and it connects
      // again by itself". The service can report `started` after the stop --
      // the plugin's command client re-attaches asynchronously and its
      // `onConnected` sets STATE_STARTED (the same late-arrival that §40's
      // restore had to learn to wait for). Arriving here after a deliberate
      // disconnect, it looked exactly like a tunnel that had surfaced late,
      // and the app adopted it. The stopped branch above already knew about
      // `_cancelled`; this one did not.
      //
      // So: stop it rather than adopt it. The user asked for off, and a core
      // still reporting started after that is something to shut down, not to
      // show as a connection.
      if (_cancelled) {
        _log.info('Service reported started after a disconnect',
            detail: 'stopping it instead of adopting it');
        unawaited(_stop());
      } else {
        unawaited(_adopt());
      }
    }
  }

  void _onTraffic(TrafficStats stats) {
    if (_snapshot.phase != TunnelPhase.connected) return;
    _emit(_snapshot.copyWith(
      uploadSpeed: stats.uplinkBps,
      downloadSpeed: stats.downlinkBps,
      uploadTotal: stats.uplinkTotalBytes,
      downloadTotal: stats.downlinkTotalBytes,
      duration: _elapsed(),
    ));
  }

  void _onGroups(List<OutboundGroup> groups) {
    for (final group in groups) {
      for (final item in group.items) {
        // urlTestTime is stamped whether or not the outbound answered, so it
        // marks the test as done; the delay says whether it passed. A urltest
        // reports 0 for an outbound it could not reach, and keeping that as a
        // delay would sort dead servers to the top.
        if (item.urlTestTime != null) _tested.add(item.tag);
        if (item.urlTestDelayMs > 0) _delays[item.tag] = item.urlTestDelayMs;
      }
    }
  }

  /// Re-examines a running tunnel after the network underneath it changed.
  Future<void> _onNetworkChange(NetworkChange change) async {
    if (!change.invalidatesTunnel) return;
    // The phone is somewhere else now, so the remembered key is not a safe
    // stand-in any more: the next connect measures or goes to `unknown`.
    _lastMeasuredNetwork = null;
    if (_snapshot.phase != TunnelPhase.connected) return;
    if (_recovering || _testing) return;

    _recovering = true;
    try {
      _log.info('Network changed', detail: '$change');

      // The same question that qualified this tunnel in the first place: do
      // bytes come back? A handover the core absorbed leaves this answering
      // yes, and then there is nothing to do.
      final still = await _readEgress(timeout: const Duration(seconds: 8));
      if (still != null) {
        _log.good('Tunnel survived the change', detail: still.ip);
        _emit(_snapshot.copyWith(
          exitIp: still.ip,
          exitCountryCode: still.country,
        ));
        return;
      }

      if (_lastCandidates.isEmpty) {
        _log.warn('Tunnel lost with the network',
            detail: 'nothing to rebuild from');
        onTunnelDown?.call(EndedBy.network);
        await _stop();
        _emit(const TunnelSnapshot(phase: TunnelPhase.idle));
        return;
      }

      _log.warn('Tunnel died with the network', detail: 'rebuilding');
      onTunnelDown?.call(EndedBy.network);
    } finally {
      _recovering = false;
    }

    // Outside the guard: connect() is long, and holding _recovering across it
    // would block the next change from ever being noticed.
    await connect(
      _lastCandidates,
      userChose: _lastUserChose,
      preferredCountry: _lastPreferredCountry,
    );
  }

  String _elapsed() {
    final since = _connectedAt;
    if (since == null) return '00:00:00';
    final d = DateTime.now().difference(since);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(d.inHours)}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
  }

  // -- public API ----------------------------------------------------------

  /// True when no VPN tunnel carries this app's own traffic: nothing is
  /// running, or only the device test's proxy-mode core, which routes
  /// nothing. Reports are sent only then, so the address the API sees is
  /// the phone's own network and not a VPN server's exit.
  bool get noTunnel => _state == ServiceState.stopped || _testing;

  /// Whether this app's own core stopped moments ago.
  ///
  /// Android keeps reporting a VPN network for several seconds after a tunnel
  /// is torn down, so "a VPN is up" right after our own teardown is our own
  /// ghost rather than another app's. Without this, a whole 346-server test
  /// run had its results discarded as "measured through someone else's VPN"
  /// while nothing else was running (seen in the in-app log at 23:38 on
  /// 2026-09-17).
  bool get justStopped {
    final at = _stoppedAt;
    if (at == null) return false;
    return DateTime.now().difference(at) < const Duration(seconds: 10);
  }

  Future<bool> requestPermission() async {
    await _ensureInitialized();
    return _client.requestVPNPermission();
  }

  /// Re-attach to a tunnel that is already running.
  ///
  /// The service outlives the UI: closing the app leaves it running while
  /// Android may destroy the Flutter engine, and the rebuilt Dart state would
  /// otherwise report "not connected" over a live tunnel. The core is asked
  /// rather than remembered, and the exit address is re-measured rather than
  /// restored, because a stored one could describe a tunnel that has since
  /// dropped.
  Future<void> restore() async {
    ServiceState state;
    try {
      await _ensureInitialized();
      state = await _client.getServiceState();
    } catch (_) {
      return;
    }
    if (state.isRunning) {
      _state = ServiceState.started;
      await _adopt();
      return;
    }

    // "Stopped" is not the answer yet when Android shows a VPN.
    //
    // On detaching from the engine the plugin disposes its manager, and the
    // next engine re-attaches to a still-running service asynchronously
    // (initialize -> tryConnectToRunningService). For that moment the core
    // reads "stopped" over a live tunnel, and this asked in exactly that
    // window. Measured on a J7 on 2026-09-14 after "Close all" during a
    // connect: the app said OFF, Android showed a VPN, and the phone's traffic
    // was going into a candidate tunnel that had never been verified.
    final vpn = await NetworkStatus.vpnActive();
    if (vpn != true) {
      await ActiveSessionStore.clear();
      return;
    }
    _log.info('Restore: waiting for the core',
        detail: 'Android shows a VPN up');
    final deadline = DateTime.now().add(const Duration(seconds: 6));
    while (
        _state != ServiceState.started && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (_state == ServiceState.started) {
      // _onServiceState may have adopted it already; _adopt guards against a
      // second run.
      await _adopt();
      return;
    }

    // The core never answered, so this app can neither see nor steer that
    // tunnel. Stopping it is the only honest move left: the alternative is a
    // screen saying OFF over traffic going somewhere the user did not choose.
    _log.warn('Restore: core never answered',
        detail: 'stopping the VPN it left behind');
    await ActiveSessionStore.clear();
    try {
      await _client.disconnect();
    } catch (_) {
      // Already gone.
    }
    _emit(const TunnelSnapshot(phase: TunnelPhase.idle));
  }

  /// Takes over a running tunnel this Dart state did not start.
  ///
  /// A tunnel that was verified before -- a session was saved -- is shown as
  /// it was. One that was never verified is a candidate left behind by a
  /// connect attempt that was killed half-way; if it carries nothing it is
  /// stopped, rather than left holding the phone's traffic.
  Future<void> _adopt() async {
    if (_adopting || _snapshot.phase == TunnelPhase.connected) return;
    _adopting = true;
    try {
      // A running core is not a tunnel.
      //
      // The device test runs sing-box in PROXY mode: the same foreground
      // service, the same notification in the status bar, and no VPN network
      // at all. Close the app while a test is running and that service
      // outlives it -- and this used to adopt it as a connection. The egress
      // read further down then went out over the ordinary network, succeeded,
      // and the app sat there saying Protected with no server, no ping, no
      // country on the map and no key in the status bar. the owner caught it with
      // a screenshot on 2026-10-07: "it shows connected without being
      // connected".
      //
      // Waited for rather than asked once: a tunnel that is genuinely coming
      // up reports `started` before Android has published its network, and
      // refusing it in that window would kill a real connection.
      if (!await _awaitVpn(const Duration(seconds: 4))) {
        _log.warn('A core was running without a VPN network',
            detail: 'proxy-mode leftover, not a tunnel; stopping it');
        _connectedAt = null;
        await ActiveSessionStore.clear();
        await _stop();
        _emit(const TunnelSnapshot(phase: TunnelPhase.idle));
        return;
      }
      // A live tunnel is this app's again. A disconnect earlier in this run
      // left _cancelled set, which would read as "the user stopped it".
      _cancelled = false;
      final saved = await ActiveSessionStore.load();
      _connectedAt ??= saved?.connectedAt ?? DateTime.now();
      _emit(TunnelSnapshot(
        phase: TunnelPhase.connected,
        active: saved?.config,
        pingMs: saved?.pingMs,
        exitIp: saved?.exitIp,
        exitCountryCode: saved?.exitCountryCode,
        duration: _elapsed(),
      ));
      _log.info('Tunnel restored',
          detail: saved == null
              ? 'no saved session'
              : '${saved.config.type.label} ${saved.config.countryCode}');

      final egress = await _readEgress(timeout: const Duration(seconds: 10));
      if (egress != null) {
        _emit(_snapshot.copyWith(
          exitIp: egress.ip,
          exitCountryCode: egress.country,
        ));
        return;
      }
      if (saved == null) {
        _log.warn('Restored tunnel carried no traffic',
            detail: 'it was never verified; stopped');
        _connectedAt = null;
        // Idle first: stopping from `connected` reads as a stop from outside
        // the app, and this one is the app's own.
        _emit(const TunnelSnapshot(phase: TunnelPhase.idle));
        await _stop();
      } else {
        _log.warn('Restored tunnel: no answer yet',
            detail: 'it carried traffic before; checking again in '
                '${_restoreRecheck.inSeconds} s');
        unawaited(_recheckRestored(saved));
      }
    } finally {
      _adopting = false;
    }
  }

  /// How long a restored tunnel that did not answer gets before it is asked
  /// again.
  static const Duration _restoreRecheck = Duration(seconds: 15);

  /// Called when a restored tunnel failed its second check, with the session
  /// it was restored from. Set by the provider, which holds the candidate
  /// lists this service lost with the previous Flutter engine.
  Future<void> Function(ActiveSession saved)? onRestoredTunnelDead;

  /// Second look at a restored tunnel that did not answer.
  ///
  /// Keeping such a tunnel unconditionally meant the screen could say
  /// Connected indefinitely over nothing. Seen on the A54 on 2026-09-14: after
  /// Close all on a tunnel up for thirteen minutes, both egress lookups timed
  /// out, the tunnel was kept, and download stayed at zero until the user
  /// disconnected. One silent check is not enough to drop a tunnel that was
  /// verified -- a lookup can time out on a working one -- two are.
  Future<void> _recheckRestored(ActiveSession saved) async {
    final session = _connectedAt;
    bool stillThisTunnel() =>
        identical(session, _connectedAt) &&
        _snapshot.phase == TunnelPhase.connected &&
        !_cancelled;

    await Future<void>.delayed(_restoreRecheck);
    if (!stillThisTunnel()) return;
    final egress = await _readEgress(timeout: const Duration(seconds: 10));
    if (!stillThisTunnel()) return;

    if (egress != null) {
      _log.good('Restored tunnel answered',
          detail: '${egress.ip} (${egress.country ?? '?'})');
      _emit(_snapshot.copyWith(
        exitIp: egress.ip,
        exitCountryCode: egress.country,
      ));
      return;
    }

    _log.warn('Restored tunnel carried nothing',
        detail: saved.userChose
            ? 'twice; connecting to the chosen server again'
            : 'twice; searching again');
    // Idle before stopping, so the service-state listener does not take this
    // for a stop from outside the app.
    _connectedAt = null;
    _emit(const TunnelSnapshot(phase: TunnelPhase.idle));
    await ActiveSessionStore.clear();
    await _stop();
    await onRestoredTunnelDead?.call(saved);
  }

  /// Brings up the first candidate that demonstrably carries traffic.
  ///
  /// [userChose] marks a server picked by hand. It turns off the remembered
  /// shortlist, which otherwise runs first and wins: choosing a server in the
  /// United States connected to the Italian one that happened to work last
  /// time, every time, because memory was consulted before the request was.
  /// A deliberate choice is not a hint to be improved upon.
  /// [preferredCountry] is the exit the user asked for, and it filters the
  /// remembered shortlist as well as the candidates.
  ///
  /// Without it, choosing Germany connected to the United Kingdom every time
  /// (reported 2026-09-17): the remembered servers are consulted before
  /// anything else, they are what worked on this network last, and nothing
  /// checked whether they were in the country the user had just picked. The
  /// memory was answering a question nobody asked.
  Future<void> connect(
    List<VpnConfig> candidates, {
    bool userChose = false,
    String? preferredCountry,
    bool Function(VpnConfig)? allowRemembered,
  }) async {
    if (_testing) {
      _testCancelled = true;
      // Waited out properly, not for a token 400 ms.
      //
      // The device test only notices the cancel between batches, and a batch
      // takes eight to fourteen seconds. Measured on the A54 at 01:11 on
      // 2026-09-18: a connect started during a run, brought up a tunnel and
      // verified it in France at 126 ms -- and ten seconds later the test's
      // own teardown stopped the core underneath it. The log said "Tunnel
      // ended · stopped outside the app", which was true and useless.
      final deadline = DateTime.now().add(const Duration(seconds: 20));
      while (_testing && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      if (_testing) {
        _log.warn('Test did not stop in time',
            detail: 'connecting anyway; the port may still be held');
      }
    }
    _cancelled = false;
    _connects++;
    _lastCandidates = candidates;
    _lastUserChose = userChose;
    _lastPreferredCountry = preferredCountry;
    // Every attempt opens with one line, so the log can be read as a story:
    // this is where an attempt began, and everything under it belongs to it.
    _connectStartedAt = DateTime.now();
    _attemptsMade = 0;
    _shortlistCount = 0;
    _probeAnswered = 0;
    _usedMemory = false;
    _widened = false;
    _lastProtocol = null;
    _log.info(
      'Connect requested',
      detail: '${candidates.length} candidates · '
          '${preferredCountry ?? 'any country'} · '
          '${userChose ? 'user choice' : 'automatic'}',
    );
    // Named in the log, because the row a finger lands on is not always the
    // row the eye picked -- and "it failed" is only a useful report once it
    // is certain which server failed.
    if (userChose && candidates.length == 1) {
      final chosen = candidates.single;
      _log.info('Connecting to chosen server',
          detail: '${chosen.type.label} ${chosen.countryCode} #${chosen.id}');
    }
    unawaited(ActiveSessionStore.clear());
    _emit(const TunnelSnapshot(phase: TunnelPhase.preparing));

    try {
      await _ensureInitialized();
      await _stop();

      // Also here, because a hand-picked server comes straight to the service
      // without the provider's fetch -- and would otherwise spend its egress
      // and reachability timeouts discovering the same thing.
      if (!await NetworkStatus.hasInternet()) {
        _log.warn('Connect stopped', detail: 'the phone has no internet');
        _reportFailure(FailReason.noInternet);
        _emit(const TunnelSnapshot(
          phase: TunnelPhase.failed,
          failure: TunnelFailure.noInternet,
        ));
        return;
      }

      // Timed, because "denied" covers two situations with different fixes.
      // A person needs well over a second to read Android's consent dialog
      // and dismiss it; a refusal faster than that means the dialog never
      // appeared and Android said no on its own, which is what another VPN
      // app set to Always-on does to every other app.
      final asked = DateTime.now();
      // Not asked of the plugin when Android already allows it: the plugin
      // answers "no" whenever it has no Activity, and a connect started from
      // the Quick Settings tile has none.
      if (await NetworkStatus.vpnPrepared() != true &&
          !await _client.requestVPNPermission()) {
        final instant =
            DateTime.now().difference(asked) < const Duration(milliseconds: 900);
        _log.warn('Connect stopped',
            detail: instant
                ? 'VPN permission refused by Android without a dialog'
                : 'VPN permission was not granted');
        // One telemetry reason for both: gave_up_after_s already separates
        // them, and a new reason would need a server change for nothing.
        _reportFailure(FailReason.permissionDenied);
        _emit(TunnelSnapshot(
          phase: TunnelPhase.failed,
          failure: instant
              ? TunnelFailure.permissionBlocked
              : TunnelFailure.permissionDenied,
        ));
        return;
      }

      // Asked here, right after the VPN consent, because the two dialogs
      // belong to the same moment. Not awaited: a refusal costs the
      // notification, never the tunnel.
      if (!await NotificationPermission.granted()) {
        unawaited(NotificationPermission.request());
      }

      var usable =
          candidates.where((c) => tunnelableTypes.contains(c.type)).toList();

      // A server picked by hand gets its own attempt first, alone, exactly as
      // it did when it was the only candidate -- and then, if it fails, the
      // search carries on through everything else instead of stopping.
      //
      // It used to stop. `connectTo` passed a one-element list, so a chosen
      // server that did not carry traffic ended the whole connect: 8.9%
      // success against automatic's 37% over four days, and the user was left
      // with a failure screen while a hundred untried servers sat behind it.
      // The pick is still honoured -- it is tried first, every time -- it is
      // just no longer a cliff.
      if (userChose && usable.length > 1) {
        final chosen = usable.first;
        _log.info('Connecting to chosen server',
            detail: '${chosen.type.label} ${chosen.countryCode} #${chosen.id}');
        _attemptsMade = 1;
        _shortlistCount = usable.length;
        _lastProtocol = chosen.type.name;
        if (await _tryCandidate(chosen, 0, null, 'unknown', 1, 1)) return;
        if (_cancelled) return;
        _widened = true;
        _log.info('Chosen server did not carry traffic',
            detail: 'continuing with ${usable.length - 1} others');
        usable = usable.sublist(1);
      }

      if (usable.isEmpty) {
        _reportFailure(FailReason.noCandidates);
        _emit(const TunnelSnapshot(
          phase: TunnelPhase.failed,
          failure: TunnelFailure.noCandidates,
        ));
        return;
      }

      // The device's own exit, so a change of country means something -- and
      // the network it is on, so the right memories are consulted.
      // Another app's VPN, if one is up: this app's own is not yet started, so
      // the sweep below would go through it and blame servers for its path.
      final foreignVpn = _state == ServiceState.stopped &&
          !justStopped &&
          await NetworkStatus.vpnActive() == true;
      // Measured only once the previous tunnel's network is really gone.
      //
      // Android keeps a VPN network alive for seconds after the core stops, so
      // a reading taken right after a teardown travels through the tunnel that
      // just died. Two things went wrong because of that, both found from the
      // outside: the reported `asn` was the old exit -- an Iranian SIM filed
      // AS16276 (OVH France) 440 times, which the bot session spotted in
      // reports.db -- and `_verifyEgress` then compared the new tunnel against
      // that same exit and rejected working servers with "address unchanged".
      final canMeasure = await _awaitNoVpn(const Duration(seconds: 5));
      final before = canMeasure
          ? await _readEgress(timeout: const Duration(seconds: 6))
          : null;
      final network = before?.network ?? 'unknown';
      if (before?.network != null) {
        lastAsn = before!.network;
        _lastMeasuredNetwork = before.network;
      }
      _memoryKey = await _memoryKeyFor(before?.network ?? _lastMeasuredNetwork);
      if (!canMeasure) {
        _log.info('Server memory bucket',
            detail: '$_memoryKey, chosen without a fresh egress reading');
      }

      // Servers this phone has already connected through on this network, in
      // front of everything. A connection used to begin by rediscovering the
      // world: fetch the pool, sweep it, probe it in batches, then try
      // candidates one by one. Ninety seconds, for a question that had been
      // answered ten minutes earlier and thrown away when the process ended.
      final remembered = userChose
          ? const <KnownGood>[]
          : await KnownGoodStore.forNetwork(_memoryKey);
      final wanted = preferredCountry?.toUpperCase();
      final rememberedConfigs = [
        for (final entry in remembered)
          if (entry.toConfig() case final config)
            // A remembered server in the wrong country is not a shortcut, it
            // is the app ignoring the request.
            if (wanted == null || config.countryCode.toUpperCase() == wanted)
              // Nor is one from a source the user has since switched off.
              if (allowRemembered == null || allowRemembered(config))
                config,
      ];

      // A plain TCP connect to each server, all at once. The core's own test
      // is better but costs a service start; this throws out hosts that are
      // not listening at all for the price of a single timeout.
      _emit(_snapshot.copyWith(
        phase: TunnelPhase.searching,
        attempt: 0,
        total: usable.length,
      ));
      final reachable = await _reachable(usable, fallbackToAll: false);
      if (_cancelled) return;

      // Servers that refused a connection while others accepted one: the
      // network was working, so the refusal is the server's to report.
      if (reachable.isNotEmpty && !foreignVpn) {
        final accepted = {for (final c in reachable) c.id};
        for (final config in usable) {
          if (accepted.contains(config.id)) continue;
          onTunnelResult?.call(config, ReportStage.probe,
              ReportOutcome.unreachable, null, before?.network, null);
        }
      }

      // Nothing on the list accepts a connection from this network, and
      // nothing has worked here before. Every tunnel would fail for the same
      // reason, so say so now instead of proving it forty times.
      if (reachable.isEmpty && rememberedConfigs.isEmpty) {
        _log.warn('No server reachable',
            detail: '0 of ${usable.length} accepted a connection');
        _reportFailure(FailReason.noneReachable);
        _emit(TunnelSnapshot(
          phase: TunnelPhase.failed,
          failure: TunnelFailure.noneAnswered,
          total: usable.length,
        ));
        return;
      }

      // Remembered servers are compared, not trusted blindly.
      //
      // They used to be tried first, one by one, with no probe: fast, and it
      // meant automatic mode went back to the same server every time for as
      // long as that server kept working, however much better the rest of the
      // list had become since. the owner asked (2026-09-14) that the fastest win.
      //
      // So they lead the shortlist and are probed in the same batch as the
      // best of everything else -- the phone's own proven servers come first
      // in [candidates] -- and whichever answers fastest is tried first. It
      // costs one probe, a few seconds, over the old shortcut. They are still
      // exempt from the reachability sweep: they have carried real traffic
      // here, and the probe asks them the same question more precisely.
      final seenIds = <String>{};
      final shortlist = [
        for (final config in [...rememberedConfigs, ...reachable])
          if (seenIds.add(config.id)) config,
      ].take(_shortlistSize).toList();
      // Not an overwrite when a hand-picked server was already tried: that
      // attempt set the size from the full list and this one is what is left.
      _shortlistCount = max(_shortlistCount, shortlist.length);
      _usedMemory = rememberedConfigs.isNotEmpty;
      _emit(_snapshot.copyWith(
        phase: TunnelPhase.searching,
        attempt: 0,
        total: shortlist.length,
      ));
      if (rememberedConfigs.isNotEmpty) {
        _log.info('Comparing servers',
            detail: '${rememberedConfigs.length} remembered against '
                '${max(0, min(shortlist.length, _batchSize) - rememberedConfigs.length)} others');
      }

      // A batch at a time: probe twenty, try whatever answered, fastest
      // first, and only probe the next twenty if none of those carried
      // traffic. When the probe finds nobody answering, only
      // [_blindAttempts] are tried anyway -- on RighTel the old fallback to
      // the whole shortlist took ten minutes to report a failure the probe
      // had already reported.
      var attempt = 0;
      var checked = 0;
      int total = min<int>(shortlist.length, _blindAttempts);

      // A one-member group reports nothing at all -- measured on an A54,
      // "1 outbounds -> 0 tested, 0 answered" -- so a single candidate is not
      // probed; it is simply tried.
      var anyAnswered = shortlist.length <= 1;
      if (shortlist.length == 1) {
        attempt++;
        total = attempt;
        _lastProtocol = shortlist.single.type.name;
        if (await _tryCandidate(
            shortlist.single, 0, before, network, attempt, total)) {
          return;
        }
      }

      for (var start = 0;
          shortlist.length > 1 && start < shortlist.length;
          start += _batchSize) {
        if (_cancelled) return;
        final batch =
            shortlist.sublist(start, min(start + _batchSize, shortlist.length));
        final ranked = await _rank(batch, retryOnlyIfSilent: true);
        if (_cancelled) return;
        // Published whether or not anyone answered: a silent batch is still
        // work the user waited through, and it is the case that looked most
        // like nothing happening.
        checked += batch.length;
        _emit(_snapshot.copyWith(checked: checked));
        if (ranked.isEmpty) continue;

        anyAnswered = true;
        _probeAnswered += ranked.length;
        total = attempt + ranked.length;
        for (final candidate in ranked) {
          if (_cancelled) return;
          attempt++;
          _lastProtocol = candidate.config.type.name;
          if (await _tryCandidate(candidate.config, candidate.milliseconds,
              before, network, attempt, total)) {
            return;
          }
        }
      }

      // Nobody answered a single probe. The probe can be wrong, so a few are
      // tried anyway -- remembered ones first, since they lead the list.
      if (!anyAnswered) {
        final blind = shortlist.take(_blindAttempts).toList();
        total = attempt + blind.length;
        for (final config in blind) {
          if (_cancelled) return;
          attempt++;
          _lastProtocol = config.type.name;
          if (await _tryCandidate(config, 0, before, network, attempt, total)) {
            return;
          }
        }
      }

      // Reachable servers existed and none of them carried traffic -- a
      // different fact from "nothing answered", and the two must not be one
      // number in the data.
      _reportFailure(FailReason.noTraffic);
      _emit(TunnelSnapshot(
        phase: TunnelPhase.failed,
        failure: TunnelFailure.noneAnswered,
        total: attempt,
      ));
    } catch (e) {
      await _stop();
      _reportFailure(FailReason.coreFailed);
      _emit(TunnelSnapshot(
        phase: TunnelPhase.failed,
        failure: TunnelFailure.error,
        errorDetail: '$e',
      ));
    }
  }

  /// How much of this connection the user decided.
  ///
  /// A country counts as a choice: it is how most people steer the app, and
  /// recording it as `auto` would answer "does choosing help" with the wrong
  /// two groups.
  PickedBy get _picked => _lastUserChose
      ? PickedBy.server
      : (_lastPreferredCountry != null ? PickedBy.country : PickedBy.auto);

  /// One row for the attempt as a whole: the user pressed connect and got
  /// nothing, and this is why.
  ///
  /// Per-server outcomes already go to the reports table. This is the other
  /// half of the picture -- a reason attached to the person who was left
  /// without a tunnel, which is what "68 of them failed" was missing.
  void _reportFailure(FailReason reason) {
    onConnectFailed?.call(TunnelFailedFacts(
      reason: reason,
      picked: _picked,
      candidatesTried: _attemptsMade,
      gaveUpAfterS: _connectStartedAt == null
          ? 0
          : DateTime.now().difference(_connectStartedAt!).inSeconds,
      askedCountry: _lastPreferredCountry,
      shortlistSize: _shortlistCount,
      probeAnswered: _probeAnswered,
      usedMemory: _usedMemory,
      widened: _widened,
      protocol: _lastProtocol,
    ));
  }

  /// Starts [config], proves traffic leaves through it, and publishes the
  /// connected state. False means move on to the next candidate.
  Future<bool> _tryCandidate(
    VpnConfig config,
    int probeMs,
    _Egress? before,
    String network,
    int attempt,
    int total,
  ) async {
    _emit(_snapshot.copyWith(
      phase: TunnelPhase.searching,
      attempt: attempt,
      total: total,
    ));

    // Each probe's own failure, kept for the log. "No answer through the
    // tunnel" was all a rejected server ever said, and it covers causes with
    // different fixes: names that will not resolve inside the tunnel, a route
    // that swallows connections, a TLS error.
    final failures = <String>[];

    // The proxy check comes first, and no VPN interface is requested until it
    // passes. A server that cannot carry an HTTP request through a local port
    // will not carry the phone's traffic either, and finding that out this way
    // costs no TUN, no route, and no key in the status bar.
    if (_cancelled) return false;
    _attemptsMade++;
    final viaProxy = await _checkThroughProxy(config, failures);
    final proxyVerdict = _verifyEgress(before, viaProxy, config);
    if (viaProxy == null || proxyVerdict != null) {
      _log.warn('Server did not answer through a proxy',
          detail: [
            proxyVerdict ?? 'no answer',
            if (failures.isNotEmpty) failures.join('; '),
          ].join(' -- '));
      await KnownGoodStore.forget(config.id, _memoryKey);
      // No VPN was ever requested here -- the proxy check is deliberately
      // first. Reported as such so the bot can weigh it below a real tunnel
      // failure instead of treating the two alike.
      onTunnelResult?.call(config, ReportStage.tunnel, ReportOutcome.noTraffic,
          null, network == 'unknown' ? null : network, FailStage.proxy);
      return false;
    }
    if (_cancelled) return false;
    _log.good('Server answered a proxy check',
        detail: '${viaProxy.ip}${viaProxy.country == null ? '' : ' (${viaProxy.country})'}'
            ' -- bringing the tunnel up');

    if (!await _startTunnel(config)) {
      await _stop();
      return false;
    }
    _log.info('Tunnel up', detail: 'checking that the route carries traffic');

    // Let the route settle before the first request, or the cost of
    // installing it is charged to the server.
    await Future<void>.delayed(_tunnelSettle);
    if (_cancelled) return false;

    // What the tunnel has to prove here is narrower than it used to be.
    //
    // The exit address and its country were already measured through this
    // same server, seconds ago, by the proxy check -- and [_verifyEgress] has
    // already passed judgement on them. Racing three geolocation services
    // again, with a twelve second budget, was asking the same question twice
    // and charging the user for it: measured on an A54, seven seconds between
    // "Tunnel up" and "Connected", all of it with the VPN key showing in the
    // status bar for a connection the app had not claimed yet. the owner has
    // raised that key twice.
    //
    // So the tunnel is asked the one thing the proxy could not answer -- does
    // the phone's own routing reach the internet through it -- and that is a
    // single small request.
    final routed = await _tunnelRoutes();
    if (!routed) {
      // A hand-picked server gets one more question before it is given up
      // on, because its failure is the one a user asks about: does anything
      // pass when no name has to be resolved? That tells a server that is
      // dead in the tunnel from one that only cannot reach the resolver.
      final withoutDns = _lastUserChose ? await _probeWithoutDns() : null;
      _log.warn('Tunnel carried no traffic',
          detail: [
            'the route is up but nothing came back through it',
            if (withoutDns != null) withoutDns,
          ].join(' -- '));
      // A remembered server that has stopped working must not keep being
      // tried first, or the shortcut becomes the slow path.
      await KnownGoodStore.forget(config.id, _memoryKey);
      // The route was genuinely up and carried nothing. The strong negative.
      onTunnelResult?.call(config, ReportStage.tunnel, ReportOutcome.noTraffic,
          null, network == 'unknown' ? null : network, FailStage.tunnel);
      await _stop();
      return false;
    }

    // The exit address comes from the proxy check: same server, same exit,
    // measured a few seconds ago and already checked by [_verifyEgress].
    final after = viaProxy;

    final latency = await _measureLatency();
    final pingMs = latency ?? (probeMs > 0 ? probeMs : null);

    await KnownGoodStore.remember(config, _memoryKey, milliseconds: pingMs);
    onTunnelResult?.call(config, ReportStage.tunnel, ReportOutcome.alive,
        pingMs, network == 'unknown' ? null : network, null);

    _connectedAt = DateTime.now();
    unawaited(ActiveSessionStore.save(ActiveSession(
      config: config,
      connectedAt: _connectedAt!,
      pingMs: pingMs,
      exitIp: after.ip,
      exitCountryCode: after.country,
      userChose: _lastUserChose,
    )));
    _emit(TunnelSnapshot(
      phase: TunnelPhase.connected,
      active: config,
      exitIp: after.ip,
      exitCountryCode: after.country,
      pingMs: pingMs,
      attempt: attempt,
      total: total,
    ));
    _log.good('Connected',
        detail: '${after.ip} (${after.country ?? '?'}), '
            '${pingMs == null ? 'latency unknown' : '$pingMs ms'}');
    onTunnelUp?.call(TunnelUpFacts(
      usedMemory: _usedMemory,
      widened: _widened,
      config: config,
      picked: _picked,
      connectMs: _connectStartedAt == null
          ? 0
          : DateTime.now().difference(_connectStartedAt!).inMilliseconds,
      // Not counting this one: the question is how many the user sat through
      // before the one that worked.
      attemptsBefore: _attemptsMade > 0 ? _attemptsMade - 1 : 0,
      // Side by side on purpose. A prediction of 90 ms that delivers 400 is a
      // fault in the ranking, and only these two columns together show it.
      probeMs: probeMs > 0 ? probeMs : null,
      tunnelMs: latency,
      exitCountry: after.country,
      askedCountry: _lastPreferredCountry,
    ));
    return true;
  }

  /// Round trip through the finished tunnel, on a connection already open.
  ///
  /// What the screen called "ping" used to be either the core's urltest delay
  /// or the time the whole verification took. Both include setting up a
  /// connection -- the TCP handshake to the server, the proxy's own
  /// handshake, and for the verification a TLS handshake on top -- so a
  /// server 250ms away read as 546ms, 1900ms, 3291ms. That measures how long
  /// a new connection takes to open, not how far away the server is.
  ///
  /// So this opens one connection, discards the first request (it pays for
  /// the setup), and times the next two on the same socket. The faster of
  /// those is one request and one response through the tunnel, which is what
  /// a person means by ping.
  /// Does anything come back through the tunnel at all?
  ///
  /// One request to a 204 endpoint, which answers with no body and is the
  /// cheapest possible "yes". It proves the route Android installed actually
  /// carries the phone's traffic; whether the *server* works was settled by
  /// the proxy check before the interface was ever created.
  Future<bool> _tunnelRoutes() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..idleTimeout = const Duration(seconds: 8);
    try {
      final request = await client
          .getUrl(Uri.parse(_latencyProbe))
          .timeout(const Duration(seconds: 6));
      final response = await request.close().timeout(const Duration(seconds: 6));
      await response.drain<void>();
      return true;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// The round trip through the tunnel, as the best of three.
  ///
  /// Each round is its own attempt. It used to be one try/catch around all
  /// three, so a single slow round threw away the two good ones and the whole
  /// measurement came back null -- which on an Iranian mobile tunnel is most
  /// of the time. Measured on an A54 on Irancell, 2026-10-05: the session row
  /// had no tunnel_ms at all, so the one comparison this is for (what the app
  /// promised against what it delivered) was missing on exactly the network
  /// that matters. Eight seconds rather than five for the same reason.
  Future<int?> _measureLatency() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..idleTimeout = const Duration(seconds: 12);
    try {
      int? best;
      for (var i = 0; i < 3; i++) {
        try {
          final stopwatch = Stopwatch()..start();
          final request = await client
              .getUrl(Uri.parse(_latencyProbe))
              .timeout(const Duration(seconds: 8));
          final response =
              await request.close().timeout(const Duration(seconds: 8));
          await response.drain<void>();
          stopwatch.stop();
          // The first round pays for the connection and the TLS handshake,
          // which is not what latency means here.
          if (i == 0) continue;
          final ms = stopwatch.elapsedMilliseconds;
          if (best == null || ms < best) best = ms;
        } catch (_) {
          // This round only. A tunnel that answers twice and stalls once has
          // a latency, and it is the two answers.
        }
      }
      return best;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> disconnect() async {
    // With how long it lasted: a session that ends after four seconds and one
    // that ends after four hours are different stories, and only the log
    // remembers which it was.
    final up = _connectedAt == null
        ? 'was not connected'
        : 'after ${DateTime.now().difference(_connectedAt!).inSeconds}s';
    _log.info('Disconnect requested', detail: up);
    if (_connectedAt != null) {
      onTunnelDown?.call(EndedBy.user);
    } else if (_snapshot.isBusy) {
      // Pressed stop in the middle of a search: not a failure of the app, but
      // the user still ended up with no tunnel, and how often that happens is
      // worth knowing.
      _reportFailure(FailReason.cancelled);
    }
    _cancelled = true;
    // Forget the request, so a network change after a deliberate disconnect
    // does not helpfully bring the tunnel back up.
    _lastCandidates = const [];
    await _stop();
    _connectedAt = null;
    await ActiveSessionStore.clear();
    _emit(const TunnelSnapshot(phase: TunnelPhase.idle));
  }

  void stopTesting() => _testCancelled = true;

  /// Tests configs from this phone and reports which carry traffic.
  ///
  /// The server can only prove a config is alive from where the server sits.
  /// This answers the question that decides whether the user can use it.
  /// Reorders a test run so every country is reached early.
  ///
  /// The run measures [_batchSize] servers at a time, and the list arrives
  /// grouped: twenty consecutive rows are usually one or two countries. So
  /// Locations filled in at roughly **one country per batch**. Measured on a
  /// J7 from a cold start on 2026-10-13: first country at 45s, three at 64s,
  /// five at 118s -- about five minutes to fill fifteen, which is what the owner
  /// reported ("I was in Locations for five minutes").
  ///
  /// Taking one server from each country in turn means the first batch lands
  /// on up to twenty different countries, so the list is populated after one
  /// round instead of twenty. The run as a whole takes exactly as long and
  /// measures exactly the same servers -- only the order changes.
  ///
  /// A country's first number is whichever of its servers came up first, so
  /// it may not be its best. That is fine and self-correcting: the list keeps
  /// the best measurement per country, so the figures improve as the run
  /// continues. A number that improves beats an empty row for five minutes.
  /// Visible to tests only; the behaviour is worth pinning and the method is
  /// otherwise private.
  static List<VpnConfig> spreadByCountryForTest(List<VpnConfig> configs) =>
      _spreadByCountry(configs);

  static List<VpnConfig> _spreadByCountry(List<VpnConfig> configs) {
    final byCountry = <String, List<VpnConfig>>{};
    for (final config in configs) {
      // Unknown countries share one bucket rather than each becoming their
      // own, which would hand them the whole first round.
      byCountry.putIfAbsent(config.countryCode.toUpperCase(), () => []).add(config);
    }
    if (byCountry.length <= 1) return configs;

    final queues = byCountry.values.toList();
    final spread = <VpnConfig>[];
    for (var round = 0; spread.length < configs.length; round++) {
      for (final queue in queues) {
        if (round < queue.length) spread.add(queue[round]);
      }
    }
    return spread;
  }

  Future<Map<String, LocalTest>> testCandidates(
    List<VpnConfig> configs, {
    void Function(int done, int total, int working)? onProgress,
    void Function(Map<String, LocalTest> partial)? onBatch,
  }) async {
    if (_state != ServiceState.stopped) {
      _log.warn('Server test skipped', detail: 'a tunnel is currently up');
      return const {};
    }
    // The core being stopped is not enough. A connect spends most of its
    // minute with the core down between candidates, and a test starting in
    // one of those gaps ends by stopping the core -- which, measured on the
    // A54 at 02:06 on 2026-09-18, killed a tunnel the connect had just
    // brought up. The phase knows what the core cannot: that someone is
    // already working on a connection.
    if (_snapshot.isConnected || _snapshot.isBusy) {
      _log.warn('Server test skipped',
          detail: 'a connection is in progress (${_snapshot.phase.name})');
      return const {};
    }
    final subject =
        configs.where((c) => tunnelableTypes.contains(c.type)).toList();
    if (subject.isEmpty) return const {};

    _testing = true;
    _testCancelled = false;
    _log.info('Testing servers from this device',
        detail: '${subject.length} configs');

    final results = <String, LocalTest>{};
    await _ensureInitialized();

    // Which network these results are about, for the reports. Read while no
    // tunnel is up -- including the ghost network a teardown leaves behind,
    // which would label this run with the last tunnel's exit.
    final here = await _awaitNoVpn(const Duration(seconds: 5))
        ? await _readEgress(timeout: const Duration(seconds: 6))
        : null;
    lastAsn = here?.network;

    final reachable = (await _reachable(subject)).toSet();
    _log.info('Reachability filter',
        detail: '${reachable.length} of ${subject.length} accepted TCP');
    for (final config in subject) {
      if (!reachable.contains(config)) {
        results[config.id] = const LocalTest.unreachable();
      }
    }
    var done = subject.length - reachable.length;
    onProgress?.call(done, subject.length, 0);
    onBatch?.call(Map<String, LocalTest>.from(results));

    final ordered = _spreadByCountry(reachable.toList());
    var working = 0;
    // No _enoughWorking shortcut here, unlike the connect sweep: stopping at
    // ten leaves the rest of the list saying "Not tested" next to rows that
    // have a ping, which reads as the test having failed.
    for (var start = 0; start < ordered.length; start += _batchSize) {
      if (_testCancelled) break;
      final batch =
          ordered.sublist(start, min(start + _batchSize, ordered.length));
      final ranked = await _rank(batch);

      final byId = {for (final r in ranked) r.config.id: r};
      final partial = <String, LocalTest>{};
      for (final config in batch) {
        final hit = byId[config.id];
        final result = hit == null
            ? const LocalTest.noTraffic()
            : LocalTest.alive(hit.milliseconds, null);
        results[config.id] = result;
        partial[config.id] = result;
        if (hit != null) working++;
      }
      done += batch.length;
      onBatch?.call(partial);
      onProgress?.call(done, subject.length, working);
    }

    _testing = false;
    _log.good('Server test finished',
        detail: '$working of ${subject.length} carried traffic from here');
    return results;
  }

  // -- core interaction ----------------------------------------------------

  /// Runs [candidates] in proxy mode and asks the core to time each one.
  ///
  /// Replaces a hand-written SOCKS5 client, manual batching and a halving
  /// retry: sing-box measures a urltest group itself, in parallel, and reports
  /// per-outbound delays. No TUN device is created, so nothing here can
  /// disturb a connection or leave a descriptor behind.
  Future<List<({VpnConfig config, int milliseconds})>> _rank(
    List<VpnConfig> candidates, {
    bool retryOnlyIfSilent = false,
  }) async {
    if (candidates.isEmpty) return const [];

    final tags = <String, VpnConfig>{};
    final outbounds = <Map<String, dynamic>>[];
    for (var i = 0; i < candidates.length; i++) {
      final tag = 'node_$i';
      final outbound = SingboxOutbound.fromConfig(candidates[i], tag);
      if (outbound == null) continue;
      tags[tag] = candidates[i];
      outbounds.add(outbound);
    }
    if (outbounds.isEmpty) {
      _log.warn('Probe skipped', detail: 'no candidate could be converted');
      return const [];
    }
    _log.info('Probe starting', detail: '${outbounds.length} outbounds');

    final config = _probeConfig(outbounds);
    try {
      // Validated before it is run: a single malformed outbound used to take
      // the whole batch down with it, and the core will say so up front.
      await _client.checkConfig(config);
    } catch (e) {
      _log.warn('Probe config rejected', detail: '$e');
      return const [];
    }

    _delays.clear();
    _tested.clear();
    await _awaitPortFree();
    try {
      await _client.connect(SessionOptions(
        config: config,
        networkMode: NetworkMode.proxy,
        notification: const NotificationConfig(
          title: 'Verna VPN',
          channelName: 'VPN service',
          showTrafficStats: false,
          showStopButton: false,
        ),
      ));
      if (!await _awaitState(ServiceState.started, seconds: 10)) {
        _log.warn('Probe skipped', detail: 'core never reached started');
        return const [];
      }
      await Future<void>.delayed(const Duration(milliseconds: 600));
      for (var pass = 1; pass <= _probePasses; pass++) {
        await _client.urlTest(_groupTag);
        await _awaitGroupTested(outbounds.length);
        // Everyone answered, so a second race would only cost time.
        if (_delays.length >= outbounds.length) break;
        // A connection needs one server that works, not a complete ranking:
        // if anyone answered, try them before spending another pass.
        if (retryOnlyIfSilent && _delays.isNotEmpty) break;
        if (pass < _probePasses) {
          _log.info('Probe retrying',
              detail: '${_delays.length} of ${outbounds.length} answered');
        }
      }
      _log.info('Probe finished',
          detail: '${_tested.length} tested, ${_delays.length} answered');
    } catch (e) {
      _log.warn('Probe failed', detail: '$e');
      return const [];
    } finally {
      await _stop();
    }

    final ranked = <({VpnConfig config, int milliseconds})>[];
    _delays.forEach((tag, delay) {
      final config = tags[tag];
      if (config != null) ranked.add((config: config, milliseconds: delay));
    });
    // Plain-HTTP vless after the rest, as in [_reachable]: the probe fetches
    // from Cloudflare, so a Cloudflare-fronted config answers fast whether or
    // not it will carry anything once it is the tunnel.
    ranked.sort((a, b) {
      final pa = CandidateSelector.isPlainHttpVless(a.config) ? 1 : 0;
      final pb = CandidateSelector.isPlainHttpVless(b.config) ? 1 : 0;
      if (pa != pb) return pa.compareTo(pb);
      return a.milliseconds.compareTo(b.milliseconds);
    });
    return ranked;
  }

  /// Decides whether traffic is really leaving through the tunnel.
  ///
  /// Returns null when the tunnel is carrying traffic, or a short reason when
  /// it is not.
  ///
  /// This used to be `after.ip != before.ip`, and that comparison is not the
  /// question. A phone moving from mobile data to Wi-Fi changes its address;
  /// so does carrier NAT, on its own schedule. On an A54 on 2026-08-27 the app
  /// announced "Connected -- 31.171.101.93" -- the handset's own Iranian
  /// address -- and Chrome could not load a page, because the only thing the
  /// check had established was that two readings differed.
  ///
  /// Country is the honest test. It survives NAT rotation, it survives a
  /// change of network, and it is what the user is actually buying: an exit
  /// somewhere else. Where the server's own country is known, the exit has to
  /// match it; where it is not, the exit merely has to be somewhere other than
  /// where the phone started.
  /// Waits until Android reports no VPN network at all, up to [limit].
  ///
  /// False means one is still up, and therefore that anything measured now
  /// would describe that tunnel's path rather than this phone's network. The
  /// caller's job is then to record nothing rather than to record the wrong
  /// thing: an unmeasured network and a measured one must not look alike.
  /// Waits for Android to publish a VPN network, up to [limit].
  ///
  /// The mirror of [_awaitNoVpn]: there the question is whether the old
  /// tunnel has finally gone, here whether a new one has actually arrived.
  Future<bool> _awaitVpn(Duration limit) async {
    final deadline = DateTime.now().add(limit);
    while (true) {
      if (await NetworkStatus.vpnActive() == true) return true;
      if (!DateTime.now().isBefore(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  Future<bool> _awaitNoVpn(Duration limit) async {
    final deadline = DateTime.now().add(limit);
    while (true) {
      if (await NetworkStatus.vpnActive() != true) return true;
      if (!DateTime.now().isBefore(deadline)) {
        _log.warn('Egress reading skipped',
            detail: 'a VPN network is still up; it would measure that path');
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }

  String? _verifyEgress(_Egress? before, _Egress? after, VpnConfig config) {
    if (after == null) return 'no answer through the tunnel';

    final exit = after.country?.toUpperCase();
    final expected = config.countryCode.toUpperCase();
    final origin = before?.country?.toUpperCase();

    if (exit != null && expected.length == 2) {
      // The server says where it is; the tunnel has to agree.
      return exit == expected ? null : 'exit in $exit, server claims $expected';
    }

    if (exit != null && origin != null) {
      return exit == origin ? 'exit still in $exit' : null;
    }

    // No country from either reading -- fall back to the address, which is
    // weak but better than accepting anything.
    if (before?.ip != null && after.ip == before!.ip) {
      return 'address unchanged';
    }
    return null;
  }

  /// Waits for the core to finish testing all [expected] outbounds.
  ///
  /// urlTest returns the moment the core accepts the request -- the results
  /// then trickle in over several seconds. Returning on the first one, as this
  /// did, meant every server still being measured was recorded as dead: one
  /// row showed a ping and the rest of the list vanished.
  ///
  /// Ends on whichever comes first: every outbound tested, no new result for
  /// [_settleWindow] (the stragglers are servers that will not answer at all),
  /// or the hard ceiling.
  /// Whether the job the core is running for has been called off.
  ///
  /// Each job by its own flag. Both used to be checked together, and each
  /// flag outlives its job: `_cancelled` stays set after the user's last
  /// Disconnect, `_testCancelled` after a connect stopped the device test. So
  /// the device test run after any disconnect, and every connect that
  /// interrupted the device test, ended every probe batch at once with nobody
  /// answering. On the J7 on 2026-11-09 that was "2 of 284 carried traffic",
  /// batches of 20 finished in about a second against an 8 s floor -- and
  /// all the rest recorded as dead. In the code since 1.0.0.
  bool get _stopRequested => _testing ? _testCancelled : _cancelled;

  Future<void> _awaitGroupTested(int expected) async {
    final start = DateTime.now();
    final floor = start.add(_probeFloor);
    final deadline = start.add(_probeCeiling);
    var seen = -1;
    var lastChange = start;

    while (DateTime.now().isBefore(deadline)) {
      if (_stopRequested) return;

      // Counted on answers, not on the core's own "tested" stamp: a server
      // that will never answer looks identical to one still being tried, and
      // only the passage of time tells them apart.
      if (_delays.length != seen) {
        seen = _delays.length;
        lastChange = DateTime.now();
      }

      final past = DateTime.now().isAfter(floor);
      if (past && _delays.length >= expected) return;
      if (past && DateTime.now().difference(lastChange) > _settleWindow) return;

      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  /// Asks one server, through a local proxy, where traffic comes out.
  ///
  /// No TUN, so no VPN key in the status bar, and nothing for Android to tear
  /// down if the answer is no. A candidate that fails here is rejected before
  /// a VPN interface is ever requested, which is both quieter and cheaper: a
  /// dead server used to cost a full interface setup and teardown.
  ///
  /// The reading still has to satisfy [_verifyEgress] afterwards. This says
  /// the server carries traffic and resolves names; only the tunnel itself
  /// can say that the phone's whole route does.
  Future<_Egress?> _checkThroughProxy(
    VpnConfig config,
    List<String> failures,
  ) async {
    final outbound = SingboxOutbound.fromConfig(config, 'proxy');
    if (outbound == null) {
      failures.add('config could not be converted');
      return null;
    }
    final json = _checkConfig(outbound);
    try {
      await _awaitPortFree();
      await _client.checkConfig(json);
      await _client.connect(SessionOptions(
        config: json,
        networkMode: NetworkMode.proxy,
        notification: const NotificationConfig(
          title: 'Verna VPN',
          channelName: 'VPN service',
          showTrafficStats: false,
          showStopButton: false,
        ),
      ));
      if (!await _awaitState(ServiceState.started, seconds: 12)) {
        failures.add('the core did not start for the check');
        return null;
      }
      return await _readEgress(
        timeout: _verifyBudget,
        failures: failures,
        viaProxyPort: _probePort,
      );
    } catch (e) {
      failures.add('check failed: $e');
      return null;
    } finally {
      // Always: the tunnel that may follow needs this port, and a check
      // session left running would hold it.
      await _stop();
    }
  }

  Future<bool> _startTunnel(VpnConfig config) async {
    final outbound = SingboxOutbound.fromConfig(config, 'proxy');
    if (outbound == null) return false;
    final json = _tunnelConfig(outbound, config);
    try {
      await _awaitPortFree();
      await _client.checkConfig(json);
      if (bypassApps.isNotEmpty || lanDirect) {
        _log.info('Tunnel routing',
            detail: '${bypassApps.length} apps outside'
                '${lanDirect ? ', local network direct' : ''}');
      }
      await _client.connect(SessionOptions(
        config: json,
        networkMode: NetworkMode.vpn,
        perAppProxy: bypassApps.isEmpty
            ? null
            : PerAppProxyOptions(
                mode: PerAppProxyMode.exclude,
                packages: bypassApps,
              ),
        notification: NotificationConfig(
          // Reads left to right even on a Persian system: without the mark the
          // shell reorders the pieces around the pipe.
          title: '‎Verna VPN | ${_label(config)}',
          channelName: 'VPN service',
          showTrafficStats: true,
          showStopButton: true,
          stopButtonLabel: 'Disconnect',
        ),
      ));
      return _awaitState(ServiceState.started, seconds: 15);
    } catch (e) {
      _log.warn('Tunnel start failed', detail: '$e');
      return false;
    }
  }

  String _label(VpnConfig config) {
    final name =
        config.country.isNotEmpty ? config.country : config.countryCode;
    if (name.isEmpty) return 'Verna';
    final code = config.countryCode;
    return code.length == 2 ? '$name ${_flag(code)}' : name;
  }

  String _flag(String code) {
    const base = 0x1F1E6;
    final upper = code.toUpperCase();
    return String.fromCharCodes(
        [base + upper.codeUnitAt(0) - 0x41, base + upper.codeUnitAt(1) - 0x41]);
  }

  /// Stops the service and waits until the core has actually let go.
  ///
  /// "Stopped" arrives on the state stream before the core has released its
  /// command port, and starting the next candidate into that gap fails --
  ///
  ///   Start failed: listen command server: listen tcp 127.0.0.1:10086:
  ///   bind: address already in use
  ///
  /// -- and then keeps failing, because each attempt leaves another listener
  /// half-closed behind it. Every start after that times out at fifteen
  /// seconds. This is what turns "the first server did not work" into "connect
  /// and disconnect a few times and eventually it works": a search that should
  /// move on after one failure instead poisons every attempt that follows.
  ///
  /// The settle is short and unconditional. Skipping it when the state says
  /// stopped is exactly the mistake -- the state is what was wrong.
  /// Blocks until the core has had [_teardownSettle] since it last stopped.
  ///
  /// The settle used to live at the end of _stop(), which looked right and was
  /// not: _stop() returns immediately when the state already says stopped, so
  /// a start that followed a *probe* -- the device test stops the core dozens
  /// of times -- skipped the wait entirely and hit
  ///
  ///   listen tcp 127.0.0.1:10086: bind: address already in use
  ///
  /// The guard belongs at the start, where every path passes, rather than at
  /// the end of one of them.
  ///
  /// And it waits for Android to say the core service is gone, not only for
  /// the plugin's state: a start sent to a service that is still alive reuses
  /// it, and the core already in it is orphaned with both ports (see
  /// `CoreServices.kt`).
  Future<void> _awaitPortFree() async {
    final stopped = _stoppedAt;
    if (stopped != null) {
      final elapsed = DateTime.now().difference(stopped);
      if (elapsed < _teardownSettle) {
        await Future<void>.delayed(_teardownSettle - elapsed);
      }
    }
    if (!await _awaitCoreGone(const Duration(seconds: 4))) {
      _log.warn('Core still running before a start', detail: 'stopping it');
      try {
        await _client.disconnect();
      } catch (_) {
        // Then the wait below says so.
      }
      if (!await _awaitCoreGone(const Duration(seconds: 6))) {
        _log.warn('Core would not stop', detail: 'starting anyway');
      }
    }
    await _movePortsIfHeld();
  }

  /// True once no core service of this app is alive -- or when Android cannot
  /// say, which is what this used to assume every time.
  Future<bool> _awaitCoreGone(Duration limit) async {
    final deadline = DateTime.now().add(limit);
    while (true) {
      if (await NetworkStatus.coreRunning() != true) return true;
      if (!DateTime.now().isBefore(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  /// Moves to free ports after a start failed to bind its own.
  ///
  /// The waits above stop this app from leaving a core behind. This is for
  /// one that is already there -- every 1.0.9 phone that hit the bug, until
  /// its process ends -- and for any way of leaving one that is not known
  /// yet. It cannot be stopped from here; it can be stepped around.
  Future<void> _movePortsIfHeld() async {
    if (!_portsHeld) return;
    _portsHeld = false;
    final command = await _freePort();
    final probe = await _freePort();
    if (command == null || probe == null) return;
    _commandPort = command;
    _probePort = probe;
    await _reinitEngine();
    _log.warn('Core ports were held',
        detail: 'a core left running owns them; moved to $command and $probe');
  }

  static Future<int?> _freePort() async {
    try {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      return port;
    } on SocketException {
      return null;
    }
  }

  /// Stops the core, whatever the plugin's state says.
  ///
  /// This returned early when the state already read stopped -- and that state
  /// is the plugin's guess from its control link, which drops while a core is
  /// still running. Skipping the stop then is how a core was left running
  /// with nobody holding it. Stopping something already stopped costs nothing.
  Future<void> _stop() async {
    try {
      await _client.disconnect();
    } catch (_) {
      // Already gone.
    }
    await _awaitState(ServiceState.stopped, seconds: 8);
  }

  Future<bool> _awaitState(ServiceState want, {int seconds = 10}) async {
    final deadline = DateTime.now().add(Duration(seconds: seconds));
    while (DateTime.now().isBefore(deadline)) {
      if (_state == want) return true;
      if (_stopRequested && want == ServiceState.started) return false;
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    return _state == want;
  }

  // -- configs -------------------------------------------------------------

  /// A proxy-mode config whose outbounds sit in one urltest group.
  String _probeConfig(List<Map<String, dynamic>> outbounds) {
    return jsonEncode({
      'log': {'level': 'error'},
      'inbounds': [
        {
          // Mixed, not socks: the same port has to serve the core's own
          // urltest and the egress check, and Dart's HttpClient speaks HTTP
          // proxy, not SOCKS.
          'type': 'mixed',
          'tag': 'in',
          'listen': '127.0.0.1',
          'listen_port': _probePort,
        }
      ],
      'outbounds': [
        {
          'type': 'urltest',
          'tag': _groupTag,
          'outbounds': [for (final o in outbounds) o['tag'] as String],
          // Plain HTTP on purpose: a TLS handshake failing tells us about the
          // certificate, not about whether the proxy passes bytes.
          'url': 'http://cp.cloudflare.com/generate_204',
          'interval': '10m',
        },
        ...outbounds,
        {'type': 'direct', 'tag': 'direct'},
      ],
      'route': {
        'rules': [
          {'inbound': 'in', 'outbound': _groupTag}
        ]
      },
    });
  }

  /// The resolver, shared by the tunnel and by the proxy-mode check that now
  /// precedes it.
  ///
  /// One copy on purpose: the check exists to answer "will this server work",
  /// and a check that resolved names differently from the tunnel would be
  /// answering a different question. Everything here was learned the hard way
  /// in VPN mode -- see the notes inside.
  Map<String, dynamic> _dnsSection() => {
          // The 1.12 server format, not the `address:` one every share-config
          // tutorial still shows: sing-box 1.14 removed the legacy shape and
          // refuses the whole config over it, which surfaced here as a tunnel
          // that reported "the server didn't respond" without contacting one.
          'servers': [
            // DNS over HTTPS, on port 443.
            //
            // Two wrong answers came before this one. UDP needs the outbound to
            // relay UDP, and most free configs here are TCP-only, so every
            // query vanished. DoT fixed that but asks for port 853, and the
            // core's log showed those connections timing out at 5 and 10
            // seconds -- these proxies carry 443 and little else.
            //
            // DoH is the shape that matches what a censored network already
            // permits: it is a TCP connection to port 443 carrying what looks
            // like ordinary web traffic, which is precisely what the proxy
            // exists to move.
            {
              'tag': 'remote',
              'type': 'https',
              'server': '1.1.1.1',
              'detour': 'proxy',
            },
            // No detour: naming the direct outbound explicitly is rejected by
            // 1.14 ("detour to an empty direct outbound makes no sense"), and
            // direct is what a server without one does anyway.
            {'tag': 'local', 'type': 'udp', 'server': '8.8.8.8'},
            // The phone's own resolver, for one job only: finding the proxy
            // server itself. See default_domain_resolver below.
            {'tag': 'system', 'type': 'local'},
          ],
          // Resolved through the tunnel, so name lookups cannot leak to a
          // resolver that is being tampered with locally.
          'final': 'remote',
          'strategy': 'ipv4_only',
      };

  /// A proxy-mode config for one server: the same outbound and the same
  /// resolver as the tunnel, reached through a local port instead of a TUN.
  ///
  /// This is what lets a candidate be checked before Android is asked for a
  /// VPN interface. the owner, 2026-09-29: the key in the status bar means "a
  /// VPN is up" in every other app, and Verna was showing it while it was
  /// still looking for a server.
  String _checkConfig(Map<String, dynamic> outbound) {
    return jsonEncode({
      'log': {'level': 'warn'},
      'dns': _dnsSection(),
      'inbounds': [
        {
          'type': 'mixed',
          'tag': 'in',
          'listen': '127.0.0.1',
          'listen_port': _probePort,
        }
      ],
      'outbounds': [
        outbound,
        {'type': 'direct', 'tag': 'direct'},
      ],
      'route': {
        'auto_detect_interface': true,
        // As in the tunnel: the proxy's own address is found with the system
        // resolver, everything else through the proxy.
        'default_domain_resolver': 'system',
        'rules': [
          {'inbound': 'in', 'outbound': 'proxy'},
        ],
      },
    });
  }

  /// A VPN-mode config for one chosen server.
  String _tunnelConfig(Map<String, dynamic> outbound, VpnConfig config) {
    return jsonEncode({
      // Warnings too, not only errors: a DNS exchange failing inside the
      // tunnel is not always logged at error level, and the core's own account
      // of it is what tells a resolver problem apart from a dead server.
      'log': {'level': 'warn'},
      'dns': _dnsSection(),
      'inbounds': [
        {
          'type': 'tun',
          'tag': 'tun-in',
          'address': ['172.19.0.1/30'],
          // 1500 leaves no headroom for the tunnel's own framing: the TCP
          // handshake gets through and larger packets are dropped, which reads
          // as a connection that opens and then stalls.
          'mtu': 1400,
          'auto_route': true,
          'strict_route': false,
          'stack': 'mixed',
          // Not routed into the tunnel at all: the router's page, a printer
          // or a TV answer on the home network, not from abroad.
          if (lanDirect) 'route_exclude_address': _lanRanges,
        }
      ],
      'outbounds': [
        outbound,
        {'type': 'direct', 'tag': 'direct'},
      ],
      'route': {
        'auto_detect_interface': true,
        // How the core finds a server published under a name, not an address.
        //
        // Unset, it asked dns.final -- DNS over HTTPS *through the proxy*,
        // which cannot be reached before the proxy's address is known. Every
        // such server was dead in the tunnel while passing the device test,
        // whose config has no dns block and so uses the system resolver.
        // Measured on a J7 on 2026-09-13: a Trojan server under a .ir name
        // tested green at 226 ms, then "Tunnel carried no traffic -- 1.1.1.1:
        // connection reset; ip-api.com, api.ipify.org: connect timed out".
        // About one verified server in ten has a name for an address, and six
        // Trojan servers in ten do.
        //
        // The system resolver is what the device test already relies on, and
        // it leaks nothing a connection to that server would not show anyway.
        // Every other lookup still goes through the tunnel.
        'default_domain_resolver': 'system',
        'rules': [
          // Sniffing first, so the router can tell what a connection carries.
          {'action': 'sniff'},

          // Hijacked by port, not by protocol.
          //
          // `{'protocol': 'dns', 'action': 'hijack-dns'}` reads better and did
          // nothing: protocol matching depends on sniffing having identified
          // the payload, and a DNS query is one UDP packet that the router
          // never got to inspect. The core said so plainly once its own log
          // was being read --
          //
          //   inbound/tun[tun-in]: inbound packet connection to 172.19.0.2:53
          //   outbound/shadowsocks[proxy]: outbound packet connection to
          //                                172.19.0.2:53
          //
          // -- every query was being posted to the tunnel's own peer address
          // and then forwarded abroad as ordinary traffic, where nothing was
          // ever going to answer it. Port 53 is the one thing about a DNS
          // query that needs no interpretation.
          {'port': 53, 'action': 'hijack-dns'},

          // Kept as well: it costs nothing and catches DNS on odd ports once
          // sniffing has had its say.
          //
          // Routing DNS to an outbound forwards the raw UDP packet and hopes
          // something answers it; the dns block above is then never consulted,
          // so nothing resolves. Measured on a Galaxy J7 on 2026-08-27 with a
          // working Dutch exit: a raw address (208.95.112.1) returned a full
          // page through the tunnel, while api.ipify.org hung forever. Every
          // app had working connectivity and no names -- which is exactly what
          // "connected but nothing loads" looks like from the inside.
          //
          // The action hands the query to sing-box's own resolver instead,
          // which is what the dns block was written for.
          {'protocol': 'dns', 'action': 'hijack-dns'},

          // After DNS, which is addressed to the private 172.19.0.2: anything
          // private that still reaches the tunnel leaves directly.
          if (lanDirect) {'ip_is_private': true, 'outbound': 'direct'},
        ],
      },
    });
  }

  // -- measurement ---------------------------------------------------------

  /// Drops candidates whose server will not accept a TCP connection, ordered
  /// by how quickly it did.
  Future<List<VpnConfig>> _reachable(
    List<VpnConfig> candidates, {
    bool fallbackToAll = true,
  }) async {
    final checks = candidates.map((config) async {
      // Kept, untested, and sorted after everything that answered: see
      // [_udpTypes]. The core's probe decides whether they work.
      if (_udpTypes.contains(config.type)) {
        return (config: config, micros: 1 << 29);
      }
      final endpoint = CandidateSelector.endpointOf(config);
      if (endpoint == null) return (config: config, micros: 1 << 30);
      final stopwatch = Stopwatch()..start();
      try {
        final socket = await Socket.connect(endpoint.host, endpoint.port,
            timeout: const Duration(seconds: 4));
        stopwatch.stop();
        socket.destroy();
        return (config: config, micros: stopwatch.elapsedMicroseconds);
      } catch (_) {
        return null;
      }
    });

    // Fastest first, except plain-HTTP vless: its handshake is with a
    // Cloudflare edge, so it always looks fastest and almost never carries
    // traffic from Iran (see [CandidateSelector.isPlainHttpVless]). Kept,
    // only moved behind everything else that answered.
    final results = (await Future.wait(checks)).nonNulls.toList()
      ..sort((a, b) {
        final pa = CandidateSelector.isPlainHttpVless(a.config) ? 1 : 0;
        final pb = CandidateSelector.isPlainHttpVless(b.config) ? 1 : 0;
        if (pa != pb) return pa.compareTo(pb);
        return a.micros.compareTo(b.micros);
      });
    final live = results.map((r) => r.config).toList();
    // With [fallbackToAll], nothing reachable is read as "probably offline"
    // and the whole list comes back, which suits the server list. The connect
    // path turns it off: there, nothing reachable is an answer, and treating
    // it as "try everything" was the longest route to the same failure.
    if (live.isEmpty && fallbackToAll) return candidates;
    return live;
  }

  /// Asks, through the tunnel, where traffic is coming out.
  ///
  /// All probes at once, and the first useful answer wins.
  ///
  /// They used to be tried in turn, each with a twelve second budget for
  /// connecting and another twelve for reading. When a tunnel carried nothing
  /// -- the common case while searching -- every probe ran to its timeout
  /// before the next was tried, and rejecting one dead server took the best
  /// part of forty seconds. Measured on a J7: four candidates, thirty-seven
  /// seconds apart, which is most of why connecting felt like minutes.
  ///
  /// Racing them costs nothing extra: they are three small requests, and a
  /// tunnel that cannot answer any of them in [timeout] is not one worth
  /// waiting longer for.
  Future<_Egress?> _readEgress({
    required Duration timeout,
    List<String>? failures,
    int? viaProxyPort,
  }) async {
    // The comment above always described this; the code did not. It used
    // Future.wait, which returns when the *last* probe finishes -- and one
    // probe is 1.1.1.1, blocked from Iran, so outside the tunnel every reading
    // ran to its full timeout however fast ip-api answered. A Completer
    // returns on the first reading that carries a country.
    final answer = Completer<_Egress?>();
    final clients = <Dio>[];
    _Egress? partial;
    var pending = _egressProbes.length;

    void settle() {
      pending--;
      if (pending == 0 && !answer.isCompleted) answer.complete(partial);
    }

    for (final url in _egressProbes) {
      final dio = Dio(BaseOptions(
        connectTimeout: timeout,
        receiveTimeout: timeout,
        responseType: ResponseType.plain,
      ));
      if (viaProxyPort != null) {
        // Through the core's own listener, so the reading travels the server
        // being checked without a TUN. The name is resolved at the far end --
        // an HTTP proxy is asked for a host, not an address -- which is the
        // same lookup the tunnel would have to do.
        dio.httpClientAdapter = IOHttpClientAdapter(
          createHttpClient: () => HttpClient()
            ..findProxy = (_) => 'PROXY 127.0.0.1:$viaProxyPort',
        );
      }
      clients.add(dio);
      dio.get<String>(url).then<void>((res) {
        final reading = _parseEgress(res.data ?? '');
        if (reading == null) {
          failures?.add('${_hostOf(url)}: unreadable reply');
          return;
        }
        // A reading with a country settles the question at once; one without
        // only half answers it and is kept in case nothing better arrives.
        if (reading.country != null) {
          if (!answer.isCompleted) answer.complete(reading);
        } else {
          partial ??= reading;
        }
      }, onError: (Object e) {
        failures?.add('${_hostOf(url)}: ${_whyFailed(e)}');
      }).whenComplete(settle);
    }

    try {
      return await answer.future.timeout(
        timeout + const Duration(seconds: 2),
        onTimeout: () => partial,
      );
    } finally {
      // The losers are cut off rather than left to run out their timeouts in
      // the background, still holding sockets through a tunnel that may be
      // about to be torn down.
      for (final dio in clients) {
        dio.close(force: true);
      }
    }
  }

  /// Asked through a tunnel that just failed its egress check, by address, so
  /// no name has to resolve. Never used to pass a tunnel -- a tunnel whose
  /// names do not resolve is useless however well it carries bytes -- only to
  /// say why one failed.
  static const List<String> _dnsFreeProbes = [
    // ip-api.com by its address: not Cloudflare, no DNS. Answers means the
    // tunnel carries traffic and the failure is the resolver.
    'http://208.95.112.1/json',
    // Google's DNS-over-HTTPS, by address. Answers means a resolver other
    // than 1.1.1.1 would have worked through this server.
    'https://8.8.8.8/resolve?name=example.com&type=A',
  ];

  Future<String> _probeWithoutDns() async {
    final answers = await Future.wait([
      for (final url in _dnsFreeProbes) _probeOnce(url),
    ]);
    return 'without DNS: ${answers.join('; ')}';
  }

  Future<String> _probeOnce(String url) async {
    const timeout = Duration(seconds: 6);
    final dio = Dio(BaseOptions(
      connectTimeout: timeout,
      receiveTimeout: timeout,
      responseType: ResponseType.plain,
    ));
    try {
      final res = await dio.get<String>(url);
      return '${_hostOf(url)}: answered ${res.statusCode}';
    } catch (e) {
      return '${_hostOf(url)}: ${_whyFailed(e)}';
    } finally {
      dio.close(force: true);
    }
  }

  static String _hostOf(String url) => Uri.tryParse(url)?.host ?? url;

  /// A probe's failure in the fewest words that still separate the causes: a
  /// name that would not resolve points at DNS inside the tunnel, a timeout at
  /// a route that swallows the connection, a handshake error at something
  /// rewriting it.
  static String _whyFailed(Object error) {
    if (error is DioException) {
      final inner = error.error;
      if (inner is SocketException) {
        if (inner.message.toLowerCase().contains('host lookup')) {
          return 'name did not resolve';
        }
        return 'socket: ${inner.osError?.message ?? inner.message}';
      }
      if (inner is HandshakeException) return 'TLS handshake failed';
      return switch (error.type) {
        DioExceptionType.connectionTimeout => 'connect timed out',
        DioExceptionType.receiveTimeout => 'no reply in time',
        DioExceptionType.sendTimeout => 'send timed out',
        DioExceptionType.badResponse =>
          'HTTP ${error.response?.statusCode ?? '?'}',
        DioExceptionType.cancel => 'cut off',
        _ => error.type.name,
      };
    }
    return error.runtimeType.toString();
  }

  _Egress? _parseEgress(String body) {
    if (body.contains('ip=')) {
      String? ip;
      String? loc;
      for (final line in body.split('\n')) {
        if (line.startsWith('ip=')) ip = line.substring(3).trim();
        if (line.startsWith('loc=')) loc = line.substring(4).trim();
      }
      if (ip != null) return _Egress(ip, loc);
    }
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final ip = (decoded['query'] ?? decoded['ip']) as String?;
        final country = decoded['countryCode'] as String?;
        // "AS44244 Iran Cell Service and Communication Company" -- the number
        // is the stable part; the name changes spelling between lookups.
        final asn = (decoded['as'] as String?)?.split(' ').first;
        if (ip != null) return _Egress(ip, country, asn);
      }
    } catch (_) {
      // Not JSON.
    }
    return null;
  }

  void dispose() {
    _cancelled = true;
    _serviceStateSub?.cancel();
    _trafficSub?.cancel();
    _groupSub?.cancel();
    _faultSub?.cancel();
    _coreLogSub?.cancel();
    _networkSub?.cancel();
    _network.dispose();
    _controller.close();
    _client.dispose();
  }
}

class _Egress {
  const _Egress(this.ip, this.country, [this.network]);
  final String ip;
  final String? country;

  /// The autonomous system the reading came from -- "AS44244" for Irancell,
  /// "AS29049" for a Delta Telecom home line, and so on.
  ///
  /// Free, because ip-api.com returns it in the same response the egress check
  /// already asks for. It is what makes a remembered server meaningful: the
  /// question is never "did this config work" but "did it work here".
  final String? network;
}
