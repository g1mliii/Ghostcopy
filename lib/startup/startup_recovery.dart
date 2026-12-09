import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../services/auth_service.dart';
import '../services/auto_start_service.dart';
import '../services/crash_reporting_service.dart';
import '../services/device_service.dart';
import '../services/settings_service.dart';

/// The parts of desktop startup that must not stop the app coming up.
///
/// Moved out of main.dart so their failure handling can be tested without a
/// Flutter engine, Supabase or a window. An `await` before the app is
/// reachable is load-bearing (tasks/lessons.md, 2026-09-25): anything optional
/// goes through [optionalStep], which reports and continues.
class StartupRecovery {
  /// [crashReporting] receives every failure this absorbs, as a handled
  /// error. [recoveryBackoff] spaces [recoverSession]'s attempts; its last
  /// entry repeats.
  const StartupRecovery(
    this._crashReporting, {
    this.recoveryBackoff = const [
      Duration(seconds: 15),
      Duration(seconds: 30),
      Duration(minutes: 1),
      Duration(minutes: 2),
      Duration(minutes: 5),
    ],
  });

  final ICrashReportingService _crashReporting;

  /// Delays between [recoverSession]'s attempts, the last one repeating.
  final List<Duration> recoveryBackoff;

  /// Run [step], and if it throws anything at all, report it under [context]
  /// and carry on. Returns whether it completed.
  ///
  /// [context] names the step in the report and must not contain clipboard
  /// content. The report is not awaited: on Windows it goes out over HTTP,
  /// and these steps run before the tray and hotkey exist, so an offline
  /// launch - the case the guard is for - would otherwise stall on it.
  Future<bool> optionalStep(
    String context,
    Future<void> Function() step,
  ) async {
    try {
      await step();
      return true;
      // Object, not Exception: a StateError escaping here is exactly what
      // left 1.0.x running with no tray icon (lessons.md, 2026-09-25).
    } on Object catch (error, stackTrace) {
      unawaited(
        _crashReporting.reportHandled(error, stackTrace, context: context),
      );
      return false;
    }
  }

  /// Sign in and register this device, without letting either stop startup.
  ///
  /// Both steps are things the app is better off without than blocked by. A
  /// desktop that cannot reach Supabase still has to put its tray icon up and
  /// listen for the hotkey, so the user can see it is running and sign in
  /// when the network comes back; a device row that fails to register costs a
  /// name in a list, and the next launch writes it.
  ///
  /// The failures this absorbs are not hypothetical:
  ///   * offline at launch, where `signInAnonymously` throws;
  ///   * a sign-in that returns without a session, which left `currentUser`
  ///     null and made `registerCurrentDevice` throw a StateError - the crash
  ///     this was written for;
  ///   * `deviceService.initialize()` failing, which makes registration throw
  ///     a different StateError.
  /// Each is reported as handled, so they stay visible without being counted
  /// as crashes. [authService] and [deviceService] are the app's own.
  Future<void> startAuthAndDevice(
    IAuthService authService,
    IDeviceService deviceService,
  ) async {
    await optionalStep(
      'auth_and_device_init',
      () => Future.wait([authService.initialize(), deviceService.initialize()]),
    );

    // Checked rather than assumed: the guard above means reaching here
    // proves nothing about the session. registerCurrentDevice would only
    // return false without one, but skipping it says why in the log.
    if (authService.currentUser == null) {
      debugPrint(
        '[Main] ⚠️ No session after init - skipping device registration',
      );
      return;
    }

    await optionalStep(
      'register_current_device',
      deviceService.registerCurrentDevice,
    );
  }

  /// Make the system's start-at-login match the saved setting in
  /// [settingsService], through [autoStartService], without letting a failure
  /// stop startup. Ported from #156, which caught that this step was unguarded.
  Future<void> syncAutoStart(
    ISettingsService settingsService,
    IAutoStartService autoStartService,
  ) => optionalStep('auto_start_sync', () async {
    // Future.wait, not a record's .wait: that wraps a failure in a
    // ParallelWaitError, and the report should name the real one.
    final [autoStartEnabled, systemAutoStartEnabled] = await Future.wait([
      settingsService.getAutoStartEnabled(),
      autoStartService.isEnabled(),
    ]);
    if (autoStartEnabled == systemAutoStartEnabled) return;
    // Not while Task Manager or a policy holds it: the request cannot change
    // anything, so it only cost a blocking WinRT call - and once the user
    // turned it back on in Task Manager, a saved "off" would undo that the
    // next time the app started. Asked only when the two disagree.
    if (await autoStartService.lock() != AutoStartLock.none) return;
    if (autoStartEnabled) {
      await autoStartService.enable();
    } else {
      await autoStartService.disable();
    }
  });

  /// Keep retrying the anonymous sign-in a launch could not complete.
  ///
  /// On success the device is registered and [onRecovered] rebinds whatever
  /// was waiting on a session. Stops without doing anything if a session
  /// appears some other way - the user signing in through the auth panel
  /// handles its own rebinding. Waits [recoveryBackoff] between attempts, so
  /// an app left offline all day costs almost nothing. [authService] and
  /// [deviceService] are the app's own.
  Future<void> recoverSession(
    IAuthService authService,
    IDeviceService deviceService, {
    required void Function() onRecovered,
  }) async {
    for (var attempt = 0; ; attempt++) {
      await Future<void>.delayed(
        recoveryBackoff[min(attempt, recoveryBackoff.length - 1)],
      );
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
}
