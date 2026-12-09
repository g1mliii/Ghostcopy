import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../services/crash_reporting_service.dart';
import '../services/packaged_app_data.dart';
import '../services/reinstall_keychain_reset.dart';
import '../services/single_instance.dart';
import '../ui/screens/distribution_onboarding.dart';

/// The gates `main()` passes before the app proper starts, in order.
///
/// Each one decides whether, and how, the app may start at all - packaged data
/// moved, the one desktop instance, setup accepted - so their ordering is
/// load-bearing and each dependency is injectable for tests. Adapted from the
/// parallel attempt in #156.
///
/// [R] is the crash reporter type [runAppMain] needs.
class AppLaunch<R extends ICrashReportingService> {
  /// [createCrashReporting] builds this launch's reporter, which wraps
  /// [runAppMain] - the app proper, given the launch arguments and that
  /// reporter. The rest default to the real platform calls: [isDesktop] and
  /// [isIOS] pick the platform path, [preparePackagedAppData] moves a Store
  /// install's data, [ensureBindingInitialized] starts the Flutter binding,
  /// [clearIosKeychain] drops a deleted install's Keychain items,
  /// [acquireSingleInstance] claims the one desktop instance,
  /// [onSecondaryInstance] runs when another instance already has it (exits by
  /// default), and [ensureConsent] runs first-run setup when needed.
  AppLaunch({
    required this._createCrashReporting,
    required this._runAppMain,
    bool Function()? isDesktop,
    bool Function()? isIOS,
    Future<void> Function()? preparePackagedAppData,
    VoidCallback? ensureBindingInitialized,
    Future<void> Function()? clearIosKeychain,
    Future<bool> Function(List<String> args)? acquireSingleInstance,
    void Function()? onSecondaryInstance,
    Future<void> Function({required bool headless})? ensureConsent,
  }) : _isDesktop =
           isDesktop ??
           (() => Platform.isWindows || Platform.isMacOS || Platform.isLinux),
       _isIOS = isIOS ?? (() => Platform.isIOS),
       _preparePackagedAppData =
           preparePackagedAppData ?? PackagedAppData.prepare,
       _ensureBindingInitialized =
           ensureBindingInitialized ?? WidgetsFlutterBinding.ensureInitialized,
       _clearIosKeychain =
           clearIosKeychain ?? clearKeychainLeftByEarlierInstall,
       _acquireSingleInstance =
           acquireSingleInstance ?? SingleInstance.instance.acquire,
       _onSecondaryInstance = onSecondaryInstance ?? (() => exit(0)),
       _ensureConsent = ensureConsent ?? ensureDistributionConsent;

  final R Function() _createCrashReporting;
  final Future<void> Function(List<String> args, R crashReporting) _runAppMain;
  final bool Function() _isDesktop;
  final bool Function() _isIOS;
  final Future<void> Function() _preparePackagedAppData;
  final VoidCallback _ensureBindingInitialized;
  final Future<void> Function() _clearIosKeychain;
  final Future<bool> Function(List<String> args) _acquireSingleInstance;
  final void Function() _onSecondaryInstance;
  final Future<void> Function({required bool headless}) _ensureConsent;

  /// Pass the gates for the launch arguments [args], then run the app inside
  /// crash reporting, so an error that stops it coming up is reported too.
  Future<void> launch(List<String> args) async {
    // First of all, before Sentry opens its crash database or anything opens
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

    // Only one desktop instance may run. Without this, the ghostcopy://
    // registry entry starts a whole second app every time Google OAuth
    // redirects back - second window, second tray icon, second hotkey - and
    // the callback lands in that new process, so the running app never signs
    // in and the browser sits on the callback page forever.
    //
    // --send-file is exempt: it is a headless one-shot that uploads and exits
    // without any UI, so a second process there is harmless and simpler.
    final headless = args.contains('--send-file');
    if (_isDesktop() && !headless) {
      if (!await _acquireSingleInstance(args)) {
        // Arguments were handed to the running instance; nothing else to do.
        _onSecondaryInstance();
        return;
      }
    }

    await _ensureConsent(headless: headless);

    // No diagnostics SDK starts from a local receipt alone. It follows the
    // server's classification: on for an allowed, opted-in independent adult,
    // off for anything else.
    final crashReporting = _createCrashReporting();
    return crashReporting.run(() {
      if (stopped case (final error, final stack)) {
        Error.throwWithStackTrace(error, stack);
      }
      return _runAppMain(args, crashReporting);
    });
  }
}
