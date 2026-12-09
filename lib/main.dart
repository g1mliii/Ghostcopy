import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:ghostcopy_agent/agent_protocol.dart';
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:window_manager/window_manager.dart';

import 'app/app_startup.dart';
import 'locator.dart';
import 'models/clipboard_item.dart';
import 'models/clipboard_limits.dart';
import 'repositories/clipboard_repository.dart';
import 'services/account_prompt_store.dart';
import 'services/agent_command_handler.dart';
import 'services/app_update_service.dart';
import 'services/auth_service.dart';
import 'services/auto_start_service.dart';
import 'services/clipboard_sync_service.dart';
import 'services/cloud_consent_service.dart';
import 'services/device_service.dart';
import 'services/distribution_consent_service.dart';
import 'services/fcm_service.dart';
import 'services/file_type_service.dart';
import 'services/game_mode_service.dart';
import 'services/hotkey_service.dart';
import 'services/impl/linux_app_update_service.dart';
import 'services/impl/notification_service.dart';
import 'services/impl/tray_service.dart';
import 'services/lifecycle_controller.dart';
import 'services/notification_service.dart';
import 'services/obsidian_service.dart';
import 'services/public_backend_config.dart';
import 'services/settings_service.dart';
import 'services/system_power_service.dart';
import 'services/temp_file_service.dart';
import 'services/timeout_http_client.dart';
import 'services/tray_service.dart';
import 'services/url_shortener_service.dart';
import 'services/webhook_service.dart';
import 'services/window_service.dart';
import 'services/windows_package_service.dart';
import 'ui/platform_adaptive.dart';
import 'ui/screens/mobile_main_screen.dart';
import 'ui/screens/mobile_welcome_screen.dart';
import 'ui/screens/spotlight_screen.dart';
import 'ui/theme/app_theme.dart';
import 'ui/theme/appearance.dart';
import 'ui/theme/colors.dart';
import 'ui/tray_menu_lifecycle.dart';
import 'ui/viewmodels/spotlight_viewmodel.dart';
import 'ui/widgets/cloud_access_guard.dart';
import 'ui/widgets/tray_menu_window.dart';
import 'utils/auth_callback.dart';
import 'utils/platform_label.dart';
import 'utils/windows_registry.dart';

export 'app/app_startup.dart' show recoverSession, startAuthAndDevice;

// Configuration - These values are safe to be public
// Security comes from Supabase Row-Level Security (RLS) policies, not hiding these keys
//
// This is the publishable key from Supabase's current API key scheme, not the
// legacy `anon` JWT it replaced. Both were accepted while legacy keys stayed
// enabled, which is exactly what made the switchover easy to miss: the project
// had already been migrated, and the only thing that broke was a server-side
// comparison against SUPABASE_SERVICE_ROLE_KEY, silently, for a day.
// Moved now because there are no released builds to strand - the key is
// compiled in, so changing it later would mean every old install keeps sending
// the legacy key and legacy keys could never be turned off.
const _supabaseUrl = PublicBackendConfig.url;
const _supabasePublishableKey = PublicBackendConfig.publishableKey;

/// Top-level background message handler for Firebase Cloud Messaging.
/// This handles notifications when the app is terminated or in background.
@pragma('vm:entry-point')
Future<void> _firebaseBackgroundHandler(RemoteMessage message) async {
  debugPrint('[FCM Background] Received message: ${message.messageId}');

  // Pre-stage the clip so tapping the notification is instant.
  //
  // This isolate runs about a second after the push lands, with the app closed,
  // which is well before the user can reach the notification. CopyActivity is
  // then a pure local read: no network, no Flutter engine, no visible app - it
  // writes the clipboard and finishes. Without this it has nothing to copy, so
  // it falls back to cold starting MainActivity (~2.5s, and the app stays open).
  //
  // The push itself still carries no clipboard value; the content is fetched
  // here over an authenticated, RLS-scoped connection and decrypted in Dart.
  await _prefetchClipForInstantCopy(message);
}

/// Fetch the clip a push refers to and stage it for CopyActivity.
///
/// Best effort by design: every failure path just leaves no cache file, and
/// CopyActivity falls back to opening the app. Never throws - an exception
/// escaping a background isolate kills delivery handling for later messages.
Future<void> _prefetchClipForInstantCopy(RemoteMessage message) async {
  final clipboardId = message.data['clipboard_id'] as String?;
  if (clipboardId == null || clipboardId.isEmpty) return;

  try {
    WidgetsFlutterBinding.ensureInitialized();

    final prefs = await loadConsentPreferences();
    if (!DistributionConsentService(prefs).isAccepted) return;
    // A background isolate starts with none of main()'s state.
    CloudConsentService.seedParentManaged(prefs);

    // Before anything that can fail: note that a push really did name this
    // clip. MainActivity is exported, so a notification tap and a third-party
    // app inventing an id look identical in the extras - this record is what
    // tells them apart. Deliberately ahead of the Supabase work below, which
    // has several early returns that would otherwise leave a genuine tap
    // unverifiable.
    await _recordIncomingPush(clipboardId);

    // A background isolate starts with none of main()'s state, so Supabase has
    // to be stood up here. The session is restored from the same persisted
    // store the UI isolate uses, so this runs as the signed-in user and RLS
    // still applies.
    await Supabase.initialize(
      url: _supabaseUrl,
      publishableKey: _supabasePublishableKey,
      // A deadline on every request; see TimeoutHttpClient.
      httpClient: TimeoutHttpClient(),
      // Same guard as the UI isolate: this one also starts a deep-link
      // observer, and it must not accept a session from a URL either.
      authOptions: const FlutterAuthClientOptions(
        detectSessionInUriPredicate: _acceptAuthCallbackUri,
      ),
    );

    if (Supabase.instance.client.auth.currentUser == null) {
      debugPrint('[FCM Background] No session in this isolate - skipping');
      return;
    }

    // RLS already refuses an unauthorized account's read. Only a parent lease
    // (15 minutes) needs renewing first, or the read fails while still allowed.
    if (CloudConsentService.parentManaged.value) {
      final backgroundSession = Supabase.instance.client.auth.currentSession;
      if (backgroundSession == null ||
          !(await CloudConsentService.instance.authorize(
            backgroundSession.accessToken,
          )).allowed) {
        return;
      }
    }

    // getById() applies RLS and decrypts, so `content` is plaintext here.
    final match = await ClipboardRepository().getById(clipboardId);

    if (match == null) {
      debugPrint('[FCM Background] Clip $clipboardId not in history');
      return;
    }

    // Images and files need a download and a share sheet, neither of which
    // CopyActivity can do. Leave no cache so it routes to the app instead.
    if (match.isImage || match.isFile) {
      debugPrint(
        '[FCM Background] $clipboardId is a file - app will handle it',
      );
      return;
    }

    await _writePendingCopy(match);
  } on Object catch (e) {
    // Object, not Exception. The doc above promises this never throws, but a
    // bad cast raises TypeError - an Error - which an Exception-only handler
    // lets escape, and an exception escaping a background isolate stops later
    // messages from being handled at all.
    debugPrint('[FCM Background] Prefetch failed (tap will open app): $e');
  }
}

/// Note that a push arrived naming [clipboardId], for PushRegistry to check.
///
/// The Kotlin side (PushRegistry.kt) records the same file for foreground
/// deliveries; this covers background and terminated ones. Which of the two
/// runs depends on app state, so both write it and the store is keyed by id.
///
/// Best effort: a failure here costs one silent notification tap, which beats
/// copying a clip whose id nothing vouched for.
Future<void> _recordIncomingPush(String clipboardId) async {
  // Keep in step with PushRegistry.kt.
  const ttl = Duration(hours: 24);
  const maxEntries = 50;

  try {
    final dir = await getApplicationSupportDirectory();
    final file = File('${dir.path}/pending_push.json');

    final entries = <String, int>{};
    if (file.existsSync()) {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map) {
        decoded.forEach((key, value) {
          if (key is String && value is int) entries[key] = value;
        });
      }
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    entries[clipboardId] = now;

    final cutoff = now - ttl.inMilliseconds;
    entries.removeWhere((_, at) => at < cutoff);

    if (entries.length > maxEntries) {
      final newest = entries.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      entries
        ..clear()
        ..addEntries(newest.take(maxEntries));
    }

    await file.writeAsString(jsonEncode(entries), flush: true);
    debugPrint('[FCM Background] Recorded push for $clipboardId');
  } on Object catch (e) {
    debugPrint('[FCM Background] Could not record push: $e');
  }
}

/// Stage one clip's plaintext where CopyActivity can read it synchronously.
///
/// Deliberately holds a single clip and is deleted by CopyActivity the moment
/// it is read, so plaintext is at rest only between the push arriving and the
/// user acting on it. Lives in the app-private files dir (filesDir), which is
/// the same place the widget already keeps its rows.
Future<void> _writePendingCopy(ClipboardItem item) async {
  final dir = await getApplicationSupportDirectory();
  final file = File('${dir.path}/pending_copy.json');

  await file.writeAsString(
    jsonEncode({
      'id': item.id,
      'content': item.content,
      'contentType': item.contentType.value,
      'richTextFormat': item.richTextFormat?.value,
    }),
    flush: true,
  );

  debugPrint('[FCM Background] ✅ Staged clip ${item.id} for instant copy');
}

/// Everything runs inside crash reporting, startup included, so an error that
/// stops the app coming up is reported too.
Future<void> main(List<String> args) {
  return AppStartup().launch(
    args,
    hooks: AppStartupHooks(
      acceptAuthCallbackUri: _acceptAuthCallbackUri,
      takeEarlyEmailLink: () {
        final link = _earlyEmailLink;
        _earlyEmailLink = null;
        return link;
      },
      handleDeepLinkArgs: _handleDeepLinkArgs,
      sendFileFromCommandLine: _sendFileFromCommandLine,
      sendSharedFile: _sendSharedFile,
      invokeSendClipboard: _invokeSendClipboard,
      registerWindowsUrlScheme: _registerWindowsUrlScheme,
      registerWindowsContextMenu: _registerWindowsContextMenu,
      firebaseBackgroundHandler: _firebaseBackgroundHandler,
      buildDesktopApp: ({required launchedAtStartup}) =>
          MyApp(launchedAtStartup: launchedAtStartup),
      buildMobileApp:
          ({
            required fcmTokenFuture,
            required tokenRefreshSubscription,
            required foregroundMessageSubscription,
            required messageOpenedAppSubscription,
          }) => MyApp(
            fcmTokenFuture: fcmTokenFuture,
            tokenRefreshSubscription: tokenRefreshSubscription,
            foregroundMessageSubscription: foregroundMessageSubscription,
            messageOpenedAppSubscription: messageOpenedAppSubscription,
          ),
    ),
  );
}

/// Check if running on desktop platform
bool _isDesktop() => AppStartup.isDesktopPlatform();

// Global Supabase client accessor
final supabase = Supabase.instance.client;

class MyApp extends StatefulWidget {
  const MyApp({
    this.fcmTokenFuture,
    this.tokenRefreshSubscription,
    this.foregroundMessageSubscription,
    this.messageOpenedAppSubscription,
    this.launchedAtStartup = false,
    super.key,
  });

  final Future<String?>? fcmTokenFuture;
  final StreamSubscription<String>? tokenRefreshSubscription;
  final StreamSubscription<RemoteMessage>? foregroundMessageSubscription;
  final StreamSubscription<RemoteMessage>? messageOpenedAppSubscription;
  final bool launchedAtStartup;

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WindowListener {
  bool _showingTrayMenu = false;

  late final TrayMenuLifecycle _trayMenuLifecycle = TrayMenuLifecycle(
    isFocused: windowManager.isFocused,
    onDismiss: _hideTrayMenu,
  );
  Future<void>? _trayMenuOpening;
  bool _openSettingsOnShow = false;
  bool _mobileAuthComplete = false;
  bool _servicesDisposed = false;
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  StreamSubscription<PowerEvent>? _powerEventSubscription;
  StreamSubscription<bool>? _gameModeMenuSub;

  // Lazy-initialized mobile services (created once, not on every build)
  // Removed: now registered in main()

  @override
  void initState() {
    super.initState();
    // Only Windows draws the tray menu as this window; macOS pops a native
    // NSMenu, which dismisses itself.
    if (Platform.isWindows) windowManager.addListener(this);
    if (_isDesktop()) {
      // Initialize notification service with navigator key
      locator<INotificationService>().initialize(_navigatorKey);

      // Warm up shaders to reduce UI jank on first animations
      // This precompiles common shaders used in the app
      WidgetsBinding.instance.addPostFrameCallback((_) {
        debugPrint('[Main] Warming up shaders and precaching icons...');

        // Shader warmup
        final recorder = PictureRecorder();
        final canvas = Canvas(recorder);
        final paint = Paint()..color = Colors.white;

        // Warm up common shader operations used in app
        canvas
          ..drawRect(const Rect.fromLTWH(0, 0, 100, 100), paint) // Rectangles
          ..drawRRect(
            RRect.fromRectAndRadius(
              const Rect.fromLTWH(0, 0, 100, 100),
              const Radius.circular(12),
            ),
            paint,
          ); // Rounded corners
        paint.maskFilter = const MaskFilter.blur(
          BlurStyle.normal,
          10,
        ); // Blur effects
        canvas.drawRect(const Rect.fromLTWH(0, 0, 100, 100), paint);
        recorder.endRecording().dispose();

        debugPrint('[Main] ✅ Shader warmup complete');

        // Precache common icons
        _precacheCommonIcons();
      });

      // Wire up Game Mode notification callback (Requirement 6.3)
      locator<IGameModeService>().setNotificationCallback((item) {
        locator<INotificationService>().showClipboardNotification(
          content: item.content,
          deviceType: item.deviceType,
        );
      });

      // Wire up power events to lifecycle controller
      _powerEventSubscription = locator<ISystemPowerService>().powerEventStream
          .listen((event) {
            debugPrint('[Main] 🔌 Power event: ${event.type.name}');

            switch (event.type) {
              case PowerEventType.systemSleep:
                locator<ILifecycleController>().onSystemSleep();
                break;
              case PowerEventType.systemWake:
                locator<ILifecycleController>().onSystemWake();
                // The realtime socket rarely survives a sleep, and nothing
                // else finds out: without this the app fell back to the
                // five-minute poll until it was restarted.
                locator<IClipboardSyncService>().ensureRealtimeConnected();
                break;
              case PowerEventType.screenLock:
                locator<ILifecycleController>().onScreenLock();
                break;
              case PowerEventType.screenUnlock:
                locator<ILifecycleController>().onScreenUnlock();
                locator<IClipboardSyncService>().ensureRealtimeConnected();
                break;
            }
          });

      // Set up tray right-click to show custom menu
      (locator<ITrayService>() as TrayService)
        ..onRightClick = _showTrayMenu
        // Left-click toggles rather than always showing: clicking the icon of
        // an app that is already open, and having it jump and re-centre, is
        // worse than having it close.
        ..onLeftClick = () {
          final window = locator<IWindowService>();
          // Clicking the icon deactivates an open Spotlight first, and its
          // blur hides it before this runs - so a window that was hidden a
          // moment ago was closed by this very click, which meant "close".
          // Showing it again made the toggle unable to close anything.
          if (window.hiddenWithin(const Duration(milliseconds: 500))) return;
          if (window.isVisible) {
            unawaited(_toggleVisibleSpotlight(window));
            return;
          }
          // Through the hotkey's path, not showSpotlight directly: with the
          // tray menu open the window is shown but not "visible", and only
          // that path clears _showingTrayMenu - otherwise the Spotlight's
          // size and position came up rendering the tray menu.
          unawaited(_handleHotkeySpotlight());
        };

      if (Platform.isLinux) {
        locator.registerSingleton<IAppUpdateService>(
          LinuxAppUpdateService(
            confirmInstall: (version) => _showUpdateDialog(
              title: 'GhostCopy updates',
              message:
                  'Install GhostCopy $version? The download will be verified, '
                  'then GhostCopy will close, update and reopen. The CLI updates too.',
              confirmText: 'Download and install',
            ),
            showMessage: (message) =>
                _showUpdateDialog(title: 'GhostCopy updates', message: message),
            showDownloading: () => locator<INotificationService>().showToast(
              message: 'Downloading update. GhostCopy will restart when ready.',
              duration: const Duration(seconds: 8),
            ),
            quit: _handleQuit,
          ),
        );
      }
      // macOS receives shared files from Finder.
      if (Platform.isMacOS) {
        unawaited(_listenForSharedFiles(locator<IAuthService>()));
      }
      if (Platform.isMacOS || Platform.isLinux) {
        locator<IAppUpdateService>().addListener(_onUpdaterStateChanged);
        unawaited(locator<IAppUpdateService>().initialize());
        // Native tray menus. Rebuild when Game Mode changes so the checkmark
        // matches its current state.
        unawaited(_refreshNativeTrayMenu());
        _gameModeMenuSub = locator<IGameModeService>().isActiveStream.listen(
          (_) => unawaited(_refreshNativeTrayMenu()),
        );
      }

      // Register the global hotkey the user chose, falling back to the default
      // only when nothing has been saved. This used to always register the
      // hardcoded default, so a customised shortcut was discarded on restart.
      _onHotkeyPressed = _handleHotkeySpotlight;
      unawaited(_registerDesktopShortcuts());
      if (Platform.isLinux && !widget.launchedAtStartup) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_handleHotkeySpotlight());
        });
      }
    } else {
      // Mobile: Check if user is already signed in
      final currentUser = locator<IAuthService>().currentUser;
      if (canSkipMobileWelcome(
        currentUser,
        linkedGuestUserId: locator<AccountPromptStore>().linkedGuestUserId,
      )) {
        // Signed in, or the guest this phone was linked into by QR
        _mobileAuthComplete = true;
        debugPrint('[Mobile] User already signed in, skipping welcome screen');

        // The FCM token is persisted for this path too, once the account
        // guard authorizes it (onAuthorized below). It was once only written
        // inside MobileWelcomeScreen's onAuthComplete callback, which never
        // runs for an already-signed-in user, so every FCM token rotation
        // (reinstall, cleared data, restore to a new device) silently killed
        // push until the user signed out and back in.
      }
    }
  }

  /// Register this device and store its current FCM token.
  ///
  /// Safe to run on every launch: registerCurrentDevice() upserts, and
  /// updateFcmToken() is a no-op write when the value has not changed.
  Future<void> _registerDeviceForPush() async {
    // Awaited here rather than at startup: by the time this runs the UI is
    // already on screen, so waiting on Google's registration servers costs the
    // user nothing.
    final prefs = await loadConsentPreferences();
    // A permission denial deleted the token and turned auto-init off. The
    // launch-time token is then stale or missing, so fetch a new one.
    final revoked =
        prefs.getBool(IDistributionConsentService.pushRevokedKey) == true;
    String? token;
    if (revoked && locator.isRegistered<IFcmService>()) {
      try {
        await FirebaseMessaging.instance.setAutoInitEnabled(true);
        token = await locator<IFcmService>().getToken();
      } on Exception {
        // Device sync can register without push during a Firebase outage.
      }
    } else {
      token = await widget.fcmTokenFuture;
    }
    try {
      final registered = await locator<IDeviceService>().registerCurrentDevice(
        fcmToken: token,
      );
      if (registered && token != null) {
        if (revoked) {
          await prefs.remove(IDistributionConsentService.pushRevokedKey);
        }
        debugPrint('[Mobile] ✅ FCM token stored for signed-in device');
      } else {
        debugPrint(
          token == null
              ? '[Mobile] ⚠️ No FCM token available - push will not arrive'
              : '[Mobile] ⚠️ Device registration failed - will retry',
        );
      }
    } on Exception catch (e) {
      // Push is not worth failing startup over; sync still works without it.
      debugPrint('[Mobile] ⚠️ Could not register device for push: $e');
    }
  }

  /// A tray click on a Spotlight that is up. Usually that means close it -
  /// but an ordinary pin (not on top) can be up and covered by another app,
  /// and then the click is the user looking for it: bring it forward.
  /// Covered means it lost focus earlier than this click; losing it just now
  /// was the click itself taking it, from a window that was in front.
  Future<void> _toggleVisibleSpotlight(IWindowService window) async {
    final spotlight = locator<SpotlightViewModel>();
    final ordinaryPin = spotlight.keepsOpen && !spotlight.staysOnTop;
    if (ordinaryPin &&
        !await windowManager.isFocused() &&
        !window.blurredWithin(const Duration(milliseconds: 500))) {
      await window.showSpotlight();
      return;
    }
    await window.hideSpotlight();
  }

  /// Handle Ctrl+Shift+S hotkey - ensures correct state before showing
  Future<void> _handleHotkeySpotlight() async {
    // Always ensure tray menu state is false
    final opening = _trayMenuOpening;
    if (_showingTrayMenu || opening != null) {
      _trayMenuLifecycle.close();
      setState(() => _showingTrayMenu = false);
      // Finish an in-flight native call before restoring Spotlight geometry.
      await opening;
      if (!mounted) return;
      await renderTrayTransitionFrame();
    }
    if (!mounted) return;

    // Now show spotlight
    await locator<IWindowService>().showSpotlight();
  }

  /// Precache frequently used Material Icons to prevent first-frame jank
  /// This renders common icons to warm up the icon font cache
  void _precacheCommonIcons() {
    // List of commonly used icons in the app
    final commonIcons = [
      Icons.content_copy, // Copy icon (used throughout)
      Icons.send_rounded, // Send button
      Icons.settings_outlined, // Settings panel
      Icons.devices, // Device management
      Icons.check_circle, // Success states
      Icons.error_outline, // Error states
      Icons.close, // Close buttons
      Icons.search, // Search functionality
      Icons.delete_outline, // Delete actions
      Icons.visibility, // Show/hide toggles
      Icons.visibility_off, // Show/hide toggles
      Icons.lock, // Encryption
      Icons.lock_open, // Encryption
      Icons.history, // History
      Icons.refresh, // Refresh actions
      Icons.more_vert, // More options
    ];

    // Create a temporary canvas and paint to render icons
    // This forces Flutter to load and cache the icon glyphs
    final recorder = PictureRecorder();
    final canvas = Canvas(recorder);

    for (final icon in commonIcons) {
      // Create, use, and dispose TextPainter to prevent memory leak
      TextPainter(
          text: TextSpan(
            text: String.fromCharCode(icon.codePoint),
            style: TextStyle(
              fontFamily: icon.fontFamily,
              fontSize: 24,
              color: Colors.white,
            ),
          ),
          textDirection: TextDirection.ltr,
        )
        ..layout()
        ..paint(canvas, Offset.zero)
        ..dispose();
    }

    // End recording and dispose picture to prevent memory leak
    recorder.endRecording().dispose();

    debugPrint('[Main] ✅ Precached ${commonIcons.length} common icons');
  }

  @override
  void dispose() {
    _trayMenuLifecycle.dispose();
    if (Platform.isWindows) windowManager.removeListener(this);
    _disposeServices();
    super.dispose();
  }

  /// Dismiss the tray menu when the user clicks anywhere else.
  ///
  /// The menu is topmost, and it replaces the SpotlightScreen - the only
  /// other thing listening for blur - so without this it stayed on top of
  /// every other window until something in GhostCopy itself was clicked.
  @override
  void onWindowBlur() {
    if (!_showingTrayMenu) return;
    _trayMenuLifecycle.onWindowBlur();
  }

  void _disposeServices() {
    if (_servicesDisposed) return;
    _servicesDisposed = true;

    if (_isDesktop()) {
      // Synchronous State.dispose teardown cannot await; fire-and-forget cleanup.
      unawaited(_powerEventSubscription?.cancel());
      _powerEventSubscription = null;
      unawaited(_gameModeMenuSub?.cancel());
      _gameModeMenuSub = null;
      if (Platform.isMacOS || Platform.isLinux) {
        locator<IAppUpdateService>()
          ..removeListener(_onUpdaterStateChanged)
          ..dispose();
      }

      // Dispose all services to prevent memory leaks (synchronous teardown).
      locator<IAuthService>().dispose();
      locator<IDeviceService>().dispose();
      locator<INotificationService>().dispose();
      unawaited(locator<ITrayService>().dispose());
      unawaited(locator<IHotkeyService>().dispose());
      locator<IGameModeService>().dispose();
      unawaited(locator<IWindowService>().dispose());
      locator<ILifecycleController>().dispose();
      locator<ISettingsService>().dispose();
      locator<IAutoStartService>().dispose();
      // NOTE: ClipboardRepository is a singleton - dispose is a no-op now
      locator<IClipboardRepository>().dispose();
      locator<IClipboardSyncService>().dispose();
      locator<IUrlShortenerService>().dispose();
      locator<IWebhookService>().dispose();
      locator<IObsidianService>().dispose();
      locator<ISystemPowerService>().dispose();

      // Dispose singleton ViewModel
      // Note: We don't register it by interface so we access concrete class
      try {
        locator<SpotlightViewModel>().dispose();
      } on Object catch (_) {
        // Ignore if not initialized
      }
      // Note: securityService, transformerService, pushNotificationService
      // are stateless and don't need disposal
    } else {
      // Mobile disposal (synchronous State.dispose teardown cannot await).

      // Cancel FCM stream subscriptions to prevent memory leaks
      unawaited(widget.tokenRefreshSubscription?.cancel());
      unawaited(widget.foregroundMessageSubscription?.cancel());
      unawaited(widget.messageOpenedAppSubscription?.cancel());

      locator<IAuthService>().dispose();
      locator<IDeviceService>().dispose();
      if (locator.isRegistered<IFcmService>()) {
        locator<IFcmService>().dispose();
      }
    }

    // Stop temp file cleanup timer (cross-platform)
    TempFileService.instance.stopPeriodicCleanup();
  }

  Future<void> _handleQuit() async {
    debugPrint('[App] 🛑 Quit requested - starting cleanup...');
    _disposeServices();
    debugPrint('[App] ✅ Manual cleanup complete');
    await windowManager.destroy();
  }

  void _onUpdaterStateChanged() {
    unawaited(_refreshNativeTrayMenu());
  }

  /// Show the Spotlight and an updater dialog over it. With [confirmText] it
  /// asks, and returns whether the user agreed; otherwise it informs.
  Future<bool> _showUpdateDialog({
    required String title,
    required String message,
    String? confirmText,
  }) async {
    await locator<IWindowService>().showSpotlight();
    final dialogContext = _navigatorKey.currentContext;
    if (!mounted || dialogContext == null || !dialogContext.mounted) {
      return false;
    }
    if (confirmText != null) {
      return Adaptive.confirm(
        dialogContext,
        title: title,
        message: message,
        confirmText: confirmText,
        cancelText: 'Not now',
      );
    }
    await showDialog<void>(
      context: dialogContext,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
    return true;
  }

  Future<void> _runUpdateAction(Future<void> Function() action) async {
    try {
      await action();
    } on PlatformException catch (error) {
      debugPrint('[AppUpdateService] Update action failed: ${error.message}');
      await _showUpdateDialog(
        title: 'Unable to check for updates',
        message: error.message ?? 'Please try again later.',
      );
    }
  }

  Future<void> _refreshNativeTrayMenu() async {
    // A Linux build that did not come from install_linux.py - the AUR package,
    // or a source build - is updated by whoever installed it. Offering a
    // check there only ends in an error naming an installer they never used.
    final registered = locator.maybeGet<IAppUpdateService>();
    final updater = Platform.isLinux && !(registered?.isAvailable ?? false)
        ? null
        : registered;
    final gameMode = locator<IGameModeService>();
    await locator<ITrayService>().setUpdateAvailable(
      available: updater?.updateAvailable ?? false,
    );
    if (!mounted) return;
    await locator<ITrayService>().setContextMenu([
      TrayMenuItem(
        label: 'Open GhostCopy',
        onTap: () => locator<IWindowService>().showSpotlight(),
      ),
      TrayMenuItem(
        label: 'Game Mode',
        isChecked: gameMode.isActive,
        onTap: gameMode.toggle,
      ),
      TrayMenuItem(label: 'Settings', onTap: _openSettingsFromTray),
      if (updater != null) ...[
        const TrayMenuItem.separator(),
        TrayMenuItem(
          label: updater.updateAvailable
              ? 'Update available…'
              : 'Check for Updates…',
          onTap: () => _runUpdateAction(updater.checkForUpdates),
        ),
        if (updater.isAvailable)
          TrayMenuItem(
            label: 'Automatically check for updates',
            isChecked: updater.automaticChecks,
            onTap: () => _runUpdateAction(
              () =>
                  updater.setAutomaticChecks(enabled: !updater.automaticChecks),
            ),
          ),
      ],
      const TrayMenuItem.separator(),
      TrayMenuItem(label: 'Quit GhostCopy', onTap: _handleQuit),
    ]);
  }

  /// Windows only. macOS pops a real NSMenu from TrayService and never
  /// reaches this, so there are no platform branches below - one that looked
  /// like the place to fix macOS placement was exactly the trap this note
  /// replaces.
  Future<void> _showTrayMenu() async {
    // Coalesce repeated right-clicks while native window operations are busy.
    if (_trayMenuOpening != null) return;
    final opening = _openTrayMenuSafely();
    _trayMenuOpening = opening;
    try {
      await opening;
    } finally {
      _trayMenuOpening = null;
    }
  }

  Future<void> _openTrayMenuSafely() async {
    try {
      await _openTrayMenu();
    } on Exception catch (e) {
      debugPrint('[TrayMenu] Could not open menu: $e');
      _trayMenuLifecycle.close();
      if (mounted && _showingTrayMenu) _hideTrayMenu();
    }
  }

  Future<void> _openTrayMenu() async {
    final revision = _trayMenuLifecycle.beginOpening();
    bool stillOpening() => mounted && _trayMenuLifecycle.isCurrent(revision);

    // Hide window first to prevent warping during resize
    await windowManager.hide();
    if (!stillOpening()) return;

    // Update state so correct widget (TrayMenuWindow) will render
    setState(() => _showingTrayMenu = true);

    // Wait for the menu to replace Spotlight, including removing its blur
    // listener. A fixed delay does not guarantee that Flutter drew a frame.
    await renderTrayTransitionFrame();
    if (!stillOpening()) return;

    // Configure window for tray menu
    // Increase size to handling overflow issues on different DPIs
    await windowManager.setSize(const Size(320, 450));
    if (!stillOpening()) return;
    await windowManager.setBackgroundColor(Colors.transparent);
    if (!stillOpening()) return;
    await locator<IWindowService>().setFramelessForTrayMenu();
    if (!stillOpening()) return;

    // Wait for resize to complete
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (!stillOpening()) return;

    // Bottom-right, because the taskbar is at the bottom.
    //
    // No macOS branch: macOS pops a real NSMenu from TrayService instead and
    // never reaches this window, so a branch here could only ever be dead
    // code that looked like the place to fix macOS placement.
    await windowManager.setAlignment(Alignment.bottomRight);
    if (!stillOpening()) return;

    // Show with correct size and content
    await windowManager.show();
    if (!stillOpening()) return;
    await windowManager.focus();
    _trayMenuLifecycle.finishOpening(revision);
  }

  void _hideTrayMenu() {
    _trayMenuLifecycle.close();
    setState(() => _showingTrayMenu = false);
    unawaited(locator<IWindowService>().hideSpotlight());
    // No "App closed to tray" toast: hiding to the tray is the app's normal
    // resting state, so announcing it every time is noise. It was also a
    // fire-and-forget Future.delayed that could fire after disposal.
  }

  Future<void> _openSettingsFromTray() async {
    _trayMenuLifecycle.close();
    setState(() => _showingTrayMenu = false);

    await _trayMenuOpening;
    if (!mounted) return;
    await renderTrayTransitionFrame();
    if (!mounted) return;

    await locator<IWindowService>().showSpotlight();
    if (!mounted) return;

    // Only now, with the Spotlight up. showSpotlight hides the window to
    // resize it, and the Spotlight this just mounted reads that blur as a
    // click away and hides into Tray Mode, which stops its slide controllers.
    // A panel requested before that was stopped a few milliseconds into its
    // slide: the settings button lit, the panel still off-screen, and nothing
    // to restart it. The old 100ms wait here only hid that by letting most of
    // the 120ms slide finish first.
    setState(() => _openSettingsOnShow = true);
  }

  @override
  Widget build(BuildContext context) {
    return AppearanceBuilder(
      builder: (context) => MaterialApp(
        navigatorKey: _navigatorKey,
        title: 'GhostCopy',
        theme: AppTheme.platformTheme,
        themeAnimationDuration: Duration.zero,
        builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
          value: appearanceOverlayStyle(isLight: GhostColors.isLight),
          child: child!,
        ),
        // No overscroll stretch or glow anywhere in the app.
        scrollBehavior: Adaptive.scrollBehavior,
        debugShowCheckedModeBanner: false,
        // Keep the Navigator full-width for iOS edge-back gestures. Mobile
        // screens apply horizontal safe areas inside their route content.
        home: CloudAccessGuard(
          builder: _buildHome,
          watchAuthorization: watchCloudAuthorization,
          onAuthorized: (authorization) {
            if (!_isDesktop()) {
              // The one registration per authorized account, already signed in
              // or not. A fresh FCM token is fetched only when a denial
              // revoked push (see CloudAccessGuard).
              unawaited(_registerDeviceForPush());
            }
          },
          onBlocked: () {
            // A single redirect covers any settings/auth route above the gate.
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _navigatorKey.currentState?.popUntil((route) => route.isFirst);
            });
          },
        ),
      ),
    );
  }

  Widget _buildHome() {
    // Desktop app
    if (_isDesktop()) {
      return _showingTrayMenu
          ? TrayMenuWindow(
              windowService: locator<IWindowService>(),
              gameModeService: locator<IGameModeService>(),
              onClose: _hideTrayMenu,
              onOpenSettings: _openSettingsFromTray,
              onQuit: _handleQuit,
            )
          : SpotlightScreen(
              openSettingsOnShow: _openSettingsOnShow,
              onSettingsOpened: () {
                // Guarded: the child now calls back even when the panel was
                // already open, so without this a repeat tray click rebuilt
                // this whole subtree to write false over false.
                if (_openSettingsOnShow) {
                  setState(() => _openSettingsOnShow = false);
                }
              },
            );
    }

    // Mobile app - show welcome screen or main screen based on auth state
    if ((Supabase.instance.client.auth.currentSession == null ||
            !_mobileAuthComplete) &&
        !CloudConsentService.parentManaged.value) {
      return MobileWelcomeScreen(
        fcmTokenFuture: widget.fcmTokenFuture,
        onAuthComplete: () async {
          // Update FCM token if available. Resolved by now in practice - the
          // fetch starts at launch and signing in takes seconds - but awaited
          // rather than assumed.
          final token = await widget.fcmTokenFuture;
          final registered = await locator<IDeviceService>()
              .registerCurrentDevice(fcmToken: token);
          if (registered && token != null) {
            debugPrint('[Mobile] ✅ Device registered with FCM token');
          }

          // Navigate to main mobile UI
          debugPrint('[Mobile] Auth complete, showing main UI');
          setState(() {
            _mobileAuthComplete = true;
          });
        },
      );
    }

    // Mobile main screen - show after auth complete
    return const MobileMainScreen();
  }
}

/// The shortcut used when the user has never chosen one.
///
/// A global hotkey takes its combination away from every app, so the default
/// has to be one almost nothing else binds. Ctrl+Shift+S is safe on Windows.
///
/// On macOS it is Option+Space, and the two obvious alternatives are worse:
///
///   - Cmd+Shift+S is Save As in most apps, and Cmd+Shift+V is
///     paste-without-formatting in browsers, editors and chat apps. Taking
///     either globally breaks a command people use constantly.
///   - Ctrl+Shift+Space types no character and collides with nothing, but
///     nobody reaches for it, which for a shortcut meant to be pressed dozens
///     of times a day is its own kind of wrong.
///
/// Option+Space is a deliberate, known tradeoff rather than an oversight:
/// macOS types a non-breaking space with it, so while GhostCopy is resident
/// that character cannot be entered. This is accepted because the key is a
/// launcher convention on this platform - Raycast and Alfred both ship
/// Option+Space as their default - and because a non-breaking space is a
/// character most users never type on purpose. Anyone who does need it, or
/// who already runs a launcher on this combination, can rebind in Settings;
/// only this fallback is affected.
///
/// On Linux it is Meta+Shift+V. Ctrl+Shift+S is Save As in most Linux apps
/// too, and there the portal really does take it from all of them. KDE keeps
/// global shortcuts on Meta, and Meta+V is already Plasma's clipboard history,
/// so the Shift variant sits beside it rather than on it.
final HotKey defaultHotkey = Platform.isMacOS
    ? const HotKey(key: 'space', alt: true)
    : Platform.isLinux
    ? const HotKey(key: 'v', meta: true, shift: true)
    : const HotKey(key: 's', ctrl: true, shift: true);

/// Invoked when the global hotkey fires.
///
/// Set by [_MyAppState], which owns the tray/window state the handler needs.
/// Held at top level so [applyHotkey] can re-register from anywhere (the
/// settings panel) without threading the callback through the widget tree.
Future<void> Function()? _onHotkeyPressed;

void _invokeHotkeyCallback() {
  unawaited(_onHotkeyPressed?.call());
}

/// Register [hotkey] as the global shortcut and persist it.
///
/// Single entry point so the Spotlight callback is wired in exactly one place.
/// Throws [UnsupportedHotkeyException] if the key cannot be registered; the
/// previous registration is left in place in that case, and nothing is saved.
Future<void> applyHotkey(HotKey hotkey) => _queueHotkeyUpdate(() async {
  if (hotkey == _activeSendHotkey) throw HotkeyInUseException(hotkey);
  final hotkeyService = locator<IHotkeyService>();

  // Register first: if the new combo is rejected, the old one must survive and
  // nothing should be written to settings.
  await hotkeyService.registerHotkey(hotkey, _invokeHotkeyCallback);

  final previous = _activeHotkey;
  if (previous != null && hotkey != previous) {
    await hotkeyService.unregisterHotkey(previous);
  }
  _activeHotkey = hotkey;

  await locator<ISettingsService>().setHotkey(hotkey);
  debugPrint('[Hotkey] Applied ${hotkey.toStorageString()}');
});

/// The shortcut currently registered with the OS.
HotKey? _activeHotkey;
HotKey? _activeSendHotkey;

void _invokeSendClipboard() {
  unawaited(locator<IClipboardSyncService>().sendCurrentClipboard());
}

Future<void> _hotkeyUpdates = Future<void>.value();

Future<void> _queueHotkeyUpdate(Future<void> Function() update) {
  final result = _hotkeyUpdates.then((_) => update());
  // Report failures to the caller while allowing later changes to proceed.
  _hotkeyUpdates = result.then<void>(
    (_) {},
    onError: (Object _, StackTrace _) {},
  );
  return result;
}

Future<void> _registerDesktopShortcuts() => _queueHotkeyUpdate(() async {
  await _registerSavedHotkey();
  if (locator<IHotkeyService>().managedBySystem) return;
  // A failure here is often transient - another app holding the combination
  // at login, or the Spotlight shortcut having fallen back onto it - so the
  // saved shortcut is kept and retried on the next launch, as the Spotlight
  // one is. Settings shows only what is actually registered.
  try {
    final saved = await locator<ISettingsService>().getSendHotkey();
    if (saved != null) await _registerSendHotkey(saved);
  } on Exception catch (e) {
    debugPrint('[Hotkey] Could not restore send shortcut: $e');
  }
});

Future<void> _registerSendHotkey(HotKey? hotkey) async {
  if (hotkey != null && hotkey == _activeHotkey) {
    throw HotkeyInUseException(hotkey);
  }
  final service = locator<IHotkeyService>();
  final previous = _activeSendHotkey;
  if (previous == hotkey) return;
  if (hotkey != null) {
    await service.registerHotkey(hotkey, _invokeSendClipboard);
  }
  if (previous != null) {
    try {
      await service.unregisterHotkey(previous);
    } on Object {
      // Leave exactly one send shortcut live: the one still recorded.
      if (hotkey != null) await service.unregisterHotkey(hotkey);
      rethrow;
    }
  }
  _activeSendHotkey = hotkey;
}

/// The shortcuts actually registered with the OS, once pending registrations
/// have settled - not the saved ones, which a conflict at login can leave
/// unregistered.
Future<({HotKey? spotlight, HotKey? send})> registeredHotkeys() async {
  await _hotkeyUpdates;
  return (spotlight: _activeHotkey, send: _activeSendHotkey);
}

/// Apply or clear the global send shortcut.
Future<void> applySendHotkey(HotKey? hotkey) => _queueHotkeyUpdate(() async {
  await _registerSendHotkey(hotkey);
  await locator<ISettingsService>().setSendHotkey(hotkey);
});

/// Register the saved global hotkey, falling back to [defaultHotkey].
///
/// A saved hotkey naming a key this platform cannot register (written by an
/// older build, which allowed keys the service could not map) falls back rather
/// than leaving the app with no shortcut at all.
Future<void> _registerSavedHotkey() async {
  final hotkeyService = locator<IHotkeyService>();
  HotKey? saved;

  try {
    saved = await locator<ISettingsService>().getHotkey();
  } on Object catch (e) {
    debugPrint('[Hotkey] Could not read saved hotkey: $e');
  }

  final wanted = saved ?? defaultHotkey;

  try {
    await hotkeyService.registerHotkey(wanted, _invokeHotkeyCallback);
    _activeHotkey = wanted;
    debugPrint('[Hotkey] Registered ${wanted.toStorageString()}');
    return;
  } on UnsupportedHotkeyException catch (e) {
    debugPrint('[Hotkey] $e - falling back to default');
  } on Object catch (e) {
    debugPrint('[Hotkey] Failed to register ${wanted.toStorageString()}: $e');
  }

  if (wanted == defaultHotkey) return;

  try {
    await hotkeyService.registerHotkey(defaultHotkey, _invokeHotkeyCallback);
    _activeHotkey = defaultHotkey;
    debugPrint(
      '[Hotkey] Registered default ${defaultHotkey.toStorageString()}',
    );
  } on Object catch (e) {
    debugPrint('[Hotkey] Failed to register default hotkey: $e');
  }
}

/// Whether [uri] is a callback this app asked for.
///
/// Wired into `Supabase.initialize` as `detectSessionInUriPredicate`, because
/// supabase_flutter runs its own deep-link observer (`AppLinks`) that is a
/// second, parallel route to `getSessionFromUrl` - one that does not go through
/// [_handleDeepLinkArgs] at all, and on macOS and Android is the route every
/// callback takes. Its default heuristic accepts any URI merely carrying
/// `access_token`, `code` or `error` in the query OR the fragment, which is
/// exactly the URL an attacker sends. Validating both routes with the same
/// [AuthCallbackDecision] rules is the point: fixing only the command-line one
/// leaves the app wide open wherever AppLinks delivers the link.
///
/// One side effect: a provider error ends the browser sign-in waiting on it,
/// where otherwise the auth panel sat disabled until its timeout.
///
/// Only a PKCE `code` is left to gotrue. An emailed `token_hash` is redeemed by
/// [_handleDeepLinkArgs] instead: getSessionFromUrl wants a code and throws on
/// one, and a token hash needs AuthService.redeemEmailLink's guard.
bool _acceptAuthCallbackUri(Uri uri) {
  final decision = AuthCallbackDecision.evaluate(uri.toString());
  _reportProviderError(decision);
  if (decision.tokenHash != null) {
    unawaited(_handleDeepLinkArgs([uri.toString()]));
    return false;
  }
  if (decision.code != null) _surfaceAfterBrowserSignIn();
  return decision.isAccepted;
}

/// Bring the Spotlight forward when a browser sign-in comes back.
///
/// It hides itself as soon as the browser takes focus, so the user returned
/// to nothing - signed in, with no window to show it. Windows surfaces it
/// through its second-launch path; on macOS the callback only ever arrives
/// here.
void _surfaceAfterBrowserSignIn() {
  if (!Platform.isMacOS || !locator.isRegistered<IWindowService>()) return;
  unawaited(locator<IWindowService>().showSpotlight());
}

/// A `token_hash` link that arrived before AuthService was registered - the
/// app was launched by tapping the email. Replayed once startup has it.
String? _earlyEmailLink;

/// Hand a provider's error redirect (declined consent, an identity that
/// already belongs to another account) to the sign-in waiting on it.
void _reportProviderError(AuthCallbackDecision decision) {
  if (decision.rejection != AuthCallbackRejection.providerError) return;
  if (!locator.isRegistered<IAuthService>()) return;
  // Our own wording, never the URL's: anyone can open a ghostcopy:// link, so
  // its text is not something to put in front of the user.
  final message = switch (decision.errorCode) {
    'identity_already_exists' =>
      'That account is already linked to another GhostCopy account. '
          'Sign in to it instead.',
    'access_denied' || 'user_cancelled_authorize' => 'Sign-in was cancelled.',
    _ => 'Sign-in did not complete. Please try again.',
  };
  locator<IAuthService>().failBrowserSignIn(message);
}

/// Feed a ghostcopy:// callback URL to Supabase so the session is established.
///
/// Handles both `ghostcopy://auth-callback` (Google OAuth) and
/// `ghostcopy://reset-password`.
///
/// The URL is untrusted: Windows registers `ghostcopy://` as `"<exe>" "%1"`
/// (see [_registerWindowsUrlScheme]), so any web page or local process can put
/// one in front of this function, and a second launch forwards it here through
/// SingleInstance. It is therefore validated rather than handed straight to
/// `getSessionFromUrl`, which would persist whatever session the URL described.
Future<void> _handleDeepLinkArgs(List<String> args) async {
  final link = args.firstWhere(
    (a) => a.startsWith('ghostcopy://'),
    orElse: () => '',
  );
  if (link.isEmpty) return;

  debugPrint('[Main] 🔗 Handling deep link');

  final decision = AuthCallbackDecision.evaluate(link);
  if (!decision.isAccepted) {
    debugPrint(
      '[Main] ⛔ Refused deep link (${decision.rejection!.name}): '
      '${decision.detail ?? "no detail"}',
    );
    _reportProviderError(decision);
    return;
  }

  try {
    final auth = Supabase.instance.client.auth;

    if (decision.code != null) {
      // exchangeCodeForSession, not getSessionFromUrl: it requires the PKCE
      // code verifier this process stored when it started the flow, so a code
      // the app did not ask for cannot be redeemed.
      await auth.exchangeCodeForSession(decision.code!);
    } else {
      // Email confirmation links carry a one-time token instead of a code,
      // because a code can only be redeemed on the device that began the flow -
      // and mail is routinely opened somewhere else. Redeemed only when this
      // app asked for a confirmation; see redeemEmailLink.
      if (!locator.isRegistered<IAuthService>()) {
        _earlyEmailLink = link;
        return;
      }
      final redeemed = await locator<IAuthService>().redeemEmailLink(
        decision.tokenHash!,
        decision.otpType!,
      );
      if (!redeemed) return;
      // Nothing else rebinds for this sign-in: no auth panel is waiting on it,
      // and recoverSession stops as soon as it sees a session. Without this a
      // sign-up confirmed while the guest was still being retried never
      // subscribed to its own clips until a restart. (redeemEmailLink
      // registers the device.)
      if (locator.isRegistered<IClipboardSyncService>()) {
        locator<IClipboardSyncService>().reinitializeForUser();
      }
    }
    debugPrint('[Main] ✅ Session established from deep link');

    // Bring the app forward so the user sees that sign-in worked - they are
    // currently looking at a browser window.
    if (locator.isRegistered<IWindowService>()) {
      await locator<IWindowService>().showSpotlight();
    }
  } on Object catch (e) {
    debugPrint('[Main] ⚠️ Failed to handle deep link: $e');
  }
}

/// Upload a file passed on the command line, then return so main() can exit.
///
/// Uploads the file at [path] to the user's other devices.
///
/// Shared by the Windows Explorer context menu and the macOS Services entry,
/// so both send exactly the same way. [initializeAuth] is for the Windows
/// path, which runs before the app has initialised anything.
///
/// [targets] is an explicit choice, from the command line, and empty means
/// every device; null reads the "Send to devices" setting.
Future<SendFileResult> _sendSharedFile(
  String path,
  IAuthService authService, {
  bool initializeAuth = false,
  List<String>? targets,
}) async {
  try {
    // Directories are rejected by name rather than falling through to the
    // existsSync check below, which is false for a directory and would report
    // a folder that is plainly there as missing. The macOS service is declared
    // for public.data so Finder should not offer it on folders at all, but the
    // Windows path shares this function and a bundle is a directory too.
    if (FileSystemEntity.isDirectorySync(path)) {
      return (
        ok: false,
        message: 'Folders cannot be sent. Select a file instead.',
        refusal: AgentError.badRequest,
      );
    }
    final file = File(path);
    if (!file.existsSync()) {
      return (
        ok: false,
        message: 'The selected file no longer exists.',
        refusal: AgentError.badRequest,
      );
    }
    // Check the size before allocating a potentially multi-GB file in RAM.
    if (await file.length() > ClipboardLimits.maxFileBytes) {
      return (
        ok: false,
        message:
            'This file is too large. GhostCopy supports files up to '
            '${ClipboardLimits.maxFileLabel}.',
        refusal: AgentError.badRequest,
      );
    }
    if (authService.currentUserId == null) {
      return (
        ok: false,
        message: 'Open GhostCopy and sign in before sending a file.',
        refusal: AgentError.signedOut,
      );
    }

    if (initializeAuth) await authService.initialize();

    // Honour the "Send to devices" setting, so a context-menu send goes to the
    // same devices as every other send instead of always going to all of them.
    // The Windows path runs before the locator is populated, hence the fallback.
    final ISettingsService settings;
    if (locator.isRegistered<ISettingsService>()) {
      settings = locator<ISettingsService>();
    } else {
      settings = SettingsService();
      await settings.initialize();
    }
    // An explicit choice from the command line wins over the setting.
    final sendTo =
        targets?.toSet() ?? await settings.getAutoSendTargetDevices();

    final bytes = await file.readAsBytes();
    final filename = file.uri.pathSegments.last;
    final typeInfo = FileTypeService.instance.detectFromBytes(bytes, filename);
    await ClipboardRepository.instance.insertFile(
      userId: authService.currentUserId!,
      deviceType: ClipboardRepository.getCurrentDeviceType(),
      deviceName: ClipboardRepository.getCurrentDeviceName(),
      fileBytes: bytes,
      mimeType: typeInfo.mimeType,
      contentType: typeInfo.contentType,
      originalFilename: filename,
      // null, not an empty list: the repository reads null as "every device".
      targetDeviceTypes: sendTo.isEmpty ? null : sendTo.toList(),
    );

    // Counts toward the account offer like any other send. The Explorer path
    // exits before the store is registered, hence opening it here. Its own
    // try: the file has gone, and a prefs failure must not report otherwise.
    try {
      final prompts = locator.isRegistered<AccountPromptStore>()
          ? locator<AccountPromptStore>()
          : await AccountPromptStore.open();
      await prompts.recordSend();
    } on Exception catch (e) {
      debugPrint('[SendFile] Could not record the send: $e');
    }

    final where = sendTo.isEmpty
        ? 'your other devices'
        : sendTo.map(platformLabel).join(', ');
    return (ok: true, message: 'Sent $filename to $where.', refusal: null);
  } on Exception catch (e) {
    debugPrint('[SendFile] Failed to send file: $e');
    return (
      ok: false,
      message:
          'The file could not be sent. Check your connection and try '
          'again.',
      refusal: null,
    );
  }
}

/// Used by the Windows Explorer context menu. Deliberately minimal: no window,
/// no tray, no hotkey - just auth, upload, done.
Future<int> _sendFileFromCommandLine(
  String path,
  IAuthService authService,
) async {
  final result = await _sendSharedFile(path, authService, initializeAuth: true);
  final exitCode = result.ok ? 0 : 1;
  final message = result.message;
  debugPrint('[SendFile] $message');
  if (Platform.isWindows || Platform.isLinux) {
    // The same Windows toast every other notification in the app uses, in the
    // corner and in the Action Center.
    //
    // This used to call a native MessageBox, because the send-file path builds
    // no window and showToast has no overlay to draw into. It worked, but a
    // modal dialog in the middle of the screen is not what the rest of the app
    // does and not what Windows does - it had to be dismissed before anything
    // else could happen, for a message that is purely informational.
    // showSystemNotification goes straight to the notification, no window
    // needed.
    //
    // Guarded: the send has already happened, and this process has no window
    // and no tray. A notification plugin that throws must not stop it from
    // reaching exit(), or it stays resident and invisible.
    try {
      final notifications = NotificationService();
      await notifications.showSystemNotification(
        message: message,
        type: result.ok ? NotificationType.success : NotificationType.error,
      );
      // The toast is handed to Windows asynchronously; exiting the instant
      // the call returns can kill the process before it is shown.
      await Future<void>.delayed(const Duration(milliseconds: 600));
    } on Object catch (e) {
      debugPrint('[SendFile] Could not show the result notification: $e');
    }
  }
  return exitCode;
}

/// Receives files shared into GhostCopy from Finder's Share menu.
///
/// Delivered by the macOS Service, which runs inside this process and hands
/// over the file paths. Sending matches the Windows context menu: straight to
/// the default devices, with a notification rather than a staged file waiting
/// to be sent.
Future<void> _listenForSharedFiles(IAuthService authService) async {
  const channel = MethodChannel('com.ghostcopy.app/share');

  Future<void> sendAll(List<String> paths) async {
    for (final path in paths) {
      final result = await _sendSharedFile(path, authService);
      locator<INotificationService>().showToast(
        message: result.message,
        type: result.ok ? NotificationType.success : NotificationType.error,
      );
    }
  }

  channel.setMethodCallHandler((call) async {
    if (call.method == 'sendFiles') {
      await sendAll(List<String>.from(call.arguments as List));
    }
  });

  // Draining on startup covers the case where macOS launched the app purely to
  // deliver the file, so the service fired before Dart was listening.
  try {
    final pending = await channel.invokeListMethod<String>('ready');
    if (pending != null && pending.isNotEmpty) await sendAll(pending);
  } on PlatformException catch (e) {
    debugPrint('[Share] Could not drain pending shared files: $e');
  }
}

/// Add "Send with GhostCopy" to the Explorer right-click menu for all files.
///
/// Written under HKCU so no elevation is needed. `*` covers every file type.
/// The command passes the clicked path as --send-file, which main() handles
/// before any UI exists.
Future<void> _registerWindowsContextMenu(
  IWindowsPackageService packageService,
) async {
  try {
    // Inside an MSIX package this key lands in the package's private hive and
    // Explorer never reads it. The packaged entry is the
    // desktop4:FileExplorerContextMenus declaration in the manifest, backed by
    // the IExplorerCommand DLL in windows/explorer_command - registering here
    // as well would only leave a dead key behind.
    if (await packageService.isPackaged()) {
      debugPrint('[Main] Packaged: context menu comes from the manifest');
      return;
    }

    final exePath = Platform.resolvedExecutable;
    const key = r'HKCU\Software\Classes\*\shell\GhostCopySend';

    await runWindowsRegistryCommand([
      'add',
      key,
      '/ve',
      '/d',
      'Send with GhostCopy',
      '/f',
    ]);
    await runWindowsRegistryCommand([
      'add',
      key,
      '/v',
      'Icon',
      '/d',
      '"$exePath",0',
      '/f',
    ]);
    // Interpolated, NOT a raw string: r'$key' is the literal text "$key",
    // so the adjacent literals used to concatenate to `$key\command` and
    // reg rejected it as a key name with no hive. The menu entry was
    // created with its label and icon but no command subkey, so clicking
    // "Send with GhostCopy" did nothing.
    await runWindowsRegistryCommand([
      'add',
      '$key\\command',
      '/ve',
      '/d',
      '"$exePath" --send-file "%1"',
      '/f',
    ]);

    debugPrint('[Main] ✅ Registered "Send with GhostCopy" context menu');
  } on Exception catch (e) {
    debugPrint('[Main] ⚠️ Failed to register context menu: $e');
    // Non-fatal - continue app startup
  }
}

/// Register ghostcopy:// URL scheme in Windows Registry for OAuth callbacks
Future<void> _registerWindowsUrlScheme(
  IWindowsPackageService packageService,
) async {
  try {
    // Inside an MSIX package the scheme is declared by protocol_activation in
    // msix_config, and this HKCU write would be virtualized into the package's
    // own hive - so ghostcopy:// would resolve for nobody and sign-in would
    // never come back from the browser.
    if (await packageService.isPackaged()) {
      debugPrint('[Main] Packaged: ghostcopy:// comes from the manifest');
      return;
    }

    // Get the executable path
    final exePath = Platform.resolvedExecutable;

    // Register the URL protocol in Windows Registry
    // This allows ghostcopy:// links to open the app
    await runWindowsRegistryCommand([
      'add',
      r'HKCU\Software\Classes\ghostcopy',
      '/ve',
      '/d',
      'URL:GhostCopy Protocol',
      '/f',
    ]);

    await runWindowsRegistryCommand([
      'add',
      r'HKCU\Software\Classes\ghostcopy',
      '/v',
      'URL Protocol',
      '/d',
      '',
      '/f',
    ]);

    await runWindowsRegistryCommand([
      'add',
      r'HKCU\Software\Classes\ghostcopy\shell\open\command',
      '/ve',
      '/d',
      '"$exePath" "%1"',
      '/f',
    ]);

    debugPrint(
      '[Main] ✅ Registered ghostcopy:// URL scheme in Windows Registry',
    );
  } on Exception catch (e) {
    debugPrint('[Main] ⚠️ Failed to register URL scheme: $e');
    // Non-fatal - continue app startup
  }
}

// Spotlight screen now imported from ui/screens/spotlight_screen.dart
