import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/repositories/item_mutation_repository.dart';
import 'package:moonfin/data/repositories/mdblist_repository.dart';
import 'package:moonfin/data/repositories/seerr_repository.dart';
import 'package:moonfin/data/repositories/tmdb_repository.dart';
import 'package:moonfin/data/services/seerr/seerr_api_models.dart';
import 'package:moonfin/data/viewmodels/item_detail_view_model.dart';
import 'package:moonfin/preference/seerr_preferences.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/sipflix/sipflix_seerr_library_resolver.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

// request.sipflix.net (Plex-mode Seerr) for Superman, captured live
// 2026-11-03: available, but no jellyfinMediaId, and an AlphaV2 mediaUrl.
SeerrMediaInfo _plexModeSuperman({int status = 5}) => SeerrMediaInfo.fromJson({
  'tmdbId': 1061474,
  'status': status,
  'status4k': status,
  'ratingKey': '147536',
  'mediaUrl': 'https://emby.n2.d-crypt.io/web/index.html#!/item?id=1153945',
  'externalServiceSlug': '1061474',
});

class _FakeSeerr extends Fake implements SeerrRepository {
  SeerrMediaInfo mediaInfo = _plexModeSuperman();

  SeerrMovieDetails get _details => SeerrMovieDetails(
    id: 1061474,
    title: 'Superman',
    mediaInfo: mediaInfo,
  );

  @override
  Future<void> ensureInitialized({bool force = false}) async {}

  @override
  Future<Map<String, dynamic>> getPublicSettings() async => const {};

  @override
  Future<SeerrUser> getCurrentUser() async => SeerrUser(id: 1);

  @override
  Future<(SeerrMovieDetails, bool)> getMovieDetailsWithWatchlist(
    int tmdbId,
  ) async => (_details, false);

  @override
  Future<SeerrMovieDetails> getMovieDetails(int tmdbId) async => _details;
}

class _FakePrefs extends Fake implements SeerrPreferences {}

class _Client extends Mock implements MediaServerClient {}

/// Delta's library: the only Superman there is item 380207.
class _DeltaItems implements ItemsApi {
  List<Map<String, dynamic>> items = [
    {
      'Id': '380207',
      'Type': 'Movie',
      'Name': 'Superman',
      'ProviderIds': {'Tmdb': '1061474', 'Imdb': 'tt5950044'},
      'MediaSources': [
        {'Id': 'mediasource_380207', 'Width': 3840},
      ],
    },
  ];
  final queries = <String>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #getItems) {
      final a = invocation.namedArguments;
      final provider = a[#anyProviderIdEquals] as String?;
      final ids = a[#ids] as List<String>?;
      queries.add(provider ?? ids?.join(',') ?? 'search');
      if (provider != null) {
        final value = provider.substring(provider.indexOf('.') + 1);
        return Future.value(<String, dynamic>{
          'Items': items
              .where((i) => (i['ProviderIds'] as Map).values.contains(value))
              .toList(),
        });
      }
      return Future.value(<String, dynamic>{'Items': <Map>[]});
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeSeerr seerr;
  late _Client client;
  late _DeltaItems library;

  setUp(() async {
    await GetIt.instance.reset();
    SipflixSeerrLibraryResolver.instance.clear();
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
    seerr = _FakeSeerr();
    GetIt.instance.registerLazySingletonAsync<SeerrRepository>(
      () async => seerr,
    );
    GetIt.instance.registerSingleton<SeerrPreferences>(_FakePrefs());
    client = _Client();
    library = _DeltaItems();
    when(() => client.baseUrl).thenReturn('https://emby2.n2.d-crypt.io');
    when(() => client.userId).thenReturn('33d3f42311e04b9d802995b2baa1d5fc');
    when(() => client.itemsApi).thenReturn(library);
  });

  tearDown(() => GetIt.instance.reset());

  ItemDetailViewModel newVm() {
    final tmdb = TmdbRepository(client);
    return ItemDetailViewModel(
      itemId: 'tmdb:movie:1061474',
      client: client,
      mutations: ItemMutationRepository(client),
      mdbListRepository: MdbListRepository(client, tmdb),
      tmdbRepository: tmdb,
    );
  }

  test('available on a Plex-mode Seerr: swaps to the Delta library item, '
      'ignoring the AlphaV2 mediaUrl id', () {
    fakeAsync((async) {
      final vm = newVm();
      vm.load();
      async.flushMicrotasks();
      expect(vm.seerrResolvedLibraryId, '380207');
      expect(library.queries, ['tmdb.1061474']);
      vm.dispose();
    });
  });

  test('not on this server yet: Seerr page with Play; Play finds it later', () {
    fakeAsync((async) {
      final keep = library.items;
      library.items = [];
      final vm = newVm();
      vm.load();
      async.flushMicrotasks();
      expect(vm.isSeerrOnly, isTrue);
      expect(vm.seerrResolvedLibraryId, isNull);
      expect(vm.seerrLibraryCopyExpected, isTrue);

      library.items = keep;
      bool? found;
      vm.findSeerrLibraryCopy(force: true).then((v) => found = v);
      async.flushMicrotasks();
      expect(found, isTrue);
      expect(vm.seerrResolvedLibraryId, '380207');
      vm.dispose();
    });
  });

  test('a title not yet available never looks anything up', () {
    fakeAsync((async) {
      seerr.mediaInfo = _plexModeSuperman(status: 3);
      final vm = newVm();
      vm.load();
      async.flushMicrotasks();
      expect(vm.isSeerrOnly, isTrue);
      expect(vm.seerrLibraryCopyExpected, isFalse);
      expect(vm.seerrResolvedLibraryId, isNull);
      expect(library.queries, isEmpty);
      vm.dispose();
    });
  });
}
