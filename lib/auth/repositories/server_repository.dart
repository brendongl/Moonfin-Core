import 'dart:async';

import 'package:dio/dio.dart';
import 'package:server_core/server_core.dart';
import 'package:uuid/uuid.dart';

import '../../data/services/client_certificate_service.dart';
import '../../data/services/media_server_client_factory.dart';
import '../../sipflix/sipflix_servers.dart';
import '../../util/server_url.dart';
import '../models/server.dart';
import '../models/server_addition_state.dart';
import '../store/authentication_store.dart';
import '../store/client_certificate_store.dart';

class ServerRepository {
  final AuthenticationStore _authStore;
  final MediaServerClientFactory _clientFactory;
  final ClientCertificateStore? _certStore;

  final List<Server> _servers = [];
  final _stateController = StreamController<ServerAdditionState>.broadcast();

  ServerRepository(this._authStore, this._clientFactory, [this._certStore]);

  List<Server> get servers => List.unmodifiable(_servers);
  Stream<ServerAdditionState> get additionState => _stateController.stream;

  /// The most recent server that couldn't be added, for a caller that only
  /// sees the null result.
  ServerUnableToConnect? get lastFailure => _lastFailure;
  ServerUnableToConnect? _lastFailure;

  static const _defaultPorts = [8096, 8920];

  Future<void> loadStoredServers() async {
    final stored = _authStore.getServers();
    _servers.clear();

    // Group stored servers by endpoint identity first, instead of deciding
    // keep/drop as we walk the list. The old pass removed every later
    // server that collided with an earlier one on the assumption the first
    // one seen was always the "real" one — but stored-server order isn't a
    // reliable proxy for "has an account on it", and a wipe that drops the
    // wrong half of a collision (or, via a bug elsewhere, every member of a
    // group) deletes real users with no recovery. See
    // wiki/sipflix/... "Switch User -> Select Server wipes auth store".
    final groups = <String, List<Server>>{};
    for (final server in stored) {
      final normalizedAddress = normalizeServerBaseUrl(server.address);
      final normalizedServer =
          normalizedAddress != server.address && normalizedAddress.isNotEmpty
          ? server.copyWith(address: normalizedAddress)
          : server;

      if (normalizedAddress != server.address && normalizedAddress.isNotEmpty) {
        await _authStore.putServer(normalizedServer);
      }

      final endpointKey = _endpointIdentity(normalizedServer.address);
      groups.putIfAbsent(endpointKey, () => []).add(normalizedServer);
    }

    for (final group in groups.values) {
      if (group.length == 1) {
        _servers.add(group.first);
        continue;
      }

      // Multiple stored records resolve to the same endpoint. Prefer a
      // record that actually has signed-in users over one that doesn't,
      // rather than whichever happened to be first in storage order.
      Server? winner;
      for (final candidate in group) {
        if (_authStore.getUsers(candidate.id).isNotEmpty) {
          winner = candidate;
          break;
        }
      }
      winner ??= group.first;
      _servers.add(winner);

      for (final loser in group) {
        if (loser.id == winner.id) continue;
        if (_authStore.getUsers(loser.id).isNotEmpty) {
          // Never silently delete an account. If a second duplicate also
          // has users, keep both rather than destroy either one — a
          // leftover duplicate server row is a far smaller problem than a
          // dropped login.
          _servers.add(loser);
          continue;
        }
        await _authStore.removeServer(loser.id);
      }
    }

    // Defensive invariant: deduping must never turn a non-empty stored list
    // into an empty in-memory one. If it ever would (a bug in the grouping
    // above, or a future change), fail safe by keeping everything that was
    // stored instead of wiping the user's accounts.
    if (stored.isNotEmpty && _servers.isEmpty) {
      _servers.addAll(stored);
    }

    // Sipflix: every server list reads this one, so order it here — AlphaV2,
    // Delta, iDuck, Silo, then anything else in stored order.
    final ordered = SipflixServers.inListOrder(_servers);
    _servers
      ..clear()
      ..addAll(ordered);
  }

  Server? getServer(String serverId) {
    final index = _servers.indexWhere((s) => s.id == serverId);
    return index >= 0 ? _servers[index] : null;
  }

  Future<Server?> addServer(String address) async {
    final enteredAddress = address;
    address = normalizeServerBaseUrl(address.trim());
    if (address.isEmpty) {
      return null;
    }

    final candidates = _buildCandidates(address);
    _stateController.add(ServerConnecting(address: address));

    String? lastCandidate;
    String? lastErrorType;
    int? lastStatusCode;
    String? lastErrorMessage;
    String? untrustedCandidate;
    String? clientCertCandidate;
    String? possibleClientCertCandidate;

    for (final candidate in candidates) {
      try {
        final (info, serverType, resolvedUrl) = await _probeServer(candidate);
        final serverAddress = resolvedUrl.isNotEmpty ? resolvedUrl : candidate;

        final existingIndex = _servers.indexWhere(
          (s) =>
              s.address == serverAddress ||
              _endpointIdentity(s.address) == _endpointIdentity(serverAddress),
        );
        if (existingIndex >= 0) {
          final existing = _servers[existingIndex];
          final displayAddress = serverDisplayAddress(
            enteredAddress: enteredAddress,
            resolvedAddress: existing.address,
          );
          final updated = existing.copyWith(
            name: info['ServerName'] as String? ?? existing.name,
            displayAddress: displayAddress,
            clearDisplayAddress: displayAddress == null,
            version: info['Version'] as String? ?? existing.version,
            serverType: serverType,
            dateLastAccessed: DateTime.now(),
          );
          await _authStore.putServer(updated);
          _servers[existingIndex] = updated;
          _stateController.add(
            ServerConnected(id: updated.id, publicInfo: info),
          );
          return updated;
        }

        final displayAddress = serverDisplayAddress(
          enteredAddress: enteredAddress,
          resolvedAddress: serverAddress,
        );
        final server = Server(
          id: const Uuid().v4(),
          name: info['ServerName'] as String? ?? displayAddress ?? address,
          address: serverAddress,
          displayAddress: displayAddress,
          version: info['Version'] as String? ?? '',
          serverType: serverType,
          loginDisclaimer: info['LoginDisclaimer'] as String?,
          setupCompleted: info['StartupWizardCompleted'] as bool? ?? true,
          dateAdded: DateTime.now(),
        );

        await _authStore.putServer(server);
        _servers.add(server);
        _stateController.add(ServerConnected(id: server.id, publicInfo: info));
        return server;
      } on DioException catch (e) {
        final status = e.response?.statusCode;
        final detail =
            e.response?.data?.toString() ?? e.message ?? e.error?.toString();
        lastCandidate = candidate;
        lastErrorType = e.type.name;
        lastStatusCode = status;
        lastErrorMessage = detail;
        if (isUntrustedCertificate(e)) untrustedCandidate ??= candidate;
        if (isClientCertificateRejected(e)) clientCertCandidate ??= candidate;
        if (candidate.startsWith('https:') && _reachedServer(e)) {
          possibleClientCertCandidate ??= candidate;
        }
      } catch (e) {
        lastCandidate = candidate;
        lastErrorType = 'exception';
        lastStatusCode = null;
        lastErrorMessage = e.toString();
      }
    }

    final failure = ServerUnableToConnect(
      candidatesTried: candidates,
      lastCandidate: lastCandidate,
      lastErrorType: lastErrorType,
      lastStatusCode: lastStatusCode,
      lastErrorMessage: lastErrorMessage,
      untrustedCandidate: untrustedCandidate,
      clientCertCandidate: clientCertCandidate,
      possibleClientCertCandidate: possibleClientCertCandidate,
    );
    _lastFailure = failure;
    _stateController.add(failure);
    return null;
  }

  /// Adds [server] as is, or replaces the one with its id, for servers that
  /// can't go through the [addServer] probe.
  Future<void> saveServer(Server server) async {
    _servers.removeWhere((s) => s.id == server.id);
    _servers.add(server);
    await _authStore.putServer(server);
  }

  Future<void> updateServer(Server server) async {
    final index = _servers.indexWhere((s) => s.id == server.id);
    if (index >= 0) {
      _servers[index] = server;
    }
    await _authStore.putServer(server);
  }

  Future<void> deleteServer(String serverId) async {
    final removed = getServer(serverId);
    _servers.removeWhere((s) => s.id == serverId);
    _clientFactory.removeClient(serverId);
    await _authStore.removeServer(serverId);
    final certStore = _certStore;
    if (removed == null || certStore == null) return;
    final host = Uri.tryParse(removed.address)?.host ?? '';
    if (clientCertificateFor(host) == null ||
        _servers.any((s) => Uri.tryParse(s.address)?.host == host)) {
      return;
    }
    await removeClientCertificate(certStore, host);
  }

  Future<(Map<String, dynamic>, ServerType, String)> _probeServer(
    String baseUrl,
  ) async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 15),
        followRedirects: false,
        validateStatus: (status) => status != null && status < 400,
      ),
    );
    configureServerDio(dio);

    try {
      final result = await probeServerPublicInfo(dio, baseUrl);
      if (result == null) {
        throw const FormatException('No Jellyfin or Emby server at this address');
      }
      return (
        result.info,
        result.serverType,
        normalizeServerBaseUrl(result.resolvedBaseUrl),
      );
    } finally {
      dio.close();
    }
  }

  /// Whether [e] came after something answered at the address. A refused,
  /// unreachable, timed out or unresolved connection means nothing is
  /// listening there. The OS message is localised, so it goes by errno.
  static bool _reachedServer(DioException e) {
    if (e.type == DioExceptionType.connectionTimeout) return false;
    final reason = '${e.error}';
    if (reason.contains('Failed host lookup')) return false;
    final errno = int.tryParse(
      _errnoPattern.firstMatch(reason)?.group(1) ?? '',
    );
    return errno == null || !_unreachableErrnos.contains(errno);
  }

  static final _errnoPattern = RegExp(r'errno = (\d+)');

  /// Connection refused, network down, network or host unreachable and timed
  /// out, as Linux and Android, Apple platforms and Windows number them.
  static const _unreachableErrnos = {
    111, 100, 101, 113, 110, // Linux, Android
    61, 50, 51, 65, 60, // macOS, iOS
    10061, 10050, 10051, 10065, 10060, 1225, 1231, 1232, // Windows
  };

  List<String> _buildCandidates(String address) {
    final candidates = <String>{};

    void addCandidate(String value) {
      final normalized = normalizeServerBaseUrl(value);
      if (normalized.isNotEmpty) {
        candidates.add(normalized);
      }
    }

    final explicitScheme =
        address.startsWith('http://') || address.startsWith('https://');
    final parseTarget = explicitScheme ? address : 'https://$address';
    final parsed = Uri.tryParse(parseTarget);

    if (parsed == null || parsed.host.isEmpty) {
      addCandidate(address);
      return candidates.toList();
    }

    String buildCandidate(String scheme, {int? port}) {
      final candidate = Uri(
        scheme: scheme,
        host: parsed.host,
        port: port,
        path: parsed.path,
      );
      return candidate.toString();
    }

    if (explicitScheme) {
      final preferredScheme = parsed.scheme.toLowerCase() == 'http'
          ? 'http'
          : 'https';
      final fallbackScheme = preferredScheme == 'https' ? 'http' : 'https';

      if (parsed.hasPort) {
        addCandidate(buildCandidate(preferredScheme, port: parsed.port));
        addCandidate(buildCandidate(fallbackScheme, port: parsed.port));
        return candidates.toList();
      }

      addCandidate(buildCandidate(preferredScheme));
      addCandidate(buildCandidate(fallbackScheme));

      for (final port in _defaultPorts) {
        addCandidate(buildCandidate(preferredScheme, port: port));
      }
      for (final port in _defaultPorts) {
        addCandidate(buildCandidate(fallbackScheme, port: port));
      }
      return candidates.toList();
    }

    if (parsed.hasPort) {
      addCandidate(buildCandidate('https', port: parsed.port));
      addCandidate(buildCandidate('http', port: parsed.port));
      return candidates.toList();
    }

    addCandidate(buildCandidate('https'));
    addCandidate(buildCandidate('http'));

    for (final port in _defaultPorts) {
      addCandidate(buildCandidate('https', port: port));
    }
    for (final port in _defaultPorts) {
      addCandidate(buildCandidate('http', port: port));
    }
    return candidates.toList();
  }

  String _endpointIdentity(String address) {
    final normalized = normalizeServerBaseUrl(address);
    final parseTarget =
        normalized.startsWith('http://') || normalized.startsWith('https://')
        ? normalized
        : 'https://$normalized';

    final uri = Uri.tryParse(parseTarget);
    if (uri == null || uri.host.isEmpty) {
      return normalized.toLowerCase();
    }

    final host = uri.host.toLowerCase();
    final path = uri.path.isEmpty ? '' : uri.path;
    final port = uri.hasPort
        ? uri.port
        : (uri.scheme == 'http'
              ? 80
              : uri.scheme == 'https'
              ? 443
              : null);

    return '$host:${port ?? ''}$path';
  }

  void dispose() {
    _stateController.close();
  }
}
