import 'package:get_it/get_it.dart';
import 'package:server_core/server_core.dart';

import '../data/services/plugin_sync_service.dart';
import '../preference/home_section_config.dart';
import '../preference/preference_constants.dart';
import '../preference/user_preferences.dart';
import '../util/home_refresh_helper.dart';

/// Sipflix: "Pin to Homepage as Carousel" on a collection.
///
/// A pin is upstream's own per-collection Home row (a collections
/// plugin-dynamic section keyed by the server's base URL, the same entry the
/// Rows screen lists), switched on and placed in the pin block right under
/// Continue Watching / Next Up, newest pin last. Unpinning switches it off,
/// which drops it to the Rows screen's Disabled list like any hidden row.
/// Customers then reorder or hide pins in Settings › Appearance › Home Screen
/// › Home Rows, which Basic mode reaches too.
class SipflixCollectionPins {
  SipflixCollectionPins._();

  static String _stableId(String serverBaseUrl, String collectionId) =>
      HomeSectionConfig.pluginDynamic(
        serverId: serverBaseUrl,
        pluginSection: 'collection',
        pluginAdditionalData: collectionId,
      ).stableId;

  static bool _isPin(HomeSectionConfig c) =>
      c.isPluginDynamic &&
      c.pluginSource == HomeSectionPluginSource.collections &&
      c.pluginSection == 'collection';

  static bool isPinned(String collectionId) {
    final prefs = GetIt.instance<UserPreferences>();
    if (!prefs.get(UserPreferences.displayCollectionsRows)) return false;
    final id = _stableId(_baseUrl, collectionId);
    return prefs.homeSectionsConfig.any((c) => c.stableId == id && c.enabled);
  }

  static String get _baseUrl => GetIt.instance<MediaServerClient>().baseUrl;

  static Future<void> pin(String collectionId, String name) async {
    final prefs = GetIt.instance<UserPreferences>();
    // Collection rows only show while this is on, and the Rows screen drops
    // collection entries when it's off. Basic mode never shows the toggle.
    await prefs.set(UserPreferences.displayCollectionsRows, true);
    final sections = prefs.homeSectionsConfig.toList()
      ..sort((a, b) => a.order.compareTo(b.order));
    final pin = HomeSectionConfig.pluginDynamic(
      serverId: _baseUrl,
      pluginSection: 'collection',
      pluginAdditionalData: collectionId,
      pluginDisplayText: name,
      pluginSource: HomeSectionPluginSource.collections,
    );
    sections.removeWhere((c) => c.stableId == pin.stableId);
    sections.insert(pinInsertIndex(sections), pin);
    await _save(prefs, sections);
  }

  static Future<void> unpin(String collectionId) async {
    final prefs = GetIt.instance<UserPreferences>();
    final id = _stableId(_baseUrl, collectionId);
    final sections = prefs.homeSectionsConfig.toList()
      ..sort((a, b) => a.order.compareTo(b.order));
    final i = sections.indexWhere((c) => c.stableId == id);
    if (i < 0) return;
    sections[i] = sections[i].copyWith(enabled: false);
    await _save(prefs, sections);
  }

  /// Just past the enabled pins that already follow Continue Watching / Next
  /// Up, or first when the layout has neither.
  static int pinInsertIndex(List<HomeSectionConfig> sorted) {
    var at = 0;
    for (final (i, c) in sorted.indexed) {
      if (c.isBuiltin &&
          c.enabled &&
          (c.type == HomeSectionType.resume ||
              c.type == HomeSectionType.nextUp)) {
        at = i + 1;
      }
    }
    while (at < sorted.length && _isPin(sorted[at]) && sorted[at].enabled) {
      at++;
    }
    return at;
  }

  static Future<void> _save(
    UserPreferences prefs,
    List<HomeSectionConfig> sections,
  ) async {
    await prefs.setHomeSectionsConfig([
      for (final (i, c) in sections.indexed) c.copyWith(order: i),
    ]);
    final sync = GetIt.instance<PluginSyncService>();
    if (sync.pluginAvailable) {
      sync.pushSettings(GetIt.instance<MediaServerClient>());
    }
    refreshHomeRows();
  }
}
