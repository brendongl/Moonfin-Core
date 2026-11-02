// Sipflix 1.3.0 build 2400062 regression tests.
//
// Device finding (t1b §5, Samplay Max, build 2400061): Silo refused an HEVC
// Main10 episode, Back was pressed out of the refusal screen, and Silo's
// stored users became `users:{}`. Back from the sign-in screen then fell
// through the empty "Who's watching" picker to "Saved Servers". The same
// landing followed Switch User (t2/t4). Cause: the central 401 handler took
// any single 401 from the active client as "the session is dead" and ended it
// with destroyCurrentSession(), which deletes the stored account and forgets
// the last server. These tests pin:
//  - a stray 401 whose token the server still accepts ends nothing;
//  - a genuinely refused token ends the session but keeps the account and
//    the last server (so Back/startup reach that server's user picker);
//  - only an explicit Sign Out removes the account;
//  - a stale teardown never ends a session that became active since;
//  - Switch User's fallback is the server's user picker, not Saved Servers.

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/auth/models/server.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/server_repository.dart';
import 'package:moonfin/auth/repositories/session_repository.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/auth/store/authentication_preferences.dart';
import 'package:moonfin/auth/store/authentication_store.dart';
import 'package:moonfin/auth/store/credential_store.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/data/services/socket_handler.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/ui/navigation/destinations.dart';
import 'package:moonfin/ui/widgets/user_menu_dialog.dart';
import 'package:server_core/server_core.dart';

class _AuthApi extends Fake implements AuthApi {
  int logoutCalls = 0;
  @override
  Future<void> logout() async => logoutCalls++;
}

class _Client extends Fake implements MediaServerClient {
  final authApiFake = _AuthApi();
  @override
  String? accessToken = 'silo-token';
  @override
  String baseUrl = 'https://s.sipflix.test';
  @override
  String? userId = 'silo-user';
  @override
  AuthApi get authApi => authApiFake;
}

class _Factory extends Fake implements MediaServerClientFactory {
  final client = _Client();
  int removedClients = 0;
  @override
  MediaServerClient? getClientIfExists(String serverId) => client;
  @override
  void removeClient(String serverId) => removedClients++;
}

class _Store extends Fake implements AuthenticationStore {
  _Store(this.user);
  PrivateUser user;
  int removedUsers = 0;
  @override
  List<PrivateUser> getUsers(String serverId) => [user];
  @override
  PrivateUser? getUser(String serverId, String userId) =>
      user.id == userId ? user : null;
  @override
  Future<void> putUser(PrivateUser user) async => this.user = user;
  @override
  Future<void> removeUser(String serverId, String userId) async =>
      removedUsers++;
}

class _Prefs extends Fake implements AuthenticationPreferences {
  String lastServerId = 'silo';
  String lastUserId = 'silo-user';
  @override
  UserSelectBehavior get loginBehavior => UserSelectBehavior.lastUser;
  @override
  Future<void> setLastServerId(String id) async => lastServerId = id;
  @override
  Future<void> setLastUserId(String id) async => lastUserId = id;
  @override
  Future<void> clearAutoLogin() async {}
}

class _Credentials extends Fake implements CredentialStore {
  int deletedTokens = 0;
  @override
  Future<String?> getToken(String serverId) async => null;
  @override
  Future<void> deleteToken(String serverId) async => deletedTokens++;
}

class _Socket extends Fake implements SocketHandler {
  @override
  void disconnect() {}
}

class _Servers extends Fake implements ServerRepository {
  _Servers(this.server);
  final Server server;
  @override
  Server? getServer(String id) => server;
}

class _Users extends Fake implements UserRepository {
  @override
  void setCurrentUser(User? user) {}
}

class _Sync extends Fake implements PluginSyncService {
  @override
  void resetState({
    bool notify = true,
    bool stopStream = true,
    bool keepIncompleteRecordings = false,
  }) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Factory factory;
  late _Store store;
  late _Prefs prefs;
  late _Credentials credentials;
  late SessionRepository repo;
  late int tokenChecks;

  // Silo is a Jellyfin-type server; a test record that is not a Sipflix
  // hardcoded record, so no silent re-auth with vault credentials runs.
  final silo = Server(
    id: 'silo',
    name: 'Silo',
    address: 'https://s.sipflix.test',
    version: '10.11.0',
    serverType: ServerType.jellyfin,
    dateAdded: DateTime.utc(2026, 11, 2),
  );

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    factory = _Factory();
    store = _Store(
      PrivateUser(
        id: 'silo-user',
        name: 'SipflixTester',
        serverId: 'silo',
        accessToken: 'silo-token',
        lastUsed: DateTime.utc(2026, 11, 2),
      ),
    );
    prefs = _Prefs();
    credentials = _Credentials();
    repo = SessionRepository(
      store,
      prefs,
      credentials,
      factory,
      _Socket(),
      _Servers(silo),
      _Users(),
      _Sync(),
    );
    repo.debugSetActiveSession('silo', 'silo-user');
    tokenChecks = 0;
  });

  void tokenAnswers(bool? answer) {
    repo.tokenCheck = (_) async {
      tokenChecks++;
      return answer;
    };
  }

  void expectStillSignedIn() {
    expect(repo.activeServerId, 'silo');
    expect(repo.activeUserId, 'silo-user');
    expect(store.removedUsers, 0);
    expect(store.user.accessToken, 'silo-token');
    expect(credentials.deletedTokens, 0);
    expect(factory.removedClients, 0);
    expect(prefs.lastServerId, 'silo');
  }

  test('a stray 401 whose token the server still accepts ends nothing',
      () async {
    tokenAnswers(true);
    expect(await repo.handleUnauthorized(factory.client), isFalse);
    expectStillSignedIn();
    expect(tokenChecks, 1);
  });

  test('a burst of stray 401s costs one token check', () async {
    tokenAnswers(true);
    for (var i = 0; i < 5; i++) {
      await repo.handleUnauthorized(factory.client);
    }
    expect(tokenChecks, 1);
    expectStillSignedIn();
  });

  test('a 401 when the token check gets no answer keeps the session',
      () async {
    tokenAnswers(null);
    expect(await repo.handleUnauthorized(factory.client), isFalse);
    expectStillSignedIn();
  });

  test(
    'a refused token ends the session but keeps the account and last server',
    () async {
      tokenAnswers(false);
      expect(await repo.handleUnauthorized(factory.client), isFalse);
      expect(repo.activeServerId, isNull);
      expect(
        store.removedUsers,
        0,
        reason: 'the user did not ask to remove the account (t1b users:{})',
      );
      expect(store.user.id, 'silo-user');
      expect(store.user.accessToken, isEmpty);
      expect(credentials.deletedTokens, 1);
      expect(
        prefs.lastServerId,
        'silo',
        reason: 'startup and Back must reach this server\'s user picker',
      );
      expect(prefs.lastUserId, isEmpty);
      expect(factory.client.authApiFake.logoutCalls, 0);
    },
  );

  test('explicit Sign Out still removes the account', () async {
    await repo.destroyCurrentSession();
    expect(store.removedUsers, 1);
    expect(prefs.lastServerId, isEmpty);
    expect(repo.activeServerId, isNull);
  });

  test('a stale teardown never ends a session that became active since',
      () async {
    await repo.destroyCurrentSession(
      tokenKnownInvalid: true,
      forgetAccount: false,
      onlyIfActive: 'alpha',
    );
    expectStillSignedIn();
  });

  test('a 401 from a client that is not the active session is ignored',
      () async {
    tokenAnswers(false);
    final other = _Client()..baseUrl = 'https://other.test';
    expect(await repo.handleUnauthorized(other), isFalse);
    expectStillSignedIn();
    expect(tokenChecks, 0);
  });

  test('the default token check reads a 401 as refused', () async {
    // A port nothing listens on: no answer at all, which must not count as
    // a refusal.
    final client = _ReachableClient('http://127.0.0.1:9');
    expect(await repo.tokenCheck(client), isNull);
    client.accessToken = '';
    expect(await repo.tokenCheck(client), isFalse);
  });

  test('Switch User falls back to the server\'s user picker', () {
    final route = Uri.parse(switchUserFallbackRoute('silo-id'));
    expect(route.path, Destinations.server);
    expect(route.path, isNot(Destinations.serverSelect));
    expect(route.queryParameters['serverId'], 'silo-id');
  });
}

class _ReachableClient extends _Client {
  _ReachableClient(String url) {
    baseUrl = url;
  }
  @override
  ServerType get serverType => ServerType.jellyfin;
  @override
  DeviceInfo get deviceInfo =>
      const DeviceInfo(id: 'test', name: 'test', appName: 'Moonfin', appVersion: '1.3.0');
}
