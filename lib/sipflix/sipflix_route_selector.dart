import 'dart:async';
import 'dart:convert';

import 'package:get_it/get_it.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../auth/repositories/server_repository.dart';
import '../auth/repositories/session_repository.dart';
import '../data/services/cast/cast_service.dart';
import '../data/services/media_server_client_factory.dart';
import '../preference/user_preferences.dart';
import 'sipflix_bandwidth_probe.dart';
import 'sipflix_perf_trace.dart';
import 'sipflix_connection_manager.dart';
import 'sipflix_route_pin.dart';
import 'sipflix_servers.dart';

/// An immutable identity snapshot. The token is private app state, never logged.
class SipflixRouteSession {
  const SipflixRouteSession({
    required this.serverId,
    required this.userId,
    required this.token,
    required this.address,
    required this.clientIdentity,
    required this.routes,
  });

  final String serverId;
  final String userId;
  final String token;
  final String address;
  final Object clientIdentity;
  final List<SipflixRouteDef> routes;

  bool sameSession(SipflixRouteSession? other) =>
      other != null &&
      serverId == other.serverId &&
      userId == other.userId &&
      token == other.token &&
      identical(clientIdentity, other.clientIdentity);
}

typedef SipflixRouteProbe = Future<SipflixRouteMeasurement?> Function(
  SipflixRouteDef route,
  String token,
  bool Function() isCancelled,
);

/// Refreshes routes on sign-in, home visits and app resume, without a timer.
/// Each invocation measures every route once, sequentially, up to 10 seconds
/// each. A successful check lasts four hours; failures wait 15 minutes before
/// an event can retry. Playback or session changes cancel the attempt. The
/// independent throughput samples choose the route; no bitrate setting changes.
class SipflixRouteSelector {
  SipflixRouteSelector({
    required SipflixRouteSession? Function() currentSession,
    required bool Function() playbackBusy,
    required SipflixRouteProbe probe,
    required Future<bool> Function(
      SipflixRouteSession session,
      SipflixRouteDef route,
      bool Function() stillCurrent,
    )
    apply,
    DateTime Function()? now,
    bool Function(String serverRef)? isPinned,
    this.routeTimeout = const Duration(seconds: 10),
  }) : _currentSession = currentSession,
       _isPinned = isPinned ?? SipflixRoutePin.isPinned,
       _playbackBusy = playbackBusy,
       _probe = probe,
       _apply = apply,
       _now = now ?? DateTime.now;

  static const ttl = Duration(hours: 4);
  static const failureCooldown = Duration(minutes: 15);
  final Duration routeTimeout;
  final SipflixRouteSession? Function() _currentSession;
  final bool Function() _playbackBusy;
  final SipflixRouteProbe _probe;
  final Future<bool> Function(
    SipflixRouteSession,
    SipflixRouteDef,
    bool Function(),
  )
  _apply;
  final DateTime Function() _now;

  /// A manually pinned server is never measured or moved automatically.
  final bool Function(String serverRef) _isPinned;
  final Map<String, ({DateTime at, bool success, String address})> _checks = {};
  final Map<String, ({DateTime at, String address, double mbps})> _health = {};
  Completer<void>? _idle;
  bool _running = false;
  bool _bandwidthMeasurementActive = false;
  int _generation = 0;

  bool get isRunning => _running;

  static String _healthKey(String serverRef) =>
      SipflixServers.defForRef(serverRef)?.recordId ?? serverRef;

  void noteMeasurement(String serverRef, String address, double mbps) {
    if (mbps.isFinite && mbps > 0) {
      _health[_healthKey(serverRef)] = (
        at: _now(),
        address: address,
        mbps: mbps,
      );
      unawaited(_persistChecks());
    }
  }

  /// Loads saved measurements so [needsPreflight] can trust them after a
  /// restart. Called once at startup.
  Future<void> warmUp() => _loadPersistedChecks();

  /// The last measured speed of [address] for this server, if it is within
  /// [ttl]. Lets Auto bitrate reuse a route measurement instead of
  /// downloading its own probe on the first play after every app start.
  double? freshMbps(String serverRef, String address) {
    final health = _health[_healthKey(serverRef)];
    if (health == null || health.address != address) return null;
    final age = _now().difference(health.at);
    if (age.isNegative || age >= ttl) return null;
    return health.mbps;
  }

  bool needsPreflight(String serverRef, String address, double requiredMbps) {
    // The viewer chose this route by hand: adaptive preflight must not
    // second-guess it on every play. Explicit checks still run (and warn).
    if (_isPinned(serverRef)) return false;
    final health = _health[_healthKey(serverRef)];
    if (health == null || health.address != address) return true;
    final age = _now().difference(health.at);
    return age.isNegative || age >= ttl || health.mbps < requiredMbps;
  }

  Future<void> cancelAndWait() async {
    cancel();
    await _idle?.future;
  }

  /// Shares the link with the existing Auto bitrate probe. This synchronous
  /// reservation prevents home/resume from starting route probes mid-sample.
  bool beginBandwidthMeasurement() {
    if (_running || _bandwidthMeasurementActive) return false;
    _bandwidthMeasurementActive = true;
    return true;
  }

  void endBandwidthMeasurement() => _bandwidthMeasurementActive = false;

  /// Cancels any in-flight work when the app leaves the foreground.
  void cancel() => _generation++;

  /// Successful checks survive an app restart. Without this every cold start
  /// re-measured all three routes (~36 MB) while Home was still loading.
  static const String _persistKey = 'sipflix_route_checks_v1';
  bool _persistedLoaded = false;

  Future<void> _loadPersistedChecks() async {
    if (_persistedLoaded) return;
    _persistedLoaded = true;
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_persistKey);
      if (raw == null) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final health = map.remove('_health');
      if (health is Map) {
        health.forEach((key, value) {
          if (key is! String || _health.containsKey(key) || value is! Map) return;
          final at = value['at'];
          final address = value['address'];
          final mbps = value['mbps'];
          if (at is! int || address is! String || mbps is! num) return;
          _health[key] = (
            at: DateTime.fromMillisecondsSinceEpoch(at),
            address: address,
            mbps: mbps.toDouble(),
          );
        });
      }
      map.forEach((key, value) {
        if (_checks.containsKey(key) || value is! Map) return;
        final at = value['at'];
        final address = value['address'];
        if (at is! int || address is! String) return;
        _checks[key] = (
          at: DateTime.fromMillisecondsSinceEpoch(at),
          success: true,
          address: address,
        );
      });
    } catch (_) {}
  }

  Future<void> _persistChecks() async {
    try {
      final out = <String, Object>{
        for (final e in _checks.entries)
          if (e.value.success)
            e.key: {
              'at': e.value.at.millisecondsSinceEpoch,
              'address': e.value.address,
            },
        // Stream Preflight reads this; without it the first play after every
        // app start re-measured all three routes (16 MB each).
        '_health': {
          for (final e in _health.entries)
            e.key: {
              'at': e.value.at.millisecondsSinceEpoch,
              'address': e.value.address,
              'mbps': e.value.mbps,
            },
        },
      };
      await (await SharedPreferences.getInstance())
          .setString(_persistKey, jsonEncode(out));
    } catch (_) {}
  }

  Future<SipflixRouteDef?> refreshIfStale({bool force = false}) async {
    if (_running || _bandwidthMeasurementActive || _playbackBusy()) return null;
    await _loadPersistedChecks();
    if (_running || _bandwidthMeasurementActive || _playbackBusy()) return null;
    final session = _currentSession();
    // DUMB/Silo has one Jellyfin route: never send it the Emby speed endpoint.
    if (session == null || session.routes.length < 2) return null;
    // Manual pin wins over every automatic trigger, including the forced
    // refresh after sign-in.
    if (_isPinned(session.serverId)) return null;
    final key = '${session.serverId}/${session.userId}';
    final last = _checks[key];
    if (!force && last != null && last.address == session.address) {
      final age = _now().difference(last.at);
      if (!age.isNegative && age < (last.success ? ttl : failureCooldown)) {
        SipflixPerfTrace.mark(
          'route probe skipped (last check ${age.inMinutes} min ago)',
        );
        return null;
      }
    }
    SipflixPerfTrace.mark('route probe start (force=$force)');
    _running = true;
    _idle = Completer<void>();
    final generation = _generation;
    bool stillCurrent() {
      final current = _currentSession();
      return generation == _generation &&
          !_playbackBusy() &&
          // A manual pick made while probes run cancels the automatic apply.
          !_isPinned(session.serverId) &&
          session.sameSession(current) &&
          current!.address == session.address;
    }

    try {
      SipflixRouteDef? best;
      var bestMbps = 0.0;
      for (final route in session.routes) {
        if (!stillCurrent()) return null;
        var timedOut = false;
        SipflixRouteMeasurement? measured;
        try {
          measured =
              await _probe(
                    route,
                    session.token,
                    () => timedOut || !stillCurrent(),
                  )
                  .then<SipflixRouteMeasurement?>(
                    (value) => value,
                    onError: (Object error, StackTrace stack) => null,
                  )
                  .timeout(
                    routeTimeout,
                    onTimeout: () {
                      timedOut = true;
                      return null;
                    },
                  );
        } catch (_) {
          // One unreachable route must not prevent trying the remaining ones.
        }
        if (!stillCurrent()) return null;
        final mbps = measured?.sustainedMbps ?? 0;
        if (!mbps.isFinite || mbps <= 0) continue;
        if (mbps > bestMbps ||
            (mbps == bestMbps && route.url == session.address)) {
          best = route;
          bestMbps = mbps;
        }
      }
      if (!stillCurrent()) return null;
      if (best == null) {
        _checks[key] = (at: _now(), success: false, address: session.address);
        return null;
      }
      if (best.url != session.address &&
          !await _apply(session, best, stillCurrent)) {
        return null;
      }
      final current = _currentSession();
      if (generation != _generation ||
          !session.sameSession(current) ||
          current!.address != best.url)
        return null;
      noteMeasurement(session.serverId, best.url, bestMbps);
      _checks[key] = (at: _now(), success: true, address: best.url);
      unawaited(_persistChecks());
      SipflixPerfTrace.mark(
        'route probe done: ${best.id} ${bestMbps.toStringAsFixed(1)} Mbps',
      );
      return best;
    } catch (_) {
      // Route optimisation is best effort; a working session must stay usable.
      if (stillCurrent()) {
        _checks[key] = (at: _now(), success: false, address: session.address);
      }
      return null;
    } finally {
      _running = false;
      _idle?.complete();
      _idle = null;
    }
  }

  /// Only a fully activated, matching client may lend credentials to probes.
  /// Session switching retargets the client before publishing active IDs.
  static SipflixRouteSession? coherentSession({
    required SessionState state,
    required String? serverId,
    required String? userId,
    required String? clientUserId,
    required String? token,
    required String address,
    required ServerType serverType,
    required Object clientIdentity,
  }) {
    if (state != SessionState.ready ||
        serverId == null ||
        userId == null ||
        userId.isEmpty ||
        clientUserId != userId ||
        token == null ||
        token.isEmpty ||
        serverType != ServerType.emby) {
      return null;
    }
    final def = SipflixServers.defForRef(serverId);
    final clientDef = SipflixServers.defForRef(address);
    if (def == null ||
        clientDef?.recordId != def.recordId ||
        def.routes.length < 2) {
      return null;
    }
    return SipflixRouteSession(
      serverId: serverId,
      userId: userId,
      token: token,
      address: address,
      clientIdentity: clientIdentity,
      routes: def.routes,
    );
  }

  factory SipflixRouteSelector.live() {
    final getIt = GetIt.instance;
    final probe = SipflixBandwidthProbe();
    SipflixRouteSession? current() {
      if (!getIt.isRegistered<SessionRepository>() ||
          !getIt.isRegistered<MediaServerClient>())
        return null;
      final session = getIt<SessionRepository>();
      final client = getIt<MediaServerClient>();
      return coherentSession(
        state: session.state,
        serverId: session.activeServerId,
        userId: session.activeUserId,
        clientUserId: client.userId,
        token: client.accessToken,
        address: client.baseUrl,
        serverType: client.serverType,
        clientIdentity: client,
      );
    }

    return SipflixRouteSelector(
      currentSession: current,
      playbackBusy: () {
        if (getIt.isRegistered<CastService>() &&
            getIt<CastService>().activeKind != null)
          return true;
        if (!getIt.isRegistered<PlaybackManager>()) return false;
        final manager = getIt<PlaybackManager>();
        // Paused, queued and resolving sessions count too, not just isPlaying.
        return manager.queueService.currentItem != null ||
            (manager.bringupState.phase != PlaybackBringupPhase.idle &&
                manager.bringupState.phase != PlaybackBringupPhase.failed);
      },
      probe: (route, token, cancelled) => probe.measureRoute(
        baseUrl: route.url,
        accessToken: token,
        isCancelled: cancelled,
      ),
      apply: (session, route, stillCurrent) async {
        final repo = getIt<ServerRepository>();
        final server = repo.getServer(session.serverId);
        if (server == null || !stillCurrent()) return false;
        // A cached bitrate belongs to the old route. Invalidate before changing
        // it; do not touch the viewer's explicit bitrate setting.
        await getIt<UserPreferences>().set(
          UserPreferences.measuredBandwidthAt,
          0,
        );
        return SipflixConnectionManager.applyAutomaticRoute(
          server,
          route,
          repo,
          getIt<MediaServerClientFactory>(),
          stillCurrent: stillCurrent,
        );
      },
    );
  }
}
