import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/preference/home_section_config.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/sipflix/sipflix_collection_pins.dart';

HomeSectionConfig pin(String id, {bool enabled = true}) =>
    HomeSectionConfig.pluginDynamic(
      serverId: 'https://s',
      pluginSection: 'collection',
      pluginAdditionalData: id,
      enabled: enabled,
    );

void main() {
  const resume = HomeSectionConfig(type: HomeSectionType.resume);
  const nextUp = HomeSectionConfig(type: HomeSectionType.nextUp);
  const latest = HomeSectionConfig(type: HomeSectionType.latestMedia);

  test('a new pin goes under Next Up, after the pins already there', () {
    expect(
      SipflixCollectionPins.pinInsertIndex([resume, nextUp, pin('a'), latest]),
      3,
    );
  });

  test('a disabled pin does not count as part of the pin block', () {
    expect(
      SipflixCollectionPins.pinInsertIndex(
        [nextUp, pin('a', enabled: false), latest],
      ),
      1,
    );
  });

  test('goes first when there is no Continue Watching or Next Up', () {
    expect(SipflixCollectionPins.pinInsertIndex([latest, pin('a')]), 0);
  });
}
