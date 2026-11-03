// Sipflix 1.3.0 (2400066): every Silo play is direct. Silo attaches a fallback
// transcode URL labelled VideoCodecNotSupported even while it offers direct
// play, which used to turn every Silo play into a software re-encode.
import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';

class _TestBackend extends Fake implements PlayerBackend {
  @override
  bool get decodesHevcOnlyFromOriginalFile => false;
  @override
  Duration get position => Duration.zero;
  @override
  Duration get duration => const Duration(minutes: 30);
  @override
  Duration get buffer => Duration.zero;
  @override
  bool get isPlaying => false;
  @override
  bool get isBuffering => false;
  @override
  double get playbackSpeed => 1.0;
  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();
  @override
  Stream<Duration> get durationStream => const Stream<Duration>.empty();
  @override
  Stream<Duration> get bufferStream => const Stream<Duration>.empty();
  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();
  @override
  Stream<bool> get bufferingStream => const Stream<bool>.empty();
  @override
  Stream<bool> get completedStream => const Stream<bool>.empty();
  @override
  Stream<Map<String, dynamic>>? get errorStream => null;
  @override
  bool get supportsRuntimeTrackSelection => true;
  @override
  bool get canRenderBitmapSubtitles => true;
  @override
  bool get requiresStartupMediaReadyCheck => false;
  @override
  bool get nativelyHandlesStartPosition => true;
  @override
  bool get demuxesEmbeddedSubtitles => true;

  @override
  Map<String, dynamic> getDeviceProfile({
    bool useProgressiveTranscode = false,
  }) => <String, dynamic>{'MaxStreamingBitrate': 9545000};

  @override
  Future<void> play(
    dynamic mediaItem, {
    Duration startPosition = Duration.zero,
  }) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> setSubtitleTrack(
    int trackId, {
    bool isBitmapSubtitle = false,
    String? subtitleCodec,
    bool isExternalSubtitle = false,
    String? externalSubtitleUrl,
  }) async {}
  @override
  Future<void> disableSubtitleTrack() async {}
  @override
  Future<void> waitForTracksReady() async {}
  @override
  Future<void> waitForEmbeddedSubtitleCount(int count) async {}
  @override
  Future<void> setAudioTrack(int trackId) async {}
  @override
  Future<void> addExternalSubtitle(
    String url, {
    String? title,
    String? language,
    String? codec,
  }) async {}
  @override
  Future<void> setSubtitleRendererMode(SubtitleRendererMode mode) async {}
  @override
  void dispose() {}
}

class _Request {
  _Request(this.cap, this.profileCap, this.originalFile);
  final int? cap;
  final Object? profileCap;
  final bool originalFile;
}

/// Answers like Silo: a transcode URL on every source, and the original file
/// only when the request rules out the remux and the transcode.
class _SiloResolver extends MediaStreamResolver {
  _SiloResolver({required this.offersDirectPlay, required this.reasons});

  final bool offersDirectPlay;
  final List<String> reasons;
  final List<_Request> requests = <_Request>[];

  @override
  Future<StreamResolutionResult> resolve(
    dynamic mediaItem, {
    Map<String, dynamic>? deviceProfile,
    int? maxStreamingBitrate,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    int? startTimeTicks,
    String? mediaSourceId,
    bool enableDirectPlay = true,
    bool enableDirectStream = true,
    bool enableTranscoding = true,
  }) async {
    final originalFile = !enableTranscoding && !enableDirectStream;
    requests.add(
      _Request(
        maxStreamingBitrate,
        deviceProfile?['MaxStreamingBitrate'],
        originalFile,
      ),
    );
    if (originalFile && !offersDirectPlay) {
      throw Exception('PlaybackUnavailable');
    }
    return StreamResolutionResult(
      streamUrl: originalFile
          ? 'https://silo.test/stream?Static=true'
          : 'https://silo.test/master.m3u8',
      mediaSourceId: 'source-1',
      playSessionId: 'session-${requests.length}',
      playMethod: originalFile
          ? StreamPlayMethod.directPlay
          : StreamPlayMethod.transcode,
      transcodingReasons: originalFile ? const [] : reasons,
      serverOfferedDirectPlay: offersDirectPlay,
      mediaStreams: const <Map<String, dynamic>>[
        <String, dynamic>{'Type': 'Video', 'Index': 0, 'Codec': 'h264'},
      ],
    );
  }
}

const _silo = 'This file plays only directly on Silo.';
const _movie = <String, dynamic>{'Id': 'movie-1', 'Type': 'Movie'};

Future<({List<_Request> requests, PlaybackBringupState state, bool directOnly})>
_play(
  WidgetTester tester, {
  bool onSilo = true,
  bool offersDirectPlay = true,
  List<String> reasons = const ['VideoCodecNotSupported'],
  int? overrideMbps,
}) async {
  final resolver = _SiloResolver(
    offersDirectPlay: offersDirectPlay,
    reasons: reasons,
  );
  final manager = PlaybackManager()
    ..setBackend(_TestBackend())
    ..setResolver(resolver)
    ..neverReencodeVideoPolicy = (_) => onSilo ? _silo : null;
  if (overrideMbps != null) await manager.changeBitrate(overrideMbps);
  await manager.playItems(<dynamic>[_movie]);
  await tester.pump();
  final result = (
    requests: resolver.requests,
    state: manager.bringupState,
    directOnly: manager.currentIsDirectPlayOnly,
  );
  manager.dispose();
  return result;
}

void main() {
  testWidgets('a direct play Silo offers is taken, with no bitrate ceiling', (
    tester,
  ) async {
    final r = await _play(tester, overrideMbps: 40);
    expect(r.requests.map((q) => q.originalFile), <bool>[false, true]);
    expect(r.requests.every((q) => q.cap == null), isTrue);
    expect(r.requests.every((q) => q.profileCap == null), isTrue);
    expect(r.state.playMethod, StreamPlayMethod.directPlay.name);
    expect(r.directOnly, isTrue);
  });

  testWidgets('a video re-encode Silo would run is refused', (tester) async {
    final r = await _play(tester, offersDirectPlay: false);
    expect(r.requests.map((q) => q.originalFile), <bool>[false]);
    expect(r.state.phase, PlaybackBringupPhase.failed);
    expect(r.state.error, contains(_silo));
  });

  testWidgets('an audio-only conversion on Silo still plays', (tester) async {
    final r = await _play(
      tester,
      offersDirectPlay: false,
      reasons: const ['ContainerNotSupported', 'AudioCodecNotSupported'],
    );
    expect(r.requests.map((q) => q.originalFile), <bool>[false]);
    expect(r.state.phase, isNot(PlaybackBringupPhase.failed));
    expect(r.state.playMethod, StreamPlayMethod.transcode.name);
  });

  testWidgets('other servers keep the ceiling and the server decision', (
    tester,
  ) async {
    final r = await _play(tester, onSilo: false, overrideMbps: 40);
    expect(r.requests.map((q) => q.originalFile), <bool>[false]);
    expect(r.requests.single.profileCap, 40000000);
    expect(r.state.playMethod, StreamPlayMethod.transcode.name);
    expect(r.directOnly, isFalse);
  });
}
