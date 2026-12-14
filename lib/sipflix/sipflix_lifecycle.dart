import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Sipflix: one place that knows whether the app is in the foreground, so
/// polling work (timers, probes, LAN helpers) can stop while the box is on
/// another app and resume when the viewer comes back.
///
/// `paused`, `hidden` and `detached` count as background. `inactive` is a
/// transient state on Android (a system dialog or the shade on top) and leaves
/// the current value alone, so a brief overlay does not tear things down.
///
/// Flutter itself stops producing frames outside `resumed`, so
/// `AnimationController.repeat()` and widget `Ticker`s are already silent in
/// the background. Dart `Timer`s are not; [periodic] is the drop-in for
/// `Timer.periodic` that cancels its underlying timer on background and
/// re-arms it on foreground.
class SipflixLifecycle with WidgetsBindingObserver {
  SipflixLifecycle._();

  static final SipflixLifecycle instance = SipflixLifecycle._();

  final ValueNotifier<bool> _foreground = ValueNotifier<bool>(true);
  bool _attached = false;

  /// True while the app is (or is assumed to be) in the foreground.
  ValueListenable<bool> get foreground => _foreground;

  static bool get isForeground => instance._foreground.value;

  /// Registers the binding observer. Safe to call more than once.
  void attach() {
    if (_attached) return;
    _attached = true;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      handleState(state);

  /// Sipflix fork (2400092): what to free once the app has stayed in the
  /// background for [backgroundReleaseDelay]. Set by `main`; null (tests,
  /// headless boots) schedules nothing.
  ///
  /// A hidden app keeps every decoded poster and backdrop: on a 2 GB onn box
  /// that was ~400 MB of graphics memory after some browsing. In standby the
  /// app is a cached process, so when the box woke short of memory the kernel
  /// killed Moonfin as the largest one and the paused film was lost (soak
  /// round 1). Nothing artwork-backed is visible while hidden, so dropping it
  /// costs a re-decode on return.
  ///
  /// 2400093: this only empties the image cache. What really gives the
  /// graphics memory back is the collection in sipflix_memory.dart and
  /// MainActivity.onStop, which has to happen before the surface is gone.
  void Function()? backgroundRelease;

  static const backgroundReleaseDelay = Duration(seconds: 3);

  /// Sipflix fork (2400094): called once each time the app starts to leave
  /// the screen (`inactive` comes first on Android, at onPause), before the
  /// drawing surface is taken away. Set by `main`.
  void Function()? hidingRelease;
  bool _hidingReleased = false;

  void _releaseForHiding() {
    if (_hidingReleased) return;
    _hidingReleased = true;
    try {
      hidingRelease?.call();
    } catch (_) {}
  }

  Timer? _backgroundReleaseTimer;

  void _scheduleBackgroundRelease() {
    final release = backgroundRelease;
    if (release == null || _backgroundReleaseTimer != null) return;
    _backgroundReleaseTimer = Timer(backgroundReleaseDelay, () {
      _backgroundReleaseTimer = null;
      if (_foreground.value) return;
      try {
        release();
      } catch (_) {}
    });
  }

  /// Public for tests and for callers that already observe the lifecycle.
  void handleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _foreground.value = true;
        _hidingReleased = false;
        _backgroundReleaseTimer?.cancel();
        _backgroundReleaseTimer = null;
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _foreground.value = false;
        _releaseForHiding();
        _scheduleBackgroundRelease();
      case AppLifecycleState.inactive:
        // Still counts as foreground (see above), but it is the only state
        // that arrives while the surface is certainly still there.
        _releaseForHiding();
    }
  }

  @visibleForTesting
  void debugSetForeground(bool value) => _foreground.value = value;

  /// `Timer.periodic` that only runs while the app is in the foreground.
  ///
  /// On background the underlying timer is cancelled; on foreground it is
  /// re-armed with the full [period] (or fires at once with [fireOnResume],
  /// for things like clocks that should catch up immediately). [cancel] is
  /// permanent, exactly like a normal timer.
  static Timer periodic(
    Duration period,
    void Function(Timer timer) callback, {
    bool fireOnResume = false,
  }) => _ForegroundPeriodicTimer(period, callback, fireOnResume);

  /// One-shot `Timer` whose countdown only runs in the foreground. If the app
  /// is backgrounded the countdown is cancelled and started again, in full,
  /// on the next foreground. Used for "do this shortly after start" work
  /// (the OTA check) that must never run while the app is hidden.
  static Timer foregroundOnce(Duration delay, void Function() callback) =>
      _ForegroundOneShotTimer(delay, callback);
}

class _ForegroundPeriodicTimer implements Timer {
  _ForegroundPeriodicTimer(this._period, this._callback, this._fireOnResume) {
    SipflixLifecycle.instance._foreground.addListener(_onLifecycle);
    if (SipflixLifecycle.isForeground) _arm();
  }

  final Duration _period;
  final void Function(Timer) _callback;
  final bool _fireOnResume;
  Timer? _inner;
  bool _cancelled = false;
  int _tick = 0;

  void _arm() {
    _inner?.cancel();
    _inner = Timer.periodic(_period, (_) => _fire());
  }

  void _fire() {
    if (_cancelled) return;
    _tick++;
    _callback(this);
  }

  void _onLifecycle() {
    if (_cancelled) return;
    if (SipflixLifecycle.isForeground) {
      if (_inner?.isActive == true) return;
      _arm();
      if (_fireOnResume) _fire();
    } else {
      _inner?.cancel();
      _inner = null;
    }
  }

  @override
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _inner?.cancel();
    _inner = null;
    SipflixLifecycle.instance._foreground.removeListener(_onLifecycle);
  }

  /// Still "active" while suspended in the background: it will run again.
  @override
  bool get isActive => !_cancelled;

  @override
  int get tick => _tick;
}

class _ForegroundOneShotTimer implements Timer {
  _ForegroundOneShotTimer(this._delay, this._callback) {
    SipflixLifecycle.instance._foreground.addListener(_onLifecycle);
    if (SipflixLifecycle.isForeground) _arm();
  }

  final Duration _delay;
  final void Function() _callback;
  Timer? _inner;
  bool _done = false;

  void _arm() {
    _inner?.cancel();
    _inner = Timer(_delay, () {
      if (_done) return;
      _finish();
      _callback();
    });
  }

  void _finish() {
    _done = true;
    _inner?.cancel();
    _inner = null;
    SipflixLifecycle.instance._foreground.removeListener(_onLifecycle);
  }

  void _onLifecycle() {
    if (_done) return;
    if (SipflixLifecycle.isForeground) {
      if (_inner?.isActive != true) _arm();
    } else {
      _inner?.cancel();
      _inner = null;
    }
  }

  @override
  void cancel() {
    if (_done) return;
    _finish();
  }

  @override
  bool get isActive => !_done;

  @override
  int get tick => _done ? 1 : 0;
}
