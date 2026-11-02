import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'sipflix_credential_vault.dart';
import 'sipflix_servers.dart';

/// Sipflix: built-in Seerr requests WITHOUT the Moonfin server plugin.
///
/// Upstream 3.0.0 reaches Seerr only through `<server>/Moonfin/Seerr/...`,
/// which our Emby servers don't have. For those servers the existing Seerr
/// screens and repository are kept and only the transport is swapped: the app
/// signs in to the server's Seerr directly with the customer's media-server
/// account and keeps Seerr's `connect.sid` session cookie.
///
/// Status 2026-11-02:
///  * AlphaV2: `request.sipflix.net` (Cloudflare Worker in front of the
///    provider's multi-tenant Seerr fork, request.d-crypt.io).
///    `settings/public.mediaServerType` is 1 = PLEX in Seerr's
///    `MediaServerType {PLEX=1, JELLYFIN, EMBY, NOT_CONFIGURED}`: the fork's
///    primary server is Plex and the Emby tenants sign in through its
///    `POST /api/v1/auth/media-server/provider/emby/login {username,password}`
///    (`/auth/jellyfin` answers "Jellyfin login is disabled", `/auth/local`
///    "Password sign-in is disabled").
///  * Delta (emby2): Delta's own Moonfin plugin (2.4.0.0) already points its
///    Seerr at `request.sipflix.net`, so the plugin-backed path is used
///    first. `request.sipflix.net` is also the hardcoded direct fallback
///    for Delta, in case the plugin ever stops reporting Seerr. Override
///    with `--dart-define=SIPFLIX_SEERR_DELTA_URL=https://...` (and
///    optionally `SIPFLIX_SEERR_DELTA_LOGIN=jellyfin`).
///  * iDuck: no hardcoded fallback. Hidden unless iDuck's own plugin reports
///    Seerr available.
///
/// Per-server policy (`PluginSyncService._applySipflixDirectSeerr`):
///  1. The server's Moonfin/Moonbase plugin reports Seerr available (from
///     `/Moonfin/Ping`) → use upstream's plugin-backed Seerr. No direct
///     client needed.
///  2. Else, if this map has a direct Seerr URL for the server → use the
///     direct transport below.
///  3. Else → hidden.
///  * Silo: the dumb-requests shim already serves the Moonfin plugin routes
///    on s.sipflix.net, so the upstream plugin path is used first; when it
///    doesn't answer, the app falls back to `s.request.sipflix.net` (stock
///    Seerr 3.5.0, mediaServerType 2 = JELLYFIN, `POST /api/v1/auth/jellyfin`).
enum SipflixSeerrMode { direct, pluginThenDirect }

enum SipflixSeerrLogin { embyProvider, jellyfin }

class SipflixSeerrEndpoint {
  final String serverKey;
  final String baseUrl;
  final SipflixSeerrLogin login;
  final SipflixSeerrMode mode;

  const SipflixSeerrEndpoint({
    required this.serverKey,
    required this.baseUrl,
    required this.login,
    this.mode = SipflixSeerrMode.direct,
  });

  String get loginPath => switch (login) {
    SipflixSeerrLogin.embyProvider => 'auth/media-server/provider/emby/login',
    SipflixSeerrLogin.jellyfin => 'auth/jellyfin',
  };

  String apiUrl(String path) {
    final trimmed = path.startsWith('/') ? path.substring(1) : path;
    final base = baseUrl.endsWith('/')
        ? baseUrl.substring(0, baseUrl.length - 1)
        : baseUrl;
    return '$base/api/v1/$trimmed';
  }
}

class SipflixSeerrConfig {
  SipflixSeerrConfig._();

  static const String _deltaUrl = String.fromEnvironment(
    'SIPFLIX_SEERR_DELTA_URL',
    defaultValue: 'https://request.sipflix.net',
  );
  static const String _deltaLogin = String.fromEnvironment(
    'SIPFLIX_SEERR_DELTA_LOGIN',
    defaultValue: 'emby-provider',
  );

  static const SipflixSeerrEndpoint alphaV2 = SipflixSeerrEndpoint(
    serverKey: 'AlphaV2',
    baseUrl: 'https://request.sipflix.net',
    login: SipflixSeerrLogin.embyProvider,
  );

  static const SipflixSeerrEndpoint silo = SipflixSeerrEndpoint(
    serverKey: 'dumb',
    baseUrl: 'https://s.request.sipflix.net',
    login: SipflixSeerrLogin.jellyfin,
    mode: SipflixSeerrMode.pluginThenDirect,
  );

  static SipflixSeerrEndpoint? get delta => _deltaUrl.isEmpty
      ? null
      : SipflixSeerrEndpoint(
          serverKey: 'emby2',
          baseUrl: _deltaUrl,
          login: _deltaLogin == 'jellyfin'
              ? SipflixSeerrLogin.jellyfin
              : SipflixSeerrLogin.embyProvider,
        );

  /// Seerr per Sipflix server key. null = no Seerr: the entry stays hidden.
  static SipflixSeerrEndpoint? forServerKey(String key) => switch (key) {
    'AlphaV2' => alphaV2,
    'emby2' => delta,
    'iDuck' => null,
    'dumb' => silo,
    _ => null,
  };

  @visibleForTesting
  static SipflixSeerrEndpoint? Function(String? ref)? debugOverride;

  /// The Seerr for a server record id or route URL, or null.
  static SipflixSeerrEndpoint? forRef(String? ref) {
    final override = debugOverride;
    if (override != null) return override(ref);
    if (ref == null || ref.isEmpty) return null;
    final def = SipflixServers.defForRef(
      ref.replaceFirst(RegExp(r'/emby/?$', caseSensitive: false), ''),
    );
    return def == null ? null : forServerKey(def.key);
  }

  /// Whether a server is served by direct Seerr regardless of the plugin.
  static bool isDirectOnly(String? ref) =>
      forRef(ref)?.mode == SipflixSeerrMode.direct;
}

class SipflixSeerrCredentials {
  final String username;
  final String password;
  const SipflixSeerrCredentials(this.username, this.password);
}

/// Where the session cookie and a password typed into the Seerr sign-in card
/// live. Encrypted platform storage on device, a map in tests.
abstract class SipflixSeerrSecrets {
  Future<String?> read(String key);
  Future<void> write(String key, String? value);
}

class SipflixSecureSeerrSecrets implements SipflixSeerrSecrets {
  final FlutterSecureStorage _storage;
  SipflixSecureSeerrSecrets([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  @override
  Future<String?> read(String key) async {
    try {
      return await _storage.read(key: key);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String key, String? value) async {
    try {
      if (value == null) {
        await _storage.delete(key: key);
      } else {
        await _storage.write(key: key, value: value);
      }
    } catch (_) {}
  }
}

class SipflixMemorySeerrSecrets implements SipflixSeerrSecrets {
  final Map<String, String> values = {};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String? value) async {
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }
}

/// Seerr refused the credentials (or the server isn't reachable).
class SipflixSeerrLoginException implements Exception {
  final int? statusCode;
  final String message;
  const SipflixSeerrLoginException(this.message, [this.statusCode]);
  @override
  String toString() => message;
}

/// The direct-Seerr session for one (server, media-server user): cookie,
/// silent sign-in with the stored media-server password, re-auth on 401.
class SipflixSeerrDirectAuth {
  final SipflixSeerrEndpoint endpoint;

  /// `<serverKey>_<media-server user id>`.
  final String scope;
  final SipflixSeerrSecrets secrets;

  /// The media-server credentials this box already holds (the Sipflix
  /// credential vault, filled by password and QR sign-in). Quick Connect
  /// sign-ins have none; then the user signs in once on the Seerr card.
  final Future<SipflixSeerrCredentials?> Function() storedCredentials;

  /// Minimum gap after a failed silent sign-in before trying again. Keeps a
  /// wrong stored password from hammering Seerr's auth rate limit.
  final Duration failureBackoff;

  SipflixSeerrDirectAuth({
    required this.endpoint,
    required this.scope,
    required this.secrets,
    required this.storedCredentials,
    this.failureBackoff = const Duration(seconds: 60),
  });

  static const _sessionCookie = 'connect.sid';
  static const extraAuthCall = 'sipflixSeerrAuthCall';
  static const extraRetried = 'sipflixSeerrRetried';

  String get _cookieKey => 'sipflix_seerr_cookie_$scope';
  String get _promptKey => 'sipflix_seerr_cred_$scope';

  String? _cookie;
  bool _cookieLoaded = false;
  Future<bool>? _reauthInFlight;
  DateTime? _lastFailedSilentLogin;

  Future<String?> cookieHeader() async {
    if (!_cookieLoaded) {
      _cookie = await secrets.read(_cookieKey);
      _cookieLoaded = true;
    }
    final c = _cookie;
    return (c == null || c.isEmpty) ? null : '$_sessionCookie=$c';
  }

  bool get hasCookie => _cookie != null && _cookie!.isNotEmpty;

  /// Keeps the newest `connect.sid` the server sent.
  Future<void> captureSetCookie(Headers headers) async {
    final values = headers.map['set-cookie'];
    if (values == null) return;
    for (final raw in values) {
      final first = raw.split(';').first.trim();
      final eq = first.indexOf('=');
      if (eq <= 0) continue;
      if (first.substring(0, eq) != _sessionCookie) continue;
      final value = first.substring(eq + 1);
      _cookie = value;
      _cookieLoaded = true;
      await secrets.write(_cookieKey, value.isEmpty ? null : value);
    }
  }

  Future<void> clearSession() async {
    _cookie = null;
    _cookieLoaded = true;
    await secrets.write(_cookieKey, null);
  }

  Future<void> forgetPromptCredentials() => secrets.write(_promptKey, null);

  Future<SipflixSeerrCredentials?> _promptCredentials() async {
    final raw = await secrets.read(_promptKey);
    if (raw == null) return null;
    try {
      final m = jsonDecode(raw);
      if (m is Map && m['u'] is String && m['p'] is String) {
        return SipflixSeerrCredentials(m['u'] as String, m['p'] as String);
      }
    } catch (_) {}
    return null;
  }

  Options _authCallOptions() => Options(
    contentType: Headers.jsonContentType,
    extra: {extraAuthCall: true},
  );

  /// `GET auth/me`. null when there is no live session.
  Future<Map<String, dynamic>?> me(Dio dio) async {
    final cookie = await cookieHeader();
    if (cookie == null) return null;
    final response = await dio.get(
      endpoint.apiUrl('auth/me'),
      options: Options(
        headers: {'Cookie': cookie},
        extra: {extraAuthCall: true},
      ),
    );
    await captureSetCookie(response.headers);
    final data = response.data;
    if (response.statusCode == 200 && data is Map) {
      return Map<String, dynamic>.from(data);
    }
    return null;
  }

  /// Signs in with [username]/[password]. Returns Seerr's user JSON. When
  /// [remember] is set (a password typed on the sign-in card) it is kept so
  /// the session can be renewed silently later.
  Future<Map<String, dynamic>> login(
    Dio dio,
    String username,
    String password, {
    bool remember = false,
  }) async {
    final Response response;
    try {
      response = await dio.post(
        endpoint.apiUrl(endpoint.loginPath),
        data: {'username': username, 'password': password},
        options: _authCallOptions(),
      );
    } on DioException catch (e) {
      throw SipflixSeerrLoginException(
        e.message ?? 'Seerr is not reachable',
        e.response?.statusCode,
      );
    }
    final data = response.data;
    final status = response.statusCode ?? 0;
    if (status < 200 || status > 299 || data is! Map || data['id'] == null) {
      var message = 'Unable to sign in';
      if (data is Map) {
        final m = (data['error'] ?? data['message'])?.toString().trim();
        if (m != null && m.isNotEmpty) {
          message = m.length > 200 ? m.substring(0, 200) : m;
        }
      }
      throw SipflixSeerrLoginException(message, status);
    }
    await captureSetCookie(response.headers);
    if (remember) {
      await secrets.write(
        _promptKey,
        jsonEncode({'u': username, 'p': password}),
      );
    }
    return Map<String, dynamic>.from(data);
  }

  /// Every distinct credential this box can use, stored vault first.
  Future<List<SipflixSeerrCredentials>> candidateCredentials() async {
    final out = <SipflixSeerrCredentials>[];
    void add(SipflixSeerrCredentials? c) {
      if (c == null || c.username.isEmpty || c.password.isEmpty) return;
      if (out.any((o) => o.username == c.username && o.password == c.password)) {
        return;
      }
      out.add(c);
    }

    try {
      add(await storedCredentials());
    } catch (_) {}
    add(await _promptCredentials());
    return out;
  }

  /// Silent sign-in with what the box holds. Concurrent callers share one
  /// attempt; a failure backs off for [failureBackoff].
  Future<bool> silentLogin(Dio dio) {
    final inFlight = _reauthInFlight;
    if (inFlight != null) return inFlight;
    final last = _lastFailedSilentLogin;
    if (last != null && DateTime.now().difference(last) < failureBackoff) {
      return Future.value(false);
    }
    final attempt = _silentLogin(dio);
    _reauthInFlight = attempt;
    return attempt.whenComplete(() => _reauthInFlight = null);
  }

  Future<bool> _silentLogin(Dio dio) async {
    final candidates = await candidateCredentials();
    for (final c in candidates) {
      try {
        await login(dio, c.username, c.password);
        _lastFailedSilentLogin = null;
        return true;
      } on SipflixSeerrLoginException catch (_) {}
    }
    _lastFailedSilentLogin = DateTime.now();
    return false;
  }
}

/// Adds the session cookie, keeps Set-Cookie, and on 401 (no session) or 403
/// (expired session; Seerr also answers a real permission refusal with 403,
/// so `auth/me` tells them apart) signs in again silently and retries once.
class SipflixSeerrDirectInterceptor extends Interceptor {
  final SipflixSeerrDirectAuth auth;
  final Dio dio;
  SipflixSeerrDirectInterceptor(this.auth, this.dio);

  bool _isAuthCall(RequestOptions o) =>
      o.extra[SipflixSeerrDirectAuth.extraAuthCall] == true;

  @override
  Future<void> onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    if (!_isAuthCall(options)) {
      final cookie = await auth.cookieHeader();
      if (cookie != null) {
        options.headers['Cookie'] = cookie;
      } else {
        options.headers.remove('Cookie');
      }
    }
    handler.next(options);
  }

  @override
  Future<void> onResponse(
    Response response,
    ResponseInterceptorHandler handler,
  ) async {
    final options = response.requestOptions;
    if (_isAuthCall(options)) return handler.next(response);
    await auth.captureSetCookie(response.headers);
    final status = response.statusCode;
    if ((status != 401 && status != 403) ||
        options.extra[SipflixSeerrDirectAuth.extraRetried] == true) {
      return handler.next(response);
    }
    try {
      if (status == 403 && auth.hasCookie && await auth.me(dio) != null) {
        // A live session: a genuine permission refusal.
        return handler.next(response);
      }
      if (!await auth.silentLogin(dio)) return handler.next(response);
      options.extra[SipflixSeerrDirectAuth.extraRetried] = true;
      final retried = await dio.fetch(options);
      return handler.resolve(retried);
    } catch (_) {
      return handler.next(response);
    }
  }
}

/// Builds the [SipflixSeerrDirectAuth] for the active session.
SipflixSeerrDirectAuth sipflixSeerrDirectAuthFor({
  required SipflixSeerrEndpoint endpoint,
  required String? serverRecordId,
  required String? userId,
  SipflixSeerrSecrets? secrets,
}) {
  return SipflixSeerrDirectAuth(
    endpoint: endpoint,
    scope: '${endpoint.serverKey}_${userId ?? ''}',
    secrets: secrets ?? SipflixSecureSeerrSecrets(),
    storedCredentials: () async {
      if (serverRecordId == null) return null;
      final c = await SipflixCredentialVault().read(serverId: serverRecordId);
      return c == null ? null : SipflixSeerrCredentials(c.username, c.password);
    },
  );
}
