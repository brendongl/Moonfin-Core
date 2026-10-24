import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/ui/widgets/offline_aware_image.dart';

import '../../support/artwork_fixture.dart';

/// Hands out clones of one image and records whether it was disposed.
class _TrackedCodec implements ui.Codec {
  _TrackedCodec(this._image);

  final ui.Image _image;
  bool disposed = false;

  @override
  int get frameCount => 1;

  @override
  int get repetitionCount => 0;

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    if (disposed) throw StateError('decoding a disposed codec');
    return _Frame(_image.clone());
  }

  @override
  void dispose() => disposed = true;
}

class _Frame implements ui.FrameInfo {
  _Frame(this.image);

  @override
  final ui.Image image;

  @override
  Duration get duration => Duration.zero;
}

class _FailingCacheManager extends Fake implements BaseCacheManager {
  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) => Stream<FileResponse>.error(const HttpException('404'));

  @override
  Future<void> removeFile(String key) async {}
}

// The engine's single frame codec keeps its decoded image for as long as the
// codec lives, and on Android that image is a GPU texture. The screensaver
// shows a new full screen backdrop every 30 seconds, so anything that kept a
// codec or completer alive past the image cache grew the box's GPU memory by
// hundreds of MB an hour (SNPBackarea, 2.67 GB after 12 hours).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final imageCache = PaintingBinding.instance.imageCache;

  group('MultiImageStreamCompleter', () {
    testWidgets('releases a still image codec once its frame is shown', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final image = await createTestImage(width: 4, height: 4);
        final codec = _TrackedCodec(image);
        final completer = MultiImageStreamCompleter(
          codec: Stream<ui.Codec>.value(codec),
          scale: 1,
        );
        final shown = Completer<ImageInfo>();
        final listener = ImageStreamListener((info, _) {
          if (!shown.isCompleted) shown.complete(info);
        });
        completer.addListener(listener);
        final info = await shown.future;

        expect(codec.disposed, isTrue);
        expect(info.image.debugDisposed, isFalse);

        completer.removeListener(listener);
        info.dispose();
        image.dispose();
      });
    });

    testWidgets('releases its codecs when the completer is disposed', (
      tester,
    ) async {
      await tester.runAsync(() async {
        final image = await createTestImage(width: 4, height: 4);
        final first = _TrackedCodec(image);
        final late = _TrackedCodec(image);
        final codecs = StreamController<ui.Codec>()..add(first);
        final completer = MultiImageStreamCompleter(
          codec: codecs.stream,
          scale: 1,
        );
        final shown = Completer<ImageInfo>();
        final listener = ImageStreamListener((info, _) {
          if (!shown.isCompleted) shown.complete(info);
        });
        completer.addListener(listener);
        final info = await shown.future;
        final handle = completer.keepAlive();

        completer.removeListener(listener);
        handle.dispose();
        // A codec that arrives after the completer is gone is released, not
        // left for a GC.
        codecs.add(late);
        await Future<void>.delayed(Duration.zero);

        expect(first.disposed, isTrue);
        expect(late.disposed, isTrue);

        await codecs.close();
        info.dispose();
        image.dispose();
      });
    });
  });

  group('CachedNetworkImage errorListener', () {
    late Directory temp;
    late FakeArtworkCacheManager cacheManager;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('moonfin-release');
      final png = await writeTestPng(temp, width: 64, height: 36);
      cacheManager = FakeArtworkCacheManager(png);
      imageCache.clear();
      imageCache.clearLiveImages();
    });

    tearDown(() async {
      imageCache.clear();
      imageCache.clearLiveImages();
      await temp.delete(recursive: true);
    });

    Future<void> waitFor(WidgetTester tester, bool Function() done) async {
      for (var i = 0; i < 50 && !done(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
      await tester.pump();
    }

    // Upstream added the errorListener as an image listener that was never
    // removed, so the completer was never disposed and the image cache kept
    // it as a live image forever, decoded image and texture included.
    testWidgets('does not keep a removed image alive', (tester) async {
      await tester.runAsync(() async {
        await tester.pumpWidget(
          Center(
            child: SizedBox(
              width: 64,
              height: 36,
              child: CachedNetworkImage(
                imageUrl: 'http://server/Items/1/Images/Backdrop/0',
                cacheManager: cacheManager,
                memCacheWidth: 64,
                fadeInDuration: Duration.zero,
                errorListener: (_) {},
              ),
            ),
          ),
        );
        await waitFor(tester, () => imageCache.currentSize > 0);
        expect(imageCache.currentSize, 1);

        await tester.pumpWidget(const SizedBox());
        imageCache.clear();

        expect(imageCache.liveImageCount, 0);
        expect(imageCache.currentSize, 0);
      });
    });

    testWidgets('still hears about a failed load', (tester) async {
      await tester.runAsync(() async {
        final errors = <Object>[];
        await tester.pumpWidget(
          Center(
            child: SizedBox(
              width: 64,
              height: 36,
              child: CachedNetworkImage(
                imageUrl: 'http://server/Items/2/Images/Backdrop/0',
                cacheManager: _FailingCacheManager(),
                memCacheWidth: 64,
                errorListener: errors.add,
                errorWidget: (_, _, _) => const SizedBox(),
              ),
            ),
          ),
        );
        await waitFor(tester, () => errors.isNotEmpty);

        expect(errors, hasLength(1));
        expect(errors.single, isA<HttpException>());
      });
    });

    // The screensaver slide is the widget that loads a new full screen
    // image every 30 seconds, through OfflineAwareImage.
    testWidgets('an OfflineAwareImage slide lets go of its image', (
      tester,
    ) async {
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: SizedBox.expand(
              child: OfflineAwareImage(
                imageUrl: 'http://server/Items/3/Images/Backdrop/0',
                cacheManager: cacheManager,
                fit: BoxFit.cover,
                sourceAspectRatio: 16 / 9,
              ),
            ),
          ),
        );
        await waitFor(tester, () => imageCache.currentSize > 0);
        expect(imageCache.currentSize, 1);

        await tester.pumpWidget(const MaterialApp(home: SizedBox()));
        imageCache.clear();

        expect(imageCache.liveImageCount, 0);
      });
    });
  });
}
