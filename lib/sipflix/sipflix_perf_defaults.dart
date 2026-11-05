import 'package:shared_preferences/shared_preferences.dart';

import '../preference/user_preferences.dart';
import '../util/platform_detection.dart';
import 'sipflix_perf_trace.dart';

/// Sipflix: one-time TV performance defaults.
///
/// Changing a `Preference` default only reaches boxes that never saved a value,
/// so an upgrade keeps the old behaviour. This writes the leaner setting ONCE
/// per [_version] and then leaves it alone, so a customer who turns a feature
/// back on in Settings keeps their choice.
///
/// v1: media bar off. On every Home visit it counted the library, fetched ten
/// random titles with Overview/Genres/ProviderIds and decoded full-screen
/// backdrops behind a blur — the largest avoidable work per Home load on a
/// 32-bit Allwinner box.
class SipflixPerfDefaults {
  SipflixPerfDefaults._();

  static const String _seedKey = 'sipflix_perf_defaults_version';
  static const int _version = 2;

  static Future<void> seed(UserPreferences prefs) async {
    if (!PlatformDetection.isTV) return;
    final sp = await SharedPreferences.getInstance();
    final seeded = sp.getInt(_seedKey) ?? 0;
    if (seeded >= _version) return;

    // v1 wrote only the active scope; v2 covers every server/user scope a
    // server profile sync may have switched back on.
    if (seeded < 2) {
      await prefs.sipflixMediaBarOffEverywhere();
    }

    await sp.setInt(_seedKey, _version);
    SipflixPerfTrace.mark('perf defaults seeded v$_version (media bar off, all scopes)');
  }
}
