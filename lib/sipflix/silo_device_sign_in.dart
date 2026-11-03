import 'package:dio/dio.dart';

import '../auth/models/server.dart';
import '../util/server_url.dart';
import 'sipflix_servers.dart';

/// A Silo device sign-in request: the 8-digit code the person approves on
/// https://s.sipflix.net/activate (or in the Silo phone app).
class SiloDeviceCode {
  /// Secret the TV polls with. Never shown.
  final String deviceCode;

  /// Eight digits, no separator.
  final String userCode;
  final String verificationUri;
  final String verificationUriComplete;
  final Duration interval;

  /// Server clock. Compare server times with it, never the box's clock (TV
  /// boxes often boot with a wrong time).
  final DateTime expiresAt;
  final Duration expiresIn;

  const SiloDeviceCode({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUri,
    required this.verificationUriComplete,
    required this.interval,
    required this.expiresAt,
    required this.expiresIn,
  });

  /// "4821 7730", the way Silo itself shows it.
  String get displayCode => SiloDeviceSignIn.formatUserCode(userCode);
}

sealed class SiloPollResult {
  const SiloPollResult();
}

class SiloPollPending extends SiloPollResult {
  /// The server can move the deadline when an approver opens the request.
  final DateTime? expiresAt;
  const SiloPollPending({this.expiresAt});
}

class SiloPollApproved extends SiloPollResult {
  /// Native Silo session token. Only used to approve the Jellyfin Quick
  /// Connect code, then ended.
  final String accessToken;
  const SiloPollApproved(this.accessToken);
}

/// denied, consumed, canceled or expired: start a new request.
class SiloPollEnded extends SiloPollResult {
  final String status;
  const SiloPollEnded(this.status);
}

class SiloSignInException implements Exception {
  final String message;
  const SiloSignInException(this.message);
  @override
  String toString() => message;
}

/// Sipflix: sign a TV in to Silo with Silo's own device flow instead of
/// Jellyfin Quick Connect, whose approval page (jellyfin-web) Silo does not
/// serve.
///
/// Silo's native token is not accepted by its Jellyfin-compatible API, so the
/// approved native session is used once to approve a Jellyfin Quick Connect
/// request this TV opened (`approve-handoff`, the same thing Silo's activate
/// page does with a 6-digit code), then logged out. The TV ends up with a
/// normal Jellyfin token, stored exactly as any Quick Connect sign-in.
/// Verified against s.sipflix.net 2026-11-03.
class SiloDeviceSignIn {
  final Dio _dio;
  final String deviceName;
  final String devicePlatform;

  SiloDeviceSignIn(
    String baseUrl, {
    Dio? dio,
    this.deviceName = 'Sipflix TV',
    this.devicePlatform = 'android_tv',
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 10),
               receiveTimeout: const Duration(seconds: 15),
             ),
           ) {
    _dio.options.baseUrl = normalizeServerBaseUrl(baseUrl);
  }

  /// Whether [server] is Silo, the only server with this flow.
  static bool isSilo(Server? server) {
    if (server == null) return false;
    if (server.id == SipflixServers.dumb.recordId) return true;
    final host = Uri.tryParse(server.address)?.host.toLowerCase();
    return host != null &&
        SipflixServers.dumb.routes.any(
          (r) => Uri.parse(r.url).host.toLowerCase() == host,
        );
  }

  /// "48217730" or "4821-7730" -> "4821 7730". Anything else unchanged.
  static String formatUserCode(String code) {
    final digits = code.replaceAll(RegExp(r'\D'), '');
    if (digits.length != 8) return code;
    return '${digits.substring(0, 4)} ${digits.substring(4)}';
  }

  static Map<String, dynamic> _json(Response<dynamic> r) {
    final data = r.data;
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return Map<String, dynamic>.from(data);
    throw const SiloSignInException('Silo sent an unexpected answer');
  }

  Options _bearer(String token, [Map<String, String>? extra]) =>
      Options(headers: {'Authorization': 'Bearer $token', ...?extra});

  Future<SiloDeviceCode> start({DateTime? now}) async {
    final r = await _dio.post(
      '/api/v2/auth/device/start',
      data: {'device_name': deviceName, 'device_platform': devicePlatform},
    );
    final j = _json(r);
    final deviceCode = j['device_code'] as String?;
    final userCode = (j['user_code'] as String? ?? '').replaceAll(
      RegExp(r'\D'),
      '',
    );
    if (deviceCode == null || deviceCode.isEmpty || userCode.isEmpty) {
      throw const SiloSignInException('Silo did not issue a sign-in code');
    }
    final base = _dio.options.baseUrl;
    final uri = j['verification_uri'] as String? ?? '$base/activate';
    final complete =
        j['verification_uri_complete'] as String? ??
        '$uri?code=${Uri.encodeQueryComponent(userCode)}';
    final interval = (j['interval'] as num?)?.toInt() ?? 5;
    final expiresIn = (j['expires_in'] as num?)?.toInt() ?? 900;
    final expiresAt =
        DateTime.tryParse(j['expires_at'] as String? ?? '') ??
        (now ?? DateTime.now()).add(Duration(seconds: expiresIn));
    return SiloDeviceCode(
      deviceCode: deviceCode,
      userCode: userCode,
      verificationUri: uri,
      verificationUriComplete: complete,
      interval: Duration(seconds: interval.clamp(2, 30)),
      expiresAt: expiresAt,
      expiresIn: Duration(seconds: expiresIn),
    );
  }

  Future<SiloPollResult> poll(String deviceCode) async {
    final r = await _dio.post(
      '/api/v2/auth/device/poll',
      data: {'device_code': deviceCode},
    );
    final j = _json(r);
    final status = j['status'] as String? ?? '';
    switch (status) {
      case 'pending':
        return SiloPollPending(
          expiresAt: DateTime.tryParse(j['expires_at'] as String? ?? ''),
        );
      case 'approved':
        final tokens = j['tokens'];
        final token = tokens is Map ? tokens['access_token'] as String? : null;
        if (token == null || token.isEmpty) {
          throw const SiloSignInException('Silo approved without a session');
        }
        return SiloPollApproved(token);
      default:
        return SiloPollEnded(status.isEmpty ? 'unknown' : status);
    }
  }

  /// Approves the Jellyfin Quick Connect [quickConnectCode] (opened by this
  /// TV) for the account's primary profile, using the approved native
  /// session [nativeToken]. Always ends that native session afterwards.
  Future<void> approveQuickConnect({
    required String nativeToken,
    required String quickConnectCode,
  }) async {
    try {
      final profiles = _json(
        await _dio.get('/api/v2/profiles', options: _bearer(nativeToken)),
      );
      final profileId = primaryProfileId(profiles);
      // Look the code up first: Silo holds it while it is being approved and
      // confirms it is a Quick Connect request, not someone else's device.
      final lookup = _json(
        await _dio.get(
          '/api/v2/auth/device',
          queryParameters: {'code': quickConnectCode},
          options: _bearer(nativeToken),
        ),
      );
      if (lookup['client_purpose'] != 'jellyfin_quick_connect' ||
          lookup['status'] != 'pending') {
        throw const SiloSignInException('Silo could not find this TV');
      }
      final r = _json(
        await _dio.post(
          '/api/v2/auth/device/approve-handoff',
          data: {'code': quickConnectCode},
          options: _bearer(nativeToken, {'X-Profile-Id': profileId}),
        ),
      );
      if (r['status'] != 'approved') {
        throw const SiloSignInException('Silo did not approve this TV');
      }
    } finally {
      await _logout(nativeToken);
    }
  }

  Future<void> _logout(String token) async {
    try {
      await _dio.post(
        '/api/v2/auth/logout',
        data: const <String, dynamic>{},
        options: _bearer(token),
      );
    } catch (_) {}
  }

  /// The primary profile's id from a `GET /api/v2/profiles` answer. A
  /// PIN-locked primary profile cannot be approved without its PIN, so that
  /// account has to use password sign-in.
  static String primaryProfileId(Map<String, dynamic> answer) {
    final raw = answer['profiles'] ?? answer['items'] ?? answer['data'];
    final list = raw is List ? raw.whereType<Map>().toList() : const <Map>[];
    if (list.isEmpty) {
      throw const SiloSignInException('This Silo account has no profile');
    }
    final primary = list.firstWhere(
      (p) => p['is_primary'] == true,
      orElse: () => list.first,
    );
    if (primary['has_pin'] == true) {
      throw const SiloSignInException(
        'This Silo profile has a PIN. Sign in with your password instead.',
      );
    }
    final id = primary['id']?.toString() ?? '';
    if (id.isEmpty) {
      throw const SiloSignInException('This Silo account has no profile');
    }
    return id;
  }
}
