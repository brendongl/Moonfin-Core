import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get_it/get_it.dart';

import '../auth/models/server.dart';
import '../auth/repositories/server_repository.dart';
import '../data/services/media_server_client_factory.dart';
import '../ui/widgets/track_selector_dialog.dart';
import 'sipflix_connection_manager.dart';
import 'sipflix_route_selector.dart';
import 'sipflix_servers.dart';

/// What the viewer picked in the Connection chooser: Automatic, or one route
/// (which pins it).
class SipflixRouteChoice {
  const SipflixRouteChoice.automatic() : route = null;
  const SipflixRouteChoice.route(SipflixRouteDef this.route);

  final SipflixRouteDef? route;
  bool get isAutomatic => route == null;
}

/// Pure: the rows of the Connection chooser, Automatic first.
class SipflixRouteChooserModel {
  SipflixRouteChooserModel({
    required this.routes,
    required this.current,
    required this.pinned,
  });

  final List<SipflixRouteDef> routes;
  final SipflixRouteDef current;
  final bool pinned;

  static const automaticLabel = 'Automatic (fastest)';

  List<TrackOption> options() => [
    TrackOption(
      label: automaticLabel,
      subtitle: pinned
          ? 'Let the app measure and use the fastest route'
          : 'On now: using ${current.label}',
      // Already automatic: re-picking it would do nothing.
      enabled: pinned,
    ),
    for (final r in routes)
      TrackOption(
        label: r.label,
        subtitle: r.id == current.id
            ? (pinned ? 'In use now, chosen by hand' : 'In use now (automatic)')
            : 'Always use ${r.label}',
        // Picking the route in use while on Automatic pins it, so it stays
        // enabled; only the pinned route already in use is inert.
        enabled: !(pinned && r.id == current.id),
      ),
  ];

  int get selectedIndex {
    if (!pinned) return 0;
    final i = routes.indexWhere((r) => r.id == current.id);
    return i < 0 ? 0 : i + 1;
  }

  SipflixRouteChoice? choiceFor(int? index) {
    if (index == null || index < 0 || index > routes.length) return null;
    if (index == 0) return const SipflixRouteChoice.automatic();
    return SipflixRouteChoice.route(routes[index - 1]);
  }
}

/// Opens the Connection chooser for [server]. Null when cancelled.
Future<SipflixRouteChoice?> showSipflixRouteChooser(
  BuildContext context,
  Server server, {
  String title = 'Connection',
}) async {
  final model = SipflixRouteChooserModel(
    routes: SipflixServers.routesFor(server),
    current: SipflixConnectionManager.currentRoute(server),
    pinned: SipflixConnectionManager.isPinned(server),
  );
  final index = await TrackSelectorDialog.show(
    context,
    title: title,
    options: model.options(),
    selectedIndex: model.selectedIndex,
    dividerBefore: 1,
  );
  return model.choiceFor(index);
}

/// Applies [choice] to [server]. Returns true when the live address changed
/// (so a running stream has to be re-resolved).
///
/// Automatic clears the pin and asks the selector to measure now; the
/// selector itself skips while something is playing, and the next Home visit
/// or resume picks it up instead.
Future<bool> applySipflixRouteChoice(
  Server server,
  SipflixRouteChoice choice,
) async {
  final getIt = GetIt.instance;
  if (choice.isAutomatic) {
    await SipflixConnectionManager.useAutomatic(server);
    if (getIt.isRegistered<SipflixRouteSelector>()) {
      unawaited(getIt<SipflixRouteSelector>().refreshIfStale(force: true));
    }
    return false;
  }
  final route = choice.route!;
  final moved = SipflixConnectionManager.currentRoute(server).id != route.id;
  await SipflixConnectionManager.applyRoute(
    server,
    route,
    getIt<ServerRepository>(),
    getIt<MediaServerClientFactory>(),
  );
  return moved;
}
