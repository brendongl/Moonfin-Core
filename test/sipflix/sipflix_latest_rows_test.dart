import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/models/aggregated_library.dart';
import 'package:moonfin/data/models/home_row.dart';
import 'package:moonfin/data/repositories/user_views_repository.dart';
import 'package:moonfin/data/services/home_row_cache_store.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/sipflix/sipflix_latest_rows.dart';
import 'package:moonfin/ui/screens/home/home_row_prefetch.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:server_core/server_core.dart';

class _Storage extends PathProviderPlatform with MockPlatformInterfaceMixin {
  _Storage(this.dir);
  final Directory dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir.path;
}

class _Client extends Mock implements MediaServerClient {}

class _Items extends Mock implements ItemsApi {}

class _Prefs extends Mock implements UserPreferences {}

class _Views extends Mock implements UserViewsRepository {}

AggregatedLibrary view(String id, [String type = 'tvshows']) =>
    AggregatedLibrary(
      id: id,
      name: id,
      collectionType: type,
      serverId: 'server',
    );

AggregatedItem item(String id, String type, int day, [String? series]) =>
    AggregatedItem(
      id: id,
      serverId: 'url',
      rawData: {
        'Id': id,
        'Name': id,
        'Type': type,
        'DateCreated': '2026-12-${day.toString().padLeft(2, '0')}T12:00:00Z',
        if (series != null) ...{'SeriesId': series, 'SeriesName': series},
      },
    );

HomeRow row(String name, List<AggregatedItem> items) => HomeRow(
  id: 'latest_$name',
  title: name,
  rowType: HomeRowType.latestMedia,
  items: items,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('only page TV Latest rows when the viewer moves horizontally', () {
    const id = 'latest_movies';
    expect(allowHomeRowPaging(androidTv: true, rowId: id), false);
    expect(allowHomeRowPaging(androidTv: true, rowId: id, focusedCard: 7), true);
    expect(allowHomeRowPaging(androidTv: true, rowId: id, horizontalOffset: 40), true);
    expect(allowHomeRowPaging(androidTv: true, rowId: 'resume'), true);
    expect(allowHomeRowPaging(androidTv: false, rowId: id), true);
    expect(SipflixLatestRows.supports(ServerType.emby), true);
    expect(SipflixLatestRows.supports(ServerType.jellyfin), true);
    expect(SipflixLatestRows.supports(ServerType.plex), false);
  });
  late Directory dir;
  late PathProviderPlatform old;
  final views = List.generate(17, (i) => view('$i'));
  late SipflixLatestRows cache;
  int count = 0, active = 0, peak = 0;
  Future<HomeRow> fetch(AggregatedLibrary lib) async {
    count++;
    active++;
    if (active > peak) peak = active;
    await Future<void>.delayed(Duration.zero);
    active--;
    return row(lib.id, [item(lib.id, 'Series', 1)]);
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('latest-rows-');
    old = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Storage(dir);
    cache = SipflixLatestRows(HomeRowCacheStore.latest());
    count = active = peak = 0;
  });
  tearDown(() {
    PathProviderPlatform.instance = old;
    dir.deleteSync(recursive: true);
  });

  test(
    'Home and both launcher rows share one bounded batch across cold starts',
    () async {
      final result = await Future.wait(
        List.generate(3, (_) => cache.resolve('owner', views, fetch)),
      );
      expect(result.every((list) => list.length == 17), true);
      expect(peak, 2);
      expect(count, 17);
      for (var i = 0; i < 3; i++) {
        final fresh = SipflixLatestRows(HomeRowCacheStore.latest());
        expect(await fresh.resolve('owner', views, fetch), hasLength(17));
      }
      expect(count, 17);
      expect(await HomeRowCacheStore().read('owner'), isNull);
    },
  );

  test(
    'headless misses do no work and cannot reuse other user results',
    () async {
      await cache.resolve('a', views, fetch);
      expect(await cache.resolve('b', views, fetch, cacheOnly: true), isEmpty);
      expect(
        await cache.resolve('a', views, fetch, cacheOnly: true),
        hasLength(17),
      );
      expect(count, 17);
      await cache.resolve('b', views, fetch);
      expect(count, 34);
    },
  );

  test(
    'force reload, expiry and backward clock invalidate snapshots',
    () async {
      await cache.resolve('a', views, fetch);
      await cache.resolve('a', views, fetch, force: true);
      expect(count, 34);
      for (final minutes in [-11, 2]) {
        final file = dir.listSync().whereType<File>().single;
        final json = jsonDecode(file.readAsStringSync()) as Map;
        json['savedAt'] = DateTime.now()
            .add(Duration(minutes: minutes))
            .millisecondsSinceEpoch;
        file.writeAsStringSync(jsonEncode(json));
        await cache.resolve('a', views, fetch);
      }
      expect(count, 68);
    },
  );

  test('failed batch is not retained and a later retry succeeds', () async {
    await expectLater(
      cache.resolve('a', views, (_) async => throw StateError('offline')),
      throwsStateError,
    );
    expect(await cache.resolve('a', views, fetch), hasLength(17));
  });

  test(
    'excluded, blank and duplicate library ids cannot reach the loader',
    () async {
      final repo = _Views();
      when(repo.getAllViewsIncludingHidden).thenAnswer(
        (_) async => [
          view('a'),
          view('b'),
          view('a'),
          view(''),
          view('  '),
          view('c', 'livetv'),
          view('d', 'BoxSets'),
          view('e', 'playlists'),
        ],
      );
      when(repo.cachedUserConfiguration).thenAnswer(
        (_) async => const UserConfiguration(latestItemsExcludes: ['b']),
      );
      expect((await SipflixLatestRows.libraries(repo)).map((v) => v.id), ['a']);
    },
  );

  test('launcher sorts across libraries, collapses by series and uses the deep-link server', () {
    final rows = [
      row('a', [
        item('one', 'Episode', 2, 'show'),
        item('movie', 'Movie', 5),
        item('x', 'Series', 3),
      ]),
      row('b', [
        item('two', 'Episode', 4, 'show'),
        item('movie', 'Movie', 5),
        item('other', 'Movie', 1),
      ]),
    ];
    final shows = SipflixLatestRows.channel(
      rows,
      'factory',
      tv: true,
      limit: 20,
    );
    expect(shows.map((s) => s.id), ['show', 'x']);
    expect(shows.every((s) => s.serverId == 'factory'), true);
    expect(rows.first.items.first.serverId, 'url');
    expect(
      SipflixLatestRows.channel(rows, 'factory', tv: false, limit: 1).single.id,
      'movie',
    );
  });

  test('actual Home loader requests only scoped TV and movie rows, isolates changes', () async {
    final client = _Client();
    when(() => client.serverType).thenReturn(ServerType.emby);
    final api = _Items();
    final prefs = _Prefs();
    var user = 'first', url = 'server', ratings = '';
    when(() => client.userId).thenAnswer((_) => user);
    when(() => client.baseUrl).thenAnswer((_) => url);
    when(() => client.itemsApi).thenReturn(api);
    when(() => prefs.get(UserPreferences.blockedParentalRatings))
        .thenAnswer((_) => ratings);
    final calls = <String>[];
    when(
      () => api.getLatestItems(
        parentId: any(named: 'parentId'),
        limit: any(named: 'limit'),
        fields: any(named: 'fields'),
        enableImageTypes: any(named: 'enableImageTypes'),
        imageTypeLimit: any(named: 'imageTypeLimit'),
      ),
    ).thenAnswer((i) async {
      final parent = i.namedArguments[#parentId] as String;
      calls.add('$parent/${i.namedArguments[#limit]}');
      return {
        'Items': [item(parent, parent == 'tv' ? 'Series' : 'Movie', 1).rawData],
      };
    });
    final libs = [view('tv'), view('film', 'movies')];
    for (var j = 0; j < 3; j++) {
      final rows = await cache.load(client, prefs, libs);
      expect(rows.map((r) => r.id), ['latest_tv', 'latest_film']);
    }
    expect(calls, ['tv/60', 'film/15']);
    user = 'second';
    await cache.load(client, prefs, libs);
    url = 'other';
    await cache.load(client, prefs, libs);
    ratings = 'R';
    await cache.load(client, prefs, libs);
    expect(calls.length, 8);
    await cache.load(client, prefs, [view('tv')]);
    expect(calls.last, 'tv/60');
    expect(calls.length, 9);
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    await cache.load(client, prefs, [view('tv')]);
    expect(calls.length, 10);
    expect(calls.every((call) => !call.endsWith('/80')), true);
  });
}
