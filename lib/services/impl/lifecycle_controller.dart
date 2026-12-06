import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../../models/clipboard_item.dart';
import '../../services/clipboard_sync_service.dart';
import '../../services/settings_service.dart';
import '../../utils/windows_working_set.dart';
import '../lifecycle_controller.dart';

/// Enhanced implementation of LifecycleController
///
/// Manages three types of app states:
/// 1. Tray Mode (UI) - Window visibility for UI resource optimization
/// 2. Connection Mode (Network) - Realtime/Polling/Paused for Supabase
/// 3. Power State (System) - Sleep/Wake/Lock detection
///
/// Single source of truth for all app lifecycle management.
class LifecycleController implements ILifecycleController {
  LifecycleController({
    required this._clipboardSyncService,
    required this._settingsService,
    this._trimWorkingSet = trimWindowsWorkingSet,
  });

  final IClipboardSyncService _clipboardSyncService;
  final ISettingsService _settingsService;

  /// Hands the working set back to the OS; a no-op off Windows.
  final Future<void> Function() _trimWorkingSet;

  /// The trim scheduled on entering tray mode.
  ///
  /// Here rather than in the Spotlight's blur handler, which only ran for one
  /// of the ways the window hides - not after a send, the tray icon, the tray
  /// menu or the hotkey. Every one of those goes through hideSpotlight, which
  /// enters tray mode. Delayed - see windowsTrimDelay - and cancelled when the
  /// window comes back, so a quick reopen never has its pages evicted.
  Timer? _trimTimer;

  // ========== TRAY MODE (UI State) ==========

  final Set<Pausable> _pausables = {};
  bool _isInTrayMode = false;

  // Safety limit to prevent unbounded memory growth if widgets don't properly dispose
  static const int _maxPausables = 100;

  @override
  bool get isInTrayMode => _isInTrayMode;

  // ========== CONNECTION MODE (Network State) ==========

  ConnectionMode _connectionMode = ConnectionMode.realtime;
  final _connectionModeController =
      StreamController<ConnectionMode>.broadcast();

  @override
  ConnectionMode get connectionMode => _connectionMode;

  @override
  Stream<ConnectionMode> get connectionModeStream =>
      _connectionModeController.stream;

  // ========== POWER STATE (System State) ==========

  PowerState _powerState = PowerState.awake;

  @override
  PowerState get powerState => _powerState;

  // ========== INACTIVITY TRACKING ==========

  DateTime? _lastClipboardActivity;

  /// Fallback origin for idle time before any clipboard activity happens.
  ///
  /// clock.now() rather than DateTime.now() throughout this class: idle
  /// switching is driven entirely by elapsed time, and DateTime.now() ignores
  /// fakeAsync, which made the behaviour untestable. Identical in production.
  final DateTime _startedAt = clock.now();

  Timer? _inactivityCheckTimer;
  static const Duration _realtimeIdleThreshold = Duration(minutes: 15);

  /// How often a desktop in the tray checks that realtime is still
  /// delivering.
  ///
  /// The realtime channel delivers clips at once and stays open in the tray:
  /// a desktop has no push to fall back on. This poll is only the check on
  /// it. Windows throttles a hidden process from the moment it hides, until
  /// the socket can die without a word, and a poll that finds a clip the
  /// channel should have delivered is what makes the sync service rejoin.
  /// It runs whenever the window is hidden, from the first second and
  /// whatever the hybrid flag says - a check that waited for fifteen idle
  /// minutes, or the flag, left a dead socket unnoticed for that long.
  @visibleForTesting
  static const Duration trayHealthCheckInterval = Duration(minutes: 5);

  /// Slower tray safety-net interval when native desktop push (Windows WNS or
  /// macOS FCM) is actively delivering clips while hidden, reducing idle
  /// PostgREST polling QPS by 4x at scale.
  @visibleForTesting
  static const Duration pushTrayHealthCheckInterval = Duration(minutes: 20);

  // ========== FEATURE FLAG ==========

  bool _isHybridModeEnabled = false;

  // ========== CALLBACK RESTORATION ==========

  // Store original callbacks so we can restore them on dispose
  void Function(ClipboardItem)? _originalOnClipboardSent;
  void Function()? _originalOnClipboardReceived;

  // ========== INITIALIZATION ==========

  @override
  Future<void> initialize() async {
    debugPrint('[Lifecycle] 🚀 Initializing lifecycle controller...');

    // 1. Check feature flag from Supabase
    _isHybridModeEnabled = await _settingsService.isHybridModeEnabled();

    if (!_isHybridModeEnabled) {
      debugPrint('[Lifecycle] 🟢 Hybrid mode DISABLED - pure realtime');
      return; // Stay in realtime mode always
    }

    debugPrint('[Lifecycle] 🟡 Hybrid mode ENABLED - smart switching active');

    // 2. Start inactivity monitoring
    _startInactivityMonitoring();

    // 3. Wire up clipboard activity callbacks (store originals for restoration)
    _originalOnClipboardSent = _clipboardSyncService.onClipboardSent;
    _originalOnClipboardReceived = _clipboardSyncService.onClipboardReceived;

    _clipboardSyncService.onClipboardSent = (item) {
      notifyClipboardActivity();
      _originalOnClipboardSent?.call(item);
    };

    _clipboardSyncService.onClipboardReceived = () {
      notifyClipboardActivity();
      _originalOnClipboardReceived?.call();
    };

    debugPrint('[Lifecycle] ✅ Lifecycle controller initialized');
  }

  // ========== TRAY MODE (UI) - Renamed from Sleep Mode ==========

  @override
  void enterTrayMode() {
    if (_isInTrayMode) return;

    debugPrint('[Lifecycle] 📦 Entering TRAY MODE (window hidden)');
    _isInTrayMode = true;

    _trimTimer?.cancel();
    _trimTimer = Timer(windowsTrimDelay, () {
      _trimTimer = null;
      if (_isInTrayMode && !_isDisposed) unawaited(_trimWorkingSet());
    });

    // Pause all registered UI resources (AnimationControllers, etc.)
    for (final pausable in _pausables) {
      try {
        pausable.pause();
      } on Exception catch (e) {
        debugPrint('[Lifecycle] ⚠️  Failed to pause resource: $e');
      }
    }

    // Locked or asleep, connections are paused; unlock starts it again.
    if (_powerState == PowerState.awake) {
      _startTrayHealthCheck();
      _applyPushConnection();
    }
  }

  bool _desktopPushActive = false;

  /// How long the window has to stay in the tray before push takes over
  /// from realtime. The Spotlight is opened and put away many times a day,
  /// and closing the socket on every hide would pay a reconnect, a channel
  /// join and a catch-up poll on every opening.
  @visibleForTesting
  static const Duration pushTakeoverDelay = Duration(minutes: 2);
  Timer? _pushTakeoverTimer;

  /// Realtime was closed because push took over, so leaving push mode must
  /// reopen it. Without this every lifecycle transition resumed realtime -
  /// and a resume runs a catch-up fetch - even though nothing had closed it.
  bool _realtimeClosedForPush = false;

  @override
  bool get desktopPushActive => _desktopPushActive;

  @override
  set desktopPushActive(bool active) {
    if (active == _desktopPushActive) return;
    _desktopPushActive = active;
    debugPrint('[Lifecycle] Desktop push ${active ? "active" : "inactive"}');
    if (_powerState == PowerState.awake) {
      if (_isInTrayMode) _startTrayHealthCheck();
      _applyPushConnection();
    }
  }

  /// Close realtime once the window has settled in the tray while push
  /// reaches this desktop; open it otherwise. Every transition - tray, power,
  /// push trust - ends here, so the rule lives in one place. Both calls are
  /// no-ops when the connection is already so.
  ///
  /// [windowOpened] resumes realtime even when push did not close it: a
  /// resume also checks a retained channel for clips it silently missed
  /// while the window was hidden.
  void _applyPushConnection({bool windowOpened = false}) {
    if (_isInTrayMode && _desktopPushActive) {
      _pushTakeoverTimer ??= Timer(pushTakeoverDelay, () {
        _pushTakeoverTimer = null;
        if (_isInTrayMode &&
            _desktopPushActive &&
            _powerState == PowerState.awake &&
            !_isDisposed) {
          _clipboardSyncService.pauseRealtime();
          _realtimeClosedForPush = true;
        }
      });
    } else {
      _pushTakeoverTimer?.cancel();
      _pushTakeoverTimer = null;
      if (_realtimeClosedForPush || windowOpened) {
        _realtimeClosedForPush = false;
        _clipboardSyncService.resumeRealtime();
      }
    }
  }

  Duration get _activeTrayHealthCheckInterval => _desktopPushActive
      ? pushTrayHealthCheckInterval
      : trayHealthCheckInterval;

  void _startTrayHealthCheck() => _clipboardSyncService.startPolling(
    interval: _activeTrayHealthCheckInterval,
  );

  @override
  void exitTrayMode() {
    if (!_isInTrayMode) return;

    debugPrint('[Lifecycle] 📭 Exiting TRAY MODE (window shown)');
    _isInTrayMode = false;
    _trimTimer?.cancel();
    _trimTimer = null;

    // Resume all registered UI resources
    for (final pausable in _pausables) {
      try {
        pausable.resume();
      } on Exception catch (e) {
        debugPrint('[Lifecycle] ⚠️  Failed to resume resource: $e');
      }
    }

    // When spotlight opens, switch back to realtime if in polling mode
    final switched =
        _connectionMode == ConnectionMode.polling &&
        _powerState == PowerState.awake;
    if (switched) {
      debugPrint('[Lifecycle] 🪟 Spotlight opened → Switching to REALTIME');
      switchToRealtime();
    }
    _clipboardSyncService.stopPolling();
    // Push may have closed realtime in the tray; the open window wants it
    // either way. The resume also catches up on clips a retained channel
    // missed while hidden, so stopping the timer above loses nothing.
    // switchToRealtime has already resumed once.
    if (_powerState == PowerState.awake) {
      _applyPushConnection(windowOpened: !switched);
    }
  }

  @override
  bool addPausable(Pausable pausable) {
    // Defensive check: reject if pausables set is too large (Fix #15)
    if (_pausables.length >= _maxPausables) {
      debugPrint(
        '[Lifecycle] ⚠️  REJECTED: Pausables set at limit ${_pausables.length}! '
        'Widget not properly calling removePausable() in dispose(). '
        'Limit: $_maxPausables',
      );
      return false; // Reject addition to prevent unbounded memory growth
    }

    _pausables.add(pausable);

    // If already in tray mode, pause the newly added resource immediately
    if (_isInTrayMode) {
      try {
        pausable.pause();
      } on Exception catch (e) {
        debugPrint('[Lifecycle] ⚠️  Failed to pause newly added resource: $e');
      }
    }
    return true;
  }

  @override
  void removePausable(Pausable pausable) {
    _pausables.remove(pausable);
  }

  // ========== CONNECTION MODE (Network) ==========

  void _startInactivityMonitoring() {
    // Check every 2 minutes if we should switch to polling
    _inactivityCheckTimer = Timer.periodic(
      const Duration(minutes: 2),
      (_) => _checkInactivity(),
    );
    debugPrint(
      '[Lifecycle] ⏰ Inactivity monitoring started (check every 2 min)',
    );
  }

  void _checkInactivity() {
    if (!_isHybridModeEnabled) return;
    if (_connectionMode != ConnectionMode.realtime) return;
    if (_powerState != PowerState.awake) {
      return; // Don't check during sleep/lock
    }

    final now = clock.now();
    final isWindowHidden = _isInTrayMode;

    // Idle time, measured from app start when there has been no activity yet.
    //
    // This used to fall back to Duration.zero, which reads as "active right
    // now" - so a session where the user never copied anything was never
    // considered idle and hybrid mode never switched to polling. That is
    // precisely the session polling exists for.
    _lastClipboardActivity ??= _startedAt;
    final idleDuration = now.difference(_lastClipboardActivity!);

    // Switch to polling if BOTH conditions true:
    // - Window is hidden (in tray) AND
    // - No clipboard activity for 15 minutes
    if (isWindowHidden && idleDuration >= _realtimeIdleThreshold) {
      debugPrint(
        '[Lifecycle] ⏱️  Idle ${idleDuration.inMinutes} min in tray → POLLING',
      );
      switchToPolling();
    }
  }

  @override
  void switchToRealtime() {
    if (_connectionMode == ConnectionMode.realtime) return;
    if (_powerState != PowerState.awake) {
      return; // Can't switch during sleep/lock
    }

    debugPrint('[Lifecycle] 🔵 Switching to REALTIME mode');
    _connectionMode = ConnectionMode.realtime;
    _connectionModeController.add(_connectionMode);

    // Stop polling, start realtime
    _clipboardSyncService
      ..stopPolling()
      ..resumeRealtime();
    _realtimeClosedForPush = false;
  }

  @override
  void switchToPolling() {
    if (_connectionMode == ConnectionMode.polling) return;
    if (_powerState != PowerState.awake) {
      return; // Can't switch during sleep/lock
    }

    debugPrint(
      '[Lifecycle] 🟡 Idle: realtime stays open, checked every '
      '${_activeTrayHealthCheckInterval.inMinutes} min',
    );
    _connectionMode = ConnectionMode.polling;
    _connectionModeController.add(_connectionMode);

    // Realtime is deliberately not paused, and the tray health check is
    // normally running already: see trayHealthCheckInterval.
    _startTrayHealthCheck();
  }

  @override
  void notifyClipboardActivity() {
    _lastClipboardActivity = clock.now();

    // A received clip can arrive while the window is still hidden. Keep the
    // fallback running in the tray until the window opens or power changes.
    if (!_isInTrayMode &&
        _connectionMode == ConnectionMode.polling &&
        _isHybridModeEnabled) {
      debugPrint('[Lifecycle] 📋 Clipboard activity → Switching to REALTIME');
      switchToRealtime();
    }
  }

  // ========== POWER STATE (System sleep/lock) ==========

  @override
  void onSystemSleep() {
    if (_powerState == PowerState.systemSleeping) return;

    debugPrint('[Lifecycle] 💤 System SLEEP detected → Pausing EVERYTHING');
    _powerState = PowerState.systemSleeping;

    // Pause all network activity
    _pauseConnections();
  }

  @override
  void onSystemWake() {
    if (_powerState == PowerState.awake) return;

    debugPrint('[Lifecycle] ⏰ System WAKE detected → Resuming');
    _powerState = PowerState.awake;

    // Resume to realtime (user just woke system, probably active)
    unawaited(_resumeConnections());
  }

  @override
  void onScreenLock() {
    if (_powerState == PowerState.screenLocked) return;

    debugPrint('[Lifecycle] 🔒 Screen LOCKED → Pausing connections');
    _powerState = PowerState.screenLocked;

    // Pause network activity
    _pauseConnections();
  }

  @override
  void onScreenUnlock() {
    if (_powerState == PowerState.awake) return;

    debugPrint('[Lifecycle] 🔓 Screen UNLOCKED → Resuming');
    _powerState = PowerState.awake;

    // Resume connections
    unawaited(_resumeConnections());
  }

  void _pauseConnections() {
    debugPrint('[Lifecycle] ⏸️  Pausing all connections');

    _pushTakeoverTimer?.cancel();
    _pushTakeoverTimer = null;

    // Save current mode to restore later
    _connectionMode = ConnectionMode.paused;
    _connectionModeController.add(_connectionMode);

    // Stop everything
    _clipboardSyncService
      ..pauseRealtime()
      ..stopPolling()
      ..stopClipboardMonitoring()
      ..stopClipboardActivityWatch();
  }

  Future<void> _resumeConnections() async {
    debugPrint('[Lifecycle] ▶️  Resuming connections');

    // Always resume to realtime (user just woke system/unlocked screen)
    switchToRealtime();
    // switchToRealtime stops the check; still in the tray, it is needed.
    if (_isInTrayMode) {
      _startTrayHealthCheck();
      _applyPushConnection();
    }

    // Not awaited, but safe against a lock that lands while it reads
    // settings: the stop that lock makes invalidates this refresh, so it
    // cannot restart the watch under the lock.
    unawaited(_clipboardSyncService.refreshClipboardActivityWatch());

    // Only resume clipboard monitoring if user has auto-send enabled
    // Prevents overriding user preference after system wake/screen unlock
    try {
      final autoSendEnabled = await _settingsService.getAutoSendEnabled();
      // Check after async gap. Locked or asleep again by now means the pause
      // already ran, and starting the monitor would undo it.
      if (_isDisposed || _powerState != PowerState.awake) return;
      if (autoSendEnabled && !_clipboardSyncService.isMonitoring) {
        _clipboardSyncService.startClipboardMonitoring();
      }
    } on Exception catch (e) {
      debugPrint('[Lifecycle] ⚠️ Failed to check auto-send setting: $e');
    }
  }

  // ========== CLEANUP & DISPOSAL ==========

  bool _isDisposed = false;

  @override
  void dispose() {
    _isDisposed = true;
    debugPrint('[Lifecycle] 🗑️  Disposing all resources');

    // Restore original callbacks to prevent memory leaks
    if (_isHybridModeEnabled) {
      _clipboardSyncService.onClipboardSent = _originalOnClipboardSent;
      _clipboardSyncService.onClipboardReceived = _originalOnClipboardReceived;
      _originalOnClipboardSent = null;
      _originalOnClipboardReceived = null;
    }

    // Cancel timers
    _inactivityCheckTimer?.cancel();
    _inactivityCheckTimer = null;
    _trimTimer?.cancel();
    _trimTimer = null;
    _pushTakeoverTimer?.cancel();
    _pushTakeoverTimer = null;

    // Close streams
    _connectionModeController.close();

    // Clear pausables
    _pausables.clear();

    // Reset state
    _isInTrayMode = false;
    _connectionMode = ConnectionMode.realtime;
    _powerState = PowerState.awake;

    debugPrint('[Lifecycle] ✅ Disposed successfully');
  }
}
