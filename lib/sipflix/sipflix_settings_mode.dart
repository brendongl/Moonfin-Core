import 'package:get_it/get_it.dart';

import '../preference/user_preferences.dart';

/// Sipflix: Basic / Advanced settings.
///
/// Customers see a short Basic list by default. The Advanced mode switch at
/// the bottom of the main Settings page shows everything else.
///
/// A third group is hidden in both modes: settings that do nothing on Sipflix
/// (games, the Moonbase plugin and everything behind it, upstream Moonfin
/// links, multi-server options). They stay in the code behind [showRetired]
/// so bringing one back is a one-line change.
class SipflixSettingsMode {
  SipflixSettingsMode._();

  /// Flip to true to bring every retired setting back.
  static const bool showRetired = false;

  static bool get advanced {
    final getIt = GetIt.instance;
    if (!getIt.isRegistered<UserPreferences>()) return false;
    return getIt<UserPreferences>().get(
      UserPreferences.sipflixAdvancedSettings,
    );
  }

  static bool get basic => !advanced;

  /// Plain wording for Basic mode, so a label never names a hidden setting.
  static String label(String full, String basic) => advanced ? full : basic;

  /// The one Sipflix settings filter: whether the settings search may list
  /// [id] (`slug` or `slug.setting`, as the search index builds them) in the
  /// current mode. Basic mode is an allow-list ([basicSearchIds]), so any
  /// setting upstream adds stays Advanced-only until it is listed here.
  /// The settings screens apply the same split with `advanced` guards.
  static bool searchVisible(
    String id, {
    required bool seerrAvailable,
    required bool isTV,
    bool? advancedMode,
  }) {
    final slug = id.split('.').first;
    if ((slug == 'seerr' || slug == 'services' || slug == 'settings-sync') &&
        !seerrAvailable) {
      return false;
    }
    if (!showRetired &&
        (retiredSearchSlugs.contains(slug) || retiredSearchIds.contains(id))) {
      return false;
    }
    // Trailer and card previews, and offline downloads, are retired on
    // Android TV boxes.
    if (!showRetired &&
        isTV &&
        (slug == 'previews' || slug == 'downloads' || slug == 'storage')) {
      return false;
    }
    return (advancedMode ?? advanced) || basicSearchIds.contains(id);
  }

  /// Whole sections that are hidden in both modes (see [SipflixSettingsMode]).
  static const retiredSearchSlugs = {
    'plugin',
    'external-lists',
    'imdb',
    'tmdb',
    'calendars',
    'seerr-lists',
    'custom-rows',
    'emulator-cores',
    'downloaded-games',
  };

  /// Single settings that are hidden in both modes.
  static const retiredSearchIds = {
    'account.pref_user_sort_by',
    'account.pref_allow_self_signed_certs',
    'navigation.pref_show_friends_button',
    'libraries.enable_multi_server_libraries',
    'libraries.pref_show_book_discover_tab',
    'playback.pref_use_native_emulator',
    'metadata.enableAdditionalRatings',
    'metadata.enableEpisodeRatings',
    'about.check_updates',
    'about.report_issue',
  };

  /// Everything Basic mode shows. Anything not listed is Advanced.
  static const basicSearchIds = {
    'account',
    'account.pref_language_override',
    'pin',
    'pin.enable',
    'pin.change',
    'pin.remove',
    'parental',
    'personalization',
    'general',
    'general.pref_language_override',
    'general.pref_clock_behavior',
    'general.pref_use_24_hour_clock',
    'appearance',
    'style',
    'style.pref_clock_behavior',
    'style.pref_use_24_hour_clock',
    'screensaver',
    'screensaver.pref_screensaver_enabled',
    'screensaver.pref_screensaver_timeout',
    'home',
    'home-sections',
    'libraries',
    'library-visibility',
    'previews',
    'previews.mediaBarTrailerPreview',
    'previews.mediaBarTrailerAudio',
    'theme-music',
    'theme-music.themeMusicEnabled',
    'theme-music.themeMusicVolume',
    'playback',
    'player',
    'player.player_zoom_mode',
    'appearance.themeMusicEnabled',
    'appearance.themeMusicVolume',
    'video',
    'video.player_zoom_mode',
    'audio',
    'audio.audio_night_mode',
    'audio.pref_audio_language',
    'subtitles',
    'subtitles.pref_subtitle_mode',
    'subtitles.pref_subtitle_language',
    'subtitle-style',
    'subtitle-style.subtitles_text_size',
    'automation',
    'automation.media_segment_actions_intro',
    'automation.media_segment_actions_outro',
    'automation.pref_autoplay_next_episode',
    'automation.enable_still_watching',
    'about',
  };
}
