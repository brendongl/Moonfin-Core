import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/models/media_bar_state.dart';
import 'package:moonfin/data/repositories/media_bar_repository.dart';
import 'package:moonfin/data/services/library_scope_service.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Client extends Mock implements MediaServerClient {}

class _ItemsApi extends Mock implements ItemsApi {}

class _ImageApi extends Mock implements ImageApi {}

class _UserViewsApi extends Mock implements UserViewsApi {}

class _Scope extends Mock implements LibraryScopeService {}

/// Fleet 1.2.1: on a Samplay Pro signed into iDuck the Home featured strip
/// stayed empty while the rows loaded. A views lookup slower than the bar's
/// 4 s budget left it with no libraries, and it answered Disabled, which is
/// never reloaded for the session.
void main() {
  late UserPreferences prefs;
  late _UserViewsApi views;
  late _Client client;

  setUp(() async {
    MediaBarRepository.viewsFirstTimeout = const Duration(milliseconds: 50);
    MediaBarRepository.viewsRetryTimeout = const Duration(milliseconds: 200);
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    prefs = UserPreferences(store);
    await prefs.set(
      UserPreferences.mediaBarSourceType,
      UserPreferences.mediaBarSourceRecentlyAdded,
    );
    views = _UserViewsApi();
    final items = _ItemsApi();
    when(
      () => items.getLatestItems(
        parentId: any(named: 'parentId'),
        includeItemTypes: any(named: 'includeItemTypes'),
        limit: any(named: 'limit'),
        fields: any(named: 'fields'),
        enableImageTypes: any(named: 'enableImageTypes'),
      ),
    ).thenAnswer(
      (_) async => {
        'Items': [
          for (var i = 0; i < 12; i++)
            {
              'Id': 'm$i',
              'BackdropImageTags': ['b$i'],
            },
        ],
      },
    );
    final images = _ImageApi();
    when(
      () => images.getBackdropImageUrl(
        any(),
        tag: any(named: 'tag'),
        maxWidth: any(named: 'maxWidth'),
      ),
    ).thenReturn('backdrop');
    when(
      () => images.getPrimaryImageUrl(
        any(),
        tag: any(named: 'tag'),
        maxWidth: any(named: 'maxWidth'),
      ),
    ).thenReturn('primary');
    client = _Client();
    when(() => client.userViewsApi).thenReturn(views);
    when(() => client.itemsApi).thenReturn(items);
    when(() => client.imageApi).thenReturn(images);
  });

  tearDown(() {
    MediaBarRepository.viewsFirstTimeout = const Duration(seconds: 4);
    MediaBarRepository.viewsRetryTimeout = const Duration(seconds: 12);
    return GetIt.instance.reset();
  });

  const library = {
    'Items': [
      {'Id': 'lib', 'Name': 'Movies', 'CollectionType': 'movies'},
    ],
  };

  test('a slow first views lookup is retried and the strip fills', () async {
    var calls = 0;
    when(() => views.getUserViews()).thenAnswer((_) {
      calls++;
      if (calls == 1) return Completer<Map<String, dynamic>>().future;
      return Future.value(library);
    });
    final repo = MediaBarRepository(client, prefs);
    GetIt.instance.registerSingleton<MediaBarRepository>(repo);

    final state = await repo.loadItems();

    expect(state, isA<MediaBarReady>());
    expect((state as MediaBarReady).items, isNotEmpty);
    expect(calls, 2);
  });

  test('views that never arrive leave a retryable error, not Disabled',
      () async {
    when(
      () => views.getUserViews(),
    ).thenAnswer((_) => Completer<Map<String, dynamic>>().future);
    final scope = _Scope();
    when(() => scope.retainPermitted(any())).thenAnswer((_) async => []);
    GetIt.instance.registerSingleton<LibraryScopeService>(scope);
    final repo = MediaBarRepository(client, prefs);
    GetIt.instance.registerSingleton<MediaBarRepository>(repo);

    final state = await repo.loadItems();

    expect(state, isA<MediaBarError>());
  });

  test('a server with no movie or series library still disables the bar',
      () async {
    when(() => views.getUserViews()).thenAnswer(
      (_) async => {
        'Items': [
          {'Id': 'pl', 'Name': 'Playlists', 'CollectionType': 'playlists'},
        ],
      },
    );
    final repo = MediaBarRepository(client, prefs);
    GetIt.instance.registerSingleton<MediaBarRepository>(repo);

    expect(await repo.loadItems(), isA<MediaBarDisabled>());
  });
}
