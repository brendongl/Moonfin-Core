import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/sipflix/sipflix_bandwidth_probe.dart';
import 'package:moonfin/sipflix/sipflix_bitrate_watchdog.dart';
import 'package:moonfin/sipflix/sipflix_lifecycle.dart';
import 'package:moonfin/sipflix/sipflix_preflight.dart';
import 'package:moonfin/sipflix/sipflix_route_chooser.dart';
import 'package:moonfin/sipflix/sipflix_route_pin.dart';
import 'package:moonfin/sipflix/sipflix_route_selector.dart';
import 'package:moonfin/sipflix/sipflix_servers.dart';
import 'package:shared_preferences/shared_preferences.dart';

const one = SipflixRouteDef(
  id: 'one',
  label: 'One',
  url: 'https://one.invalid',
);
const two = SipflixRouteDef(
  id: 'two',
  label: 'Two',
  url: 'https://two.invalid',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SipflixRoutePin storage', () {
    setUp(() {
      SipflixRoutePin.debugReset();
      SharedPreferences.setMockInitialValues({});
    });

    test(
      'pin survives a reload (restart) and clear goes back to Automatic',
      () async {
        final alpha = SipflixServers.alphaV2;
        await SipflixRoutePin.pin(alpha.recordId, 'direct');
        expect(SipflixRoutePin.pinnedRouteId(alpha.recordId), 'direct');

        // Simulate a restart: forget memory, load from SharedPreferences.
        SipflixRoutePin.debugReset();
        expect(SipflixRoutePin.isPinned(alpha.recordId), isFalse);
        await SipflixRoutePin.load();
        expect(SipflixRoutePin.pinnedRouteId(alpha.recordId), 'direct');

        await SipflixRoutePin.clear(alpha.recordId);
        SipflixRoutePin.debugReset();
        await SipflixRoutePin.load();
        expect(SipflixRoutePin.isPinned(alpha.recordId), isFalse);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.containsKey(SipflixRoutePin.prefsKey), isFalse);
      },
    );

    test(
      'any reference to the server (route URL or id) finds the same pin',
      () async {
        final alpha = SipflixServers.alphaV2;
        await SipflixRoutePin.pin(alpha.recordId, 'cdn2');
        for (final r in alpha.routes) {
          expect(SipflixRoutePin.pinnedRouteId(r.url), 'cdn2');
        }
        // Pins are per server: Delta is unaffected.
        expect(
          SipflixRoutePin.isPinned(SipflixServers.delta.recordId),
          isFalse,
        );
      },
    );

    test('garbage in storage means no pins', () {
      expect(SipflixRoutePin.decode(null), isEmpty);
      expect(SipflixRoutePin.decode('not json'), isEmpty);
      expect(SipflixRoutePin.decode('[1,2]'), isEmpty);
      expect(SipflixRoutePin.decode('{"a":"x","b":3,"c":""}'), {'a': 'x'});
    });
  });

  group('route selector respects the pin', () {
    late Set<String> pinned;
    late List<String> probes;
    late List<String> applied;
    late SipflixRouteSession session;
    late SipflixRouteSelector selector;
    late Completer<void>? probeGate;

    setUp(() {
      pinned = {};
      probes = [];
      applied = [];
      probeGate = null;
      session = SipflixRouteSession(
        serverId: 'srv',
        userId: 'u',
        token: 't',
        address: one.url,
        clientIdentity: Object(),
        routes: const [one, two],
      );
      selector = SipflixRouteSelector(
        currentSession: () => session,
        playbackBusy: () => false,
        isPinned: pinned.contains,
        probe: (route, token, cancelled) async {
          probes.add(route.id);
          await probeGate?.future;
          // Two is always faster.
          return SipflixRouteMeasurement(
            burstMbps: 0,
            sustainedMbps: route.id == 'two' ? 80 : 20,
          );
        },
        apply: (s, route, stillCurrent) async {
          if (!stillCurrent()) return false;
          applied.add(route.id);
          session = SipflixRouteSession(
            serverId: s.serverId,
            userId: s.userId,
            token: s.token,
            address: route.url,
            clientIdentity: s.clientIdentity,
            routes: s.routes,
          );
          return true;
        },
      );
    });

    test('unpinned: measures and moves to the faster route', () async {
      expect(await selector.refreshIfStale(), two);
      expect(applied, ['two']);
    });

    test('pinned: never measures or moves, even when forced', () async {
      pinned.add('srv');
      expect(await selector.refreshIfStale(), isNull);
      expect(await selector.refreshIfStale(force: true), isNull);
      expect(probes, isEmpty);
      expect(applied, isEmpty);
    });

    test('a pin made while probes run cancels the automatic apply', () async {
      probeGate = Completer<void>();
      final run = selector.refreshIfStale();
      await Future<void>.delayed(Duration.zero);
      pinned.add('srv');
      probeGate!.complete();
      expect(await run, isNull);
      expect(applied, isEmpty);
    });

    test('pinned: adaptive preflight is not needed', () {
      expect(selector.needsPreflight('srv', one.url, 10), isTrue);
      pinned.add('srv');
      expect(selector.needsPreflight('srv', one.url, 10), isFalse);
    });

    test('clearing the pin (Automatic) lets measurement run again', () async {
      pinned.add('srv');
      expect(await selector.refreshIfStale(force: true), isNull);
      pinned.clear();
      expect(await selector.refreshIfStale(force: true), two);
    });
  });

  group('preflight respectPin', () {
    final results = [
      (
        route: one,
        m: const SipflixRouteMeasurement(burstMbps: 0, sustainedMbps: 8),
      ),
      (
        route: two,
        m: const SipflixRouteMeasurement(burstMbps: 0, sustainedMbps: 60),
      ),
    ];
    final tiers = SipflixBitrateWatchdog.tiers;

    test('slow pinned route: stays on it, warns about the faster one', () {
      final best = SipflixPreflightController.decide(
        results: results,
        requiredMbps: 20,
        tiers: tiers,
      );
      expect(best.route.id, 'two');
      final r = SipflixPreflightController.respectPin(
        best: best,
        results: results,
        pinnedRouteId: 'one',
        requiredMbps: 20,
        tiers: tiers,
      );
      expect(r.decision!.route.id, 'one');
      expect(r.decision!.direct, isFalse);
      expect(r.decision!.capMbps, isNotNull);
      expect(r.faster?.id, 'two');
    });

    test('pinned route is the best: no warning', () {
      final best = SipflixPreflightController.decide(
        results: results,
        requiredMbps: 20,
        tiers: tiers,
      );
      final r = SipflixPreflightController.respectPin(
        best: best,
        results: results,
        pinnedRouteId: 'two',
        requiredMbps: 20,
        tiers: tiers,
      );
      expect(r.decision!.route.id, 'two');
      expect(r.faster, isNull);
    });

    test('pinned route unreachable: no decision, never a switch', () {
      final reachable = [results[1]];
      final best = SipflixPreflightController.decide(
        results: reachable,
        requiredMbps: 20,
        tiers: tiers,
      );
      final r = SipflixPreflightController.respectPin(
        best: best,
        results: reachable,
        pinnedRouteId: 'one',
        requiredMbps: 20,
        tiers: tiers,
      );
      expect(r.decision, isNull);
      expect(r.faster?.id, 'two');
    });
  });

  group('route chooser model', () {
    test('Automatic first and selected while unpinned', () {
      final m = SipflixRouteChooserModel(
        routes: const [one, two],
        current: one,
        pinned: false,
      );
      final opts = m.options();
      expect(opts.first.label, SipflixRouteChooserModel.automaticLabel);
      expect(opts.first.enabled, isFalse);
      expect(opts[1].enabled, isTrue, reason: 'pinning the current route');
      expect(m.selectedIndex, 0);
      expect(m.choiceFor(0)!.isAutomatic, isTrue);
      expect(m.choiceFor(2)!.route, two);
      expect(m.choiceFor(null), isNull);
      expect(m.choiceFor(3), isNull);
    });

    test('pinned: Automatic offered, pinned route selected and inert', () {
      final m = SipflixRouteChooserModel(
        routes: const [one, two],
        current: two,
        pinned: true,
      );
      final opts = m.options();
      expect(opts.first.enabled, isTrue);
      expect(opts[2].enabled, isFalse);
      expect(m.selectedIndex, 2);
    });
  });

  group('SipflixLifecycle.periodic', () {
    tearDown(() => SipflixLifecycle.instance.debugSetForeground(true));

    test('stops in the background and resumes in the foreground', () {
      fakeAsync((async) {
        var ticks = 0;
        final t = SipflixLifecycle.periodic(
          const Duration(seconds: 1),
          (_) => ticks++,
        );
        async.elapse(const Duration(seconds: 3));
        expect(ticks, 3);
        SipflixLifecycle.instance.handleState(AppLifecycleState.paused);
        async.elapse(const Duration(seconds: 10));
        expect(ticks, 3);
        expect(t.isActive, isTrue);
        // inactive alone does not resume.
        SipflixLifecycle.instance.handleState(AppLifecycleState.inactive);
        async.elapse(const Duration(seconds: 2));
        expect(ticks, 3);
        SipflixLifecycle.instance.handleState(AppLifecycleState.resumed);
        async.elapse(const Duration(seconds: 2));
        expect(ticks, 5);
        t.cancel();
        expect(t.isActive, isFalse);
        async.elapse(const Duration(seconds: 5));
        expect(ticks, 5);
      });
    });

    test('fireOnResume catches up immediately', () {
      fakeAsync((async) {
        var ticks = 0;
        final t = SipflixLifecycle.periodic(
          const Duration(seconds: 30),
          (_) => ticks++,
          fireOnResume: true,
        );
        SipflixLifecycle.instance.handleState(AppLifecycleState.hidden);
        SipflixLifecycle.instance.handleState(AppLifecycleState.resumed);
        expect(ticks, 1);
        t.cancel();
      });
    });

    test('foregroundOnce only counts down in the foreground', () {
      fakeAsync((async) {
        var ran = 0;
        SipflixLifecycle.foregroundOnce(
          const Duration(seconds: 20),
          () => ran++,
        );
        async.elapse(const Duration(seconds: 15));
        SipflixLifecycle.instance.handleState(AppLifecycleState.paused);
        async.elapse(const Duration(minutes: 5));
        expect(ran, 0);
        SipflixLifecycle.instance.handleState(AppLifecycleState.resumed);
        async.elapse(const Duration(seconds: 19));
        expect(ran, 0);
        async.elapse(const Duration(seconds: 1));
        expect(ran, 1);
        async.elapse(const Duration(minutes: 1));
        expect(ran, 1);
      });
    });
  });
}
