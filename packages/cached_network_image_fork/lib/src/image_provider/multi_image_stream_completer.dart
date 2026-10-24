import 'dart:async';
import 'dart:ui' as ui show Codec, FrameInfo;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';

/// Slows down animations by this factor to help in development.
double get timeDilation => _timeDilation;
double _timeDilation = 1;

/// An ImageStreamCompleter with support for loading multiple images.
class MultiImageStreamCompleter extends ImageStreamCompleter {
  /// The constructor to create an MultiImageStreamCompleter. The [codec]
  /// should be a stream with the images that should be shown. The
  /// [chunkEvents] should indicate the [ImageChunkEvent]s of the first image
  /// to show.
  MultiImageStreamCompleter({
    required Stream<ui.Codec> codec,
    required double scale,
    Stream<ImageChunkEvent>? chunkEvents,
    InformationCollector? informationCollector,
    ValueChanged<Object>? onError,
  })  : _informationCollector = informationCollector,
        _onError = onError,
        _scale = scale {
    codec.listen(
      (event) {
        // Sipflix fork: a codec that arrives after the completer was disposed
        // is nobody's, so release it now instead of waiting for a GC.
        if (__disposed) {
          event.dispose();
          return;
        }
        if (_timer != null) {
          _nextImageCodec?.dispose();
          _nextImageCodec = event;
        } else {
          _handleCodecReady(event);
        }
      },
      onError: (Object error, StackTrace stack) {
        reportError(
          context: ErrorDescription('resolving an image codec'),
          exception: error,
          stack: stack,
          informationCollector: informationCollector,
          silent: true,
        );
      },
    );
    if (chunkEvents != null) {
      _chunkSubscription = chunkEvents.listen(
        reportImageChunkEvent,
        onError: (Object error, StackTrace stack) {
          reportError(
            context: ErrorDescription('loading an image'),
            exception: error,
            stack: stack,
            informationCollector: informationCollector,
            silent: true,
          );
        },
      );
    }
  }

  ui.Codec? _codec;
  ui.Codec? _nextImageCodec;
  final double _scale;
  final InformationCollector? _informationCollector;
  final ValueChanged<Object>? _onError;
  ui.FrameInfo? _nextFrame;

  // When the current was first shown.
  Duration? _shownTimestamp;

  // The requested duration for the current frame;
  Duration? _frameDuration;

  // How many frames have been emitted so far.
  int _framesEmitted = 0;
  bool _codecShownFrame = false;
  Timer? _timer;
  StreamSubscription<ImageChunkEvent>? _chunkSubscription;

  // Used to guard against registering multiple _handleAppFrame callbacks for the same frame.
  bool _frameCallbackScheduled = false;

  /// We must avoid disposing a completer if it never had a listener, even
  /// if all [keepAlive] handles get disposed.
  bool __hadAtLeastOneListener = false;

  bool __disposed = false;

  void _switchToNewCodec() {
    _framesEmitted = 0;
    _timer = null;
    _handleCodecReady(_nextImageCodec!);
    _nextImageCodec = null;
  }

  void _handleCodecReady(ui.Codec codec) {
    if (!identical(_codec, codec)) _codec?.dispose();
    _codec = codec;
    _codecShownFrame = false;

    if (hasListeners) {
      _decodeNextFrameAndSchedule();
    }
  }

  void _handleAppFrame(Duration timestamp) {
    _frameCallbackScheduled = false;
    if (!hasListeners) return;
    if (_isFirstFrame() || _hasFrameDurationPassed(timestamp)) {
      _emitFrame(ImageInfo(image: _nextFrame!.image, scale: _scale));
      _shownTimestamp = timestamp;
      _frameDuration = _nextFrame!.duration;
      _nextFrame = null;
      if (_framesEmitted % _codec!.frameCount == 0 && _nextImageCodec != null) {
        _switchToNewCodec();
      } else {
        final completedCycles = _framesEmitted ~/ _codec!.frameCount;
        if (_codec!.repetitionCount == -1 ||
            completedCycles <= _codec!.repetitionCount) {
          _decodeNextFrameAndSchedule();
        }
      }
      return;
    }
    final delay = _frameDuration! - (timestamp - _shownTimestamp!);
    _timer = Timer(delay * timeDilation, _scheduleAppFrame);
  }

  bool _isFirstFrame() {
    return _frameDuration == null;
  }

  bool _hasFrameDurationPassed(Duration timestamp) {
    return timestamp - _shownTimestamp! >= _frameDuration!;
  }

  Future<void> _decodeNextFrameAndSchedule() async {
    // A frame decoded while nobody listened was never handed out, so it is
    // still ours to release before decoding another.
    _nextFrame?.image.dispose();
    _nextFrame = null;
    final codec = _codec!;
    final ui.FrameInfo frame;
    try {
      frame = await codec.getNextFrame();
    } on Object catch (exception, stack) {
      reportError(
        context: ErrorDescription('resolving an image frame'),
        exception: exception,
        stack: stack,
        informationCollector: _informationCollector,
        silent: true,
      );
      return;
    }
    if (__disposed || !identical(codec, _codec)) {
      // Disposed, or replaced by a newer codec, while this frame decoded.
      frame.image.dispose();
      return;
    }
    _nextFrame = frame;
    if (codec.frameCount == 1) {
      // ImageStreamCompleter listeners removed while waiting for next frame to
      // be decoded.
      // There's no reason to emit the frame without active listeners.
      if (!hasListeners) {
        return;
      }

      // This is not an animated image, just return it and don't schedule more
      // frames.
      //
      // Sipflix fork: like Flutter's MultiFrameImageStreamCompleter, the
      // listeners get a clone and the codec is released once its only frame
      // is out. The engine's single frame codec keeps its decoded image (a
      // GPU texture on Android) for as long as the codec lives, so a codec
      // left here pinned every still image's texture after the image cache
      // had evicted and disposed it, until a Dart GC happened to finalize
      // the codec. A screensaver showing a new 1080p backdrop every 30 s
      // grew the GPU memory by hundreds of MB an hour that way.
      _emitFrame(ImageInfo(image: frame.image.clone(), scale: _scale));
      frame.image.dispose();
      _nextFrame = null;
      if (_nextImageCodec == null) {
        codec.dispose();
        _codec = null;
      }
      return;
    }
    _scheduleAppFrame();
  }

  void _scheduleAppFrame() {
    if (_frameCallbackScheduled) {
      return;
    }
    _frameCallbackScheduled = true;
    SchedulerBinding.instance.scheduleFrameCallback(_handleAppFrame);
  }

  void _emitFrame(ImageInfo imageInfo) {
    setImage(imageInfo);
    _framesEmitted += 1;
    _codecShownFrame = true;
  }

  @override
  void addListener(ImageStreamListener listener) {
    __hadAtLeastOneListener = true;
    // super.addListener already hands a returning listener the still image
    // this codec showed, so decoding it again is wasted work. On Firefox web
    // that second decode also paints blank and the image never comes back.
    if (!hasListeners &&
        _codec != null &&
        (!_codecShownFrame || _codec!.frameCount > 1)) {
      _decodeNextFrameAndSchedule();
    }
    super.addListener(listener);
  }

  @override
  void removeListener(ImageStreamListener listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      _timer?.cancel();
      _timer = null;
      __maybeDispose();
    }
  }

  int __keepAliveHandles = 0;

  @override
  ImageStreamCompleterHandle keepAlive() {
    final delegateHandle = super.keepAlive();
    return _MultiImageStreamCompleterHandle(this, delegateHandle);
  }

  void __maybeDispose() {
    if (!__hadAtLeastOneListener ||
        __disposed ||
        hasListeners ||
        __keepAliveHandles != 0) {
      return;
    }

    __disposed = true;

    _chunkSubscription?.onData(null);
    _chunkSubscription?.cancel();
    _chunkSubscription = null;

    _releaseDecodeResources();
  }

  /// Sipflix fork: releases the codecs and any undelivered frame now, as
  /// Flutter's own completer does, rather than when a GC finds them.
  ///
  /// Never inlined so its name stays in the release snapshot, which is how a
  /// build is checked for this fix.
  @pragma('vm:never-inline')
  void _releaseDecodeResources() {
    _timer?.cancel();
    _timer = null;
    _nextFrame?.image.dispose();
    _nextFrame = null;
    _codec?.dispose();
    _codec = null;
    _nextImageCodec?.dispose();
    _nextImageCodec = null;
  }

  /// Sipflix fork: errors go to the provider's errorListener from here.
  ///
  /// Upstream registered the errorListener as an ordinary image listener that
  /// was never removed. A completer with a listener is never disposed and the
  /// image cache tracks it as a live image forever, so every image shown
  /// through a CachedNetworkImage with an errorListener kept its decoded
  /// texture for the life of the app.
  @override
  void reportError({
    DiagnosticsNode? context,
    required Object exception,
    StackTrace? stack,
    InformationCollector? informationCollector,
    bool silent = false,
  }) {
    _onError?.call(exception);
    super.reportError(
      context: context,
      exception: exception,
      stack: stack,
      informationCollector: informationCollector,
      silent: silent,
    );
  }
}

class _MultiImageStreamCompleterHandle implements ImageStreamCompleterHandle {
  _MultiImageStreamCompleterHandle(this._completer, this._delegateHandle) {
    _completer!.__keepAliveHandles += 1;
  }

  MultiImageStreamCompleter? _completer;
  final ImageStreamCompleterHandle _delegateHandle;

  /// Call this method to signal the [ImageStreamCompleter] that it can now be
  /// disposed when its last listener drops.
  ///
  /// This method must only be called once per object.
  @override
  void dispose() {
    assert(_completer != null);
    assert(_completer!.__keepAliveHandles > 0);
    assert(!_completer!.__disposed);

    _delegateHandle.dispose();

    _completer!.__keepAliveHandles -= 1;
    _completer!.__maybeDispose();
    _completer = null;
  }
}
