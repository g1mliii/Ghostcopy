import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../locator.dart';
import '../repositories/clipboard_repository.dart';
import '../services/account_prompt_store.dart';
import '../services/agent_command_handler.dart';
import '../services/app_review_service.dart';
import '../services/app_update_service.dart';
import '../services/auth_service.dart';
import '../services/auto_start_service.dart';
import '../services/clipboard_sync_service.dart';
import '../services/cloud_consent_service.dart';
import '../services/command_line_tool_service.dart';
import '../services/crash_reporting_service.dart';
import '../services/desktop_push_service.dart';
import '../services/device_service.dart';
import '../services/diagnostic_file_log.dart';
import '../services/distribution_consent_service.dart';
import '../services/fcm_service.dart';
import '../services/game_mode_service.dart';
import '../services/hotkey_service.dart';
import '../services/impl/auth_service.dart';
import '../services/impl/clipboard_sync_service.dart';
import '../services/impl/game_mode_service.dart';
import '../services/impl/hotkey_service.dart';
import '../services/impl/lifecycle_controller.dart';
import '../services/impl/linux_auto_start_service.dart';
import '../services/impl/linux_clipboard_reader.dart';
import '../services/impl/linux_hotkey_service.dart';
import '../services/impl/linux_power_service.dart';
import '../services/impl/macos_push_service.dart';
import '../services/impl/notification_service.dart';
import '../services/impl/pkce_verifier_store.dart';
import '../services/impl/security_service.dart';
import '../services/impl/system_power_service.dart';
import '../services/impl/transformer_service.dart';
import '../services/impl/tray_service.dart';
import '../services/impl/window_service.dart';
import '../services/impl/windows_package_service.dart';
import '../services/impl/windows_push_service.dart';
import '../services/lifecycle_controller.dart';
import '../services/notification_service.dart';
import '../services/obsidian_service.dart';
import '../services/packaged_app_data.dart';
import '../services/public_backend_config.dart';
import '../services/push_notification_service.dart';
import '../services/reinstall_keychain_reset.dart';
import '../services/security_service.dart';
import '../services/settings_service.dart';
import '../services/single_instance.dart';
import '../services/system_power_service.dart';
import '../services/temp_file_service.dart';
import '../services/timeout_http_client.dart';
import '../services/transformer_service.dart';
import '../services/tray_service.dart';
import '../services/url_shortener_service.dart';
import '../services/webhook_service.dart';
import '../services/window_service.dart';
import '../services/windows_package_service.dart';
import '../ui/screens/distribution_onboarding.dart';
import '../ui/theme/appearance.dart';
import '../ui/theme/colors.dart';
import '../utils/file_picker_setup.dart';
import '../utils/windows_working_set.dart';

/// Callbacks wired from `main.dart` into [AppStartup] for app-entry features
/// (deep links, CLI file sends, Windows registry setup, FCM background entry
/// point, and root widget construction).
class AppStartupHooks {
  /// Creates startup hooks supplied by `main.dart`.
  ///
  /// [acceptAuthCallbackUri] filters deep-link URIs accepted by Supabase's
  /// session detector.
  /// [takeEarlyEmailLink] drains any email deep link captured before auth
  /// initialized.
  /// [handleDeepLinkArgs] processes `ghostcopy://` callback arguments.
  /// [sendFileFromCommandLine] handles one-shot `--send-file` launches.
  /// [sendSharedFile] sends a file requested via the local agent protocol.
  /// [invokeSendClipboard] triggers the Linux Wayland send-clipboard shortcut.
  /// [registerWindowsUrlScheme] registers `ghostcopy://` for unpackaged
  /// Windows installs.
  /// [registerWindowsContextMenu] registers the Windows Explorer verb for
  /// unpackaged installs.
  /// [firebaseBackgroundHandler] handles background FCM messages on mobile.
  /// [buildDesktopApp] constructs the desktop root widget.
  /// [buildMobileApp] constructs the mobile root widget.
  const AppStartupHooks({
    required this.acceptAuthCallbackUri,
    required this.takeEarlyEmailLink,
    required this.handleDeepLinkArgs,
    required this.sendFileFromCommandLine,
    required this.sendSharedFile,
    required this.invokeSendClipboard,
    required this.registerWindowsUrlScheme,
    required this.registerWindowsContextMenu,
    required this.firebaseBackgroundHandler,
    required this.buildDesktopApp,
    required this.buildMobileApp,
  });

  final bool Function(Uri uri) acceptAuthCallbackUri;
  final String? Function() takeEarlyEmailLink;
  final Future<void> Function(List<String> args) handleDeepLinkArgs;
  final Future<int> Function(String filePath, IAuthService authService)
  sendFileFromCommandLine;
  final Future<SendFileResult> Function(
    String filePath,
    IAuthService authService, {
    List<String>? targets,
  })
  sendSharedFile;
  final VoidCallback invokeSendClipboard;
  final Future<void> Function(IWindowsPackageService packageService)
  registerWindowsUrlScheme;
  final Future<void> Function(IWindowsPackageService packageService)
  registerWindowsContextMenu;
  final Future<void> Function(RemoteMessage message) firebaseBackgroundHandler;
  final Widget Function({required bool launchedAtStartup}) buildDesktopApp;
  final Widget Function({
    required Future<String?>? fcmTokenFuture,
    required StreamSubscription<String>? tokenRefreshSubscription,
    required StreamSubscription<RemoteMessage>? foregroundMessageSubscription,
    required StreamSubscription<RemoteMessage>? messageOpenedAppSubscription,
  })
  buildMobileApp;
}

/// Orchestrates application bootstrap and startup failure isolation.
///
/// The pre-app launch gates ([launch]) and individual resilience helpers
/// ([startAuthAndDevice], [recoverSession], [syncAutoStart]) accept injectable
/// dependencies so startup failure modes can be tested directly without
/// launching the full Flutter engine.
class AppStartup {
  /// Creates an [AppStartup] coordinator with optional overrides for testing.
  ///
  /// [isDesktop] reports whether the current platform uses desktop startup.
  /// [isIOS] reports whether the current platform is iOS.
  /// [preparePackagedAppData] migrates/validates MSIX local data before the
  /// engine starts.
  /// [ensureBindingInitialized] initializes the Flutter widget binding.
  /// [clearIosKeychain] clears leftover Keychain state on fresh iOS installs.
  /// [acquireSingleInstance] enforces single-instance desktop launches.
  /// [onSecondaryInstance] runs when another desktop instance already owns the
  /// loopback socket (defaults to exiting with code 0).
  /// [ensureConsent] runs the pre-cloud distribution consent gate.
  /// [createCrashReporting] builds the crash reporting service for this launch.
  /// [runAppMain] executes post-consent service wiring and `runApp`.
  AppStartup({
    bool Function()? isDesktop,
    bool Function()? isIOS,
    Future<void> Function()? preparePackagedAppData,
    VoidCallback? ensureBindingInitialized,
    Future<void> Function()? clearIosKeychain,
    Future<bool> Function(List<String> args)? acquireSingleInstance,
    Never Function()? onSecondaryInstance,
    Future<void> Function({required bool headless})? ensureConsent,
    ICrashReportingService Function()? createCrashReporting,
    this._runAppMain,
  }) : _isDesktop = isDesktop ?? isDesktopPlatform,
       _isIOS = isIOS ?? (() => Platform.isIOS),
       _preparePackagedAppData =
           preparePackagedAppData ?? PackagedAppData.prepare,
       _ensureBindingInitialized =
           ensureBindingInitialized ?? WidgetsFlutterBinding.ensureInitialized,
       _clearIosKeychain =
           clearIosKeychain ?? clearKeychainLeftByEarlierInstall,
       _acquireSingleInstance =
           acquireSingleInstance ?? SingleInstance.instance.acquire,
       _onSecondaryInstance = onSecondaryInstance ?? _defaultSecondaryExit,
       _ensureConsent = ensureConsent ?? ensureDistributionConsent,
       _createCrashReporting =
           createCrashReporting ??
           (() => SentryCrashReportingService(
             deferUntilAuthorized: true,
             authorization: CloudConsentService.authorization,
           ));

  static Never _defaultSecondaryExit() => exit(0);

  final bool Function() _isDesktop;
  final bool Function() _isIOS;
  final Future<void> Function() _preparePackagedAppData;
  final VoidCallback _ensureBindingInitialized;
  final Future<void> Function() _clearIosKeychain;
  final Future<bool> Function(List<String> args) _acquireSingleInstance;
  final void Function() _onSecondaryInstance;
  final Future<void> Function({required bool headless}) _ensureConsent;
  final ICrashReportingService Function() _createCrashReporting;
  final Future<void> Function(
    List<String> args,
    ICrashReportingService crashReporting,
  )?
  _runAppMain;

  /// Returns whether the host OS uses the desktop startup path.
  static bool isDesktopPlatform() =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  /// Runs the pre-engine launch gates and hands off to [runAppMain] inside
  /// crash reporting.
  ///
  /// [args] are the command-line arguments passed to `main`.
  /// [hooks] supplies `main.dart` callbacks when the default [runAppMain] is
  /// used.
  Future<void> launch(List<String> args, {AppStartupHooks? hooks}) async {
    // Before WidgetsFlutterBinding so no plugin can open a path or read/write
    // a file: a Store install keeps its data in its own package folders, which
    // Windows deletes with it. A no-op everywhere else. See PackagedAppData.
    //
    // It has to run before Sentry is up, so a failure that must stop startup -
    // a move that could not be put back - is kept and rethrown inside crash
    // reporting below. Otherwise the app would not open and nothing would say
    // why.
    (Object, StackTrace)? stopped;
    try {
      await _preparePackagedAppData();
    } on PackagedAppDataRecoveryException catch (e, stack) {
      stopped = (e, stack);
    }

    _ensureBindingInitialized();
    // Preserve fresh-install Keychain detection before onboarding writes
    // preferences.
    if (_isIOS()) await _clearIosKeychain();

    // Only one desktop instance may run. --send-file is exempt: it is a
    // headless one-shot that uploads and exits without any UI.
    final isSendFile = args.contains('--send-file');
    if (_isDesktop() && !isSendFile) {
      final isPrimary = await _acquireSingleInstance(args);
      if (!isPrimary) {
        _onSecondaryInstance();
        return;
      }
    }

    await _ensureConsent(headless: isSendFile);

    // No diagnostics SDK starts from a local receipt alone. It follows the
    // server's classification: on for an allowed, opted-in independent adult,
    // off for anything else.
    final crashReporting = _createCrashReporting();
    return crashReporting.run(() {
      if (stopped case (final error, final stack)) {
        Error.throwWithStackTrace(error, stack);
      }
      final appMain = _runAppMain;
      if (appMain != null) {
        return appMain(args, crashReporting);
      }
      if (hooks == null) {
        throw StateError(
          'AppStartup.launch requires AppStartupHooks when runAppMain is omitted.',
        );
      }
      return runProductionAppMain(
        args: args,
        crashReporting: crashReporting as SentryCrashReportingService,
        hooks: hooks,
      );
    });
  }

  /// Synchronizes the saved auto-start preference with the OS startup setting
  /// unless the OS or policy locks it.
  ///
  /// [settingsService] supplies the saved user preference.
  /// [autoStartService] inspects and updates the OS startup registration.
  /// [crashReporting] records any unexpected failure so startup continues.
  static Future<void> syncAutoStart({
    required ISettingsService settingsService,
    required IAutoStartService autoStartService,
    required ICrashReportingService crashReporting,
  }) async {
    try {
      final autoStartEnabled = await settingsService.getAutoStartEnabled();
      final systemAutoStartEnabled = await autoStartService.isEnabled();
      // Not while Task Manager or a policy holds it: the request cannot change
      // anything, so it only cost a blocking WinRT call on every launch - and
      // once the user turned it back on in Task Manager, a saved "off" would
      // undo that the next time the app started.
      final autoStartLocked =
          await autoStartService.lock() != AutoStartLock.none;
      if (!autoStartLocked && autoStartEnabled != systemAutoStartEnabled) {
        if (autoStartEnabled) {
          await autoStartService.enable();
        } else {
          await autoStartService.disable();
        }
      }
    } on Object catch (error, stackTrace) {
      unawaited(
        crashReporting.reportHandled(
          error,
          stackTrace,
          context: 'auto_start_sync',
        ),
      );
    }
  }

  /// Runs the production post-consent service initialization and launches the
  /// Flutter widget tree.
  ///
  /// [args] are the command-line arguments passed to `main`.
  /// [crashReporting] is the active [SentryCrashReportingService] registered
  /// into `locator`.
  /// [hooks] supplies the `main.dart` deep-link, file-send, registry, FCM, and
  /// widget callbacks.
  static Future<void> runProductionAppMain({
    required List<String> args,
    required SentryCrashReportingService crashReporting,
    required AppStartupHooks hooks,
  }) async {
    WidgetsFlutterBinding.ensureInitialized();
    locator.registerSingleton<SentryCrashReportingService>(crashReporting);

    // Flutter's image cache defaults to 100MB / 1000 images, which is sized for
    // an app that scrolls through photos. This one shows small history
    // thumbnails and at most one preview, so the default is a ceiling it would
    // never need but could still reach - decoded clipboard images are large.
    PaintingBinding.instance.imageCache
      ..maximumSizeBytes = 24 << 20
      ..maximumSize = 100;

    // debugPrint is NOT stripped from release builds - silence it in release
    // unless DiagnosticFileLog opted in on Windows/macOS.
    if (kReleaseMode) {
      if (DiagnosticFileLog.enabled &&
          (Platform.isWindows || Platform.isMacOS)) {
        debugPrint = DiagnosticFileLog.print;
        unawaited(DiagnosticFileLog.open());
      } else {
        debugPrint = (message, {wrapWidth}) {};
      }
    }

    // Suppress known RawKeyboard assertion on Windows
    // (https://github.com/flutter/flutter/issues/93594).
    if (Platform.isWindows) {
      final reportError = FlutterError.onError;
      FlutterError.onError = (details) {
        if (details.exception is AssertionError &&
            details.exception.toString().contains('RawKeyDownEvent') &&
            details.exception.toString().contains('_keysPressed.isNotEmpty')) {
          debugPrint(
            '[Main] ⚠️ Suppressed RawKeyboard assertion (known Windows issue)',
          );
          return;
        }
        if (reportError != null) {
          reportError(details);
        } else {
          FlutterError.presentError(details);
        }
      };
    }

    final launchedAtStartup = args.contains('--launched-at-startup');

    // Start periodic cleanup timer (every 15 minutes)
    TempFileService.instance.startPeriodicCleanup();

    // Sweep last session's temp files without holding startup.
    unawaited(
      TempFileService.instance.cleanupTempFiles().catchError((Object e) {
        debugPrint('[Main] ⚠️ Temp file cleanup failed: $e');
      }),
    );

    final pkceStore = PkceVerifierStore();
    final windowsPackage = WindowsPackageService();

    // PARALLEL GROUP 1: Independent startup operations
    await Future.wait([
      Supabase.initialize(
        url: PublicBackendConfig.url,
        publishableKey: PublicBackendConfig.publishableKey,
        httpClient: TimeoutHttpClient(),
        authOptions: FlutterAuthClientOptions(
          detectSessionInUriPredicate: hooks.acceptAuthCallbackUri,
          pkceAsyncStorage: pkceStore,
        ),
      ),
      if (Platform.isWindows) hooks.registerWindowsUrlScheme(windowsPackage),
      if (Platform.isWindows) hooks.registerWindowsContextMenu(windowsPackage),
    ]);

    // Initialize services that depend on Supabase
    CloudConsentService.currentAccessToken = () =>
        Supabase.instance.client.auth.currentSession?.accessToken;
    final deviceService = DeviceService();
    final authService = AuthService(
      deviceService: deviceService,
      pkceStore: pkceStore,
      beforeGuestCreation: CloudConsentService.instance.beforeGuestCreation,
      beforeAccountChange: crashReporting.pauseForAccountChange,
      recreateGuestAfterSignOut: () => !CloudConsentService.parentManaged.value,
      pauseCloudSetup: () async {
        final prefs = await loadConsentPreferences();
        await prefs.setBool(IDistributionConsentService.cloudPausedKey, true);
      },
      beforeIndependentAuth: () async {
        if (CloudConsentService.parentManaged.value) {
          throw Exception(
            'Use parent-managed setup and device linking for this account.',
          );
        }
      },
      authorizeCloud: () async {
        final session = Supabase.instance.client.auth.currentSession;
        if (session == null) throw Exception('Sign in required.');
        final consent = await CloudConsentService.instance.authorize(
          session.accessToken,
        );
        if (!consent.allowed) throw Exception('Cloud authorization required.');
      },
    );

    locator
      ..registerSingleton<IAuthService>(authService)
      ..registerSingleton<IDeviceService>(deviceService);

    // One-shot Explorer context menu send ("Send with GhostCopy").
    final sendFileIndex = args.indexOf('--send-file');
    if (sendFileIndex != -1 && sendFileIndex + 1 < args.length) {
      final result = await hooks.sendFileFromCommandLine(
        args[sendFileIndex + 1],
        authService,
      );
      exit(result);
    }

    // PARALLEL GROUP 2: Guarded Auth and Device initialization
    if (isDesktopPlatform()) {
      await startAuthAndDevice(authService, deviceService, crashReporting);
    } else {
      await deviceService.initialize();
    }

    // Redeem any email link that arrived while Supabase was initializing.
    final earlyEmailLink = hooks.takeEarlyEmailLink();
    if (earlyEmailLink != null) {
      unawaited(hooks.handleDeepLinkArgs([earlyEmailLink]));
    }

    if (isDesktopPlatform()) {
      final trayService = TrayService();
      final hotkeyService = LinuxClipboardReader.isWayland
          ? LinuxHotkeyService(onSendClipboard: hooks.invokeSendClipboard)
          : HotkeyService();
      final gameModeService = GameModeService();
      final settingsService = SettingsService();
      final autoStartService = Platform.isLinux
          ? LinuxAutoStartService()
          : AutoStartService(windowsPackageService: windowsPackage);
      final clipboardRepository = ClipboardRepository.instance;

      locator
        ..registerSingleton<ITrayService>(trayService)
        ..registerSingleton<IHotkeyService>(hotkeyService)
        ..registerSingleton<IGameModeService>(gameModeService)
        ..registerSingleton<ISettingsService>(settingsService)
        ..registerSingleton<IAutoStartService>(autoStartService)
        ..registerSingleton<IClipboardRepository>(clipboardRepository);

      if (Platform.isMacOS) {
        locator
          ..registerSingleton<IAppUpdateService>(AppUpdateService())
          ..registerSingleton<ICommandLineToolService>(
            CommandLineToolService(),
          );
      }
      unawaited(prepareFilePicker(isMacOS: Platform.isMacOS));

      final securityService = SecurityService();
      final transformerService = TransformerService();
      final pushNotificationService = PushNotificationService();
      final urlShortenerService = UrlShortenerService();
      final webhookService = WebhookService();
      final obsidianService = ObsidianService();

      locator
        ..registerSingleton<ISecurityService>(securityService)
        ..registerSingleton<ITransformerService>(transformerService)
        ..registerSingleton<IPushNotificationService>(pushNotificationService)
        ..registerSingleton<IUrlShortenerService>(urlShortenerService)
        ..registerSingleton<IWebhookService>(webhookService)
        ..registerSingleton<IObsidianService>(obsidianService);

      await settingsService.initialize();
      locator.registerSingleton<AccountPromptStore>(
        await AccountPromptStore.open(),
      );

      final notificationService = NotificationService(
        gameModeService: gameModeService,
      );
      locator.registerSingleton<INotificationService>(notificationService);

      final clipboardSyncService = ClipboardSyncService(
        clipboardRepository: clipboardRepository,
        settingsService: settingsService,
        securityService: securityService,
        notificationService: notificationService,
        gameModeService: gameModeService,
        urlShortenerService: urlShortenerService,
        webhookService: webhookService,
        obsidianService: obsidianService,
      );

      // PARALLEL GROUP 3: ClipboardSync and SystemPower
      final systemPowerService = Platform.isLinux
          ? LinuxPowerService()
          : SystemPowerService();
      await Future.wait([
        clipboardSyncService.initialize(),
        systemPowerService.initialize(),
      ]);

      locator
        ..registerSingleton<IClipboardSyncService>(clipboardSyncService)
        ..registerSingleton<ISystemPowerService>(systemPowerService);

      if (authService.currentUser == null) {
        unawaited(
          recoverSession(
            authService,
            deviceService,
            onRecovered: clipboardSyncService.reinitializeForUser,
          ),
        );
      }

      final lifecycleController = LifecycleController(
        clipboardSyncService: clipboardSyncService,
        settingsService: settingsService,
      );
      locator.registerSingleton<ILifecycleController>(lifecycleController);
      await lifecycleController.initialize();

      final windowService = WindowService(
        lifecycleController: lifecycleController,
      );
      locator.registerSingleton<IWindowService>(windowService);
      notificationService.attachWindowService(windowService);

      setupLocator();

      // PARALLEL GROUP 4: Independent UI services
      await Future.wait([
        autoStartService.initialize(),
        windowService.initialize(),
        trayService.initialize(),
      ]);

      await syncAutoStart(
        settingsService: settingsService,
        autoStartService: autoStartService,
        crashReporting: crashReporting,
      );

      unawaited(hooks.handleDeepLinkArgs(args));

      locator.registerSingleton<IAgentCommandHandler>(
        AgentCommandHandler(
          authService: authService,
          clipboardRepository: locator<IClipboardRepository>(),
          deviceService: deviceService,
          settingsService: locator<ISettingsService>(),
          sendFile: (path, targets) =>
              hooks.sendSharedFile(path, authService, targets: targets),
          accountPromptStore: locator.maybeGet<AccountPromptStore>(),
        ),
      );
      SingleInstance.instance.commandHandler =
          locator<IAgentCommandHandler>().handle;

      SingleInstance.instance.listen((forwarded) {
        unawaited(hooks.handleDeepLinkArgs(forwarded.split(' ')));
        final isExplorerSend = forwarded.contains('--send-file');
        if (!isExplorerSend) {
          debugPrint('[Main] Second launch - showing Spotlight');
          unawaited(locator<IWindowService>().showSpotlight());
        }
      });

      unawaited(
        Future<void>.delayed(windowsStartupTrimDelay, () async {
          if (windowService.isVisible) return;
          await trimWindowsWorkingSet();
        }),
      );

      unawaited(
        startDesktopPush(
          settings: locator<ISettingsService>(),
          devices: deviceService,
          auth: authService,
          sync: clipboardSyncService,
          lifecycle: lifecycleController,
        ),
      );

      if (!windowService.isVisible) lifecycleController.enterTrayMode();

      runApp(hooks.buildDesktopApp(launchedAtStartup: launchedAtStartup));
    } else {
      FcmService? fcmService;
      Future<String?>? fcmTokenFuture;
      // ignore: cancel_subscriptions - Subscriptions are cancelled in MyApp.dispose()
      StreamSubscription<String>? tokenRefreshSubscription;
      // ignore: cancel_subscriptions - Subscriptions are cancelled in MyApp.dispose()
      StreamSubscription<RemoteMessage>? foregroundMessageSubscription;
      // ignore: cancel_subscriptions - Subscriptions are cancelled in MyApp.dispose()
      StreamSubscription<RemoteMessage>? messageOpenedAppSubscription;

      final settingsService = SettingsService();
      await Future.wait([
        ClipboardRepository.initializeDeviceName(),
        settingsService.initialize(),
      ]);
      appAppearance.value = await settingsService.getThemeMode();
      debugPrint('[App] ✅ Settings service initialized for mobile');
      final accountPromptStore = await AccountPromptStore.open();
      locator
        ..registerSingleton<ISettingsService>(settingsService)
        ..registerSingleton<AccountPromptStore>(accountPromptStore)
        ..registerSingleton<IAppReviewService>(
          AppReviewService(await loadConsentPreferences()),
        )
        ..registerSingleton<IClipboardRepository>(ClipboardRepository.instance)
        ..registerSingleton<ISecurityService>(SecurityService())
        ..registerSingleton<ITransformerService>(TransformerService());

      try {
        await Firebase.initializeApp();
        await FirebaseMessaging.instance.setAutoInitEnabled(true);
        debugPrint('[App] ✅ Firebase initialized for mobile');

        FirebaseMessaging.onBackgroundMessage(hooks.firebaseBackgroundHandler);
        debugPrint('[App] ✅ Firebase background message handler registered');

        fcmService = FcmService();
        await fcmService.initialize();

        locator.registerSingleton<IFcmService>(fcmService);

        if (Platform.isAndroid) {
          final channel = AndroidNotificationChannel(
            'clipboard_sync',
            'Clipboard Sync',
            description: 'Notifications for clipboard synchronization',
            importance: Importance.high,
            playSound: false,
            enableVibration: false,
          );

          final flutterLocalNotificationsPlugin =
              FlutterLocalNotificationsPlugin();

          await flutterLocalNotificationsPlugin
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >()
              ?.createNotificationChannel(channel);

          debugPrint(
            '[App] ✅ Android notification channel created: clipboard_sync',
          );
        }

        fcmTokenFuture = fcmService.getToken().then((token) {
          debugPrint(
            token != null
                ? '[App] FCM token ready'
                : '[App] ⚠️ No FCM token - push will not arrive',
          );
          return token;
        });

        unawaited(
          fcmTokenFuture.catchError((Object e) {
            debugPrint('[App] ⚠️ FCM token fetch failed: $e');
            return null;
          }),
        );

        tokenRefreshSubscription = fcmService.tokenRefreshStream.listen((
          newToken,
        ) async {
          debugPrint('[App] 🔄 FCM token refreshed, updating device...');
          try {
            await deviceService.registerCurrentDevice(fcmToken: newToken);
          } on Exception catch (e) {
            debugPrint('[App] ⚠️ Could not store refreshed FCM token: $e');
          }
        });

        foregroundMessageSubscription = FirebaseMessaging.onMessage.listen((
          message,
        ) {
          debugPrint('[FCM Foreground] Received message: ${message.messageId}');
          final clipboardContent =
              (message.data['clipboard_content'] as String?) ?? '';
          final deviceType =
              (message.data['device_type'] as String?) ?? 'Another device';
          if (clipboardContent.isNotEmpty) {
            debugPrint(
              '[FCM Foreground] Auto-copying content from $deviceType to clipboard',
            );
          }
        });

        messageOpenedAppSubscription = FirebaseMessaging.onMessageOpenedApp
            .listen((message) {
              debugPrint('[FCM Tap] Notification tapped: ${message.messageId}');
              final clipboardContent =
                  (message.data['clipboard_content'] as String?) ?? '';
              if (clipboardContent.isNotEmpty) {
                debugPrint(
                  '[FCM Tap] Handling notification tap with clipboard content',
                );
              }
            });
      } on Exception catch (e) {
        debugPrint(
          '[App] ⚠️  Firebase initialization skipped (not configured): $e',
        );
        debugPrint(
          '[App] Push notifications will not work until Firebase is configured',
        );
      }

      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setSystemUIOverlayStyle(
        appearanceOverlayStyle(isLight: GhostColors.isLight),
      );

      runApp(
        hooks.buildMobileApp(
          fcmTokenFuture: fcmTokenFuture,
          tokenRefreshSubscription: tokenRefreshSubscription,
          foregroundMessageSubscription: foregroundMessageSubscription,
          messageOpenedAppSubscription: messageOpenedAppSubscription,
        ),
      );
    }
  }
}

/// Initializes auth and device services, then registers the current device if
/// a session exists, without ever letting failures abort desktop startup.
///
/// [authService] initializes the user session.
/// [deviceService] initializes local device identity and registers the device.
/// [crashReporting] records handled failures without blocking startup.
@visibleForTesting
Future<void> startAuthAndDevice(
  IAuthService authService,
  IDeviceService deviceService,
  ICrashReportingService crashReporting,
) async {
  // Reports below are not awaited: on Windows they go out over HTTP, and this
  // runs before the tray and hotkey exist, so an offline launch - the case
  // these guards are for - would otherwise stall on them.
  try {
    await Future.wait([authService.initialize(), deviceService.initialize()]);
  } on Object catch (error, stackTrace) {
    unawaited(
      crashReporting.reportHandled(
        error,
        stackTrace,
        context: 'auth_and_device_init',
      ),
    );
  }

  // Checked rather than assumed: the guard above means reaching here proves
  // nothing about the session. registerCurrentDevice would only return false
  // without one, but skipping it says why in the log.
  if (authService.currentUser == null) {
    debugPrint(
      '[Main] ⚠️ No session after init - skipping device registration',
    );
    return;
  }

  try {
    await deviceService.registerCurrentDevice();
  } on Object catch (error, stackTrace) {
    unawaited(
      crashReporting.reportHandled(
        error,
        stackTrace,
        context: 'register_current_device',
      ),
    );
  }
}

// ignore: cancel_subscriptions - lives as long as the app does
StreamSubscription<AuthState>? _desktopPushAuthSubscription;

/// Lets OS push stand in for the tray's realtime connection on macOS (FCM)
/// and packaged Windows builds (WNS).
///
/// [settings] checks whether desktop push is enabled.
/// [devices] registers push tokens on the current device row.
/// [auth] re-registers the token when the signed-in account changes.
/// [sync] receives push wakeups.
/// [lifecycle] coordinates tray-mode realtime handoff.
Future<void> startDesktopPush({
  required ISettingsService settings,
  required IDeviceService devices,
  required IAuthService auth,
  required IClipboardSyncService sync,
  required ILifecycleController lifecycle,
}) async {
  if (!Platform.isMacOS && !Platform.isWindows) return;
  try {
    if (!await settings.isDesktopPushEnabled()) return;
    final push = Platform.isMacOS
        ? MacPushService(deviceService: devices)
        : WindowsPushService(deviceService: devices);
    final coordinator = DesktopPushCoordinator(
      push: push,
      sync: sync,
      lifecycle: lifecycle,
    );
    if (!await coordinator.start()) {
      push.dispose();
      return;
    }
    var userId = auth.currentUserId;
    await _desktopPushAuthSubscription?.cancel();
    _desktopPushAuthSubscription = auth.authStateChanges.listen((state) {
      final id = state.session?.user.id;
      if (id == null || id == userId) return;
      userId = id;
      unawaited(push.reregister());
    });
    debugPrint('[Main] ✅ Desktop push started');
  } on Object catch (e) {
    debugPrint('[Main] Desktop push unavailable: $e');
  }
}

/// Retries anonymous sign-in after a launch that started without a session.
///
/// [authService] retries initialization until a session exists.
/// [deviceService] registers the current device once a session is recovered.
/// [onRecovered] rebinds realtime/sync listeners after recovery.
/// [backoff] configures the retry delay schedule.
@visibleForTesting
Future<void> recoverSession(
  IAuthService authService,
  IDeviceService deviceService, {
  required void Function() onRecovered,
  List<Duration> backoff = const [
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(minutes: 1),
    Duration(minutes: 2),
    Duration(minutes: 5),
  ],
}) async {
  for (var attempt = 0; ; attempt++) {
    await Future<void>.delayed(backoff[min(attempt, backoff.length - 1)]);
    if (authService.currentUser != null) return;
    try {
      await authService.initialize();
    } on Object catch (e) {
      debugPrint('[Main] Session retry ${attempt + 1} failed: $e');
      continue;
    }
    if (authService.currentUser == null) continue;

    debugPrint('[Main] ✅ Session recovered after ${attempt + 1} retries');
    try {
      await deviceService.registerCurrentDevice();
    } on Object catch (e) {
      debugPrint('[Main] Device registration after recovery failed: $e');
    }
    onRecovered();
    return;
  }
}
