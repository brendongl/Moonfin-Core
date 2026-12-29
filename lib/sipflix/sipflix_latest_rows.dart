import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:server_core/server_core.dart';

import '../data/models/aggregated_item.dart';
import '../data/models/aggregated_library.dart';
import '../data/models/home_row.dart';
import '../data/repositories/user_views_repository.dart';
import '../data/services/home_row_cache_store.dart';
import '../data/services/row_data_source.dart';
import '../data/utils/bounded_concurrency.dart';
import '../data/utils/latest_media_row_normalizer.dart';
import '../preference/user_preferences.dart';
import 'sipflix_4k_policy.dart';

/// One scoped snapshot for Emby and Jellyfin TV Home and launcher channels. A separate
/// clock is important: saving Resume must never extend Latest's lifetime.
class SipflixLatestRows {
  SipflixLatestRows(this.store);

  static final shared = SipflixLatestRows(HomeRowCacheStore.latest());
  final HomeRowCacheStore store;
  final _pending = <String, Future<List<HomeRow>>>{};

  static bool supports(ServerType type) =>
      type == ServerType.emby || type == ServerType.jellyfin;

  static Future<List<AggregatedLibrary>> libraries(
    UserViewsRepository repo,
  ) async {
    final views = await repo.getAllViewsIncludingHidden();
    final hidden = (await repo.cachedUserConfiguration()).latestItemsExcludes
        .toSet();
    final seen = <String>{};
    return views
        .where(
          (v) =>
              v.id.trim().isNotEmpty &&
              !hidden.contains(v.id) &&
              !const {
                'boxsets',
                'playlists',
                'livetv',
              }.contains(v.collectionType.toLowerCase()) &&
              seen.add(v.id),
        )
        .toList();
  }

  Future<List<HomeRow>> load(
    MediaServerClient client,
    UserPreferences prefs,
    List<AggregatedLibrary> views, {
    bool force = false,
    bool cacheOnly = false,
  }) async {
    final owner = client.userId;
    final url = client.baseUrl;
    if (owner == null || owner.isEmpty || views.isEmpty) return [];
    final key = jsonEncode([
      url,
      client.serverType.name,
      owner,
      RowDataSource.fieldShapeToken,
      prefs.get(UserPreferences.blockedParentalRatings),
      Sipflix4kPolicy.isFragileHevcDecoder,
      for (final v in views) [v.id, v.name, v.collectionType],
    ]);
    final source = RowDataSource(client);
    bool current() => client.userId == owner && client.baseUrl == url;
    final rows = await resolve(
      key,
      views,
      (v) {
        if (!current()) throw StateError('Latest session changed');
        return source.loadLatestMedia(
          v.id,
          v.name,
          url,
          v.collectionType.toLowerCase(),
        );
      },
      force: force,
      cacheOnly: cacheOnly,
    );
    return current() ? rows : [];
  }

  @visibleForTesting
  Future<List<HomeRow>> resolve(
    String key,
    List<AggregatedLibrary> views,
    Future<HomeRow> Function(AggregatedLibrary) fetch, {
    bool force = false,
    bool cacheOnly = false,
  }) {
    final existing = _pending[key];
    if (existing != null) return existing;
    if (cacheOnly) return store.read(key).then((rows) => rows ?? <HomeRow>[]);
    return _pending[key] = _refresh(key, views, fetch, force).whenComplete(() {
      _pending.remove(key);
    });
  }

  Future<List<HomeRow>> _refresh(
    String key,
    List<AggregatedLibrary> views,
    Future<HomeRow> Function(AggregatedLibrary) fetch,
    bool force,
  ) async {
    final cached = force ? null : await store.read(key);
    if (cached != null) {
      debugPrint('[Sipflix] Latest snapshot hit rows=${cached.length}');
      return cached;
    }
    final loaded = await mapBounded<AggregatedLibrary, HomeRow>(views, 2, (
      v,
    ) async {
      try {
        return await fetch(v);
      } catch (_) {
        return null;
      }
    });
    final rows = loaded.whereType<HomeRow>().toList();
    debugPrint(
      '[Sipflix] Latest snapshot fetched ${rows.length}/${views.length}',
    );
    if (rows.isEmpty && views.isNotEmpty) {
      throw StateError('Latest unavailable');
    }
    await store.write(key, rows);
    return rows;
  }

  /// The launcher needs the factory's server id for deep links. Home uses
  /// the base URL. Copy the wrapper only and never mutate a Home item.
  static List<AggregatedItem> channel(
    List<HomeRow> rows,
    String serverId, {
    required bool tv,
    required int limit,
  }) {
    final items = [
      for (final row in rows)
        for (final item in row.items)
          if (tv
              ? const {'Episode', 'Series', 'Season'}.contains(item.type)
              : item.type == 'Movie')
            AggregatedItem(
              id: item.id,
              serverId: serverId,
              rawData: item.rawData,
            ),
    ];
    items.sort(
      (a, b) => (b.dateCreated?.millisecondsSinceEpoch ?? 0).compareTo(
        a.dateCreated?.millisecondsSinceEpoch ?? 0,
      ),
    );
    final seen = <String>{};
    return normalizeLatestMediaItems(
      items.where((i) => seen.add(i.id)).toList(),
      collectionType: tv ? 'tvshows' : 'movies',
      limit: limit,
    );
  }
}
