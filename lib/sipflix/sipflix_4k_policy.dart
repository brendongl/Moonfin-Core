import '../util/platform_detection.dart';
import 'sipflix_servers.dart';

/// Sipflix: which boxes may be handed HEVC/4K, and which sources may only
/// ever direct play.
///
/// The fleet's Allwinner boxes (H6/H313/H616/H618, `apollo` platform) crash
/// their `libOmxVdec` decoder on HEVC, so they stay on H.264. Everything else
/// (Shield, Amlogic, ...) advertises what its decoders report.
///
/// 4K is never transcoded: the provider stops 4K transcodes server-side, and a
/// 4K encode would starve the transcoder for everyone else anyway.
class Sipflix4kPolicy {
  Sipflix4kPolicy._();

  static const _allwinnerSocs = {'h6', 'h313', 'h616', 'h618'};

  /// Whether this box's HEVC decoder is known to crash, so it must be sent
  /// H.264 only. Unknown hardware (capabilities not yet probed) counts as
  /// fragile: a needless transcode is recoverable, a frozen box is not.
  static bool get isFragileHevcDecoder {
    final hardware = (PlatformDetection.deviceHardware ?? '').toLowerCase();
    final board = (PlatformDetection.deviceBoard ?? '').toLowerCase();
    final soc = (PlatformDetection.deviceSocModel ?? '').toLowerCase();
    if (hardware.isEmpty && board.isEmpty && soc.isEmpty) return true;
    return isFragileHevcHardware(hardware: hardware, board: board, soc: soc);
  }

  static bool isFragileHevcHardware({
    required String hardware,
    required String board,
    required String soc,
  }) {
    final ids = [hardware, board, soc].map((s) => s.toLowerCase());
    return ids.any(
      (id) =>
          id.startsWith('sun') ||
          id.contains('allwinner') ||
          id == 'apollo' ||
          _allwinnerSocs.contains(id),
    );
  }

  /// Width at or above which a video counts as 4K. Scope-cropped UHD
  /// (3840x1600) is still 4K, so width decides, not height.
  static const int uhdMinWidth = 3200;

  static const String refusalMessage =
      'This is a 4K title and it can only play directly — 4K is never '
      'converted. This device or connection could not play it. Choose the '
      'HD version instead.';

  static const String unsupportedDeviceMessage =
      'This is a 4K title and this device can\'t play 4K. Choose the HD '
      'version instead.';

  /// Shown instead of [unsupportedDeviceMessage] when the title has no
  /// non-4K source at all — "choose the HD version instead" is impossible
  /// advice for a 4K-only title (R1-B finding: "Barreda" reachable via
  /// Search, dead-ending on advice the customer can't follow).
  static const String onlyAvailableIn4kMessage =
      'This title is only available in 4K, which this box can\'t play.';

  /// Whether [message] is one of this policy's deliberate refusals rather
  /// than a playback fault.
  static bool isRefusal(String? message) =>
      message == refusalMessage ||
      message == unsupportedDeviceMessage ||
      message == onlyAvailableIn4kMessage ||
      message == deltaHdOnlyMessage ||
      message == castQueueUnsupportedMessage ||
      message == unsupportedSiloCodecMessage;

  /// Whether [sources] (a title's full, unfiltered media sources) has at
  /// least one version this fragile-decoder box could actually play.
  static bool hasPlayableAlternative(List<Map<String, dynamic>> sources) =>
      sources.any((s) => !isUhdSource(s));

  /// The message to show when a fragile-decoder box can't play the
  /// requested source: the normal "choose the HD version instead" when one
  /// exists, or a plain "can't play this at all" message when the title is
  /// 4K-only and there is nothing else to choose.
  static String messageForUnsupportedDevice(
    List<Map<String, dynamic>>? sources,
  ) {
    if (sources != null &&
        sources.isNotEmpty &&
        !hasPlayableAlternative(sources)) {
      return onlyAvailableIn4kMessage;
    }
    return unsupportedDeviceMessage;
  }

  /// [PlaybackManager.directPlayOnlyUnavailable]: a box on H.264 only can't
  /// direct play 4K HEVC, and trying hands it to the decoder that crashes.
  /// [item] (duck-typed: anything with a `mediaSources` getter) lets the
  /// message say "this title is 4K-only" instead of the impossible-to-follow
  /// "choose the HD version instead" when no HD version exists at all.
  static String? unavailableOnThisDevice([dynamic item]) {
    if (!isFragileHevcDecoder) return null;
    List? rawSources;
    try {
      rawSources = item?.mediaSources as List?;
    } catch (_) {}
    final sources = rawSources
        ?.whereType<Map>()
        .map((m) => m.cast<String, dynamic>())
        .toList();
    return messageForUnsupportedDevice(sources);
  }

  /// [PlaybackManager.directPlayOnlyPolicy]: the refusal message for a 4K
  /// source, null for anything else.
  ///
  /// Only the version being played counts: a title merged from a 4K and an
  /// HD file must still let the HD one transcode.
  static String? directPlayOnly(
    dynamic item,
    List<Map<String, dynamic>> mediaStreams,
    String? mediaSourceId,
  ) {
    if (_hasUhdVideo(mediaStreams)) return refusalMessage;
    List? sources;
    try {
      sources = item.mediaSources as List?;
    } catch (_) {}
    final candidates = (sources ?? const []).whereType<Map>().toList();
    // A thin item with no media-source data at all (e.g. a list-row item
    // before its detail fetch) can't be judged here either way; the
    // post-resolve safety net below re-checks the server's own resolved
    // streams once they exist, so it still catches a real 4K source.
    if (candidates.isEmpty) return null;
    final Map source = mediaSourceId == null
        ? candidates.first
        : candidates.firstWhere(
            (s) => s['Id'] == mediaSourceId,
            orElse: () => const {},
          );
    if (source.isEmpty) {
      // mediaSourceId was supplied but matches none of this item's known
      // sources — a stale/drifted id, not proof the selected version is HD.
      return refusalMessage;
    }
    final streams = source['MediaStreams'];
    if (streams is List &&
        _hasUhdVideo(
          streams.whereType<Map>().map((m) => m.cast<String, dynamic>()),
        )) {
      return refusalMessage;
    }
    return null;
  }

  /// Whether a single media [source] carries a 4K video stream.
  ///
  /// A source without video-stream data (some list endpoints and Emby's
  /// multi-version stubs omit it) falls back to its own Width, then to a
  /// 2160p/4K/UHD tag in its Name or Path, so a thin 4K version is not
  /// mistaken for the HD one.
  static bool isUhdSource(Map source) {
    final streams = source['MediaStreams'];
    if (streams is List) {
      final typed = streams
          .whereType<Map>()
          .map((m) => m.cast<String, dynamic>())
          .toList();
      if (typed.any((s) => s['Type'] == 'Video')) return _hasUhdVideo(typed);
    }
    final width = source['Width'];
    if (width is num && width > 0) return width >= uhdMinWidth;
    final label = '${source['Name'] ?? ''} ${source['Path'] ?? ''}';
    return _uhdLabel.hasMatch(label);
  }

  static final RegExp _uhdLabel = RegExp(
    r'(^|[^a-z0-9])(2160p|4k|uhd)([^a-z0-9]|$)',
    caseSensitive: false,
  );

  static const String castQueueUnsupportedMessage =
      'This remote player cannot keep the selected versions for a queue. '
      'Cast one title at a time.';

  static const String unsupportedSiloCodecMessage =
      'This version uses a video codec this box cannot safely play. '
      'Choose an H.264 version or another title; Silo cannot convert it.';

  static bool _unsafeDirectCodec(Iterable<Map<String, dynamic>> streams) =>
      streams.any(
        (stream) =>
            stream['Type'] == 'Video' &&
            const {
              'hevc',
              'h265',
              'h.265',
              'hev1',
              'hvc1',
              'av1',
              'av01',
            }.contains(stream['Codec']?.toString().toLowerCase()),
      );

  static const String deltaHdOnlyMessage =
      'This version is above 1080p and is not available on Delta. '
      'Choose an HD version or another title.';

  /// Delta, however the reference is written: record id, either route URL
  /// (direct emby2.n2 or cdn2 emby.cdn2, pinned or switched), or the item's
  /// own Emby `ServerId`. Unknown references fall back to the signed-in
  /// server (see [SipflixServers.defForItemRef]).
  static bool isDelta(String? serverRef) =>
      SipflixServers.defForItemRef(serverRef)?.key == 'emby2';

  /// Silo, however the reference is written (see [isDelta]).
  static bool isSilo(String? serverRef) =>
      SipflixServers.defForItemRef(serverRef)?.key == SipflixServers.dumb.key;

  static const String siloNoReencodeMessage =
      "This file can't play directly on this box, and Silo never converts "
      'video. Choose another version or title.';

  /// [PlaybackManager.neverReencodeVideoPolicy]: every Silo play is direct,
  /// with no bitrate ceiling and no video re-encode.
  static String? neverReencodeVideo(dynamic item) {
    String? serverId;
    try {
      serverId = item.serverId as String?;
    } catch (_) {
      if (item is Map) serverId = item['ServerId'] as String?;
    }
    return isSilo(serverId) ? siloNoReencodeMessage : null;
  }

  static bool prefersSmallest(String? serverRef) {
    final key = SipflixServers.defForItemRef(serverRef)?.key;
    return key == 'AlphaV2' || key == 'emby2';
  }

  static bool exceedsDeltaHd(Iterable<Map<String, dynamic>> streams) =>
      streams.any((stream) {
        if (stream['Type'] != 'Video') return false;
        final height = stream['Height'];
        final width = stream['Width'];
        return (height is num && height > 1080) ||
            (width is num && width >= uhdMinWidth);
      });

  static bool isAboveDeltaHdSource(Map source) {
    final height = source['Height'];
    final width = source['Width'];
    if ((height is num && height > 1080) ||
        (width is num && width >= uhdMinWidth)) {
      return true;
    }
    final streams = source['MediaStreams'];
    if (streams is List &&
        exceedsDeltaHd(
          streams.whereType<Map>().map((m) => m.cast<String, dynamic>()),
        )) {
      return true;
    }
    return isUhdSource(source);
  }

  /// Strict server restriction, independent of device codec capabilities or
  /// whether a source could direct play. Resolved streams recheck thin items.
  static String? sourceRefusal(
    dynamic item,
    List<Map<String, dynamic>> streams,
    String? mediaSourceId, {
    bool? fragileDecoder,
  }) {
    String? serverRef;
    List<Map<String, dynamic>> sources = const [];
    try {
      serverRef = item.serverId as String?;
      sources = (item.mediaSources as List)
          .whereType<Map>()
          .map((m) => m.cast<String, dynamic>())
          .toList();
    } catch (_) {}
    // Silo is direct-play-only. The generic resolver's terminal fallback
    // must never override the device profile's unsafe decoder veto.
    if (SipflixServers.defForItemRef(serverRef)?.key == 'dumb' &&
        (fragileDecoder ?? isFragileHevcDecoder)) {
      if (_unsafeDirectCodec(streams)) return unsupportedSiloCodecMessage;
      final selected = mediaSourceId == null
          ? sources.take(1)
          : sources.where(
              (source) => source['Id']?.toString() == mediaSourceId,
            );
      for (final source in selected) {
        final video = source['MediaStreams'];
        if (video is List &&
            _unsafeDirectCodec(
              video.whereType<Map>().map(
                (stream) => stream.cast<String, dynamic>(),
              ),
            )) {
          return unsupportedSiloCodecMessage;
        }
      }
    }
    if (!isDelta(serverRef)) return null;
    if (exceedsDeltaHd(streams)) return deltaHdOnlyMessage;
    if (sources.isEmpty) return null; // The resolver supplies the final check.
    if (selectableSources(sources, serverRef: serverRef).isEmpty) {
      return deltaHdOnlyMessage;
    }
    if (mediaSourceId != null) {
      final matches = sources.where(
        (s) => s['Id']?.toString() == mediaSourceId,
      );
      if (matches.isEmpty || isAboveDeltaHdSource(matches.first)) {
        return deltaHdOnlyMessage;
      }
    }
    return null;
  }

  /// Delta never offers a forbidden-only fallback. Other servers retain the
  /// fragile-device fallback so the existing explanatory refusal can show.
  static List<Map<String, dynamic>> selectableSources(
    List<Map<String, dynamic>> sources, {
    bool? cannotPlay4k,
    String? serverRef,
  }) {
    if (isDelta(serverRef)) {
      return sources.where((s) => !isAboveDeltaHdSource(s)).toList();
    }
    if (!(cannotPlay4k ?? isFragileHevcDecoder)) return sources;
    final hd = sources.where((s) => !isUhdSource(s)).toList();
    return hd.isEmpty ? sources : hd;
  }

  /// The source id playback should use: [selectedId] when it is still one
  /// of the [selectableSources] (a manual pick), otherwise [defaultSource].
  /// A stale or server-remembered 4K id never bypasses the policy on Delta
  /// or on a box that cannot play 4K.
  static String? effectiveSourceId(
    List<Map<String, dynamic>> sources,
    String? selectedId, {
    bool? cannotPlay4k,
    String? serverRef,
  }) {
    if (sources.isEmpty) return selectedId;
    final options = selectableSources(
      sources,
      cannotPlay4k: cannotPlay4k,
      serverRef: serverRef,
    );
    if (selectedId != null &&
        selectedId.isNotEmpty &&
        options.any((s) => s['Id']?.toString() == selectedId)) {
      return selectedId;
    }
    return defaultSource(
      sources,
      cannotPlay4k: cannotPlay4k,
      serverRef: serverRef,
    )?['Id']?.toString();
  }

  /// Alpha and Delta default to the smallest eligible file on every device.
  /// A manual eligible choice is retained by callers. Missing/nonfinite sizes
  /// lose to known positive sizes; ties retain server order.
  static Map<String, dynamic>? defaultSource(
    List<Map<String, dynamic>> sources, {
    bool? cannotPlay4k,
    String? serverRef,
  }) {
    final options = selectableSources(
      sources,
      cannotPlay4k: cannotPlay4k,
      serverRef: serverRef,
    );
    if (options.isEmpty) return null;
    // A 3D (side-by-side / top-bottom) file is a deliberate pick, never the
    // default: on a 2D TV it shows two half pictures. Superman (2025) on
    // Delta/AlphaV2 has a 3D WEBDL that is also its smallest file.
    final flat = options.where((s) => !is3dSource(s)).toList();
    final pool = flat.isEmpty ? options : flat;
    if (!prefersSmallest(serverRef) && identical(options, sources)) {
      return pool.first;
    }
    Map<String, dynamic>? best;
    num bestSize = 0;
    for (final s in pool) {
      final size = s['Size'];
      if (size is! num || !size.isFinite || size <= 0) continue;
      if (best == null || size < bestSize) {
        best = s;
        bestSize = size;
      }
    }
    return best ?? pool.first;
  }

  /// Whether [source] is a stereoscopic 3D version: Emby's `Video3DFormat`,
  /// or a 3D/SBS/TAB/MVC tag in its name or path.
  static bool is3dSource(Map source) {
    final format = source['Video3DFormat'];
    if (format is String && format.isNotEmpty) return true;
    final label = '${source['Name'] ?? ''} ${source['Path'] ?? ''}';
    return _stereo3dLabel.hasMatch(label);
  }

  static final RegExp _stereo3dLabel = RegExp(
    r'(^|[^a-z0-9])(3d|h-?sbs|sbs|h-?tab|h-?ou|mvc)([^a-z0-9]|$)',
    caseSensitive: false,
  );

  static bool _hasUhdVideo(Iterable<Map<String, dynamic>> streams) {
    for (final stream in streams) {
      if (stream['Type'] != 'Video') continue;
      final width = stream['Width'];
      if (width is num && width >= uhdMinWidth) return true;
    }
    return false;
  }
}
