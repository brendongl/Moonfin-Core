import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/preference/home_section_config.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/ui/screens/home/home_view_model.dart';

void main() {
  const resume = HomeSectionConfig(type: HomeSectionType.resume, order: 0);
  const nextUp = HomeSectionConfig(type: HomeSectionType.nextUp, order: 1);
  const tiles =
      HomeSectionConfig(type: HomeSectionType.libraryTilesSmall, order: 2);
  const latest = HomeSectionConfig(type: HomeSectionType.latestMedia, order: 3);

  List<HomeSectionType> types(List<HomeSectionConfig> c) =>
      c.map((e) => e.type).toList();

  test('pins the rows under Next Up and above every Latest row', () {
    final out = HomeViewModel.withSipflixPinned(
      const [tiles, resume, nextUp, latest],
      offline: false,
    );
    expect(types(out), [
      HomeSectionType.libraryTilesSmall,
      HomeSectionType.resume,
      HomeSectionType.nextUp,
      HomeSectionType.sipflixPinned,
      HomeSectionType.latestMedia,
    ]);
  });

  test('goes first when the layout has no Continue Watching or Next Up', () {
    final out = HomeViewModel.withSipflixPinned(
      const [latest, tiles],
      offline: false,
    );
    expect(out.first.type, HomeSectionType.sipflixPinned);
  });

  test('a stored copy is replaced, never duplicated, and offline drops it', () {
    const stored = HomeSectionConfig(
      type: HomeSectionType.sipflixPinned,
      enabled: false,
      order: 9,
    );
    final online = HomeViewModel.withSipflixPinned(
      const [latest, stored, nextUp],
      offline: false,
    );
    expect(
      online.where((c) => c.type == HomeSectionType.sipflixPinned).single
          .enabled,
      isTrue,
    );
    expect(online.indexWhere((c) => c.type == HomeSectionType.sipflixPinned), 2);
    expect(
      types(HomeViewModel.withSipflixPinned(const [stored, nextUp], offline: true)),
      [HomeSectionType.nextUp],
    );
  });
}
