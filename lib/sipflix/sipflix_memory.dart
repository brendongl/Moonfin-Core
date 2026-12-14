import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'sipflix_lifecycle.dart';

/// When to ask the engine to give unused graphics memory back. Pure, so the
/// rules are testable without a device.
class SipflixReclaimPolicy {
  const SipflixReclaimPolicy();

  /// Wait after a page closes, so the collection does not land on the
  /// closing animation or on a second BACK.
  static const afterPop = Duration(milliseconds: 1500);

  /// Never collect more often than this while the app is in use.
  static const minGap = Duration(seconds: 3);

  /// With frames still being drawn (screensaver slides, a paused film's
  /// overlay, a long scroll), collect at least this often.
  static const periodic = Duration(seconds: 60);

  /// Leave the remote alone: no collection this soon after a key press.
  static const quietAfterKey = Duration(seconds: 3);

  /// A box with less RAM than this is a small box (the 2 GB onn and Samplay
  /// boxes report about 1.9 GB; 3 and 4 GB boxes are well above).
  static const smallBoxCeilingBytes = 2684354560; // 2.5 GiB

  /// Decoded artwork a small box keeps for pictures that are off screen.
  static const smallBoxImageCacheBytes = 32 << 20;

  /// Whether the memory probe positively says this is a small box. Anything
  /// unknown reads as no, so a box is never held back by a failed probe.
  static bool isSmallBox(Map<String, dynamic> memory) {
    if (memory['lowRam'] == true) return true;
    final total = memory['totalMem'];
    if (total is! num) return false;
    final bytes = total.toInt();
    return bytes > 0 && bytes < smallBoxCeilingBytes;
  }

  /// The image cache budget for a TV box: [standardBytes] unless it is a
  /// small box.
  static int tvImageCacheBytes(
    Map<String, dynamic> memory,
    int standardBytes,
  ) {
    if (!isSmallBox(memory)) return standardBytes;
    return standardBytes < smallBoxImageCacheBytes
        ? standardBytes
        : smallBoxImageCacheBytes;
  }

  /// Whether a collection asked for by a closed page may run now.
  bool mayRunAfterPop({required Duration sinceLastReclaim}) =>
      sinceLastReclaim >= minGap;

  /// Whether the periodic check should collect now.
  bool shouldRunPeriodic({
    required Duration sinceLastReclaim,
    required Duration sinceLastKey,
    required int framesSinceLastReclaim,
  }) =>
      framesSinceLastReclaim > 0 &&
      sinceLastReclaim >= periodic &&
      sinceLastKey >= quietAfterKey;
}

/// Sipflix fork (2400093): gives graphics memory back on TV boxes.
///
/// A title page that was closed leaves its posters, backdrop and blurred
/// layers behind as unused Dart objects. Their pictures live in graphics
/// memory, which the Dart collector does not count, so it sees no reason to
/// run: on a 2 GB onn box twelve title pages held about 320 MB of graphics
/// memory with only 37 MB in the image cache, a paused film under the
/// screensaver grew from 150 to 330 MB, and the hidden app kept 240 MB
/// (soak rounds 1 and 2). Collecting after each closed page held the same
/// walk at about 235 MB and the hidden app at about 126 MB.
///
/// So the app asks for a collection itself: shortly after a page closes, once
/// a minute while frames are still being drawn, and (natively, in
/// MainActivity.onStop) the moment it is hidden, while the drawing surface
/// still exists.
///
/// 2400094: that alone did not hold (soak round 3: 458 MB after 40 different
/// title pages; the earlier flat reading came from a short row that kept
/// reopening the same titles). Measured on the onn with every decoded image
/// tracked: nothing leaks, the pile is the image cache itself. Its 96 MB of
/// off-screen artwork cost about 220 MB of graphics memory there, and memory
/// freed late (cache eviction, or after the app was hidden) only partly
/// comes back: the driver keeps its high-water mark. Emptying the cache as
/// each page closes held the same walk flat at about 160 MB. So a small box
/// ([SipflixReclaimPolicy.isSmallBox]) empties the cache when a page closes
/// and caps it at 32 MB for long grids, and every box empties it the moment
/// the app starts to leave the screen, before the native collection.
class SipflixMemory {
  SipflixMemory._();

  static final SipflixMemory instance = SipflixMemory._();

  static const _channel = MethodChannel('org.moonfin.androidtv/platform');
  static const _policy = SipflixReclaimPolicy();

  bool _started = false;
  bool _smallBox = false;
  Timer? _popTimer;
  final Stopwatch _sinceReclaim = Stopwatch();
  final Stopwatch _sinceKey = Stopwatch();
  int _frames = 0;

  static bool get _supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Starts the key/frame bookkeeping and the periodic check. Android only.
  void start({bool smallBox = false}) {
    if (_started || !_supported) return;
    _started = true;
    _smallBox = smallBox;
    _sinceReclaim.start();
    _sinceKey.start();
    HardwareKeyboard.instance.addHandler((_) {
      _sinceKey.reset();
      return false;
    });
    SchedulerBinding.instance.addPersistentFrameCallback((_) => _frames++);
    SipflixLifecycle.periodic(
      const Duration(seconds: 10),
      (_) {
        if (_policy.shouldRunPeriodic(
          sinceLastReclaim: _sinceReclaim.elapsed,
          sinceLastKey: _sinceKey.elapsed,
          framesSinceLastReclaim: _frames,
        )) {
          unawaited(reclaim('periodic'));
        }
      },
    );
  }

  /// A page was closed: collect once things have settled.
  void pageClosed() {
    if (!_started) return;
    _popTimer?.cancel();
    _popTimer = Timer(SipflixReclaimPolicy.afterPop, () {
      _popTimer = null;
      if (!SipflixLifecycle.isForeground) return;
      // What the closed page showed is not needed again soon, and what is
      // on screen keeps its own pictures (2400094).
      if (_smallBox) PaintingBinding.instance.imageCache.clear();
      if (!_policy.mayRunAfterPop(sinceLastReclaim: _sinceReclaim.elapsed)) {
        // Too soon after the last one; the periodic check picks it up.
        return;
      }
      unawaited(reclaim('page closed'));
    });
  }

  /// The app is leaving the screen (Home key, standby, another app on top):
  /// let go of off-screen artwork now, while the drawing surface still
  /// exists, so the native collection in MainActivity.onStop can really free
  /// it. Later (the 3 s background release) is too late: without a surface
  /// nothing is freed until the app is opened again.
  void appHiding() {
    if (!_started) return;
    PaintingBinding.instance.imageCache.clear();
  }

  /// Asks the engine to collect unused objects and empty its drawing cache.
  Future<void> reclaim(String reason) async {
    if (!_supported) return;
    _sinceReclaim.reset();
    _frames = 0;
    try {
      await _channel.invokeMethod<void>('sipflixReclaimMemory', {
        'reason': reason,
      });
    } catch (_) {}
  }
}

/// Tells [SipflixMemory] when a page leaves the main navigator.
class SipflixMemoryRouteObserver extends NavigatorObserver {
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      SipflixMemory.instance.pageClosed();

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      SipflixMemory.instance.pageClosed();

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      SipflixMemory.instance.pageClosed();
}
