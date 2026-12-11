import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/models/clipboard_item.dart';
import 'package:ghostcopy/services/clipboard_service.dart';
import 'package:ghostcopy/services/clipboard_sync_service.dart';
import 'package:ghostcopy/services/impl/lifecycle_controller.dart';
import 'package:ghostcopy/services/lifecycle_controller.dart';
import 'package:ghostcopy/services/settings_service.dart';
import 'package:mocktail/mocktail.dart';

class _MockSettingsService extends Mock implements ISettingsService {}

/// Records only what the lifecycle controller drives.
class _RecordingSyncService implements IClipboardSyncService {
  @override
  Future<void> sendCurrentClipboard() async {}

  @override
  void ensureRealtimeConnected() {}

  bool polling = false;
  bool realtimePaused = false;

  @override
  bool get isMonitoring => false;

  @override
  void Function()? onClipboardReceived;

  @override
  void Function(ClipboardItem item)? onClipboardSent;

  @override
  void Function()? onPollFoundClip;

  int checks = 0;

  @override
  void checkForNewClips() => checks++;

  @override
  Future<void> initialize() async {}

  @override
  void notifyManualSend(String content, {ClipboardContent? clipboardContent}) {}

  @override
  void pauseRealtime() => realtimePaused = true;

  @override
  void reinitializeForUser() {}

  @override
  void resumeRealtime() {
    realtimePaused = false;
    realtimeResumes++;
  }

  int realtimeResumes = 0;

  int monitoringStarts = 0;

  @override
  void startClipboardMonitoring() => monitoringStarts++;

  @override
  void startPolling({Duration interval = const Duration(minutes: 5)}) {
    polling = true;
    pollInterval = interval;
  }

  Duration? pollInterval;

  @override
  void stopClipboardMonitoring() {}

  @override
  void stopPolling() => polling = false;

  @override
  void updateClipboardModificationTime() {}

  /// How often the lifecycle stopped / re-checked the staleness watch.
  int activityWatchStops = 0;
  int activityWatchRefreshes = 0;

  @override
  Future<void> refreshClipboardActivityWatch() async =>
      activityWatchRefreshes++;

  @override
  void stopClipboardActivityWatch() => activityWatchStops++;

  @override
  void dispose() {}
}

/// Regression tests for hybrid-mode connection switching.
///
/// The idle calculation fell back to Duration.zero whenever there had been no
/// clipboard activity yet, which reads as "active right now" - so a session
/// where the user never copied anything stayed on the websocket forever and
/// never dropped to polling, which is exactly the session polling is for.
void main() {
  // Entering the tray trims the working set on Windows, over a platform
  // channel. Without a binding that call threw instead of finding no handler,
  // so these tests failed on Windows and passed everywhere else.
  TestWidgetsFlutterBinding.ensureInitialized();

  late _MockSettingsService settings;
  late _RecordingSyncService sync;

  setUp(() {
    settings = _MockSettingsService();
    sync = _RecordingSyncService();
    when(settings.isHybridModeEnabled).thenAnswer((_) async => true);
    when(settings.getAutoSendEnabled).thenAnswer((_) async => false);
  });

  // Every way the window hides goes through enterTrayMode. The trim used to
  // live in the Spotlight's blur handler, which only one of them reached.
  test('tray mode trims the working set once the window has settled', () {
    fakeAsync((async) {
      var trims = 0;
      final controller = LifecycleController(
        clipboardSyncService: sync,
        settingsService: settings,
        trimWorkingSet: () async => trims++,
      )..enterTrayMode();
      async.elapse(const Duration(seconds: 1));
      expect(trims, 0, reason: 'delayed until the window has gone');
      async.elapse(const Duration(seconds: 2));
      expect(trims, 1);

      // Reopened inside the delay: the visible window keeps its pages.
      controller
        ..exitTrayMode()
        ..enterTrayMode();
      async.elapse(const Duration(seconds: 1));
      controller.exitTrayMode();
      async.elapse(const Duration(seconds: 5));
      expect(trims, 1);
      controller.dispose();
    });
  });

  test('screen lock stops the staleness watch and unlock restarts it', () {
    fakeAsync((async) {
      final controller = LifecycleController(
        clipboardSyncService: sync,
        settingsService: settings,
      );
      // fakeAsync completes it on the next elapse.
      unawaited(controller.initialize());
      async.elapse(const Duration(seconds: 1));

      controller.onScreenLock();
      expect(sync.activityWatchStops, 1);

      controller.onScreenUnlock();
      async.elapse(const Duration(seconds: 1));
      expect(sync.activityWatchRefreshes, 1);

      controller.dispose();
    });
  });

  test('a lock during the unlock resume does not restart monitoring', () {
    fakeAsync((async) {
      final controller = LifecycleController(
        clipboardSyncService: sync,
        settingsService: settings,
      );
      // fakeAsync completes it on the next elapse.
      unawaited(controller.initialize());
      async.elapse(const Duration(seconds: 1));

      controller.onScreenLock();
      final autoSend = Completer<bool>();
      when(settings.getAutoSendEnabled).thenAnswer((_) => autoSend.future);
      controller
        ..onScreenUnlock()
        ..onScreenLock();
      autoSend.complete(true);
      async.elapse(const Duration(seconds: 1));

      expect(sync.monitoringStarts, 0);
      controller.dispose();
    });
  });

  test('idling in the tray starts the poll and keeps realtime open', () {
    fakeAsync((async) {
      final controller = LifecycleController(
        clipboardSyncService: sync,
        settingsService: settings,
      );
      // fakeAsync completes it on the next elapse.
      unawaited(controller.initialize());

      // Let initialize() settle so the inactivity timer is running.
      async.elapse(const Duration(seconds: 1));

      controller.enterTrayMode();

      // Past the 15-minute threshold, with the inactivity check running every
      // two minutes.
      async.elapse(const Duration(minutes: 20));

      expect(
        controller.connectionMode,
        ConnectionMode.polling,
        reason: 'idle in tray past the threshold should start the check',
      );
      expect(sync.polling, isTrue);
      // A desktop has no push, so idling must not close the one channel a
      // clip arrives on. The poll only checks that channel is alive.
      expect(sync.realtimePaused, isFalse);
      expect(sync.pollInterval, LifecycleController.trayHealthCheckInterval);

      controller.dispose();
      async.flushTimers();
    });
  });

  test('the tray health check starts on hiding, whatever the flag', () {
    // A socket throttled to death in the first minutes in the tray must not
    // wait for the idle switch, and turning hybrid mode off must not remove
    // the only thing that notices.
    when(settings.isHybridModeEnabled).thenAnswer((_) async => false);
    fakeAsync((async) {
      final controller = LifecycleController(
        clipboardSyncService: sync,
        settingsService: settings,
      );
      // fakeAsync completes it on the next elapse.
      unawaited(controller.initialize());
      async.elapse(const Duration(seconds: 1));

      controller.enterTrayMode();
      expect(sync.polling, isTrue);
      expect(sync.pollInterval, LifecycleController.trayHealthCheckInterval);
      expect(sync.realtimePaused, isFalse);

      controller.exitTrayMode();
      expect(sync.polling, isFalse);
      expect(sync.realtimeResumes, 1);

      controller.dispose();
      async.flushTimers();
    });
  });

  test('unlocking while in the tray brings the health check back', () {
    fakeAsync((async) {
      final controller = LifecycleController(
        clipboardSyncService: sync,
        settingsService: settings,
      );
      // fakeAsync completes it on the next elapse.
      unawaited(controller.initialize());
      async.elapse(const Duration(seconds: 1));

      controller
        ..enterTrayMode()
        ..onScreenLock();
      expect(sync.polling, isFalse);

      controller.onScreenUnlock();
      async.elapse(const Duration(seconds: 1));
      expect(sync.polling, isTrue);
      expect(sync.realtimePaused, isFalse);

      controller.dispose();
      async.flushTimers();
    });
  });

  group('with desktop push active', () {
    test('reopening within the takeover delay keeps the socket', () {
      fakeAsync((async) {
        final controller = LifecycleController(
          clipboardSyncService: sync,
          settingsService: settings,
        );
        // fakeAsync completes it on the next elapse.
        unawaited(controller.initialize());
        async.elapse(const Duration(seconds: 1));
        controller
          ..desktopPushActive = true
          ..enterTrayMode();
        async.elapse(const Duration(seconds: 30));
        controller.exitTrayMode();
        async.elapse(LifecycleController.pushTakeoverDelay);

        expect(sync.realtimePaused, isFalse);

        controller.dispose();
        async.flushTimers();
      });
    });

    test('the tray leaves an open socket alone until push takes over', () {
      fakeAsync((async) {
        final controller = LifecycleController(
          clipboardSyncService: sync,
          settingsService: settings,
        );
        // fakeAsync completes it on the next elapse.
        unawaited(controller.initialize());
        async.elapse(const Duration(seconds: 1));
        // Push arriving while hidden, before the takeover delay, must not
        // resume a socket nothing closed (a resume also runs a catch-up).
        controller
          ..enterTrayMode()
          ..desktopPushActive = true;
        expect(sync.realtimeResumes, 0);

        async.elapse(LifecycleController.pushTakeoverDelay);
        expect(sync.realtimePaused, isTrue);

        controller.exitTrayMode();
        expect(sync.realtimePaused, isFalse);
        expect(sync.realtimeResumes, 1);

        controller.dispose();
        async.flushTimers();
      });
    });

    test('the tray closes realtime and the window reopens it', () {
      fakeAsync((async) {
        final controller = LifecycleController(
          clipboardSyncService: sync,
          settingsService: settings,
        );
        // fakeAsync completes it on the next elapse.
        unawaited(controller.initialize());
        async.elapse(const Duration(seconds: 1));

        controller.desktopPushActive = true;
        expect(sync.realtimePaused, isFalse, reason: 'window still open');

        controller.enterTrayMode();
        expect(sync.realtimePaused, isFalse, reason: 'a quick reopen is free');
        expect(
          sync.pollInterval,
          LifecycleController.pushTrayHealthCheckInterval,
        );
        async.elapse(LifecycleController.pushTakeoverDelay);
        expect(sync.realtimePaused, isTrue);
        expect(sync.polling, isTrue, reason: 'the health check stays on');

        controller.exitTrayMode();
        expect(sync.realtimePaused, isFalse);

        controller.dispose();
        async.flushTimers();
      });
    });

    test('losing push in the tray reopens realtime and restores fast poll', () {
      fakeAsync((async) {
        final controller = LifecycleController(
          clipboardSyncService: sync,
          settingsService: settings,
        );
        // fakeAsync completes it on the next elapse.
        unawaited(controller.initialize());
        async.elapse(const Duration(seconds: 1));
        controller
          ..enterTrayMode()
          ..desktopPushActive = true;
        expect(
          sync.pollInterval,
          LifecycleController.pushTrayHealthCheckInterval,
        );
        async.elapse(LifecycleController.pushTakeoverDelay);
        expect(sync.realtimePaused, isTrue);

        controller.desktopPushActive = false;
        expect(sync.realtimePaused, isFalse);
        expect(sync.pollInterval, LifecycleController.trayHealthCheckInterval);

        controller.dispose();
        async.flushTimers();
      });
    });

    test('unlocking in the tray leaves realtime closed', () {
      fakeAsync((async) {
        final controller = LifecycleController(
          clipboardSyncService: sync,
          settingsService: settings,
        );
        // fakeAsync completes it on the next elapse.
        unawaited(controller.initialize());
        async.elapse(const Duration(seconds: 1));
        controller
          ..enterTrayMode()
          ..desktopPushActive = true
          ..onScreenLock()
          ..onScreenUnlock();
        async.elapse(LifecycleController.pushTakeoverDelay);

        expect(sync.realtimePaused, isTrue);
        expect(sync.polling, isTrue);

        controller.dispose();
        async.flushTimers();
      });
    });
  });

  test('stays on realtime while the window is open', () {
    fakeAsync((async) {
      final controller = LifecycleController(
        clipboardSyncService: sync,
        settingsService: settings,
      );
      // fakeAsync completes it on the next elapse.
      unawaited(controller.initialize());

      // Settle init, then idle well past the threshold. No enterTrayMode:
      // the window stays visible, which is what should keep it on realtime.
      async
        ..elapse(const Duration(seconds: 1))
        ..elapse(const Duration(minutes: 20));

      expect(controller.connectionMode, ConnectionMode.realtime);
      expect(sync.polling, isFalse);

      controller.dispose();
      async.flushTimers();
    });
  });

  test('tray polling survives a receive and stops when the window opens', () {
    fakeAsync((async) {
      final controller = LifecycleController(
        clipboardSyncService: sync,
        settingsService: settings,
      );
      // fakeAsync completes it on the next elapse.
      unawaited(controller.initialize());

      async.elapse(const Duration(seconds: 1));

      controller.enterTrayMode();

      async.elapse(const Duration(minutes: 20));
      expect(controller.connectionMode, ConnectionMode.polling);

      sync.onClipboardReceived?.call();
      expect(controller.connectionMode, ConnectionMode.polling);
      expect(sync.polling, isTrue);
      expect(sync.realtimePaused, isFalse);

      controller.exitTrayMode();
      expect(controller.connectionMode, ConnectionMode.realtime);
      expect(sync.polling, isFalse);
      expect(sync.realtimePaused, isFalse);
      expect(sync.realtimeResumes, 1);

      controller.dispose();
      async.flushTimers();
    });
  });

  test('opening while locked keeps realtime paused until unlock', () {
    fakeAsync((async) {
      final controller = LifecycleController(
        clipboardSyncService: sync,
        settingsService: settings,
      );
      // fakeAsync completes it on the next elapse.
      unawaited(controller.initialize());
      async.elapse(const Duration(seconds: 1));

      controller
        ..enterTrayMode()
        ..onScreenLock()
        ..exitTrayMode();

      expect(sync.realtimeResumes, 0);
      expect(sync.realtimePaused, isTrue);
      expect(sync.polling, isFalse);

      controller.onScreenUnlock();
      async.flushMicrotasks();
      expect(sync.realtimeResumes, 1);
      expect(sync.realtimePaused, isFalse);
      controller.dispose();
    });
  });
}
