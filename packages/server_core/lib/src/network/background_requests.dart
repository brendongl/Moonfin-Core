import 'dart:async';

const _backgroundKey = #moonfinBackgroundRequests;

/// Sipflix: runs [body] with every server request it makes (including ones
/// started from timers and futures inside it) marked as background work.
///
/// Background requests share their own slots, so a Home refresh that fires
/// dozens of list queries can no longer queue the detail page or the play
/// button behind it. The mark rides on the zone, so callers don't change.
Future<T> runAsBackgroundRequests<T>(Future<T> Function() body) =>
    runZoned(body, zoneValues: {_backgroundKey: true});

bool get isBackgroundRequestZone => Zone.current[_backgroundKey] == true;
