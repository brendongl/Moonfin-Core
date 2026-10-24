import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/sipflix/sipflix_account_probe.dart';
import 'package:moonfin/sipflix/sipflix_servers.dart';
import 'package:moonfin/sipflix/sipflix_sign_in.dart';

SipflixProbeResult accepted(SipflixServerDef server) => SipflixProbeResult(
  server: server,
  outcome: SipflixProbeOutcome.accepted,
  routeUrl: server.routes.first.url,
  authResult: const {
    'AccessToken': 'fixture',
    'User': {'Id': 'fixture'},
  },
);

class _Flow extends Fake implements SipflixSignIn {
  _Flow(this.results);
  final List<SipflixProbeResult> results;
  SipflixProbeResult? connected;
  final remembered = <SipflixProbeResult>[];

  @override
  Future<List<SipflixProbeResult>> probe(
    String username,
    String password, {
    List<SipflixServerDef> servers = SipflixServers.all,
  }) async => results;

  @override
  Future<bool> remember(
    SipflixProbeResult chosen, {
    required String username,
    required String password,
  }) async {
    remembered.add(chosen);
    return true;
  }

  @override
  Future<bool> connect(
    SipflixProbeResult chosen, {
    required String username,
    required String password,
  }) async {
    connected = chosen;
    return true;
  }

  @override
  Future<void> release(Iterable<SipflixProbeResult> unused) async {}
}

void main() {
  Future<BuildContext> mount(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (value) {
            context = value;
            return const SizedBox();
          },
        ),
      ),
    );
    return context;
  }

  final alpha = accepted(SipflixServers.alphaV2);
  final delta = accepted(SipflixServers.delta);
  final iduck = accepted(SipflixServers.iDuck);

  testWidgets('a server picked on the list is not asked for again', (
    tester,
  ) async {
    final context = await mount(tester);
    final flow = _Flow([alpha, delta, iduck]);
    var asked = 0;
    final error = await runSipflixSignIn(
      context,
      username: 'fixture',
      password: 'fixture',
      signIn: flow,
      preferredKey: SipflixServers.alphaV2.key,
      pickServer: (_, _) async {
        asked++;
        return delta;
      },
    );
    expect(error, isNull);
    expect(asked, 0, reason: 'no second "Choose a server" question');
    expect(flow.connected, alpha);
    // The other servers that took the account stay saved for Switch server.
    expect(flow.remembered, unorderedEquals([delta, iduck]));
  });

  testWidgets('with no server picked, several matches still ask', (
    tester,
  ) async {
    final context = await mount(tester);
    final flow = _Flow([alpha, delta, iduck]);
    var asked = 0;
    final error = await runSipflixSignIn(
      context,
      username: 'fixture',
      password: 'fixture',
      signIn: flow,
      pickServer: (_, _) async {
        asked++;
        return iduck;
      },
    );
    expect(error, isNull);
    expect(asked, 1);
    expect(flow.connected, iduck);
  });

  testWidgets('a picked server that refused the account still asks', (
    tester,
  ) async {
    final context = await mount(tester);
    final flow = _Flow([delta, iduck]);
    var asked = 0;
    await runSipflixSignIn(
      context,
      username: 'fixture',
      password: 'fixture',
      signIn: flow,
      preferredKey: SipflixServers.alphaV2.key,
      pickServer: (_, _) async {
        asked++;
        return delta;
      },
    );
    expect(asked, 1);
    expect(flow.connected, delta);
  });

  test('the list pick is remembered per server and cleared', () {
    SipflixServerChoice.markPicked('srv-a');
    expect(SipflixServerChoice.isPicked('srv-a'), isTrue);
    expect(SipflixServerChoice.isPicked('srv-b'), isFalse);
    SipflixServerChoice.clear();
    expect(SipflixServerChoice.isPicked('srv-a'), isFalse);
  });
}
