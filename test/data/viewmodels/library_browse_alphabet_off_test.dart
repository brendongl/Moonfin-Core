import 'package:flutter_test/flutter_test.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/data/repositories/mdblist_repository.dart';
import 'package:moonfin/data/viewmodels/library_browse_view_model.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Records the letter each page request filtered to.
class _LetterItemsApi implements ItemsApi {
  final requests = <String?>[];

  @override
  Future<Map<String, dynamic>> getItems({
    bool? serverWide,
    String? parentId,
    List<String>? ids,
    List<String>? includeItemTypes,
    List<String>? excludeItemTypes,
    String? sortBy,
    String? sortOrder,
    int? startIndex,
    int? limit,
    bool? recursive,
    String? searchTerm,
    String? fields,
    List<String>? personIds,
    List<String>? artistIds,
    List<String>? filters,
    List<String>? seriesStatus,
    String? nameStartsWith,
    String? nameLessThan,
    List<String>? genreIds,
    List<String>? genres,
    bool? isFavorite,
    bool? collapseBoxSetItems,
    bool? enableTotalRecordCount,
    String? enableImageTypes,
    int? imageTypeLimit,
    List<String>? tags,
    List<String>? studios,
    DateTime? minPremiereDate,
    String? maxOfficialRating,
    bool? hasParentalRating,
    String? anyProviderIdEquals,
    List<String>? officialRatings,
    List<int>? years,
    List<String>? videoTypes,
    List<String>? audioLanguages,
    List<String>? subtitleLanguages,
    bool? hasSubtitles,
    bool? hasTrailer,
    bool? hasSpecialFeature,
    bool? hasThemeSong,
    bool? hasThemeVideo,
    bool? isHd,
    bool? is4K,
    bool? is3D,
  }) async {
    requests.add(nameStartsWith);
    return <String, dynamic>{'TotalRecordCount': 0, 'Items': const []};
  }

  @override
  Future<Map<String, dynamic>> getItem(
    String itemId, {
    String? mediaSourceId,
    String? fields,
  }) async => <String, dynamic>{'Name': 'Movies', 'CollectionType': 'movies'};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeClient implements MediaServerClient {
  _FakeClient(this.itemsApi);

  @override
  final ItemsApi itemsApi;

  @override
  ServerType get serverType => ServerType.jellyfin;

  @override
  String get baseUrl => 'http://server';

  @override
  String? get userId => 'user';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeMdbListRepository implements MdbListRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _LetterItemsApi api;
  late UserPreferences prefs;
  late LibraryBrowseViewModel vm;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final store = PreferenceStore();
    await store.init();
    prefs = UserPreferences(store);
    prefs.set(UserPreferences.showAlphabeticalFilters, true);
    api = _LetterItemsApi();
    vm = LibraryBrowseViewModel(
      libraryId: 'movies',
      client: _FakeClient(api),
      prefs: prefs,
      mdbListRepository: _FakeMdbListRepository(),
    );
    addTearDown(vm.dispose);
    await vm.setSortBy(LibrarySortBy.name);
    await vm.setSortDirection(SortDirection.ascending);
  });

  test('turning Show Alphabet off clears the letter and reloads', () async {
    await vm.setServerLetter('M');
    expect(api.requests.last, 'M');
    expect(vm.letterFilter, 'M');

    prefs.set(UserPreferences.showAlphabeticalFilters, false);
    await pumpEventQueue();

    expect(vm.serverLetter, isNull);
    expect(vm.letterFilter, isEmpty);
    expect(api.requests.last, isNull, reason: 'reloaded unfiltered');
  });

  test('a local letter highlight is cleared too', () async {
    vm.setLetterFilter('Q');
    final before = api.requests.length;

    prefs.set(UserPreferences.showAlphabeticalFilters, false);
    await pumpEventQueue();

    expect(vm.letterFilter, isEmpty);
    expect(api.requests.length, before, reason: 'nothing to refetch');
  });

  test('a sort that hides the bar drops the letter', () async {
    await vm.setServerLetter('M');

    await vm.setSortBy(LibrarySortBy.dateAdded);

    expect(vm.serverLetter, isNull);
    expect(vm.letterFilter, isEmpty);
    expect(api.requests.last, isNull);
  });

  test('turning the bar on again does not touch the list', () async {
    prefs.set(UserPreferences.showAlphabeticalFilters, false);
    await pumpEventQueue();
    final before = api.requests.length;

    prefs.set(UserPreferences.showAlphabeticalFilters, true);
    await pumpEventQueue();

    expect(api.requests.length, before);
  });
}
