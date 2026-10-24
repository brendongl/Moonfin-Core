import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../auth/repositories/session_repository.dart';

/// Sipflix: rebuilds Home from scratch whenever the signed-in server or user
/// changes, wherever the change came from.
///
/// Home's state holds the HomeViewModel (and through it the server client and
/// row data source) it was first built with. Going to Home again after Switch
/// server does nothing when Home is already the current route, so a key taken
/// only when the route builds left Home, and everything it loads, on the old
/// server until the app restarted. This listens to the session itself instead
/// and gives Home a new key, so a fresh state picks up the new server's view
/// model, client and rows.
class SessionKeyedHome extends StatefulWidget {
  const SessionKeyedHome({
    super.key,
    required this.session,
    required this.builder,
  });

  final SessionRepository session;

  /// Builds Home with the key for the current session.
  final Widget Function(BuildContext context, Key sessionKey) builder;

  /// One value per signed-in server and user.
  static String keyFor(SessionRepository session) =>
      '${session.activeServerId ?? ''}|${session.activeUserId ?? ''}';

  @override
  State<SessionKeyedHome> createState() => _SessionKeyedHomeState();
}

class _SessionKeyedHomeState extends State<SessionKeyedHome> {
  StreamSubscription<SessionState>? _sub;
  late String _key = SessionKeyedHome.keyFor(widget.session);

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void didUpdateWidget(covariant SessionKeyedHome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.session, widget.session)) {
      _sub?.cancel();
      _listen();
    }
    _key = SessionKeyedHome.keyFor(widget.session);
  }

  void _listen() {
    _sub = widget.session.stateStream.listen((state) {
      if (!mounted || state != SessionState.ready) return;
      final key = SessionKeyedHome.keyFor(widget.session);
      if (key != _key) setState(() => _key = key);
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, ValueKey<String>('home:$_key'));
}
