import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/services/seerr/seerr_http_client.dart';
import 'package:moonfin/data/services/seerr/seerr_models.dart';
import 'package:moonfin/sipflix/sipflix_seerr_config.dart';
import 'package:moonfin/sipflix/sipflix_servers.dart';

/// A tiny stand-in for Seerr: provider login sets `connect.sid`, `auth/me`
/// and `search` need it, no cookie = 401 (Seerr's OpenAPI validator), an
/// unknown cookie = 403 (Seerr's isAuthenticated), `settings/*` is 403
/// for everyone (a real permission refusal).
class _FakeSeerr {
  late HttpServer server;
  final String password;
  int logins = 0;
  int sessions = 0;
  final Set<String> live = {};
  final List<String> paths = [];

  _FakeSeerr(this.password);

  String get base => 'http://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((req) async {
      final path = req.uri.path;
      paths.add(path);
      final body = await utf8.decoder.bind(req).join();
      String? cookie;
      for (final c in req.cookies) {
        if (c.name == 'connect.sid') cookie = c.value;
      }
      void json(int status, Object data) {
        req.response
          ..statusCode = status
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(data))
          ..close();
      }

      if (path == '/api/v1/status') {
        return json(200, {'version': '3.5.1'});
      }
      if (path == '/api/v1/auth/media-server/provider/emby/login') {
        logins++;
        final m = jsonDecode(body) as Map;
        if (m['username'] == 'SipflixTester' && m['password'] == password) {
          final sid = 's${++sessions}';
          live.add(sid);
          req.response.headers.add(
            'set-cookie',
            'connect.sid=$sid; Path=/; HttpOnly',
          );
          return json(200, {
            'id': 1864,
            'displayName': 'SipflixTester',
            'permissions': 32,
          });
        }
        return json(500, {'error': 'Unable to authenticate.'});
      }
      if (path == '/api/v1/auth/logout') {
        live.remove(cookie);
        return json(200, {'status': 'ok'});
      }
      if (cookie == null) {
        return json(401, {'message': "cookie 'connect.sid' required"});
      }
      if (!live.contains(cookie) ||
          path.startsWith('/api/v1/settings/')) {
        return json(403, {
          'status': 403,
          'error': 'You do not have permission to access this endpoint',
        });
      }
      if (path == '/api/v1/auth/me') {
        return json(200, {
          'id': 1864,
          'displayName': 'SipflixTester',
          'permissions': 32,
        });
      }
      if (path == '/api/v1/search') {
        return json(200, {'page': 1, 'totalResults': 1, 'results': []});
      }
      return json(404, {'message': 'not found'});
    });
  }

  Future<void> stop() => server.close(force: true);
}

void main() {
  group('SipflixSeerrConfig', () {
    test('AlphaV2 goes direct to request.sipflix.net by id and every route',
        () {
      for (final ref in [
        SipflixServers.alphaV2.recordId,
        ...SipflixServers.alphaV2.routes.map((r) => r.url),
      ]) {
        final ep = SipflixSeerrConfig.forRef(ref);
        expect(ep?.baseUrl, 'https://request.sipflix.net', reason: ref);
        expect(ep?.mode, SipflixSeerrMode.direct);
        expect(ep?.loginPath, 'auth/media-server/provider/emby/login');
      }
    });

    test(
        'Delta falls back to request.sipflix.net direct (plugin path wins when available)',
        () {
      for (final ref in [
        SipflixServers.delta.recordId,
        ...SipflixServers.delta.routes.map((r) => r.url),
      ]) {
        final ep = SipflixSeerrConfig.forRef(ref);
        expect(ep?.baseUrl, 'https://request.sipflix.net', reason: ref);
        expect(ep?.login, SipflixSeerrLogin.embyProvider, reason: ref);
      }
    });

    test('iDuck has no Seerr mapping (entry hidden unless its own plugin has one)',
        () {
      expect(SipflixSeerrConfig.forRef(SipflixServers.iDuck.recordId), isNull);
      for (final r in SipflixServers.iDuck.routes) {
        expect(SipflixSeerrConfig.forRef(r.url), isNull, reason: r.url);
      }
      expect(SipflixSeerrConfig.forRef('https://example.com'), isNull);
      expect(SipflixSeerrConfig.forRef(null), isNull);
    });

    test('Silo prefers its plugin shim, falls back to s.request.sipflix.net',
        () {
      final ep = SipflixSeerrConfig.forRef(SipflixServers.dumb.recordId);
      expect(ep?.mode, SipflixSeerrMode.pluginThenDirect);
      expect(ep?.baseUrl, 'https://s.request.sipflix.net');
      expect(ep?.loginPath, 'auth/jellyfin');
      expect(
        SipflixSeerrConfig.forRef('https://s.sipflix.net')?.serverKey,
        'dumb',
      );
    });
  });

  group('direct Seerr transport', () {
    late _FakeSeerr seerr;
    late SipflixMemorySeerrSecrets secrets;
    SipflixSeerrCredentials? vault;

    setUp(() async {
      seerr = _FakeSeerr('right');
      await seerr.start();
      secrets = SipflixMemorySeerrSecrets();
      vault = null;
    });
    tearDown(() => seerr.stop());

    SeerrHttpClient client({Duration backoff = const Duration(seconds: 60)}) {
      final ep = SipflixSeerrEndpoint(
        serverKey: 'AlphaV2',
        baseUrl: seerr.base,
        login: SipflixSeerrLogin.embyProvider,
      );
      return SeerrHttpClient(
        proxyConfig: const MoonfinProxyConfig(
          jellyfinBaseUrl: 'https://emby.example',
          jellyfinToken: 't',
        ),
        direct: SipflixSeerrDirectAuth(
          endpoint: ep,
          scope: 'AlphaV2_u1',
          secrets: secrets,
          storedCredentials: () async => vault,
          failureBackoff: backoff,
        ),
      );
    }

    test('signs in silently with the stored media-server password', () async {
      vault = const SipflixSeerrCredentials('SipflixTester', 'right');
      final c = client();
      final status = await c.getMoonfinStatus();
      expect(status.enabled, isTrue);
      expect(status.authenticated, isTrue);
      expect(status.seerrUserId, 1864);
      expect(status.displayName, 'SipflixTester');
      expect(secrets.values['sipflix_seerr_cookie_AlphaV2_u1'], 's1');
      final page = await c.search('dune');
      expect(page['totalResults'], 1);
      expect(seerr.logins, 1);
      // Nothing ever went to the Moonfin plugin routes.
      expect(seerr.paths.every((p) => p.startsWith('/api/v1/')), isTrue);
      c.close();
    });

    test('an expired cookie is renewed silently and the call retried',
        () async {
      vault = const SipflixSeerrCredentials('SipflixTester', 'right');
      secrets.values['sipflix_seerr_cookie_AlphaV2_u1'] = 'stale';
      final c = client();
      final page = await c.search('dune');
      expect(page['totalResults'], 1);
      expect(seerr.logins, 1);
      expect(secrets.values['sipflix_seerr_cookie_AlphaV2_u1'], 's1');
      c.close();
    });

    test('no cookie at all (401) also re-auths and retries', () async {
      vault = const SipflixSeerrCredentials('SipflixTester', 'right');
      final c = client();
      final page = await c.search('dune');
      expect(page['totalResults'], 1);
      expect(seerr.logins, 1);
      c.close();
    });

    test('a real permission refusal with a live session is not retried',
        () async {
      vault = const SipflixSeerrCredentials('SipflixTester', 'right');
      final c = client();
      await c.getMoonfinStatus();
      await expectLater(c.getRadarrSettings(), throwsA(anything));
      expect(seerr.logins, 1);
      c.close();
    });

    test('no stored password: not signed in, then a one-time typed sign-in '
        'is remembered for later silent renewals', () async {
      final c = client();
      final status = await c.getMoonfinStatus();
      expect(status.enabled, isTrue);
      expect(status.authenticated, isFalse);
      expect(seerr.logins, 0);

      final login = await c.moonfinLogin(
        username: 'SipflixTester',
        password: 'right',
      );
      expect(login.success, isTrue);
      expect(login.seerrUserId, 1864);
      c.close();

      // Session lost (server restart): a new client renews it silently.
      seerr.live.clear();
      final c2 = client();
      final page = await c2.search('dune');
      expect(page['totalResults'], 1);
      expect(seerr.logins, 2);
      c2.close();
    });

    test('a wrong password is reported and silent retries back off',
        () async {
      vault = const SipflixSeerrCredentials('SipflixTester', 'wrong');
      final c = client();
      await expectLater(
        c.moonfinLogin(username: 'SipflixTester', password: 'nope'),
        throwsA(isA<Exception>()),
      );
      expect(seerr.logins, 1);
      final status = await c.getMoonfinStatus();
      expect(status.authenticated, isFalse);
      expect(seerr.logins, 2); // the stored (wrong) password, once
      await expectLater(c.search('dune'), throwsA(anything));
      await c.getMoonfinStatus();
      expect(seerr.logins, 2, reason: 'backoff holds further attempts');
      c.close();
    });

    test('Quick Connect sign-in without a password reports unsupported',
        () async {
      final c = client();
      final r = await c.moonfinQuickConnectLogin(username: 'SipflixTester');
      expect(r.success, isFalse);
      expect(r.errorCode, 'sso_unsupported');
      c.close();
    });

    test('logout clears cookie and remembered password; calendars are empty',
        () async {
      final c = client();
      await c.moonfinLogin(username: 'SipflixTester', password: 'right');
      expect(secrets.values, isNotEmpty);
      await c.moonfinLogout();
      expect(secrets.values, isEmpty);
      expect(await c.getRadarrCalendar(), isEmpty);
      expect(await c.getSonarrCalendar(), isEmpty);
      c.close();
    });
  });
}
