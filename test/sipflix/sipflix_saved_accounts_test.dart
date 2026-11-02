import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/auth/models/login_state.dart';
import 'package:moonfin/auth/models/server.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/auth_repository.dart';
import 'package:moonfin/auth/repositories/server_repository.dart';
import 'package:moonfin/auth/repositories/session_repository.dart';
import 'package:moonfin/auth/store/authentication_store.dart';
import 'package:moonfin/sipflix/sipflix_account_probe.dart';
import 'package:moonfin/sipflix/sipflix_credential_vault.dart';
import 'package:moonfin/sipflix/sipflix_servers.dart';
import 'package:moonfin/sipflix/sipflix_sign_in.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Servers extends Fake implements ServerRepository {
  _Servers(this.store);
  final AuthenticationStore store;
  @override
  List<Server> get servers => store.getServers();
  @override
  Future<void> loadStoredServers() async {}
  @override
  Future<void> deleteServer(String serverId) async =>
      fail('Switch must not delete a server');
}

class _Sessions extends Fake implements SessionRepository {
  @override
  String? activeServerId;
  final calls =
      <
        ({
          String serverId,
          String userId,
          String? username,
          String? password,
          bool validate,
        })
      >[];
  bool succeed = true;
  @override
  Future<bool> switchCurrentSession({
    required String serverId,
    required String userId,
    String? username,
    String? password,
    bool validateToken = false,
  }) async {
    calls.add((
      serverId: serverId,
      userId: userId,
      username: username,
      password: password,
      validate: validateToken,
    ));
    if (succeed) activeServerId = serverId;
    return succeed;
  }

  @override
  Future<void> destroyCurrentSession({
    bool tokenKnownInvalid = false,
    bool forgetAccount = true,
    String? onlyIfActive,
  }) async =>
      fail('Switch must not sign out existing accounts');
}

class _Auth extends Fake implements AuthRepository {
  _Auth(this.store);
  final AuthenticationStore store;
  final activations = <bool>[];
  @override
  Future<LoginState> storeAuthResult({
    required Map<String, dynamic> result,
    required String serverId,
    required String fallbackName,
  }) async {
    activations.add(false);
    final user = result['User'] as Map<String, dynamic>;
    await store.putUser(
      PrivateUser(
        id: user['Id'] as String,
        name: fallbackName,
        serverId: serverId,
        accessToken: result['AccessToken'] as String,
        lastUsed: DateTime.utc(2026),
      ),
    );
    return Authenticated(userId: user['Id'] as String, serverId: serverId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthenticationStore store;
  late SipflixCredentialVault vault;
  late _Sessions sessions;
  late _Auth auth;
  late SipflixSignIn flow;
  late int probes;
  late int logouts;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    store = AuthenticationStore();
    await store.init();
    vault = SipflixCredentialVault();
    sessions = _Sessions();
    auth = _Auth(store);
    probes = 0;
    logouts = 0;
    flow = SipflixSignIn(
      probe: SipflixAccountProbe(
        auth: (_, _, _) async {
          probes++;
          return (status: 401, body: null);
        },
        logout: (_, _) async {
          logouts++;
        },
      ),
      serverRepo: _Servers(store),
      authStore: store,
      authRepo: auth,
      sessionRepo: sessions,
      vault: vault,
    );
  });
  SipflixProbeResult accepted(SipflixServerDef server, String id) =>
      SipflixProbeResult(
        server: server,
        outcome: SipflixProbeOutcome.accepted,
        routeUrl: server.defaultRoute.url,
        authResult: {
          'User': {'Id': id},
          'AccessToken': 'test-token-$id',
        },
      );

  test('different credentials saved on Alpha and Silo survive switching both directions', () async {
    final alpha = SipflixServers.alphaV2;
    final silo = SipflixServers.all.singleWhere(
      (s) => s.serverType == ServerType.jellyfin,
    );
    expect(
      await flow.connect(
        accepted(alpha, 'alpha-user'),
        username: 'alpha-name',
        password: 'alpha-password',
      ),
      isTrue,
    );
    expect(
      await flow.connect(
        accepted(silo, 'silo-user'),
        username: 'silo-name',
        password: 'silo-password',
      ),
      isTrue,
    );
    expect(flow.savedAccounts, hasLength(2));
    final alphaAccount = flow.savedAccounts.singleWhere(
      (a) => a.server.id == alpha.recordId,
    );
    expect(await flow.connectSaved(alphaAccount), isTrue);
    expect(sessions.calls.last.validate, isTrue);
    expect(sessions.calls.last.password, 'alpha-password');
    expect((await vault.read())?.username, 'alpha-name');
    final siloAccount = flow.savedAccounts.singleWhere(
      (a) => a.server.id == silo.recordId,
    );
    expect(await flow.connectSaved(siloAccount), isTrue);
    expect(sessions.calls.last.password, 'silo-password');
    expect(
      store.getUsers(alpha.recordId).single.accessToken,
      'test-token-alpha-user',
    );
    expect(
      store.getUsers(silo.recordId).single.accessToken,
      'test-token-silo-user',
    );
    expect(probes, 0);
    expect(logouts, 0);
  });
  test('remembering secondary accepted account does not activate it', () async {
    final alpha = SipflixServers.alphaV2;
    final silo = SipflixServers.all.singleWhere(
      (s) => s.serverType == ServerType.jellyfin,
    );
    await flow.connect(accepted(alpha, 'a'), username: 'alpha', password: 'a');
    await flow.remember(accepted(silo, 's'), username: 'silo', password: 's');
    expect(auth.activations, [false, false]);
    expect(sessions.calls, hasLength(1));
    expect((await vault.read())?.username, 'alpha');
    expect((await vault.read(serverId: silo.recordId))?.username, 'silo');
  });
  test('saved token without password is still offered and validated', () async {
    final server = SipflixServers.alphaV2.toRecord();
    await store.putServer(server);
    await store.putUser(
      PrivateUser(
        id: 'token-only',
        name: 'Token user',
        serverId: server.id,
        accessToken: 'test-saved-token',
        lastUsed: DateTime.utc(2026),
      ),
    );
    expect(await flow.connectSaved(flow.savedAccounts.single), isTrue);
    expect(sessions.calls.single.validate, isTrue);
    expect(sessions.calls.single.password, isNull);
    expect(probes, 0);
  });
  test(
    'failed saved switch preserves current vault account and other records',
    () async {
      final alpha = SipflixServers.alphaV2;
      final silo = SipflixServers.all.singleWhere(
        (s) => s.serverType == ServerType.jellyfin,
      );
      await flow.connect(
        accepted(alpha, 'a'),
        username: 'alpha',
        password: 'a',
      );
      await flow.remember(accepted(silo, 's'), username: 'silo', password: 's');
      sessions.succeed = false;
      expect(
        await flow.connectSaved(
          flow.savedAccounts.singleWhere((a) => a.server.id == silo.recordId),
        ),
        isFalse,
      );
      expect((await vault.read())?.username, 'alpha');
      expect(flow.savedAccounts, hasLength(2));
    },
  );
  test('adding Silo preserves legacy active Alpha credentials', () async {
    final alpha = SipflixServers.alphaV2;
    final silo = SipflixServers.all.singleWhere(
      (s) => s.serverType == ServerType.jellyfin,
    );
    sessions.activeServerId = alpha.recordId;
    await vault.save('legacy-alpha', 'legacy-password');
    await flow.connect(accepted(silo, 's'), username: 'silo', password: 's');
    expect(
      (await vault.read(serverId: alpha.recordId))?.username,
      'legacy-alpha',
    );
    expect((await vault.read(serverId: silo.recordId))?.username, 'silo');
  });

  group('Settings > Switch server (fleet 1.2.1)', () {
    // The probe the switch builds, answering 200 only for [acceptUrls].
    late List<String> probedUrls;
    SipflixSignIn flowAccepting(Set<String> acceptUrls) {
      probedUrls = [];
      return SipflixSignIn(
        probe: SipflixAccountProbe(
          auth: (baseUrl, _, _) async {
            probedUrls.add(baseUrl);
            if (acceptUrls.contains(baseUrl)) {
              return (
                status: 200,
                body: <String, dynamic>{
                  'User': {'Id': 'moved-user'},
                  'AccessToken': 'test-token-moved',
                },
              );
            }
            return (status: 401, body: null);
          },
          logout: (_, _) async {
            logouts++;
          },
          retryDelay: Duration.zero,
        ),
        serverRepo: _Servers(store),
        authStore: store,
        authRepo: auth,
        sessionRepo: sessions,
        vault: vault,
      );
    }

    test('the picker offers every Sipflix server, not only saved ones', () {
      final keys = SipflixServers.all.map((d) => d.key).toList();
      expect(keys, containsAll(['AlphaV2', 'emby2', 'iDuck']));
    });

    test('a server with a saved account switches on its own token', () async {
      final alpha = SipflixServers.alphaV2;
      final delta = SipflixServers.delta;
      await flow.connect(accepted(delta, 'd'), username: 'dee', password: 'd');
      await flow.remember(accepted(alpha, 'a'), username: 'ay', password: 'a');
      final calls = sessions.calls.length;

      expect(await flow.switchTo(alpha), SipflixSwitchOutcome.switched);
      expect(sessions.calls.length, calls + 1);
      expect(sessions.calls.last.serverId, alpha.recordId);
      expect(sessions.activeServerId, alpha.recordId);
      expect(probes, 0);
    });

    test('stored credentials are tried on the picked server only', () async {
      final delta = SipflixServers.delta;
      final iduck = SipflixServers.iDuck;
      await flow.connect(accepted(delta, 'd'), username: 'dee', password: 'd');
      final switching = flowAccepting({iduck.defaultRoute.url});

      expect(await switching.switchTo(iduck), SipflixSwitchOutcome.switched);
      expect(sessions.activeServerId, iduck.recordId);
      expect(
        probedUrls.every(
          (u) => iduck.routes.any((r) => r.url == u),
        ),
        isTrue,
        reason: 'no other server is asked: $probedUrls',
      );
      expect(sessions.calls.last.username, 'dee');
    });

    test('an account not on the picked server is sent to sign in there, '
        'still signed in where it was', () async {
      final delta = SipflixServers.delta;
      final iduck = SipflixServers.iDuck;
      await flow.connect(accepted(delta, 'd'), username: 'dee', password: 'd');
      final calls = sessions.calls.length;
      final switching = flowAccepting(const {});

      expect(await switching.switchTo(iduck), SipflixSwitchOutcome.needsSignIn);
      expect(sessions.calls.length, calls, reason: 'no session change');
      expect(sessions.activeServerId, delta.recordId);
      expect(store.getServer(iduck.recordId), isNotNull,
          reason: 'its sign-in screen needs the record');
      expect(
        sipflixSwitchSignInRoute(iduck),
        '/login?serverId=${iduck.recordId}&noUsers=true&switch=1',
      );
    });

    test('picking the current server does nothing', () async {
      final delta = SipflixServers.delta;
      await flow.connect(accepted(delta, 'd'), username: 'dee', password: 'd');
      final calls = sessions.calls.length;
      expect(await flow.switchTo(delta), SipflixSwitchOutcome.alreadyThere);
      expect(sessions.calls.length, calls);
    });
  });
}
