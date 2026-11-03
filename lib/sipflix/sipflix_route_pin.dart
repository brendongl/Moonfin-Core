import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'sipflix_servers.dart';

/// Sipflix: the "manual route" pin, one per Sipflix server.
///
/// When the viewer (or support, through the same buttons) picks a route by
/// hand, that choice is pinned. While a server is pinned nothing automatic may
/// move it: the route selector does not measure it, adaptive Stream Preflight
/// does not run for it, and an explicit preflight (every-play setting or the
/// Stream Check button) may warn that another route measured faster but never
/// switches. Choosing "Automatic (fastest)" clears the pin.
///
/// Stored in SharedPreferences as a JSON map `{serverKey: routeId}` so it
/// survives restarts. The key is the hardcoded server's record id, resolved
/// through [SipflixServers.defForRef], so any reference to the server (stored
/// id or any of its route URLs) finds the same pin.
class SipflixRoutePin {
  SipflixRoutePin._();

  static const String prefsKey = 'sipflix_route_pin_v1';

  static Map<String, String> _pins = {};
  static bool _loaded = false;

  /// Changes (pin or clear) for UI that shows "Automatic" vs "Pinned".
  static final ValueNotifier<int> changes = ValueNotifier<int>(0);

  static bool get isLoaded => _loaded;

  /// Resolves any server reference (record id, stored id or a route URL) to
  /// the key the pin is stored under.
  static String keyFor(String serverRef) =>
      SipflixServers.defForRef(serverRef)?.recordId ?? serverRef;

  /// Reads the stored pins. Call once at startup, before routes are measured.
  static Future<void> load([SharedPreferences? prefs]) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    _pins = decode(p.getString(prefsKey));
    _loaded = true;
  }

  /// The route pinned for [serverRef] in [prefs], read directly (before
  /// [load] has run, e.g. while startup makes the server records).
  static String? storedPin(SharedPreferences prefs, String serverRef) =>
      decode(prefs.getString(prefsKey))[keyFor(serverRef)];

  /// Parses the stored value. Anything unreadable means "no pins".
  @visibleForTesting
  static Map<String, String> decode(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final e in decoded.entries)
          if (e.key is String &&
              e.value is String &&
              (e.value as String).isNotEmpty)
            e.key as String: e.value as String,
      };
    } catch (_) {
      return {};
    }
  }

  /// The pinned route id for [serverRef], or null when it is on Automatic.
  static String? pinnedRouteId(String serverRef) => _pins[keyFor(serverRef)];

  static bool isPinned(String serverRef) => pinnedRouteId(serverRef) != null;

  /// Pin [serverRef] to [routeId] and persist it.
  static Future<void> pin(
    String serverRef,
    String routeId, [
    SharedPreferences? prefs,
  ]) async {
    _pins = {..._pins, keyFor(serverRef): routeId};
    _loaded = true;
    await _save(prefs);
  }

  /// Back to Automatic for [serverRef].
  static Future<void> clear(
    String serverRef, [
    SharedPreferences? prefs,
  ]) async {
    final key = keyFor(serverRef);
    if (!_pins.containsKey(key)) return;
    _pins = Map.of(_pins)..remove(key);
    await _save(prefs);
  }

  static Future<void> _save(SharedPreferences? prefs) async {
    changes.value++;
    final p = prefs ?? await SharedPreferences.getInstance();
    if (_pins.isEmpty) {
      await p.remove(prefsKey);
    } else {
      await p.setString(prefsKey, jsonEncode(_pins));
    }
  }

  @visibleForTesting
  static void debugReset() {
    _pins = {};
    _loaded = false;
  }
}
