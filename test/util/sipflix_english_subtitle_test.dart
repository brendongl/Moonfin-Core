import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/util/subtitle_track_logic.dart';

// Track layout of Long Way Down S01E06 (1080p source) on AlphaV2/Delta, 2026-11-13.
final _lwd = <Map<String, dynamic>>[
  {'Index': 2, 'Language': 'eng', 'Codec': 'subrip', 'IsForced': true, 'IsDefault': true, 'Title': 'English (Forced)'},
  {'Index': 3, 'Language': 'ara', 'Codec': 'subrip'},
  {'Index': 11, 'Language': 'eng', 'Codec': 'subrip', 'Title': 'English'},
  {'Index': 44, 'Language': 'da', 'Codec': 'srt', 'IsExternal': true},
  {'Index': 45, 'Language': 'en', 'Codec': 'srt', 'IsExternal': true},
];

int? _pick(List<Map<String, dynamic>> s, SubtitleMode mode) => computeEffectiveSubtitleIndex(
      subtitleStreams: s,
      selectedSubtitleIndex: null,
      activePlaybackSubtitleIndex: null,
      subtitleMode: mode,
      preferredLanguage: 'eng',
      fallbackLanguage: '',
      preferSdh: false,
      pgsDirectPlay: true,
      assDirectPlay: true,
      preferredAudioLanguage: 'eng',
      activeAudioLanguage: 'eng',
    );

void main() {
  group('sipflixPreferFullEnglishSubtitle', () {
    test('forced English pick moves to the external full English track', () {
      expect(sipflixPreferFullEnglishSubtitle(_lwd, 2), 45);
    });
    test('a full English track chosen by preferences is kept', () {
      expect(sipflixPreferFullEnglishSubtitle(_lwd, 11), 11);
    });
    test('no external: forced moves to embedded full English', () {
      final s = _lwd.where((x) => x['Index'] != 45).toList();
      expect(sipflixPreferFullEnglishSubtitle(s, 2), 11);
    });
    test('off stays off, null stays null', () {
      expect(sipflixPreferFullEnglishSubtitle(_lwd, -1), -1);
      expect(sipflixPreferFullEnglishSubtitle(_lwd, null), isNull);
    });
    test('non-English pick is left alone', () {
      expect(sipflixPreferFullEnglishSubtitle(_lwd, 3), 3);
    });
    test('single English track is left alone', () {
      final s = _lwd.where((x) => x['Index'] == 2 || x['Index'] == 3).toList();
      expect(sipflixPreferFullEnglishSubtitle(s, 2), 2);
    });
    test('never picks an external forced track', () {
      final s = [
        {'Index': 2, 'Language': 'eng', 'IsForced': true, 'IsDefault': true},
        {'Index': 48, 'Language': 'en', 'IsExternal': true, 'IsForced': true},
        {'Index': 49, 'Language': 'en', 'IsExternal': true},
      ];
      expect(sipflixPreferFullEnglishSubtitle(s, 2), 49);
    });
  });
  group('computeEffectiveSubtitleIndex with the Sipflix rule', () {
    test('flagged mode (Emby Default) no longer lands on the forced track', () {
      expect(_pick(_lwd, SubtitleMode.flagged), 45);
    });
    test('always mode keeps the normal ranking (full embedded English)', () {
      expect(_pick(_lwd, SubtitleMode.always), 11);
    });
    test('forced-only mode keeps the forced track', () {
      expect(_pick(_lwd, SubtitleMode.forced), 2);
    });
    test('none stays off', () {
      expect(_pick(_lwd, SubtitleMode.none), -1);
    });
  });
}
