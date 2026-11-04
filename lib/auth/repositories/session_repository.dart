import 'dart:async';

import 'package:custom_tv_text_field/custom_tv_text_field.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/widgets.dart'
    show
        Actions,
        ActivateIntent,
        AppLifecycleState,
        FocusManager,
        PageRoute,
        WidgetsBinding;

import '../../l10n/current_app_localizations.dart';
import '../../ui/navigation/app_router.dart';
import '../../ui/navigation/destinations.dart';
import '../../ui/navigation/home_refresh_bus.dart';
import '../../ui/screensaver/screensaver_controller.dart';
import '../../ui/widgets/overlay_sheet.dart';
import '../../ui/widgets/floating_notification.dart';

import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:logger/logger.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

import '../../data/models/aggregated_item.dart';
import '../../data/services/carplay_service.dart';
import '../../data/services/cast/cast_service.dart';
import '../../data/services/crash_report_service.dart';
import '../../data/services/download_notification_service.dart';
import '../../data/services/topshelf_service.dart';
import '../../data/services/tv_channels_service.dart';
import '../../data/services/watch_next_service.dart';
import '../../data/services/media_server_client_factory.dart';
import '../../data/services/achievements_service.dart';
import '../../data/services/plex_tv_service.dart';
import '../../data/services/plugin_sync_service.dart';
import '../../data/services/push_messaging_service.dart';
import '../../data/services/remote_search_session.dart';
import '../../data/services/server_messages_service.dart';
import '../../data/services/socket_handler.dart';
import '../../data/services/user_data_sync.dart';
import '../../di/modules/app_module.dart';
import '../../di/modules/playback_module.dart';
import '../../di/modules/server_module.dart';
import '../../playback/native_apple_player_backend.dart';
import '../../playback/audio_handler.dart';
import '../../playback/headless_session_bootstrap.dart';
import '../../playback/last_playback_session_store.dart';
import '../../playback/media_browse_service.dart';
import '../../preference/preference_constants.dart';
import '../../preference/user_preferences.dart';
import '../../sipflix/sipflix_credential_vault.dart';
import '../../sipflix/sipflix_servers.dart';
import '../../ui/screens/setup/setup_wizard_gate.dart';
import '../../syncplay/syncplay_manager.dart';
import '../../util/fullscreen_helper.dart';
import '../../util/platform_detection.dart';
import '../../util/focus/gamepad/gamepad_key_synthesizer.dart';
import '../../util/server_url.dart';
import '../store/authentication_preferences.dart';
import '../store/authentication_store.dart';
import '../store/credential_store.dart';
import '../models/server.dart';
import '../models/user.dart';
import 'server_repository.dart';
import 'user_repository.dart';
import '../../sipflix/sipflix_perf_trace.dart';

enum SessionState { ready, restoring, switching }

class SessionRepository {
  static const List<String> _baseSupportedRemoteCommands = [
    'DisplayMessage',
    'SetVolume',
    'Mute',
    'Unmute',
    'ToggleMute',
    'SetAudioStreamIndex',
    'SetSubtitleStreamIndex',
    'SetRepeatMode',
    'SetShuffleQueue',
    'GoHome',
    'GoToSearch',
    'SendString',
    'VolumeUp',
    'VolumeDown',
  ];

  static const List<String> _navigationRemoteCommands = [
    'MoveUp',
    'MoveDown',
    'MoveLeft',
    'MoveRight',
    'Select',
    'Back',
  ];

  List<String> get _supportedRemoteCommands => [
    ..._baseSupportedRemoteCommands,
    ..._navigationRemoteCommands,
    // Nothing but a desktop has a window to resize, so anywhere else would be
    // offering a button that does nothing.
    if (PlatformDetection.isDesktop) 'ToggleFullscreen',
  ];

  static const double _volumeStep = 10;
  static const Duration _initialLoginSyncWait = Duration(seconds: 3);

  final AuthenticationStore _authStore;
  final AuthenticationPreferences _authPrefs;
  final CredentialStore _credentialStore;
  final MediaServerClientFactory _clientFactory;
  final SocketHandler _socketHandler;
  final ServerRepository _serverRepository;
  final UserRepository _userRepository;
  final PluginSyncService _pluginSyncService;
  final _logger = Logger();

  String? _activeServerId;
  String? _activeUserId;
  SessionState _state = SessionState.ready;
  StreamSubscription<ServerWebSocketMessage>? _remoteCommandSubscription;
  RemoteSearchSession? _remoteSearch;
  StreamSubscription<ServerWebSocketMessage>? _pluginEventSubscription;
  StreamSubscription<void>? _socketConnectionSubscription;
  double _lastUnmutedVolume = 100;
  Future<void> _remoteVolumeFlight = Future.value();
  int _remoteVolumeGeneration = 0;
  bool _hasCheckedWriteAccess = false;

  static const Duration _socketIdleGrace = Duration(seconds: 60);
  Timer? _socketIdleTimer;
  bool _socketSuspended = false;

  final _stateController = StreamController<SessionState>.broadcast();

  SessionRepository(
    this._authStore,
    this._authPrefs,
    this._credentialStore,
    this._clientFactory,
    this._socketHandler,
    this._serverRepository,
    this._userRepository,
    this._pluginSyncService, {
    GoRouter? router,
  }) : _router = router ?? appRouter {
    // Sipflix fork: every server Dio client funnels a 401 through here
    // instead of each call site inventing its own retry/sign-out handling —
    // see [handleUnauthorized] and [UnauthorizedInterceptor]. R5/R6 bug B2.
    MediaServerClient.onUnauthorized = handleUnauthorized;
  }

  final GoRouter _router;

  String get _remoteRoutePath =>
      _router.routerDelegate.currentConfiguration.isEmpty
      ? _router.routeInformationProvider.value.uri.path
      : _router.state.uri.path;

  String? get activeServerId => _activeServerId;
  String? get activeUserId => _activeUserId;

  // save or clear the auto login target based on the chosen behavior.
  Future<void> applyAutoLoginForBehavior(UserSelectBehavior behavior) async {
    if (behavior == UserSelectBehavior.currentUser) {
      final serverId = _activeServerId;
      final userId = _activeUserId;
      if (serverId != null && userId != null) {
        await _authPrefs.setAutoLogin(serverId, userId);
      }
    } else {
      await _authPrefs.clearAutoLogin();
    }
  }

  // true when the person using the app right now is the saved auto login user.
  bool get activeUserIsAutoLoginTarget =>
      _activeUserId != null &&
      _activeServerId != null &&
      _authPrefs.savedAutoLoginUserId == _activeUserId &&
      _authPrefs.savedAutoLoginServerId == _activeServerId;

  // the name of the saved auto-login user or null if none.
  String? autoLoginTargetDisplayName() {
    final serverId = _authPrefs.savedAutoLoginServerId;
    final userId = _authPrefs.savedAutoLoginUserId;
    if (serverId.isEmpty || userId.isEmpty) return null;
    return _authStore.getUser(serverId, userId)?.name;
  }

  SessionState get state => _state;
  Stream<SessionState> get stateStream => _stateController.stream;

  bool get hasCheckedWriteAccess => _hasCheckedWriteAccess;
  set hasCheckedWriteAccess(bool value) => _hasCheckedWriteAccess = value;

  Future<bool> restoreSession() async {
    SipflixPerfTrace.mark('session restore start');
    _setState(SessionState.restoring);

    final behavior = _authPrefs.loginBehavior;
    String serverId;
    String userId;

    switch (behavior) {
      case UserSelectBehavior.disabled:
        _setState(SessionState.ready);
        return false;
      case UserSelectBehavior.lastUser:
        serverId = _authPrefs.savedLastServerId;
        userId = _authPrefs.savedLastUserId;
      case UserSelectBehavior.currentUser:
        serverId = _authPrefs.savedAutoLoginServerId;
        userId = _authPrefs.savedAutoLoginUserId;
    }

    if (serverId.isEmpty || userId.isEmpty) {
      _setState(SessionState.ready);
      return false;
    }

    try {
      return await switchCurrentSession(
        serverId: serverId,
        userId: userId,
        validateToken: true,
      );
    } catch (error) {
      // Secure storage refuses on a machine whose keychain the app cannot
      // reach, and an escape from here leaves the session mid switch forever,
      // which strands the startup screen waiting to become ready.
      _logger.w('Restoring the last session failed: $error');
      _setState(SessionState.ready);
      return false;
    }
  }

  Future<bool> switchCurrentSession({
    required String serverId,
    required String userId,
    String? username,
    String? password,
    bool validateToken = false,
  }) async {
    _setState(SessionState.switching);
    // Even the same account can have a fresh token or route. Its existing
    // stream must report stop with the old client before either is changed.
    await _stopPlaybackForSessionChange();
    _remoteVolumeGeneration++;
    _remoteNavigationGeneration++;
    _remoteSearch?.close();
    _pluginSyncService.resetState();
    if (GetIt.instance.isRegistered<AchievementsService>()) {
      GetIt.instance<AchievementsService>().reset();
    }
    if (GetIt.instance.isRegistered<ServerMessagesService>()) {
      GetIt.instance<ServerMessagesService>().clear();
    }

    final server = _serverRepository.getServer(serverId);
    if (server == null) {
      _logger.w('Server $serverId not found in stored servers');
      _setState(SessionState.ready);
      return false;
    }

    final users = _authStore.getUsers(serverId);
    final userIndex = users.indexWhere((u) => u.id == userId);
    if (userIndex < 0) {
      _logger.w('User $userId not found for server $serverId');
      _setState(SessionState.ready);
      return false;
    }
    final token = await _credentialStore.getToken(serverId);
    final storedUser = users[userIndex];
    final accessToken = storedUser.accessToken.isNotEmpty
        ? storedUser.accessToken
        : token;

    if (accessToken == null || accessToken.isEmpty) {
      _logger.w(
        'No access token available for user $userId on server $serverId',
      );
      _setState(SessionState.ready);
      return false;
    }

    // An address that never answers would hold startup for the whole probe,
    // so the saved one is used past a short wait. The probe carries on and
    // saves a better one for next time.
    final address = await _bestPlexAddress(server)
        .timeout(const Duration(seconds: 2), onTimeout: () => server.address);
    final client = _clientFactory.getClient(
      serverId: serverId,
      serverType: server.serverType,
      baseUrl: address,
    );
    // A client kept from an earlier session still has the old address.
    if (address != server.address) client.baseUrl = address;

    // The factory returns a cached client unchanged; activation owns retargeting
    // only after the previous playback has stopped above.
    client.baseUrl = server.address;
    client.accessToken = accessToken;
    client.userId = userId;

    // A stored token can be long dead, and everything past this point fires
    // authenticated requests in parallel. One rejected probe here keeps a dead
    // token to a single 401 instead of a burst that trips fail2ban jails.
    ServerUser? validatedUser;
    var user = storedUser;
    if (validateToken) {
      // Sipflix fork: while the stored token is being validated, the central
      // 401 hook stands aside so this block alone decides what a rejection
      // means (no double sign-out / double redirect).
      _validatingTokenServerId = serverId;
      try {
        final validateClock = Stopwatch()..start();
        validatedUser = await client.usersApi.getCurrentUser();
        SipflixPerfTrace.mark(
          'session token validated in ${validateClock.elapsedMilliseconds}ms',
        );
      } on DioException catch (e) {
        if (e.response?.statusCode == 401) {
          // Sipflix fork: a Sipflix box with stored credentials re-signs in
          // silently, and if that fails asks every Sipflix server where the
          // account went (an admin move 401s the old token) instead of
          // dropping the customer at a login page.
          final vaultCredentials = await SipflixCredentialVault().read(serverId: serverId);
          if (vaultCredentials != null &&
              SipflixServers.isSipflixServerRecord(server) &&
              await _trySilentReauth(
                client,
                serverId,
                vaultCredentials,
                expectedUserId: userId,
              )) {
            user = _authStore.getUser(serverId, userId) ?? user;
            try {
              validatedUser = await client.usersApi.getCurrentUser();
            } catch (_) {}
          } else {
            _logger.w('Stored access token was rejected. Logging out.');
            // Point the teardown at this session so it removes the right
            // stored credentials.
            _activeServerId = serverId;
            _activeUserId = userId;
            // Sipflix fork (2400062): a refused token is not a request to
            // remove the account. Keep it on the picker, drop the token.
            await destroyCurrentSession(
              tokenKnownInvalid: true,
              forgetAccount: false,
            );
            if (vaultCredentials != null &&
                SipflixServers.isSipflixServerRecord(server)) {
              appRouter.go(
                '${Destinations.qrLogin}?serverId=$serverId&reprobe=1',
              );
            } else {
              appRouter.go(
                '${Destinations.login}?serverId=$serverId&username=${Uri.encodeComponent(user.name)}',
              );
            }
            return false;
          }
        }
        // Anything else is the server being unreachable, and startup still
        // has to reach the offline experience.
      } catch (_) {
      } finally {
        _validatingTokenServerId = null;
      }
    }

    setActiveServerClient(client);
    resetUserScopedSingletons();
    // Sipflix fork: boxes ship with our own defaults, so 2.7.0's first-run
    // setup wizard is marked done before the router can redirect to it. A
    // deliberate re-run from Settings still works.
    if (GetIt.instance.isRegistered<SetupWizardGate>()) {
      try {
        await GetIt.instance<SetupWizardGate>().markComplete(client);
      } catch (_) {}
    }
    setActiveStreamResolver(client);
    _cancelSocketIdleTimer();
    // A headless boot has no UI to serve, and car browse, playback, and
    // progress reporting all go over REST, so skip the socket there and let
    // onAppResumed connect it if the user opens the app later.
    _socketSuspended = _isHeadlessAndroidBoot();
    if (!_socketSuspended) {
      _socketHandler.connectTo(client);
    }
    _bindRemoteCommandHandling();
    _bindCapabilityReporting(client);
    _bindPluginEventHandling(client);
    userDataSync.bindTo(_socketHandler.events, userId: userId);
    _refreshCarBrowseTree(signedIn: true);

    _activeServerId = serverId;
    _activeUserId = userId;
    if (SipflixServers.isSipflixServerRecord(server)) {
      final vault = SipflixCredentialVault();
      await vault.read(serverId: serverId); // Bind a legacy single-account install.
      await vault.activate(serverId);
    }

    _userRepository.setCurrentUser(user);
    await _authPrefs.setLastServerId(serverId);
    await _authPrefs.setLastUserId(userId);

    final shouldPrioritizeInitialSync = !_pluginSyncService
        .isSyncInitializedForServer(client, serverId: serverId);
    final Future<void> postLoginSyncFuture = _postLoginSync(
      client,
      user,
      serverId,
      username,
      password,
      preFetchedServerUser: validatedUser,
    ).catchError((_) {});

    if (shouldPrioritizeInitialSync) {
      // Give first-login server sync a short head start so Home can build
      // from synced preferences, without blocking startup indefinitely.
      SipflixPerfTrace.mark('session waiting on first-login plugin sync');
      await Future.any<void>([
        postLoginSyncFuture,
        Future<void>.delayed(_initialLoginSyncWait),
      ]);
    } else {
      unawaited(postLoginSyncFuture);
    }

    SipflixPerfTrace.mark('session ready');
    _setState(SessionState.ready);

    return true;
  }

  /// The best address a Plex server answers at right now, saved when it
  /// changed. Without an answer the saved one stays.
  Future<String> _bestPlexAddress(Server server) async {
    if (server.candidateAddresses.length < 2 ||
        !GetIt.instance.isRegistered<PlexTvService>()) {
      return server.address;
    }
    final best = await GetIt.instance<PlexTvService>().findReachableUri(
      server.candidateAddresses,
      server.id,
    );
    if (best == null || best == server.address) return server.address;
    await _serverRepository.saveServer(server.copyWith(address: best));
    return best;
  }

  Future<void> _postLoginSync(
    MediaServerClient client,
    PrivateUser user,
    String serverId,
    String? username,
    String? password, {
    ServerUser? preFetchedServerUser,
  }) async {
    await _reportRemoteCapabilities(client);

    // A server is signed in now, so crash reports from earlier runs can go.
    try {
      unawaited(GetIt.instance<CrashReportService>().flushPending());
    } catch (_) {}

    try {
      final serverUser =
          preFetchedServerUser ?? await client.usersApi.getCurrentUser();
      final isAdmin = serverUser.policy?.isAdministrator ?? false;
      final canDownload = serverUser.policy?.enableContentDownloading ?? false;
      final canManageSubtitles =
          serverUser.policy?.canFetchRemoteSubtitles ?? false;
      final canManageCollections =
          serverUser.policy?.enableCollectionManagement ?? false;
      final canManageLiveTv =
          serverUser.policy?.enableLiveTvManagement ?? false;

      if (isAdmin != user.isAdministrator ||
          canDownload != user.canDownload ||
          canManageSubtitles != user.canManageSubtitles ||
          canManageCollections != user.canManageCollections ||
          canManageLiveTv != user.canManageLiveTv) {
        final updatedUser = user.copyWith(
          isAdministrator: isAdmin,
          canDownload: canDownload,
          canManageSubtitles: canManageSubtitles,
          canManageCollections: canManageCollections,
          canManageLiveTv: canManageLiveTv,
        );
        await _authStore.putUser(updatedUser);
        _userRepository.setCurrentUser(updatedUser);
      }

      // init language prefs if not already set
      if (serverUser.configuration != null) {
        GetIt.instance<UserPreferences>().initLanguagePrefs(
          serverUser.configuration!,
        );
      }
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        // handleUnauthorized (wired as MediaServerClient.onUnauthorized) has
        // already run for this request before it could reach here — tried a
        // silent re-auth with the box's stored credentials and, on failure,
        // torn the session down and routed to sign-in/QR-reprobe. Nothing
        // left to do but stop this sync; repeating that here would double
        // the sign-out/navigation.
        _logger.w('Access token expired or unauthorized during post-login sync.');
        return;
      }
    } catch (_) {}

    // The settings entry and the friends button stay hidden until this
    // answers. It doesn't wait for the settings sync, which on a first
    // connection can take long enough to leave them hidden on the home screen.
    if (GetIt.instance.isRegistered<AchievementsService>()) {
      final achievements = GetIt.instance<AchievementsService>();
      unawaited(
        achievements.refreshAvailability(client).then((available) {
          if (available) achievements.startPolling(client);
        }),
      );
    }

    // Plugin sync, push enrollment and Seerr all need the Moonbase plugin,
    // which only runs on Jellyfin and Emby.
    if (client.serverType == ServerType.plex) return;

    await _pluginSyncService.syncOnLogin(client, serverId: serverId);

    // Register the FCM token now that a session exists, and push the current
    // notification prefs so defaults reach the plugin. Startup registration
    // bails before login, so this is where closed-app push actually enrolls.
    if (PlatformDetection.isMobile) {
      try {
        if (GetIt.instance.isRegistered<PushMessagingService>()) {
          await GetIt.instance<PushMessagingService>()
              .registerWithCurrentToken();
        }
        await _pluginSyncService.pushNotificationPrefs(client);
      } catch (_) {}
    }

    final seerrCameUp = await _pluginSyncService.configureSeerr(
      client,
      username: username ?? user.name,
      password: password,
    );
    if (seerrCameUp) {
      homeRefreshBus.requestNowOrAfterNavigation(newSectionsOnly: true);
    }
  }

  /// Called when the app moves to the background. After a grace period this
  /// drops the server websocket, taking the keepalive and reconnect timers
  /// with it, unless something still needs the socket.
  void onAppBackgrounded() {
    _socketIdleTimer?.cancel();
    _socketIdleTimer = Timer(_socketIdleGrace, _evaluateSocketIdle);
  }

  /// Called when the app returns to the foreground. Reconnects the websocket
  /// if it was dropped while backgrounded.
  void onAppResumed() {
    _cancelSocketIdleTimer();
    if (!_socketSuspended) {
      // A socket that dropped while the app sat idle is waiting out its
      // backoff, and the user is here now, so do not make them wait for it.
      _socketHandler.retryNow();
      return;
    }
    _socketSuspended = false;
    final serverId = _activeServerId;
    if (serverId == null) return;
    final client = _clientFactory.getClientIfExists(serverId);
    if (client != null) {
      _socketHandler.connectTo(client);
    }
  }

  /// Called when the device regains a network, so a socket part way through
  /// its backoff reconnects now rather than at the end of the wait.
  void onNetworkRegained() {
    if (_socketSuspended) return;
    _socketHandler.retryNow();
  }

  void _evaluateSocketIdle() {
    if (_shouldKeepSocketAlive()) {
      // Check again later so the socket still drops once playback or casting
      // ends while the app stays backgrounded.
      _socketIdleTimer = Timer(_socketIdleGrace, _evaluateSocketIdle);
      return;
    }
    _socketIdleTimer = null;
    _socketHandler.disconnect();
    _socketSuspended = true;
  }

  void _cancelSocketIdleTimer() {
    _socketIdleTimer?.cancel();
    _socketIdleTimer = null;
  }

  /// True when this engine was booted without a UI, which on Android happens
  /// when Android Auto or media resumption binds the media browser service.
  /// Such an engine never receives an activity lifecycle event, so its state
  /// stays null or detached. Treat inactive as having a UI to avoid false
  /// positives.
  bool _isHeadlessAndroidBoot() {
    if (!PlatformDetection.isAndroid) return false;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    return lifecycle == null || lifecycle == AppLifecycleState.detached;
  }

  /// Background audio still needs the socket for remote control and SyncPlay,
  /// and a joined group or a live cast session needs it too.
  bool _shouldKeepSocketAlive() {
    final getIt = GetIt.instance;
    if (getIt.isRegistered<PlaybackManager>() &&
        getIt<PlaybackManager>().state.isPlaying) {
      return true;
    }
    if (getIt.isRegistered<SyncPlayManager>() &&
        getIt<SyncPlayManager>().state.groupId != null) {
      return true;
    }
    if (getIt.isRegistered<CastService>() &&
        getIt<CastService>().activeKindNotifier.value != null) {
      return true;
    }
    return false;
  }

  /// [tokenKnownInvalid] is set when the server has already rejected the
  /// token. The push unregister and the logout both authenticate with it, so
  /// sending them would only add 401s to the burst that got us here.
  // Music left playing in the background belongs to the user being left, and
  // the sign-in screen has no mini player to stop it. Running before the token
  // changes reports the stop for that user.
  Future<void> _stopPlaybackForSessionChange() async {
    if (!GetIt.instance.isRegistered<PlaybackManager>()) return;
    try {
      await GetIt.instance<PlaybackManager>().stop(userInitiated: false);
    } catch (_) {}
  }

  ///
  /// [forgetAccount] removes the stored user from this device. Only an
  /// explicit Sign Out may do that. Sipflix fork (1.3.0 build 2400062): a
  /// teardown the user did not ask for (a 401, a token the server refused)
  /// passes false, which keeps the account on the "Who's watching" picker and
  /// the last server remembered, and only drops the refused token. Before,
  /// a 401 behind a refused Silo playback emptied Silo's stored users, and
  /// Back from the sign-in screen then fell through to "Saved Servers".
  ///
  /// [onlyIfActive], when given, is the server the caller meant to end. If
  /// another session became active while this one waited for playback to
  /// stop (a Switch User racing a stale 401), nothing is torn down.
  Future<void> destroyCurrentSession({
    bool tokenKnownInvalid = false,
    bool forgetAccount = true,
    String? onlyIfActive,
  }) async {
    await _stopPlaybackForSessionChange();
    if (onlyIfActive != null && _activeServerId != onlyIfActive) {
      _logger.w(
        'Skipping teardown of $onlyIfActive: the active session is now '
        '$_activeServerId.',
      );
      return;
    }
    _remoteVolumeGeneration++;
    _remoteNavigationGeneration++;
    _remoteSearch?.close();
    final serverId = _activeServerId;
    final userId = _activeUserId;

    _cancelSocketIdleTimer();
    _socketSuspended = false;

    // Drop this device's push registration while the session/token is still
    // live, otherwise the plugin keeps sending closed-app pushes after logout.
    if (PlatformDetection.isMobile && !tokenKnownInvalid) {
      try {
        if (GetIt.instance.isRegistered<PushMessagingService>()) {
          await GetIt.instance<PushMessagingService>().unregister();
        }
      } catch (_) {}
    }

    _pluginSyncService.resetState();
    if (GetIt.instance.isRegistered<AchievementsService>()) {
      GetIt.instance<AchievementsService>().reset();
    }
    if (GetIt.instance.isRegistered<ServerMessagesService>()) {
      GetIt.instance<ServerMessagesService>().clear();
    }

    if (serverId != null && !tokenKnownInvalid) {
      try {
        final client = _clientFactory.getClientIfExists(serverId);
        await client?.authApi.logout();
      } catch (_) {}
    }

    _remoteCommandSubscription?.cancel();
    _remoteCommandSubscription = null;
    _pluginEventSubscription?.cancel();
    _pluginEventSubscription = null;
    _socketConnectionSubscription?.cancel();
    _socketConnectionSubscription = null;
    userDataSync.reset();
    _socketHandler.disconnect();

    if (serverId != null) {
      await _credentialStore.deleteToken(serverId);
      if (userId != null) {
        if (forgetAccount) {
          await _authStore.removeUser(serverId, userId);
        } else {
          await _dropStoredToken(serverId, userId);
        }
      }
      _clientFactory.removeClient(serverId);
      resetActiveStreamResolver();
      clearAutoDownloadForSignOut();
    }

    // Kept on an involuntary teardown so startup and Back land on this
    // server's user picker instead of the generic "Saved Servers" list.
    if (forgetAccount || serverId == null) {
      await _authPrefs.setLastServerId('');
    } else {
      await _authPrefs.setLastServerId(serverId);
    }
    await _authPrefs.setLastUserId('');
    if (_authPrefs.loginBehavior != UserSelectBehavior.currentUser) {
      await _authPrefs.clearAutoLogin();
    }

    _activeServerId = null;
    _activeUserId = null;
    _hasCheckedWriteAccess = false;
    _userRepository.setCurrentUser(null);
    _refreshCarBrowseTree(signedIn: false);
    _setState(SessionState.ready);
  }

  /// Keeps [userId] on [serverId] in the auth store but blanks the token the
  /// server refused, so the account stays on the picker and signs in again
  /// with its password (or the box's stored credentials) instead of vanishing.
  Future<void> _dropStoredToken(String serverId, String userId) async {
    try {
      final stored = _authStore.getUser(serverId, userId);
      if (stored == null || stored.accessToken.isEmpty) return;
      await _authStore.putUser(stored.copyWith(accessToken: ''));
    } catch (error) {
      _logger.w('Could not clear the refused token for $userId: $error');
    }
  }

  /// Checks whether the server still accepts [client]'s token, outside the
  /// client's own interceptors (a 401 here must not re-enter
  /// [handleUnauthorized], whose pending recovery it would otherwise wait on).
  /// True: accepted. False: the server answered 401. Null: no usable answer.
  @visibleForTesting
  Future<bool?> Function(MediaServerClient client) tokenCheck =
      _defaultTokenCheck;

  /// Marks [serverId]/[userId] as the active session without the client and
  /// socket bring-up of [switchCurrentSession], for a test of the teardown.
  @visibleForTesting
  void debugSetActiveSession(String serverId, String userId) {
    _activeServerId = serverId;
    _activeUserId = userId;
  }

  static Future<bool?> _defaultTokenCheck(MediaServerClient client) async {
    final token = client.accessToken;
    final userId = client.userId;
    if (token == null || token.isEmpty || userId == null || userId.isEmpty) {
      return false;
    }
    final isEmby = client.serverType == ServerType.emby;
    final dio = Dio(
      BaseOptions(
        baseUrl: client.baseUrl,
        connectTimeout: const Duration(seconds: 6),
        receiveTimeout: const Duration(seconds: 6),
        validateStatus: (_) => true,
        headers: {
          'Authorization': buildServerAuthorizationHeader(
            scheme: isEmby ? 'Emby' : 'MediaBrowser',
            deviceInfo: client.deviceInfo,
            accessToken: token,
          ),
          if (isEmby) 'X-Emby-Token': token,
        },
      ),
    );
    try {
      final response = await dio.get<dynamic>('/Users/$userId');
      final status = response.statusCode ?? 0;
      if (status >= 200 && status < 300) return true;
      if (status == 401) return false;
      return null;
    } catch (_) {
      return null;
    } finally {
      dio.close(force: true);
    }
  }

  /// When [tokenCheck] last confirmed a server still accepts its token, so a
  /// burst of stray 401s (a progress ping every 5 s) costs one check, not one
  /// each.
  final Map<String, ({String token, DateTime at})> _tokenConfirmedAt = {};
  static const _tokenConfirmTtl = Duration(seconds: 30);

  Future<bool?> _confirmToken(MediaServerClient client, String serverId) async {
    final token = client.accessToken ?? '';
    final last = _tokenConfirmedAt[serverId];
    if (last != null &&
        last.token == token &&
        DateTime.now().difference(last.at) < _tokenConfirmTtl) {
      return true;
    }
    final accepted = await tokenCheck(client);
    if (accepted == true) {
      _tokenConfirmedAt[serverId] = (token: token, at: DateTime.now());
    } else {
      _tokenConfirmedAt.remove(serverId);
    }
    return accepted;
  }

  static const _signedOutMessage =
      "You've been signed out. Please sign in again.";

  /// Server ids currently running [handleUnauthorized], so the sign-out it
  /// triggers (which itself issues a `logout` call that can also 401) never
  /// re-enters this for the same server.
  final Set<String> _unauthorizedRecoveryInFlight = {};

  /// Set while [switchCurrentSession] validates a stored token, so the
  /// central 401 hook leaves that rejection to the validation block.
  String? _validatingTokenServerId;

  /// Wired as [MediaServerClient.onUnauthorized]: the one place a 401 from
  /// any server client is handled, instead of each call site inventing its
  /// own retry/sign-out (which is how a raw `DioException` reached the
  /// viewer verbatim — Sipflix swarm R5/R6 bug B2). Tries one silent
  /// re-auth with the box's stored credentials when the 401 belongs to the
  /// currently active session; otherwise tears the session down and sends
  /// the viewer to a plain sign-in screen.
  Future<bool> handleUnauthorized(MediaServerClient client) async {
    final serverId = _activeServerId;
    if (serverId == null || !_isActiveServerClient(client, serverId)) {
      // A 401 from a client that isn't the active session's (a background
      // probe, or a session already switched away from under this request)
      // has no screen to route to and nothing of this session left to
      // recover — let it surface to its own caller unchanged.
      return false;
    }
    if (_validatingTokenServerId != null) {
      // Startup token validation (switchCurrentSession) owns this 401.
      return false;
    }
    if (!_unauthorizedRecoveryInFlight.add(serverId)) {
      return false;
    }
    try {
      // Sipflix fork (2400062): one 401 is not proof the session is dead. An
      // endpoint can refuse a request the token is fine for, and a request
      // sent before a session switch can come back after it. Ask the server
      // about the token itself before ending anything; only a 401 to that
      // signs the viewer out. No answer at all keeps the session too.
      final accepted = await _confirmToken(client, serverId);
      if (_activeServerId != serverId ||
          !_isActiveServerClient(client, serverId)) {
        return false;
      }
      if (accepted != false) {
        _logger.w(
          'A request to $serverId got 401 but the token is '
          '${accepted == true ? 'still accepted' : 'unverifiable'}; '
          'keeping the session.',
        );
        return false;
      }

      final vaultCredentials = await SipflixCredentialVault().read(serverId: serverId);
      final server = _serverRepository.getServer(serverId);

      if (vaultCredentials != null &&
          server != null &&
          SipflixServers.isSipflixServerRecord(server) &&
          await _trySilentReauth(client, serverId, vaultCredentials,
            expectedUserId: _activeUserId)) {
        return true;
      }

      if (_activeServerId != serverId || !_isActiveServerClient(client, serverId)) return false;
      await _signOutAfterUnauthorized(
        serverId,
        hadStoredCredentials: vaultCredentials != null,
      );
      return false;
    } finally {
      _unauthorizedRecoveryInFlight.remove(serverId);
    }
  }

  /// Sipflix fork: one `AuthenticateByName` with the box's stored
  /// credentials, adopting the new token on [client] and in the auth store.
  /// When [expectedUserId] is given, a token for a different user is refused.
  Future<bool> _trySilentReauth(
    MediaServerClient client,
    String serverId,
    ({String username, String password}) credentials, {
    String? expectedUserId,
  }) async {
    final activeServerAtEntry = _activeServerId;
    final activeUserAtEntry = _activeUserId;
    try {
      final result = await client.authApi.authenticateByName(
        credentials.username,
        credentials.password,
      );
      if (_activeServerId != activeServerAtEntry || _activeUserId != activeUserAtEntry) return false;
      final accessToken = result['AccessToken'] as String?;
      final userJson = result['User'] as Map<String, dynamic>?;
      final userId =
          userJson?['Id']?.toString() ?? result['UserId']?.toString();
      if (accessToken == null || userId == null) return false;
      if (expectedUserId != null && userId != expectedUserId) return false;
      client.accessToken = accessToken;
      client.userId = userId;
      final existingUser = _authStore.getUser(serverId, userId);
      if (existingUser != null) {
        await _authStore.putUser(
          existingUser.copyWith(accessToken: accessToken),
        );
      }
      if (_activeServerId == serverId) _activeUserId = userId;
      _logger.i('Silently re-authenticated $serverId after a 401.');
      return true;
    } catch (error) {
      _logger.w('Silent re-auth after a 401 failed for $serverId: $error');
      return false;
    }
  }

  bool _isActiveServerClient(MediaServerClient client, String serverId) {
    final existing = _clientFactory.getClientIfExists(serverId);
    if (existing == null) return false;
    return normalizeServerBaseUrl(existing.baseUrl) ==
        normalizeServerBaseUrl(client.baseUrl);
  }

  Future<void> _signOutAfterUnauthorized(
    String serverId, {
    required bool hadStoredCredentials,
  }) async {
    // The token is already rejected; logout/push-unregister would only add
    // more 401s (and could re-enter this hook). The account stays stored:
    // nobody asked to remove it.
    await destroyCurrentSession(
      tokenKnownInvalid: true,
      forgetAccount: false,
      onlyIfActive: serverId,
    );
    if (_activeServerId != null) return; // Another session took over.
    if (hadStoredCredentials) {
      // Sipflix: the same recovery path a server-side account move already
      // uses (SipflixSignIn.probe) — ask every saved server where this
      // account went, instead of assuming it's still this one.
      appRouter.go('${Destinations.qrLogin}?serverId=$serverId&reprobe=1');
      return;
    }
    appRouter.go(
      '${Destinations.login}?serverId=$serverId&message='
      '${Uri.encodeComponent(_signedOutMessage)}',
    );
  }

  // Keep car clients (Android Auto / CarPlay) in sync with sign-in changes:
  // drop cached browse data and make the car re-query its root. On sign-out
  // the persisted resumption queue is cleared too.
  void _refreshCarBrowseTree({required bool signedIn}) {
    try {
      GetIt.instance<HeadlessSessionBootstrap>().invalidate();
      GetIt.instance<MediaBrowseService>().clearCache();
      if (signedIn) {
        WatchNextService().schedulePeriodicRefresh();
        unawaited(TvChannelsService().publish());
      } else {
        unawaited(GetIt.instance<LastPlaybackSessionStore>().clear());
        WatchNextService().clear();
        WatchNextService().cancelPeriodicRefresh();
        TvChannelsService().clear();
        TopShelfService().clear();
      }
      if (GetIt.instance.isRegistered<MoonfinAudioHandler>()) {
        GetIt.instance<MoonfinAudioHandler>().notifyChildrenChanged();
      }
      if (GetIt.instance.isRegistered<CarPlayService>()) {
        GetIt.instance<CarPlayService>().notifySignInChanged(signedIn: signedIn);
      }
    } catch (_) {}
  }

  void _setState(SessionState state) {
    _state = state;
    _stateController.add(state);
  }

  void _bindRemoteCommandHandling() {
    _remoteCommandSubscription?.cancel();
    _remoteCommandSubscription = _socketHandler.events.listen(
      (event) => unawaited(
        _handleRemoteCommand(event).catchError((Object error) {
          _logger.w('Remote command failed: ${error.runtimeType}');
        }),
      ),
    );
  }

  /// A server that restarts forgets every session it held, and the one it
  /// builds for the next request carries no capabilities, which is what makes
  /// it refuse remote control. Saying them again on each connect is what puts
  /// the session back in a controllable state.
  void _bindCapabilityReporting(MediaServerClient client) {
    _socketConnectionSubscription?.cancel();
    _socketConnectionSubscription = _socketHandler.connections.listen(
      (_) => unawaited(_reportRemoteCapabilities(client)),
    );
  }

  // Plugin events pushed over the session websocket (Emby transport) get
  // forwarded to the same dispatch the SSE stream uses.
  void _bindPluginEventHandling(MediaServerClient client) {
    _pluginEventSubscription?.cancel();
    _pluginEventSubscription = _socketHandler.events.listen((event) {
      if (event is! ServerEventMessage || event.type != 'MoonfinEvent') {
        return;
      }
      try {
        unawaited(
          _pluginSyncService
              .handleServerEvent(client, event.data)
              .catchError((_) {}),
        );
      } catch (_) {}
    });
  }

  Future<void> _reportRemoteCapabilities(MediaServerClient client) async {
    try {
      await client.sessionApi.reportCapabilities({
        'PlayableMediaTypes': const ['Audio', 'Video'],
        'SupportsMediaControl': true,
        'SupportedCommands': _supportedRemoteCommands,
      });
    } catch (_) {}
  }

  Future<void> _handleRemoteCommand(ServerWebSocketMessage event) async {
    switch (event) {
      case PlayMessage():
        await _handlePlayMessage(event);
      case PlaystateMessage():
        await _handlePlaystateMessage(event);
      case GeneralCommandMessage():
        if (const {
          'setvolume',
          'volumeup',
          'volumedown',
          'mute',
          'unmute',
          'togglemute',
        }.contains(event.name.toLowerCase())) {
          final generation = _remoteVolumeGeneration;
          final result = _remoteVolumeFlight.then((_) async {
            if (generation == _remoteVolumeGeneration) {
              await _handleGeneralCommandMessage(event);
            }
          });
          // A failed setter shouldn't block the next adjustment.
          _remoteVolumeFlight = result.catchError((_) {});
          await result;
        } else {
          await _handleGeneralCommandMessage(event);
        }
      default:
        break;
    }
  }

  /// Lets a test drive a command straight in, so every name a control surface
  /// sends can be checked against what the receiver does with it.
  @visibleForTesting
  Future<void> handleRemoteCommandForTest(ServerWebSocketMessage event) =>
      _handleRemoteCommand(event);

  int? _parseIntArg(Map<String, String> args, String key) {
    final value = args[key];
    if (value == null) {
      return null;
    }
    return int.tryParse(value);
  }

  Future<void> _setLocalVolume(PlaybackManager manager, double volume) async {
    final clamped = volume.clamp(0, 100).toDouble();
    final backend = manager.backend;
    if (backend == null) return;
    if (PlatformDetection.isMobile) {
      // Mobile playback keeps player gain at full and adjusts system volume.
      await VolumeController.instance.setVolume(clamped / 100);
      final actual = await VolumeController.instance.getVolume();
      manager.reportVolumeState(
        volume: actual * 100,
        isMuted: actual <= 0,
        reportImmediately: true,
      );
    } else {
      await backend.setVolume(clamped);
      manager.reportVolumeState(
        volume: clamped,
        isMuted: clamped <= 0,
        reportImmediately: true,
      );
    }
    if (manager.volume > 0) _lastUnmutedVolume = manager.volume;
  }

  Future<void> _setRemoteMuted(PlaybackManager manager, bool muted) async {
    final current = await _currentVolume(manager);
    if (muted && current > 0) {
      _lastUnmutedVolume = current;
      await _setLocalVolume(manager, 0);
    } else if (!muted && current <= 0) {
      await _setLocalVolume(manager, _lastUnmutedVolume);
    }
  }

  Future<double> _currentVolume(PlaybackManager manager) async =>
      PlatformDetection.isMobile && manager.backend != null
      ? await VolumeController.instance.getVolume() * 100
      : manager.volume;

  void _wakeRemoteScreen() {
    if (!GetIt.instance.isRegistered<ScreensaverController>()) return;
    final screensaver = GetIt.instance<ScreensaverController>();
    screensaver.dismissIfVisible();
    screensaver.notifyInteraction();
  }

  final _remoteKeys = GamepadKeySynthesizer.remote();
  int _remoteNavigationGeneration = 0;

  Future<void> _navigateRemote(String command, GamepadNavKey key) async {
    final backend = GetIt.instance<PlaybackManager>().backend;
    if (backend is NativeApplePlayerBackend && backend.isPlayerPresented) {
      // Native playback owns its input, including any menu above the player.
      await backend.sendRemoteNavigation(command);
      return;
    }
    final handled = _remoteKeys.tap(key);
    if (!handled && key == GamepadNavKey.select) {
      // Cupertino's default shortcuts don't map the TV Select key.
      final context = FocusManager.instance.primaryFocus?.context;
      if (context != null) Actions.maybeInvoke(context, const ActivateIntent());
    }
    if (!handled && key == GamepadNavKey.back) {
      await _router.routerDelegate.navigatorKey.currentState?.maybePop();
    }
  }

  double? _normalizeVolume(String raw) {
    final parsed = double.tryParse(raw);
    if (parsed == null || !parsed.isFinite) return null;
    // Session commands send a percentage, so 1 means 1%. Only a value between
    // 0 and 1 is read as a fraction.
    if (parsed > 0 && parsed < 1) {
      return (parsed * 100).clamp(0, 100).toDouble();
    }
    return parsed.clamp(0, 100).toDouble();
  }

  Future<void> _setRepeatMode(PlaybackManager manager, String mode) async {
    final target = switch (mode) {
      'repeatall' => RepeatMode.repeatAll,
      'repeatone' => RepeatMode.repeatOne,
      _ => RepeatMode.none,
    };

    var attempts = 0;
    while (manager.state.repeatMode != target && attempts < 3) {
      manager.toggleRepeat();
      attempts++;
    }
  }

  Future<void> _setShuffleMode(PlaybackManager manager, String mode) async {
    final wantsShuffle = mode.toLowerCase() == 'shuffle';
    if (manager.state.isShuffled != wantsShuffle) {
      manager.toggleShuffle();
    }
  }

  Duration? _durationFromTicks(int? ticks) {
    if (ticks == null || ticks <= 0) {
      return null;
    }
    return Duration(microseconds: ticks ~/ 10);
  }

  Future<void> _handlePlayMessage(PlayMessage message) async {
    final serverId = _activeServerId;
    if (serverId == null || message.itemIds.isEmpty) {
      return;
    }

    final client = _clientFactory.getClientIfExists(serverId);
    if (client == null) {
      return;
    }

    final loaded = await Future.wait(
      message.itemIds.map((itemId) async {
        try {
          final itemData = await client.itemsApi.getItem(itemId);
          return AggregatedItem(
            id: itemId,
            serverId: serverId,
            rawData: itemData,
          );
        } catch (_) {
          return null;
        }
      }),
    );
    final items = loaded.whereType<AggregatedItem>().toList(growable: false);

    if (items.isEmpty) {
      return;
    }

    final startIndex = message.startIndex.clamp(0, items.length - 1).toInt();
    final manager = GetIt.instance<PlaybackManager>();
    final command = message.playCommand.toLowerCase();

    switch (command) {
      case 'playnow':
        await _playRemoteItems(manager, items, startIndex, message);
        break;
      case 'playnext':
        for (final item in items.reversed) {
          manager.queueService.insertNext(item);
        }
        break;
      case 'playlast':
      case 'enqueue':
        manager.queueService.addItems(items);
        break;
      default:
        await _playRemoteItems(manager, items, startIndex, message);
        break;
    }
  }

  Future<void> _playRemoteItems(
    PlaybackManager manager,
    List<AggregatedItem> items,
    int startIndex,
    PlayMessage message,
  ) async {
    _remoteNavigationGeneration++;
    _remoteSearch?.close();
    final item = items[startIndex];
    final isLiveTv = _isLiveTvItem(item);
    final allowDirect = isLiveTv
        ? GetIt.instance<UserPreferences>().get(
            UserPreferences.liveTvDirectPlayEnabled,
          )
        : true;

    _ensurePlayerRouteForItem(item);
    await manager.playItems(
      items,
      startIndex: startIndex,
      startPosition:
          _durationFromTicks(message.startPositionTicks) ?? Duration.zero,
      audioStreamIndex: message.audioStreamIndex,
      subtitleStreamIndex: message.subtitleStreamIndex,
      mediaSourceId: message.mediaSourceId,
      enableDirectPlay: allowDirect,
      enableDirectStream: allowDirect,
      enableTranscoding: !isLiveTv || !allowDirect,
    );
  }

  bool _isLiveTvItem(AggregatedItem item) {
    final type = item.type;
    return type == 'TvChannel' ||
        type == 'LiveTvChannel' ||
        type == 'Program' ||
        item.rawData['ChannelId'] != null ||
        item.rawData['TimerId'] != null;
  }

  void _ensurePlayerRouteForItem(AggregatedItem item) {
    final currentPath = appRouter.routerDelegate.currentConfiguration.uri.path;
    if (currentPath == Destinations.videoPlayer ||
        currentPath == Destinations.audioPlayer) {
      return;
    }

    final mediaType = item.rawData['MediaType'] as String?;
    final isAudio =
        item.type == 'Audio' ||
        item.type == 'MusicAlbum' ||
        item.type == 'AudioBook' ||
        mediaType == 'Audio';

    appRouter.push(
      isAudio ? Destinations.audioPlayer : Destinations.videoPlayer,
    );
  }

  Future<void> _handlePlaystateMessage(PlaystateMessage message) async {
    final manager = GetIt.instance<PlaybackManager>();
    switch (message.command.toLowerCase()) {
      case 'pause':
        await manager.pause();
      case 'unpause':
      case 'play':
        await manager.resume();
      case 'stop':
        await manager.stop(userInitiated: false, notifySessionEnded: true);
      case 'seek':
        final seek = _durationFromTicks(message.seekPositionTicks);
        if (seek != null) {
          await manager.seekTo(seek);
        }
      case 'nexttrack':
        await manager.next();
      case 'previoustrack':
        await manager.previous();
      case 'playpause':
        // The backend knows before the state does, so a track still being
        // brought up reads as paused rather than as already playing.
        if (manager.backend?.isPlaying ?? manager.state.isPlaying) {
          await manager.pause();
        } else {
          await manager.resume();
        }
      case 'rewind':
        await _remoteSkip(manager, forward: false);
      case 'fastforward':
        await _remoteSkip(manager, forward: true);
      default:
        break;
    }
  }

  /// Moves playback by the same amount this device's own skip buttons use, so
  /// a jump from a remote lands where a local one would.
  Future<void> _remoteSkip(
    PlaybackManager manager, {
    required bool forward,
  }) async {
    final prefs = GetIt.instance<UserPreferences>();
    final length = Duration(
      milliseconds: prefs.get(
        forward
            ? UserPreferences.skipForwardLength
            : UserPreferences.skipBackLength,
      ),
    );
    final position = manager.state.position;
    final target = forward ? position + length : position - length;
    if (target < Duration.zero) {
      await manager.seekTo(Duration.zero);
      return;
    }
    // A duration of zero means nothing has reported one yet, and clamping to
    // it would send every skip back to the start.
    final duration = manager.state.duration;
    if (duration > Duration.zero && target > duration) {
      await manager.seekTo(duration);
      return;
    }
    await manager.seekTo(target);
  }

  Future<void> _handleGeneralCommandMessage(
    GeneralCommandMessage message,
  ) async {
    final manager = GetIt.instance<PlaybackManager>();
    switch (message.name.toLowerCase()) {
      case 'displaymessage':
        final text = message.arguments['Text'];
        if (text != null && text.trim().isNotEmpty) {
          await _showRemoteMessage(text, message.arguments['Header']);
        }
      case 'setvolume':
        final raw = message.arguments['Volume'];
        if (raw != null) {
          final volume = _normalizeVolume(raw);
          if (volume != null) await _setLocalVolume(manager, volume);
        }
      case 'mute':
        await _setRemoteMuted(manager, true);
      case 'unmute':
        await _setRemoteMuted(manager, false);
      case 'togglemute':
        await _setRemoteMuted(manager, await _currentVolume(manager) > 0);
      case 'volumeup':
        final raised = await _currentVolume(manager) + _volumeStep;
        await _setLocalVolume(manager, raised);
      case 'volumedown':
        final lowered = await _currentVolume(manager) - _volumeStep;
        await _setLocalVolume(manager, lowered);
      case 'togglefullscreen':
        await FullscreenHelper.toggle();
      case 'moveup':
        await _navigateRemote('moveup', GamepadNavKey.up);
      case 'movedown':
        await _navigateRemote('movedown', GamepadNavKey.down);
      case 'moveleft':
        await _navigateRemote('moveleft', GamepadNavKey.left);
      case 'moveright':
        await _navigateRemote('moveright', GamepadNavKey.right);
      case 'select':
        await _navigateRemote('select', GamepadNavKey.select);
      case 'back':
        _remoteNavigationGeneration++;
        // An attached Search ends with its route. Back may only hide a keyboard.
        if (_remoteSearch?.opening == true) _remoteSearch?.close();
        await _navigateRemote('back', GamepadNavKey.back);
      case 'setaudiostreamindex':
        final index = _parseIntArg(message.arguments, 'Index');
        if (index != null) {
          await manager.changeAudioTrack(index);
        }
      case 'setsubtitlestreamindex':
        final index = _parseIntArg(message.arguments, 'Index');
        if (index == null) {
          return;
        }
        if (index < 0) {
          await manager.disableSubtitles();
          return;
        }
        await manager.changeSubtitleTrack(index);
      case 'setrepeatmode':
        final mode = message.arguments['RepeatMode'];
        if (mode != null) {
          await _setRepeatMode(manager, mode.toLowerCase());
        }
      case 'setshufflequeue':
        final mode = message.arguments['ShuffleMode'];
        if (mode != null) {
          await _setShuffleMode(manager, mode);
        }
      case 'gohome':
        _wakeRemoteScreen();
        final generation = ++_remoteNavigationGeneration;
        _remoteSearch?.close();
        CustomTVTextField.closeTopKeyboard();
        _router.routerDelegate.navigatorKey.currentState?.popUntil(
          (route) => route is PageRoute,
        );
        final backend = manager.backend;
        if (OverlaySheetController.hasOpenSheet) {
          await OverlaySheetController.closeAllSheets();
        }
        if (generation != _remoteNavigationGeneration) return;
        await manager.stop(userInitiated: false);
        if (generation != _remoteNavigationGeneration) return;
        if (backend is NativeApplePlayerBackend) await backend.dismissPlayer();
        if (generation != _remoteNavigationGeneration) return;
        _router.go(Destinations.home);
      case 'gotosearch':
        await _openRemoteSearch(
          manager,
          RemoteSearchSession(message.arguments['MoonfinInputId']),
        );
      case 'sendstring':
        final search = _remoteSearch;
        if (search != null &&
            !search.opening &&
            _remoteRoutePath != Destinations.search) {
          search.close();
        }
        if (search != null && search.active) {
          _wakeRemoteScreen();
          search.receive(message.arguments);
        } else if (message.arguments['MoonfinInputId'] == null) {
          // Another controller's text has no Search to land in yet, so it
          // opens one. Edits from a phone whose input session ended stay
          // dropped.
          final opened = RemoteSearchSession(null)
            ..receive(message.arguments);
          await _openRemoteSearch(manager, opened);
        }
      default:
        break;
    }
  }

  /// Opens Search for [search] once dialogs, the TV keyboard and playback are
  /// out of the way. A stopped player or an earlier Search is replaced rather
  /// than kept, so Back skips it. From anywhere else Search is pushed, so Back
  /// returns to where the viewer was.
  Future<void> _openRemoteSearch(
    PlaybackManager manager,
    RemoteSearchSession search,
  ) async {
    _remoteNavigationGeneration++;
    _remoteSearch?.close();
    _remoteSearch = search;
    _wakeRemoteScreen();
    try {
      CustomTVTextField.closeTopKeyboard();
      _router.routerDelegate.navigatorKey.currentState?.popUntil(
        (route) => route is PageRoute,
      );
      if (OverlaySheetController.hasOpenSheet) {
        await OverlaySheetController.closeAllSheets();
      }
      if (!search.active) return;
      await manager.stop(userInitiated: false);
      if (!search.active) return;
      // Native tvOS playback is presented above Flutter's routes.
      final backend = manager.backend;
      if (backend is NativeApplePlayerBackend) await backend.dismissPlayer();
      if (!search.active) return;
      final path = _remoteRoutePath;
      if (path == Destinations.search || Destinations.isPlayerRoute(path)) {
        unawaited(_router.pushReplacement(Destinations.search, extra: search));
      } else {
        unawaited(_router.push(Destinations.search, extra: search));
      }
    } catch (_) {
      search.close();
      rethrow;
    }
  }

  /// Shows a message another client sent to this one. It takes the system
  /// notification where the device has them and an in-app banner where it
  /// doesn't, so a message the sender saw go through always lands somewhere.
  Future<void> _showRemoteMessage(String text, String? header) async {
    final delivered = await GetIt.instance<DownloadNotificationService>()
        .showRemoteMessage(text: text, header: header);
    if (delivered) return;

    final context = appRouter.routerDelegate.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    final l10n = currentAppLocalizations();
    FloatingNotification.show(
      context,
      (header != null && header.trim().isNotEmpty)
          ? header.trim()
          : l10n.serverMessagesNotificationTitle,
      text.trim(),
      null,
    );
  }

  void dispose() {
    _remoteVolumeGeneration++;
    _remoteNavigationGeneration++;
    _remoteKeys.releaseAll();
    _remoteSearch?.close();
    _remoteCommandSubscription?.cancel();
    _pluginEventSubscription?.cancel();
    _stateController.close();
  }
}
