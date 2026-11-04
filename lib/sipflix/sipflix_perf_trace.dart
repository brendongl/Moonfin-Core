import 'package:flutter/foundation.dart';

import '../data/services/log_service.dart';
import 'sipflix_log.dart';

/// Sipflix: startup / Home timing marks, readable on the box.
///
/// The clock starts when Dart `main()` begins, so every mark is "ms since app
/// start". Lines go to logcat (`[Sipflix] perf …`) and to Settings >
/// Diagnostics, so a slow box can be measured without adb.
class SipflixPerfTrace {
  SipflixPerfTrace._();

  static final Stopwatch _clock = Stopwatch()..start();
  static final _log = sipflixLogger();

  static int get elapsedMs => _clock.elapsedMilliseconds;

  static void mark(String what) {
    final line = 'perf +${elapsedMs}ms $what';
    _log.i('[Sipflix] $line');
    debugPrint('[Sipflix] $line');
    sipflixDiag(line, category: LogCategory.general);
  }
}
