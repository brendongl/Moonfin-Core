// Sipflix 1.4.0 build 2400093: when the app asks the engine to give unused
// graphics memory back (soak round 2: 2 GB onn box, 320 MB after 12 title
// pages, 240 MB kept while hidden).

import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/sipflix/sipflix_memory.dart';

void main() {
  const policy = SipflixReclaimPolicy();

  test('a closed page collects, but not twice in a row', () {
    expect(
      policy.mayRunAfterPop(sinceLastReclaim: const Duration(seconds: 1)),
      isFalse,
    );
    expect(
      policy.mayRunAfterPop(sinceLastReclaim: SipflixReclaimPolicy.minGap),
      isTrue,
    );
  });

  test('periodic: runs once a minute while frames are drawn', () {
    expect(
      policy.shouldRunPeriodic(
        sinceLastReclaim: const Duration(seconds: 61),
        sinceLastKey: const Duration(seconds: 30),
        framesSinceLastReclaim: 500,
      ),
      isTrue,
    );
    expect(
      policy.shouldRunPeriodic(
        sinceLastReclaim: const Duration(seconds: 30),
        sinceLastKey: const Duration(seconds: 30),
        framesSinceLastReclaim: 500,
      ),
      isFalse,
    );
  });

  test('periodic: a still screen has nothing new to free', () {
    expect(
      policy.shouldRunPeriodic(
        sinceLastReclaim: const Duration(minutes: 10),
        sinceLastKey: const Duration(minutes: 10),
        framesSinceLastReclaim: 0,
      ),
      isFalse,
    );
  });

  test('periodic: waits while the remote is in use', () {
    expect(
      policy.shouldRunPeriodic(
        sinceLastReclaim: const Duration(minutes: 2),
        sinceLastKey: const Duration(seconds: 1),
        framesSinceLastReclaim: 500,
      ),
      isFalse,
    );
  });

  // 2400094 (fix after soak round 3): the pile was the image cache itself.
  group('small box', () {
    test('a 2 GB box is small, a 4 GB box is not', () {
      expect(SipflixReclaimPolicy.isSmallBox({'totalMem': 2018906112}), isTrue);
      expect(SipflixReclaimPolicy.isSmallBox({'totalMem': 3900000000}), isFalse);
    });

    test('an unknown or broken probe never makes a box small', () {
      expect(SipflixReclaimPolicy.isSmallBox(const {}), isFalse);
      expect(SipflixReclaimPolicy.isSmallBox({'totalMem': 'x'}), isFalse);
      expect(SipflixReclaimPolicy.isSmallBox({'totalMem': -5}), isFalse);
      expect(SipflixReclaimPolicy.isSmallBox({'totalMem': 0}), isFalse);
    });

    test('Android low-RAM flag counts as small', () {
      expect(
        SipflixReclaimPolicy.isSmallBox({'lowRam': true, 'totalMem': 8 << 30}),
        isTrue,
      );
    });

    test('image cache: 32 MB on a small box, unchanged elsewhere', () {
      expect(
        SipflixReclaimPolicy.tvImageCacheBytes({'totalMem': 2018906112}, 96 << 20),
        32 << 20,
      );
      expect(
        SipflixReclaimPolicy.tvImageCacheBytes({'totalMem': 3900000000}, 96 << 20),
        96 << 20,
      );
      expect(SipflixReclaimPolicy.tvImageCacheBytes(const {}, 96 << 20), 96 << 20);
      // Never raises a budget that is already smaller.
      expect(
        SipflixReclaimPolicy.tvImageCacheBytes({'totalMem': 2018906112}, 16 << 20),
        16 << 20,
      );
    });
  });

  test('before start() nothing is scheduled and reclaim is a no-op off Android',
      () async {
    SipflixMemory.instance.pageClosed();
    await SipflixMemory.instance.reclaim('test');
  });
}
