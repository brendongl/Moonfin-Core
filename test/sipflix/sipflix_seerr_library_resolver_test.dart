import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/services/seerr/seerr_api_models.dart';
import 'package:moonfin/sipflix/sipflix_seerr_library_resolver.dart';
import 'package:moonfin/sipflix/sipflix_servers.dart';

// The mediaInfo request.sipflix.net (Plex-mode Seerr) returns for Superman
// (tmdb 1061474), captured live 2026-11-03: no jellyfinMediaId at all.
const _supermanMediaInfo = <String, dynamic>{
  'id': 9001,
  'tmdbId': 1061474,
  'status': 5,
  'status4k': 5,
  'ratingKey': '147536',
  'mediaUrl':
      'https://emby.n2.d-crypt.io/web/index.html#!/item?id=1153945',
  'externalServiceSlug': '1061474',
};

const _ids = {
  'Tmdb': '1061474',
  'Imdb': 'tt5950044',
  'Tvdb': '343855',
};

Map<String, dynamic> _movie(
  String id,
  String path,
  int width,
  int size, {
  Map<String, String> ids = _ids,
}) => {
  'Id': id,
  'Type': 'Movie',
  'Name': 'Superman',
  'Path': path,
  'ProviderIds': ids,
  'MediaSources': [
    {
      'Id': 'mediasource_$id',
      'Path': path,
      'Size': size,
      'MediaStreams': [
        {'Type': 'Video', 'Width': width, 'Height': width >= 3840 ? 2160 : 1080},
      ],
    },
  ],
};

// AlphaV2's four separate Superman items (verified live, Emby 4.10.1).
final _alphaSuperman = [
  _movie(
    '1153945',
    '/mnt/unionfs/movies/20s/Superman (2025)/Superman (2025) [Remux-1080p].mkv',
    1920,
    26057070584,
  ),
  _movie(
    '380207',
    '/mnt/unionfs/movies/3d/3-d/Superman (2025)/Superman (2025) 3D [WEBDL-2160p].mkv',
    3840,
    7898192037,
  ),
  _movie(
    '414214',
    '/mnt/unionfs/movies/4k/Superman (2025)/Superman (2025) [Remux-2160p].mkv',
    3840,
    64277035246,
  ),
  _movie(
    '616054',
    '/mnt/unionfs/movies/4k-dv/Superman (2025)/Superman (2025) [Remux-2160p].mkv',
    3840,
    64277035246,
  ),
];

class _FakeServer {
  _FakeServer(this.items, {this.honoursProviderFilter = true});
  final List<Map<String, dynamic>> items;
  final bool honoursProviderFilter;
  final calls = <String>[];

  Future<List<Map<String, dynamic>>> fetch({
    List<String>? ids,
    String? anyProviderIdEquals,
    String? searchTerm,
    required List<String> types,
  }) async {
    calls.add(
      ids != null
          ? 'ids=${ids.join(',')}'
          : anyProviderIdEquals != null
          ? 'provider=$anyProviderIdEquals'
          : 'search=$searchTerm',
    );
    final typed = items.where((i) => types.contains(i['Type'])).toList();
    if (ids != null) return typed.where((i) => ids.contains(i['Id'])).toList();
    if (anyProviderIdEquals != null) {
      if (!honoursProviderFilter) return typed; // ignores it: everything
      final dot = anyProviderIdEquals.indexOf('.');
      final p = anyProviderIdEquals.substring(0, dot);
      final v = anyProviderIdEquals.substring(dot + 1);
      return typed
          .where((i) => SipflixSeerrLibraryResolver.hasProviderId(i, p, v))
          .toList();
    }
    return typed
        .where(
          (i) => i['Name'].toString().toLowerCase().contains(
            searchTerm!.toLowerCase(),
          ),
        )
        .toList();
  }
}

void main() {
  const alphaCdn = SipflixServers.cdnUrl;
  const delta = 'https://emby2.n2.d-crypt.io';

  test('the real request.sipflix.net mediaInfo parses, with no jellyfin id', () {
    final info = SeerrMediaInfo.fromJson(_supermanMediaInfo);
    expect(info.jellyfinMediaId, isNull);
    expect(info.jellyfinMediaId4k, isNull);
    expect(info.ratingKey, '147536');
    expect(info.mediaUrl, contains('id=1153945'));
    expect(
      SipflixSeerrLibraryResolver.isAvailable(
        status: info.status,
        status4k: info.status4k,
      ),
      isTrue,
    );
    // A numeric ratingKey from another fork still parses.
    expect(
      SeerrMediaInfo.fromJson({..._supermanMediaInfo, 'ratingKey': 147536})
          .ratingKey,
      '147536',
    );
  });

  test('availability: 4 and 5 on either track, nothing else', () {
    expect(SipflixSeerrLibraryResolver.isAvailable(status: 4), isTrue);
    expect(SipflixSeerrLibraryResolver.isAvailable(status4k: 5), isTrue);
    expect(
      SipflixSeerrLibraryResolver.isAvailable(status: 3, status4k: 1),
      isFalse,
    );
    expect(SipflixSeerrLibraryResolver.isAvailable(), isFalse);
  });

  test('mediaUrl id counts only on the server whose route it names', () {
    const url =
        'https://emby.n2.d-crypt.io/web/index.html#!/item?id=1153945';
    expect(
      SipflixSeerrLibraryResolver.mediaUrlItemId(url, SipflixServers.alphaV2),
      '1153945',
    );
    expect(
      SipflixSeerrLibraryResolver.mediaUrlItemId(url, SipflixServers.delta),
      isNull,
    );
    expect(SipflixSeerrLibraryResolver.mediaUrlItemId(url, null), isNull);
  });

  test('AlphaV2: Seerr link verified on the server and used first', () async {
    final server = _FakeServer(_alphaSuperman);
    final info = SeerrMediaInfo.fromJson(_supermanMediaInfo);
    final id = await SipflixSeerrLibraryResolver().resolve(
      cacheKey: 'AlphaV2|u',
      fetch: server.fetch,
      isTv: false,
      tmdbId: 1061474,
      mediaUrl: info.mediaUrl,
      serverRef: alphaCdn,
      cannotPlay4k: true,
    );
    expect(id, '1153945');
    expect(server.calls, ['ids=1153945']);
  });

  test('AlphaV2 without the link: policy picks the HD item, not 3D/4K',
      () async {
    for (final cannot in [true, false]) {
      final server = _FakeServer(_alphaSuperman);
      final id = await SipflixSeerrLibraryResolver().resolve(
        cacheKey: 'AlphaV2|u',
        fetch: server.fetch,
        isTv: false,
        tmdbId: 1061474,
        serverRef: alphaCdn,
        cannotPlay4k: cannot,
      );
      expect(id, '1153945', reason: 'cannotPlay4k=$cannot');
      expect(server.calls, ['provider=tmdb.1061474']);
    }
  });

  test('Delta: AlphaV2 link ignored, looked up on Delta by tmdb id', () async {
    // Delta has a separate DB; its only Superman is the 3D 2160p item.
    final server = _FakeServer([_alphaSuperman[1]]);
    final info = SeerrMediaInfo.fromJson(_supermanMediaInfo);
    final id = await SipflixSeerrLibraryResolver().resolve(
      cacheKey: 'emby2|u',
      fetch: server.fetch,
      isTv: false,
      tmdbId: 1061474,
      mediaUrl: info.mediaUrl,
      serverRef: delta,
      cannotPlay4k: true,
    );
    expect(id, '380207');
    expect(server.calls, ['provider=tmdb.1061474']);
  });

  test('Delta with several copies prefers the HD one', () async {
    final server = _FakeServer([
      _alphaSuperman[2],
      {..._alphaSuperman[0], 'Id': 'd-hd'},
    ]);
    final id = await SipflixSeerrLibraryResolver().resolve(
      cacheKey: 'emby2|u',
      fetch: server.fetch,
      isTv: false,
      tmdbId: 1061474,
      serverRef: delta,
      cannotPlay4k: false,
    );
    expect(id, 'd-hd');
  });

  test('a link to a 4K copy is not taken; the HD copy wins', () async {
    final server = _FakeServer(_alphaSuperman);
    final id = await SipflixSeerrLibraryResolver().resolve(
      cacheKey: 'AlphaV2|u',
      fetch: server.fetch,
      isTv: false,
      tmdbId: 1061474,
      mediaUrl: 'https://emby.n2.d-crypt.io/web/index.html#!/item?id=414214',
      serverRef: alphaCdn,
      cannotPlay4k: true,
    );
    expect(id, '1153945');
  });

  test('series: tmdb miss falls back to tvdb; HD folder before 4K', () async {
    Map<String, dynamic> got(String id, String folder) => {
      'Id': id,
      'Type': 'Series',
      'Name': 'Game of Thrones',
      'Path': '/mnt/unionfs/television/$folder/Game of Thrones (2011)',
      'ProviderIds': {'Tvdb': '121361'},
    };
    final server = _FakeServer([
      got('539826', '4k'),
      got('621307', '4k-dv'),
      got('796611', '10s'),
      // Same tmdb number, but a movie: must never match a tv lookup.
      _movie('m1399', '/m/x.mkv', 1920, 1, ids: {'Tmdb': '1399'}),
    ]);
    final id = await SipflixSeerrLibraryResolver().resolve(
      cacheKey: 'AlphaV2|u',
      fetch: server.fetch,
      isTv: true,
      tmdbId: 1399,
      tvdbId: 121361,
      serverRef: alphaCdn,
      cannotPlay4k: false,
    );
    expect(id, '796611');
    expect(server.calls, ['provider=tmdb.1399', 'provider=tvdb.121361']);
  });

  test('server ignoring AnyProviderIdEquals: no false match, title search',
      () async {
    final server = _FakeServer([
      {..._movie('x1', '/m/other.mkv', 1920, 5), 'Name': 'Other', 'ProviderIds': {'Tmdb': '1'}},
      {..._alphaSuperman[0], 'Id': 'silo-1'},
    ], honoursProviderFilter: false);
    final id = await SipflixSeerrLibraryResolver().resolve(
      cacheKey: 'dumb|u',
      fetch: server.fetch,
      isTv: false,
      tmdbId: 1061474,
      title: 'Superman',
      serverRef: 'https://s.sipflix.net',
      cannotPlay4k: true,
    );
    expect(id, 'silo-1');
  });

  test('not on the server: null, cached; force retries; hits cached',
      () async {
    var now = DateTime(2026, 11, 3);
    final resolver = SipflixSeerrLibraryResolver(now: () => now);
    final server = _FakeServer([]);
    Future<String?> run({bool force = false}) => resolver.resolve(
      cacheKey: 'emby2|u',
      fetch: server.fetch,
      isTv: false,
      tmdbId: 1061474,
      imdbId: 'tt5950044',
      serverRef: delta,
      cannotPlay4k: true,
      force: force,
    );
    expect(await run(), isNull);
    final first = server.calls.length;
    expect(first, 2); // tmdb, imdb
    expect(await run(), isNull);
    expect(server.calls.length, first, reason: 'miss cached');
    server.items.add({..._alphaSuperman[0], 'Id': 'late'});
    expect(await run(force: true), 'late');
    final afterHit = server.calls.length;
    expect(await run(), 'late');
    expect(server.calls.length, afterHit, reason: 'hit cached');
    // A different server is a different cache entry.
    expect(
      await resolver.resolve(
        cacheKey: 'AlphaV2|u',
        fetch: _FakeServer([]).fetch,
        isTv: false,
        tmdbId: 1061474,
        serverRef: alphaCdn,
      ),
      isNull,
    );
    now = now.add(SipflixSeerrLibraryResolver.missTtl);
  });

  test('a failing server is a miss, not an error', () async {
    final id = await SipflixSeerrLibraryResolver().resolve(
      cacheKey: 'emby2|u',
      fetch: ({ids, anyProviderIdEquals, searchTerm, required types}) =>
          Future.error(Exception('502')),
      isTv: false,
      tmdbId: 1061474,
      title: 'Superman',
      serverRef: delta,
    );
    expect(id, isNull);
  });
}
