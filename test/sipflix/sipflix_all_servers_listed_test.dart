// Sipflix 1.3.0 (2400065): the sidebar's server list (Switch User) showed only
// the servers a box already had records for — on an upgraded box, AlphaV2
// alone — because injectOrMigrate only ever made the AlphaV2 record. Every
// launch now makes sure all four hardcoded servers have a record, without
// touching existing records, users, tokens or the active server, and every
// list shows them in the order AlphaV2, Delta, iDuck, Silo.
import 'package:flutter_test/flutter_test.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:moonfin/auth/models/server.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/store/authentication_store.dart';
import 'package:moonfin/sipflix/sipflix_route_pin.dart';
import 'package:moonfin/sipflix/sipflix_servers.dart';
import 'package:moonfin/ui/widgets/user_menu_dialog.dart';

const _order = ['AlphaV2', 'emby2', 'iDuck', 'dumb'];

List<String> _keys(Iterable<Server> servers) => [
  for (final s in servers) SipflixServers.defForServer(s)?.key ?? s.name,
];

PrivateUser _user(String serverId, {String token = 'tok'}) => PrivateUser(
  id: 'user-$serverId',
  name: 'SipflixTester',
  serverId: serverId,
  accessToken: token,
  lastUsed: DateTime.utc(2026),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthenticationStore store;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SipflixRoutePin.debugReset();
    store = AuthenticationStore();
    await store.init();
  });

  void expectAllFourOnce() {
    final sipflix = store.getServers().where(
      SipflixServers.isSipflixServerRecord,
    );
    expect(sipflix, hasLength(4));
    for (final def in SipflixServers.all) {
      final matches = sipflix.where(
        (s) => SipflixServers.defForServer(s) == def,
      );
      expect(matches, hasLength(1), reason: '${def.name} once');
      final record = matches.single;
      expect(record.serverType, def.serverType, reason: def.name);
      expect(record.setupCompleted, isTrue, reason: def.name);
      expect(
        def.routes.map((r) => r.url),
        contains(record.address),
        reason: '${def.name} on one of its own routes',
      );
    }
  }

  test('fresh install gets all four records on their default routes', () async {
    await SipflixServers.injectOrMigrate(store);

    expectAllFourOnce();
    for (final def in SipflixServers.all) {
      final record = store.getServer(def.recordId)!;
      expect(record.name, def.name);
      expect(record.address, def.defaultRoute.url);
    }
    expect(
      store.getServer(SipflixServers.dumb.recordId)!.serverType,
      ServerType.jellyfin,
    );
    expect(_keys(SipflixServers.inListOrder(store.getServers())), _order);
  });

  test('a new record starts on the route pinned for that server', () async {
    SharedPreferences.setMockInitialValues({
      SipflixRoutePin.prefsKey: '{"${SipflixServers.delta.recordId}":"cdn2"}',
    });
    await SipflixServers.injectOrMigrate(store);
    expect(
      store.getServer(SipflixServers.delta.recordId)!.address,
      'https://emby.cdn2.d-crypt.io',
    );
  });

  test('upgrade from a box with only AlphaV2 (signed in, on Direct) adds the '
      'other three and leaves AlphaV2, its user and its route alone', () async {
    SharedPreferences.setMockInitialValues({'sipflix_route_migrated_v1': true});
    final alpha = SipflixServers.alphaV2.toRecord(
      address: SipflixServers.directUrl,
    );
    await store.putServer(alpha);
    await store.putUser(_user(alpha.id));

    await SipflixServers.injectOrMigrate(store);

    expectAllFourOnce();
    final after = store.getServer(SipflixServers.serverId)!;
    expect(after.address, SipflixServers.directUrl);
    expect(store.getUsers(alpha.id).single.accessToken, 'tok');
    for (final def in SipflixServers.all.skip(1)) {
      expect(store.getUsers(def.recordId), isEmpty, reason: def.name);
    }
  });

  test('an upgraded box whose AlphaV2 record predates the fixed id is matched '
      'by address, not duplicated', () async {
    await store.putServer(
      Server(
        id: 'legacy-random-id',
        name: 'Sipflix',
        address: SipflixServers.cdnUrl,
        version: '4.9.5.0',
        serverType: ServerType.emby,
        setupCompleted: true,
        dateAdded: DateTime(2026, 1, 1),
      ),
    );
    await store.putUser(_user('legacy-random-id'));

    await SipflixServers.injectOrMigrate(store);

    expectAllFourOnce();
    expect(store.getServer(SipflixServers.serverId), isNull);
    expect(store.getServer('legacy-random-id'), isNotNull);
  });

  test(
    'a box with all four leaves every record, user and token as it is',
    () async {
      SharedPreferences.setMockInitialValues({
        'sipflix_route_migrated_v1': true,
      });
      final before = <String, Server>{};
      for (final def in SipflixServers.all) {
        final record = def.toRecord(address: def.routes.last.url);
        before[def.recordId] = record;
        await store.putServer(record);
        await store.putUser(_user(def.recordId, token: 'tok-${def.key}'));
      }

      await SipflixServers.injectOrMigrate(store);
      await SipflixServers.injectOrMigrate(store);

      expectAllFourOnce();
      expect(store.getServers(), hasLength(4));
      for (final def in SipflixServers.all) {
        expect(
          store.getServer(def.recordId)!.address,
          before[def.recordId]!.address,
        );
        expect(
          store.getUsers(def.recordId).single.accessToken,
          'tok-${def.key}',
        );
      }
    },
  );

  test('repeated launches never duplicate a record', () async {
    for (var i = 0; i < 3; i++) {
      await SipflixServers.injectOrMigrate(store);
    }
    expectAllFourOnce();
    expect(store.getServers(), hasLength(4));
  });

  test('old names are corrected (Sipflix stub, Sipflix DUMB)', () async {
    await store.putServer(
      SipflixServers.alphaV2.toRecord().copyWith(name: 'Sipflix'),
    );
    await store.putServer(
      SipflixServers.dumb.toRecord().copyWith(name: 'Sipflix DUMB'),
    );
    await SipflixServers.injectOrMigrate(store);
    expect(store.getServer(SipflixServers.serverId)!.name, 'AlphaV2');
    expect(store.getServer(SipflixServers.dumb.recordId)!.name, 'Silo');
  });

  test('list order is AlphaV2, Delta, iDuck, Silo, then anything else', () {
    final other = Server(
      id: 'jf',
      name: 'Jellyfin',
      address: 'http://192.168.50.101:8096',
      version: '10.11.11',
      serverType: ServerType.jellyfin,
      setupCompleted: true,
      dateAdded: DateTime(2026, 1, 1),
    );
    final shuffled = [
      SipflixServers.dumb.toRecord(),
      other,
      SipflixServers.iDuck.toRecord(),
      SipflixServers.alphaV2.toRecord(),
      SipflixServers.delta.toRecord(),
    ];
    expect(_keys(SipflixServers.inListOrder(shuffled)), [
      ..._order,
      'Jellyfin',
    ]);
  });

  group('Switch User cards (the sidebar server list)', () {
    List<String> describe(List<SwitchUserEntry<(Server, String)>> entries) => [
      for (final e in entries)
        e.account != null
            ? '${SipflixServers.defForServer(e.account!.$1)?.name ?? e.account!.$1.name}:${e.account!.$2}'
            : '${e.signIn!.name}:sign-in',
    ];

    test('a box signed in to AlphaV2 only offers the other three', () {
      final alpha = SipflixServers.alphaV2.toRecord();
      final entries = switchUserEntries<(Server, String)>([
        (alpha, 'SipflixTester'),
      ], (a) => a.$1);
      expect(describe(entries), [
        'AlphaV2:SipflixTester',
        'Delta:sign-in',
        'iDuck:sign-in',
        'Silo:sign-in',
      ]);
    });

    test('accounts sit in server order, with sign-in cards between', () {
      final silo = SipflixServers.dumb.toRecord();
      final delta = SipflixServers.delta.toRecord();
      final entries = switchUserEntries<(Server, String)>([
        (silo, 'a'),
        (delta, 'b'),
        (delta, 'c'),
      ], (a) => a.$1);
      expect(describe(entries), [
        'AlphaV2:sign-in',
        'Delta:b',
        'Delta:c',
        'iDuck:sign-in',
        'Silo:a',
      ]);
    });

    test('a box signed in to all four shows no sign-in cards', () {
      final entries = switchUserEntries<(Server, String)>([
        for (final d in SipflixServers.all.reversed) (d.toRecord(), d.key),
      ], (a) => a.$1);
      expect(entries.every((e) => e.account != null), isTrue);
      expect(describe(entries), [
        'AlphaV2:AlphaV2',
        'Delta:emby2',
        'iDuck:iDuck',
        'Silo:dumb',
      ]);
    });
  });
}
