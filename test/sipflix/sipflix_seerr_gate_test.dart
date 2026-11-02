import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/auth/repositories/session_repository.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/preference/seerr_preferences.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/sipflix/sipflix_servers.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockClient extends Mock implements MediaServerClient {}

class _MockSessionRepository extends Mock implements SessionRepository {}

/// An Emby server without the Moonfin plugin: every /Moonfin route is 404.
class _NoPluginAdapter implements HttpClientAdapter {
  final List<String> requests = [];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add('${options.method} ${options.uri}');
    return ResponseBody.fromString('', 404);
  }

  @override
  void close({bool force = false}) {}
}

/// Delta's Emby as it answered on 2026-11-02: Moonfin plugin 2.4.0.0 with
/// its own Seerr (request.sipflix.net, shown as "Requests").
class _DeltaPluginAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    Map<String, dynamic>? body;
    if (path.endsWith('/Moonfin/Ping')) {
      body = {
        'installed': true,
        'version': '2.4.0.0',
        'settingsSyncEnabled': true,
        'serverName': 'Emby',
        'seerrEnabled': true,
        'seerrUrl': 'https://request.sipflix.net',
        'jellyseerrEnabled': true,
        'jellyseerrUrl': 'https://request.sipflix.net',
      };
    } else if (path.endsWith('/Moonfin/Seerr/Config')) {
      body = {
        'Enabled': true,
        'Url': 'https://request.sipflix.net',
        'DisplayName': 'Requests',
        'Variant': 'seerr',
        'UserEnabled': true,
      };
    }
    if (body == null) return ResponseBody.fromString('', 404);
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late PluginSyncService service;
  late _NoPluginAdapter adapter;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    final prefs = UserPreferences(store);
    final session = _MockSessionRepository();
    when(() => session.activeUserId).thenReturn('user1');
    GetIt.instance.registerSingleton<SeerrPreferences>(
      SeerrPreferences(store, session),
    );
    adapter = _NoPluginAdapter();
    final dio = Dio()..httpClientAdapter = adapter;
    service = PluginSyncService(prefs, store, dio: dio);
  });

  tearDown(() => GetIt.instance.reset());

  _MockClient clientAt(String url) {
    final client = _MockClient();
    when(() => client.baseUrl).thenReturn(url);
    when(() => client.accessToken).thenReturn('token');
    when(() => client.serverType).thenReturn(ServerType.emby);
    when(() => client.deviceInfo).thenReturn(
      const DeviceInfo(id: 'd', name: 't', appName: 'm', appVersion: '0'),
    );
    return client;
  }

  test('AlphaV2 without the plugin gets direct Seerr (settings visible)',
      () async {
    for (final route in SipflixServers.alphaV2.routes) {
      service.resetState(notify: false);
      await service.refreshAvailability(clientAt(route.url));
      expect(service.pluginAvailable, isFalse, reason: route.url);
      expect(service.sipflixDirectSeerr, isTrue, reason: route.url);
      expect(service.seerrBackendAvailable, isTrue, reason: route.url);
      // Nav entries wait for a Seerr sign-in (the local pref).
      expect(service.seerrAvailable, isFalse);
    }
  });

  test('Delta without the plugin falls back to direct Seerr', () async {
    service.resetState(notify: false);
    await service.refreshAvailability(
      clientAt(SipflixServers.delta.defaultRoute.url),
    );
    expect(service.pluginAvailable, isFalse);
    expect(service.sipflixDirectSeerr, isTrue);
    expect(service.seerrBackendAvailable, isTrue);
  });

  test('iDuck without the plugin has no Seerr: entry stays hidden', () async {
    service.resetState(notify: false);
    await service.refreshAvailability(
      clientAt(SipflixServers.iDuck.defaultRoute.url),
    );
    expect(service.sipflixDirectSeerr, isFalse);
    expect(service.seerrBackendAvailable, isFalse);
    expect(service.seerrAvailable, isFalse);
  });

  test(
      'Delta plugin Seerr (request.sipflix.net) is used on every route, not vetoed',
      () async {
    final store = PreferenceStore();
    await store.init();
    final plugin = PluginSyncService(
      UserPreferences(store),
      store,
      dio: Dio()..httpClientAdapter = _DeltaPluginAdapter(),
    );
    for (final route in SipflixServers.delta.routes) {
      for (final url in [route.url, '${route.url}/emby']) {
        plugin.resetState(notify: false);
        await plugin.refreshAvailability(clientAt(url));
        expect(plugin.pluginAvailable, isTrue, reason: url);
        expect(plugin.sipflixDirectSeerr, isFalse, reason: url);
        expect(plugin.seerrBackendAvailable, isTrue, reason: url);
        expect(plugin.seerrAvailable, isTrue, reason: url);
        expect(plugin.seerrUrl, 'https://request.sipflix.net', reason: url);
      }
    }
  });

  test('the same plugin Seerr on AlphaV2 stays available', () async {
    final store = PreferenceStore();
    await store.init();
    final plugin = PluginSyncService(
      UserPreferences(store),
      store,
      dio: Dio()..httpClientAdapter = _DeltaPluginAdapter(),
    );
    await plugin.refreshAvailability(
      clientAt(SipflixServers.alphaV2.defaultRoute.url),
    );
    expect(plugin.pluginAvailable, isTrue);
    expect(plugin.seerrBackendAvailable, isTrue);
  });
}
