import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/ui/widgets/mediabar/media_bar_horizontal_key.dart';

/// Fleet 1.2.1: LEFT on the Home featured strip changed slide (or seemed to
/// do nothing after BACK closed the nav) instead of opening the left nav.
void main() {
  MediaBarHorizontalAction act({
    bool left = true,
    bool rtl = false,
    bool nav = true,
    bool wraps = true,
    int index = 0,
    int count = 10,
  }) => mediaBarHorizontalAction(
    physicalLeft: left,
    rtl: rtl,
    canOpenNav: nav,
    wraps: wraps,
    index: index,
    count: count,
  );

  test('LEFT opens the nav from any slide of an auto-advancing strip', () {
    for (final i in [0, 1, 6, 9]) {
      expect(act(index: i), MediaBarHorizontalAction.openNav, reason: '$i');
    }
  });

  test('RIGHT still cycles the slides, wrapping at the end', () {
    expect(act(left: false, index: 0), MediaBarHorizontalAction.next);
    expect(act(left: false, index: 9), MediaBarHorizontalAction.next);
    expect(act(left: false, count: 1), MediaBarHorizontalAction.none);
  });

  test('without a left nav (top bar) LEFT keeps stepping back', () {
    expect(act(nav: false, index: 3), MediaBarHorizontalAction.previous);
    expect(act(nav: false, index: 0), MediaBarHorizontalAction.none);
  });

  test('a bookshelf (no wrap) steps back, and opens the nav from slide one',
      () {
    expect(act(wraps: false, index: 3), MediaBarHorizontalAction.previous);
    expect(act(wraps: false, index: 0), MediaBarHorizontalAction.openNav);
    expect(
      act(left: false, wraps: false, index: 9),
      MediaBarHorizontalAction.none,
    );
  });
}
