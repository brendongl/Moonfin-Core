import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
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
import 'package:moonfin/ui/screens/home/session_keyed_home.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Servers extends Fake implements ServerRepository {
  _Servers(this.store);
  final AuthenticationStore store;
  @override
  List<Server> get servers => store.getServers();
  @override
  Future<void> loadStoredServers() async {}
}

/// Stands in for SessionRepository: switching moves the active server and user
/// and reports switching, then ready, the way the real one does.
class _Sessions extends Fake implements SessionRepository {
  final _states = StreamController<SessionState>.broadcast();
  @override
  String? activeServerId;
  @override
  String? activeUserId;
  @override
  Stream<SessionState> get stateStream => _states.stream;

  @override
  Future<bool> switchCurrentSession({
    required String serverId,
    required String userId,
    String? username,
    String? password,
    bool validateToken = false,
  }) async {
    _states.add(SessionState.switching);
    activeServerId = serverId;
    activeUserId = userId;
    _states.add(SessionState.ready);
    return true;
  }
}

class _Auth extends Fake implements AuthRepository {
  _Auth(this.store);
  final AuthenticationStore store;
  @override
  Future<LoginState> storeAuthResult({
    required Map<String, dynamic> result,
    required String serverId,
    required String fallbackName,
  }) async {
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

/// Stands in for Home: each new state loads the rows of the server that is
/// active when it is built, as HomeScreen's view model does.
class _HomeProbe extends StatefulWidget {
  const _HomeProbe({super.key, required this.sessions, required this.loads});
  final _Sessions sessions;
  final List<String?> loads;
  @override
  State<_HomeProbe> createState() => _HomeProbeState();
}

class _HomeProbeState extends State<_HomeProbe> {
  late final String? server = widget.sessions.activeServerId;
  @override
  void initState() {
    super.initState();
    widget.loads.add(server);
  }

  @override
  Widget build(BuildContext context) => Text('home:$server');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  testWidgets('Switch server while Home is the current route rebuilds Home '
      'on the new server', (tester) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final store = AuthenticationStore();
    await store.init();
    final sessions = _Sessions();
    final flow = SipflixSignIn(
      probe: SipflixAccountProbe(
        auth: (_, _, _) async => (status: 401, body: null),
        logout: (_, _) async {},
      ),
      serverRepo: _Servers(store),
      authStore: store,
      authRepo: _Auth(store),
      sessionRepo: sessions,
      vault: SipflixCredentialVault(),
    );

    // Signed in to Delta, with the same account also saved on iDuck.
    await tester.runAsync(() async {
      await flow.connect(
        accepted(SipflixServers.delta, 'delta-user'),
        username: 'tester',
        password: 'pw',
      );
      await flow.remember(
        accepted(SipflixServers.iDuck, 'iduck-user'),
        username: 'tester',
        password: 'pw',
      );
    });
    expect(sessions.activeServerId, SipflixServers.delta.recordId);

    final loads = <String?>[];
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => SessionKeyedHome(
            session: sessions,
            builder: (_, key) =>
                _HomeProbe(key: key, sessions: sessions, loads: loads),
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    expect(loads, [SipflixServers.delta.recordId]);
    expect(find.text('home:${SipflixServers.delta.recordId}'), findsOneWidget);

    late SipflixSwitchOutcome outcome;
    await tester.runAsync(() async {
      outcome = await flow.switchTo(SipflixServers.iDuck);
    });
    // What runSipflixSwitchServer does next: a no-op, Home is already here.
    router.go('/');
    await tester.pumpAndSettle();

    expect(outcome, SipflixSwitchOutcome.switched);
    expect(sessions.activeServerId, SipflixServers.iDuck.recordId);
    expect(sessions.activeUserId, 'iduck-user');
    // Home was built again and loaded the new server's rows.
    expect(loads, [
      SipflixServers.delta.recordId,
      SipflixServers.iDuck.recordId,
    ]);
    expect(find.text('home:${SipflixServers.iDuck.recordId}'), findsOneWidget);
    expect(find.text('home:${SipflixServers.delta.recordId}'), findsNothing);
  });

  testWidgets('a ready session on the same server leaves Home alone', (
    tester,
  ) async {
    final sessions = _Sessions()
      ..activeServerId = 'srv'
      ..activeUserId = 'u';
    final loads = <String?>[];
    await tester.pumpWidget(
      MaterialApp(
        home: SessionKeyedHome(
          session: sessions,
          builder: (_, key) =>
              _HomeProbe(key: key, sessions: sessions, loads: loads),
        ),
      ),
    );
    await sessions.switchCurrentSession(serverId: 'srv', userId: 'u');
    await tester.pump();
    expect(loads, ['srv']);
  });
}
