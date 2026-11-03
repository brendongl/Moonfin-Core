import 'sipflix_4k_policy.dart';
import 'sipflix_servers.dart';

/// One library query: either [ids], a provider match
/// ([anyProviderIdEquals], `provider.id`) or a [searchTerm], always limited to
/// [types] (`Movie` or `Series`). Returns the raw item maps, which must carry
/// `ProviderIds`, and for movies `MediaSources`.
typedef SipflixLibraryFetch =
    Future<List<Map<String, dynamic>>> Function({
      List<String>? ids,
      String? anyProviderIdEquals,
      String? searchTerm,
      required List<String> types,
    });

/// Sipflix: finds the library copy of a title Seerr says is available.
///
/// Upstream relies on Seerr's `mediaInfo.jellyfinMediaId`. Our AlphaV2/Delta
/// Seerr (request.sipflix.net) is a provider Seerr configured as a Plex
/// backend, so its mediaInfo carries only `ratingKey` and a `mediaUrl` that
/// points at an AlphaV2 item, which means nothing on Delta (separate DB).
/// So the title is looked up on the server this box is signed in to, by
/// provider id (`AnyProviderIdEquals=tmdb.<id>`, verified on Emby 4.10.1
/// AlphaV2 and Delta, case-insensitive provider name), then tvdb/imdb, then a
/// title search. Every result is checked against its own `ProviderIds`, so a
/// server that ignores the filter (it would return the whole library) never
/// produces a wrong match.
///
/// When several items match (AlphaV2 keeps per-quality folders: 1080p, 3D,
/// 4K, 4K-DV as separate items), the one holding the source
/// [Sipflix4kPolicy.defaultSource] would pick wins: HD on Delta and on boxes
/// that can't play 4K, never a 3D file, the smallest file on AlphaV2/Delta.
class SipflixSeerrLibraryResolver {
  SipflixSeerrLibraryResolver({DateTime Function()? now})
    : _now = now ?? DateTime.now;

  /// The session-wide cache the detail screens share.
  static final SipflixSeerrLibraryResolver instance =
      SipflixSeerrLibraryResolver();

  final DateTime Function() _now;

  /// A miss is retried after this long, since the title may be mid-import.
  static const missTtl = Duration(minutes: 2);

  final Map<String, _Entry> _cache = {};
  final Map<String, Future<String?>> _inFlight = {};

  /// Seerr's "partially available" (4) or "available" (5), on either track.
  static bool isAvailable({int? status, int? status4k}) =>
      status == 4 || status == 5 || status4k == 4 || status4k == 5;

  /// The `id=` of a Seerr `mediaUrl`
  /// (`https://emby.n2.d-crypt.io/web/index.html#!/item?id=1153945`), but only
  /// when its host is one of [server]'s own routes. Anything else is an id in
  /// some other server's database.
  static String? mediaUrlItemId(String? mediaUrl, SipflixServerDef? server) {
    if (mediaUrl == null || mediaUrl.isEmpty || server == null) return null;
    final uri = Uri.tryParse(mediaUrl);
    if (uri == null || uri.host.isEmpty) return null;
    final host = uri.host.toLowerCase();
    final ours = server.routes.any(
      (r) => Uri.tryParse(r.url)?.host.toLowerCase() == host,
    );
    if (!ours) return null;
    final match = RegExp(r'[?&#]id=([A-Za-z0-9-]+)').firstMatch(mediaUrl);
    return match?.group(1);
  }

  /// Whether [item]'s own `ProviderIds` contain [provider] = [value]
  /// (provider name compared case-insensitively).
  static bool hasProviderId(Map item, String provider, String value) {
    final ids = item['ProviderIds'];
    if (ids is! Map || value.isEmpty) return false;
    final want = provider.toLowerCase();
    for (final entry in ids.entries) {
      if (entry.key.toString().toLowerCase() == want &&
          entry.value?.toString().toLowerCase() == value.toLowerCase()) {
        return true;
      }
    }
    return false;
  }

  /// The id of the item in [items] that the Sipflix version policy would play.
  static String? pickPreferred(
    List<Map<String, dynamic>> items, {
    required bool isTv,
    String? serverRef,
    bool? cannotPlay4k,
  }) {
    if (items.isEmpty) return null;
    if (items.length == 1) return items.first['Id']?.toString();
    final sources = <Map<String, dynamic>>[];
    for (final item in items) {
      final id = item['Id']?.toString();
      if (id == null) continue;
      final raw = item['MediaSources'];
      final own = raw is List ? raw.whereType<Map>().toList() : const <Map>[];
      if (isTv || own.isEmpty) {
        // A series has no sources; its folder says what it is
        // (`television/4k/...`, `television/4k-dv/...`).
        sources.add({
          'Id': id,
          'Name': item['Name'],
          'Path': item['Path'],
          '_owner': id,
        });
      } else {
        for (final s in own) {
          sources.add({...s.cast<String, dynamic>(), '_owner': id});
        }
      }
    }
    // Sizes are unknown for series, so HD folders go first and the policy's
    // "first in order" fallback lands on the smaller copy.
    final ordered = [
      ...sources.where((s) => !Sipflix4kPolicy.isUhdSource(s)),
      ...sources.where((s) => Sipflix4kPolicy.isUhdSource(s)),
    ];
    final chosen = Sipflix4kPolicy.defaultSource(
      ordered,
      cannotPlay4k: cannotPlay4k,
      serverRef: serverRef,
    );
    // Nothing allowed (e.g. Delta holding only a 4K copy): open that copy, and
    // let the detail page explain why it won't play.
    return (chosen ?? ordered.first)['_owner']?.toString();
  }

  /// Library item id for a Seerr title on the active server, or null.
  ///
  /// [cacheKey] names the server and account (results differ per library
  /// access). [force] skips a cached miss (a hit is always reused).
  Future<String?> resolve({
    required String cacheKey,
    required SipflixLibraryFetch fetch,
    required bool isTv,
    required int tmdbId,
    int? tvdbId,
    String? imdbId,
    String? title,
    String? mediaUrl,
    String? serverRef,
    bool? cannotPlay4k,
    bool force = false,
  }) {
    final key = '$cacheKey|${isTv ? 'tv' : 'movie'}|$tmdbId';
    final cached = _cache[key];
    if (cached != null) {
      if (cached.id != null) return Future.value(cached.id);
      if (!force && _now().difference(cached.at) < missTtl) {
        return Future.value(null);
      }
    }
    final running = _inFlight[key];
    if (running != null) return running;
    final future = _lookup(
      fetch: fetch,
      isTv: isTv,
      tmdbId: tmdbId,
      tvdbId: tvdbId,
      imdbId: imdbId,
      title: title,
      mediaUrl: mediaUrl,
      serverRef: serverRef,
      cannotPlay4k: cannotPlay4k,
    ).then((id) {
      _cache[key] = _Entry(id, _now());
      return id;
    }).whenComplete(() {
      // A block body: `remove` returns this very future, and handing that
      // back to whenComplete would make it wait on itself.
      _inFlight.remove(key);
    });
    _inFlight[key] = future;
    return future;
  }

  Future<String?> _lookup({
    required SipflixLibraryFetch fetch,
    required bool isTv,
    required int tmdbId,
    int? tvdbId,
    String? imdbId,
    String? title,
    String? mediaUrl,
    String? serverRef,
    bool? cannotPlay4k,
  }) async {
    final types = [isTv ? 'Series' : 'Movie'];
    final tmdb = tmdbId > 0 ? '$tmdbId' : '';
    final tvdb = tvdbId != null && tvdbId > 0 ? '$tvdbId' : '';
    final imdb = imdbId ?? '';

    bool matchesAny(Map item) =>
        (tmdb.isNotEmpty && hasProviderId(item, 'Tmdb', tmdb)) ||
        (tvdb.isNotEmpty && hasProviderId(item, 'Tvdb', tvdb)) ||
        (imdb.isNotEmpty && hasProviderId(item, 'Imdb', imdb));

    String? pick(List<Map<String, dynamic>> items) => pickPreferred(
      items,
      isTv: isTv,
      serverRef: serverRef,
      cannotPlay4k: cannotPlay4k,
    );

    Future<List<Map<String, dynamic>>> safe(
      Future<List<Map<String, dynamic>>> Function() call,
    ) async {
      try {
        return await call();
      } catch (_) {
        return const [];
      }
    }

    // Shortcut: Seerr's own link, when it points at this very server. Taken
    // only if it is the copy the policy would play anyway; otherwise the
    // provider lookup below finds the better one.
    final server = SipflixServers.defForItemRef(serverRef);
    final linked = mediaUrlItemId(mediaUrl, server);
    if (linked != null) {
      final items = (await safe(
        () => fetch(ids: [linked], types: types),
      )).where((i) => i['Id']?.toString() == linked && matchesAny(i)).toList();
      if (items.isNotEmpty) {
        // An HD, non-3D copy is always what the policy prefers.
        final raw = items.first['MediaSources'];
        final sources = raw is List && raw.isNotEmpty && !isTv
            ? raw.whereType<Map>().toList()
            : [
                {'Name': items.first['Name'], 'Path': items.first['Path']},
              ];
        final plainHd = sources.every(
          (s) =>
              !Sipflix4kPolicy.isUhdSource(s) && !Sipflix4kPolicy.is3dSource(s),
        );
        if (plainHd) return linked;
      }
    }

    for (final (provider, value) in [
      ('tmdb', tmdb),
      if (isTv) ('tvdb', tvdb),
      ('imdb', imdb),
      if (!isTv) ('tvdb', tvdb),
    ]) {
      if (value.isEmpty) continue;
      final items = (await safe(
        () => fetch(anyProviderIdEquals: '$provider.$value', types: types),
      )).where((i) => hasProviderId(i, provider, value)).toList();
      if (items.isNotEmpty) return pick(items);
    }

    // A server that doesn't know AnyProviderIdEquals, or an item matched
    // under another id: search by title, keep only provider matches.
    final name = title?.trim() ?? '';
    if (name.isNotEmpty) {
      final items = (await safe(
        () => fetch(searchTerm: name, types: types),
      )).where(matchesAny).toList();
      if (items.isNotEmpty) return pick(items);
    }
    return null;
  }

  /// Test hook.
  void clear() {
    _cache.clear();
    _inFlight.clear();
  }
}

class _Entry {
  final String? id;
  final DateTime at;
  const _Entry(this.id, this.at);
}
