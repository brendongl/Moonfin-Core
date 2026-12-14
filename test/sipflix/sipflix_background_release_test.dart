// Sipflix 1.4.0 build 2400092: a hidden app gives its decoded artwork back
// after a short stay in the background, and a quick return keeps it.

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/sipflix/sipflix_lifecycle.dart';

void main() {
  final lifecycle = SipflixLifecycle.instance;

  tearDown(() {
    lifecycle.backgroundRelease = null;
    lifecycle.hidingRelease = null;
    lifecycle.handleState(AppLifecycleState.resumed);
  });

  test('releases once after staying hidden', () {
    fakeAsync((async) {
      var released = 0;
      lifecycle.backgroundRelease = () => released++;
      lifecycle.handleState(AppLifecycleState.inactive);
      lifecycle.handleState(AppLifecycleState.hidden);
      lifecycle.handleState(AppLifecycleState.paused);
      async.elapse(SipflixLifecycle.backgroundReleaseDelay * 2);
      expect(released, 1);
    });
  });

  test('a quick return to the foreground releases nothing', () {
    fakeAsync((async) {
      var released = 0;
      lifecycle.backgroundRelease = () => released++;
      lifecycle.handleState(AppLifecycleState.paused);
      async.elapse(const Duration(seconds: 1));
      lifecycle.handleState(AppLifecycleState.resumed);
      async.elapse(SipflixLifecycle.backgroundReleaseDelay * 2);
      expect(released, 0);
    });
  });

  test('a transient overlay (inactive) releases nothing', () {
    fakeAsync((async) {
      var released = 0;
      lifecycle.backgroundRelease = () => released++;
      lifecycle.handleState(AppLifecycleState.inactive);
      async.elapse(SipflixLifecycle.backgroundReleaseDelay * 2);
      expect(released, 0);
    });
  });

  // 2400094: off-screen artwork is let go the moment the app starts to
  // leave, while the drawing surface still exists.
  test('hiding releases at once, on the first sign of leaving, once', () {
    var hiding = 0;
    lifecycle.hidingRelease = () => hiding++;
    lifecycle.handleState(AppLifecycleState.inactive);
    expect(hiding, 1);
    lifecycle.handleState(AppLifecycleState.hidden);
    lifecycle.handleState(AppLifecycleState.paused);
    expect(hiding, 1);
    lifecycle.handleState(AppLifecycleState.resumed);
    lifecycle.handleState(AppLifecycleState.paused);
    expect(hiding, 2);
  });

  test('inactive still counts as foreground', () {
    lifecycle.hidingRelease = () {};
    lifecycle.handleState(AppLifecycleState.inactive);
    expect(SipflixLifecycle.isForeground, isTrue);
  });
}
