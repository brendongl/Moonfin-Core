import 'package:flutter/services.dart';

/// Sipflix: the fleet build number (`sipflix_tv_build_number`, the Android
/// versionCode) shown next to the version in Settings > About, so builds that
/// all say "1.3.0" can be told apart. Display only: the version sent to the
/// server is unchanged.
class SipflixBuildLabel {
  SipflixBuildLabel._();

  static String? _build;

  static Future<void> load() async {
    try {
      final pubspec = await rootBundle.loadString('pubspec.yaml');
      _build = RegExp(r'^\s*sipflix_tv_build_number:\s*(\d+)', multiLine: true)
          .firstMatch(pubspec)
          ?.group(1);
    } catch (_) {
      _build = null;
    }
  }

  static String label(String version) =>
      _build == null ? version : '$version ($_build)';
}
