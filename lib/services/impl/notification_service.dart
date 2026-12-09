import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../ui/theme/animations.dart';

import '../../ui/theme/colors.dart';
import '../../ui/theme/typography.dart';
import '../game_mode_service.dart';
import '../notification_service.dart';
import '../window_service.dart';
import 'linux_session_bus.dart';

/// Concrete implementation of universal notification service
///
/// Uses TWO approaches depending on window state:
/// 1. Spotlight VISIBLE: Flutter overlay (current window)
/// 2. Spotlight HIDDEN: Native System Notifications (Windows/macOS)
///
/// This ensures toasts are always visible, even when app is in tray.
class NotificationService implements INotificationService {
  /// [systemNotificationsAvailable] is asked once, before the first system
  /// notification sets up the plugin; it defaults to
  /// [linuxSessionBusAvailable] on Linux and to always-available elsewhere.
  /// A false answer, including a probe that timed out, turns system
  /// notifications off for the lifetime of this service: the answer is not
  /// asked again.
  NotificationService({
    this._windowService,
    this._gameModeService,
    Future<bool> Function()? systemNotificationsAvailable,
  }) : _systemNotificationsAvailable =
           systemNotificationsAvailable ??
           (Platform.isLinux ? linuxSessionBusAvailable : null);

  /// Asked before the plugin is set up; null means always available. On Linux
  /// it checks for a session bus, without which the plugin's own setup crashes
  /// the app - see [linuxSessionBusAvailable].
  final Future<bool> Function()? _systemNotificationsAvailable;

  /// Set when [_systemNotificationsAvailable] said no. Every system
  /// notification is then dropped rather than handed to an uninitialized
  /// plugin.
  bool _systemNotificationsDisabled = false;

  /// Read only to choose between the in-window overlay and a system
  /// notification. main.dart builds this service before the window service -
  /// the clipboard sync service it depends on needs a notifier from the
  /// start - so the window arrives through [attachWindowService]. Until then
  /// every notice is a system notification, which is right while no window
  /// has been shown yet.
  IWindowService? _windowService;

  // ignore: use_setters_to_change_properties - named for what it wires up
  void attachWindowService(IWindowService windowService) {
    _windowService = windowService;
  }

  final IGameModeService? _gameModeService;
  final FlutterLocalNotificationsPlugin _flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  GlobalKey<NavigatorState>? _navigatorKey;
  OverlayEntry? _currentOverlay;
  Timer? _dismissTimer;

  // Track pending actions for system notifications
  final Map<int, VoidCallback> _pendingActions = {};

  /// Completes once the local notifications plugin is initialized. That
  /// happens in MyApp.initState and is not awaited, while ClipboardSyncService
  /// can raise a notification as soon as it has a notifier - so a banner
  /// shown first would reach an uninitialized plugin and be lost.
  final Completer<void> _pluginReady = Completer<void>();
  final Map<int, String> _actionPayloads =
      {}; // Track payload for each action ID
  final Map<int, DateTime> _actionTimestamps =
      {}; // Track when action was created
  /// Starts somewhere random, not at 0. Every process has its own counter -
  /// each Explorer "Send with GhostCopy" is a separate headless process - and
  /// Windows replaces a toast that reuses an id, so a multi-file send showed
  /// only its last result, and could replace one of the running app's.
  int _notificationIdCounter = Random().nextInt(1 << 30);

  // Repeated-toast coalescing. Deleting several clips in a row fired one toast
  // each, which replaced the overlay over and over and stacked a separate
  // entry per delete in Notification Center.
  String? _lastToastMessage;
  DateTime? _lastToastAt;
  int _toastRepeatCount = 1;
  int? _lastSystemNotificationId;

  /// The message [_lastSystemNotificationId] was created for.
  ///
  /// Held alongside the id because a repeat is decided from the message and the
  /// clock, without regard to which surface showed it. A message displayed as
  /// an overlay while Spotlight was open counts as a repeat when it recurs
  /// moments later with Spotlight hidden - but no system notification was ever
  /// created for it, so the id still belongs to some earlier, unrelated one.
  /// Reusing it replaced that banner, and if it had been created by
  /// showClickableToast its pending action was still mapped to the id, so
  /// tapping the new toast ran the old one's callback.
  String? _lastSystemNotificationMessage;
  static const _toastCoalesceWindow = Duration(seconds: 4);

  // Timer to periodically clean up stale actions (memory leak prevention)
  Timer? _actionCleanupTimer;

  @override
  void initialize(GlobalKey<NavigatorState> navigatorKey) {
    _navigatorKey = navigatorKey;
    unawaited(_ensureLocalNotifications());
  }

  /// Memoised so initialize() and the lazy path in showSystemNotification
  /// share one plugin setup rather than each running their own.
  Future<void>? _localNotificationsReady;

  Future<void> _ensureLocalNotifications() =>
      _localNotificationsReady ??= _initializeLocalNotifications();

  Future<void> _initializeLocalNotifications() async {
    final available = _systemNotificationsAvailable;
    if (available != null && !await available()) {
      debugPrint(
        '[NotificationService] System notifications unavailable - '
        'no D-Bus session bus',
      );
      _systemNotificationsDisabled = true;
      if (!_pluginReady.isCompleted) _pluginReady.complete();
      return;
    }

    // Android initialization
    // Not ic_launcher: Android builds status bar icons from the alpha channel
    // only, painting every opaque pixel flat white, so the full-colour launcher
    // icon shows up as a white square. ic_stat_ghostcopy is the alpha-only
    // silhouette, and matches what FCM-displayed pushes use.
    const androidSettings = AndroidInitializationSettings(
      '@drawable/ic_stat_ghostcopy',
    );

    // iOS/macOS initialization
    const darwinSettings = DarwinInitializationSettings();

    // Linux initialization
    final linuxSettings = LinuxInitializationSettings(
      defaultActionName: 'Open notification',
      defaultIcon: AssetsLinuxIcon('assets/icons/app_icon.png'),
    );

    // Windows initialization
    // Note: In debug mode with 'flutter run', notifications might not appear
    // if a correct AppUserModelID/Shortcut is not set up on the OS.
    // We try to use minimal settings here.
    const windowsSettings = WindowsInitializationSettings(
      appName: 'GhostCopy',
      guid: '2c295777-6228-48b4-82a9-7b7c25c78d06',
      appUserModelId: 'com.ghostcopy.app',
    );

    final initSettings = InitializationSettings(
      android: androidSettings,
      iOS: darwinSettings,
      macOS: darwinSettings,
      linux: linuxSettings,
      windows: windowsSettings,
    );

    await _flutterLocalNotificationsPlugin.initialize(
      settings: initSettings,
      onDidReceiveNotificationResponse: _onNotificationResponse,
    );

    debugPrint('[NotificationService] Local notifications initialized');
    if (!_pluginReady.isCompleted) _pluginReady.complete();

    // Start periodic cleanup of stale actions (every 5 minutes)
    // This prevents memory leaks from dismissed notifications
    _actionCleanupTimer = Timer.periodic(const Duration(minutes: 5), (_) {
      _cleanupStaleActions();
    });
  }

  /// Clean up pending actions older than 5 minutes (dismissed notifications)
  void _cleanupStaleActions() {
    final now = DateTime.now();
    final staleIds = <int>[];

    for (final entry in _actionTimestamps.entries) {
      if (now.difference(entry.value).inMinutes >= 5) {
        staleIds.add(entry.key);
      }
    }

    if (staleIds.isNotEmpty) {
      for (final id in staleIds) {
        _pendingActions.remove(id);
        _actionPayloads.remove(id);
        _actionTimestamps.remove(id);
        // Take the notification down with its action. Left in Notification
        // Center or Action Center it still said "Click to Copy", and clicking
        // it did nothing once the callback was gone.
        unawaited(
          _flutterLocalNotificationsPlugin.cancel(id: id).catchError((
            Object e,
          ) {
            debugPrint('[NotificationService] Could not remove $id: $e');
          }),
        );
      }
      debugPrint(
        '[NotificationService] Cleaned up ${staleIds.length} stale action(s)',
      );
    }
  }

  void _onNotificationResponse(NotificationResponse response) {
    debugPrint(
      '[NotificationService] Notification response: ${response.notificationResponseType}, ID: ${response.id}, Payload: ${response.payload}',
    );

    // Try ID-based lookup first (works on some platforms)
    if (response.id != null && _pendingActions.containsKey(response.id)) {
      final action = _pendingActions[response.id];
      if (action != null) {
        debugPrint(
          '[NotificationService] Executing pending action for ID: ${response.id}',
        );
        action();
        _pendingActions.remove(response.id);
        _actionPayloads.remove(response.id);
        _actionTimestamps.remove(response.id);
        return;
      }
    }

    // Fallback: Use payload-based lookup (for Windows where ID is null)
    if (response.payload != null && response.payload!.isNotEmpty) {
      // Find action by searching for matching payload
      final matchingEntry = _pendingActions.entries.firstWhere(
        (entry) => _actionPayloads[entry.key] == response.payload,
        orElse: () => MapEntry(-1, () {}),
      );

      if (matchingEntry.key != -1) {
        debugPrint(
          '[NotificationService] Executing action via payload: ${response.payload}',
        );
        matchingEntry.value();
        _pendingActions.remove(matchingEntry.key);
        _actionPayloads.remove(matchingEntry.key);
        _actionTimestamps.remove(matchingEntry.key);
        return;
      }
    }
    if (Platform.isLinux) unawaited(_windowService?.showSpotlight());
  }

  // ...

  @override
  void showToast({
    required String message,
    NotificationType type = NotificationType.info,
    Duration duration = const Duration(seconds: 2),
  }) {
    // 1. Check Game Mode
    if (_gameModeService?.isActive ?? false) {
      debugPrint(
        '🔕 [NotificationService] Suppressed toast (Game Mode active)',
      );
      return;
    }

    debugPrint('🔔 [NotificationService] showToast: "$message"');

    // Same message again in quick succession: count it rather than showing it
    // twice. The window is measured from the previous toast, so a steady run
    // of deletes keeps incrementing instead of resetting.
    final now = DateTime.now();
    final isRepeat =
        message == _lastToastMessage &&
        _lastToastAt != null &&
        now.difference(_lastToastAt!) <= _toastCoalesceWindow;

    _toastRepeatCount = isRepeat ? _toastRepeatCount + 1 : 1;
    _lastToastMessage = message;
    _lastToastAt = now;

    final displayMessage = _toastRepeatCount > 1
        ? '$message (x$_toastRepeatCount)'
        : message;

    // Check if Spotlight window is visible
    final isSpotlightVisible = _windowService?.isVisible ?? false;

    if (!isSpotlightVisible) {
      // Use system notification when Spotlight is hidden
      debugPrint(
        '🔔 [NotificationService] Using system notification (Spotlight hidden)',
      );
      // showToast is synchronous; system notification dispatch runs fire-and-forget.
      unawaited(
        _showSystemNotification(
          message: displayMessage,
          coalesceKey: message,
          type: type,
          // Reusing the id updates the existing banner in place instead of
          // adding one per repeat - but only when the previous showing of THIS
          // message was itself a system notification.
          replaceId: isRepeat && _lastSystemNotificationMessage == message
              ? _lastSystemNotificationId
              : null,
        ),
      );
    } else {
      // Use overlay when Spotlight is visible
      debugPrint('🔔 [NotificationService] Using overlay (Spotlight visible)');
      _showToastInOverlay(displayMessage, type, duration);
    }
  }

  Future<void> _showSystemNotification({
    required String message,
    // The message without the "(xN)" counter, used for coalescing. The
    // displayed text changes on every repeat, so remembering that instead
    // meant the comparison failed from the third one onward and each further
    // repeat stacked a new notification rather than replacing the last.
    String? coalesceKey,
    NotificationType type = NotificationType.info,
    String? actionLabel,
    VoidCallback? onAction,
    int? replaceId,
  }) async {
    // Double check Game Mode (in case called directly)
    if (_gameModeService?.isActive ?? false) {
      debugPrint(
        '🔕 [NotificationService] Suppressed system notification (Game Mode active)',
      );
      return;
    }

    final id = replaceId ?? _notificationIdCounter++;
    _lastSystemNotificationId = id;
    _lastSystemNotificationMessage = coalesceKey ?? message;

    // Reusing an id means replacing the notification that held it, so any
    // action mapped to it belongs to something the user can no longer see.
    //
    // showClickableToast sets _lastSystemNotificationMessage but not
    // _lastToastMessage, so a clickable toast can become the tracked system
    // notification between two ordinary repeats of the same message. The next
    // repeat then reuses its id, replaced the banner, and left the callback in
    // _pendingActions - so tapping a toast with no action ran the previous
    // one's. Clearing first makes the id carry only what the notification
    // currently on screen actually does.
    if (replaceId != null) {
      _pendingActions.remove(replaceId);
      _actionTimestamps.remove(replaceId);
      _actionPayloads.remove(replaceId);
    }

    // Store action if provided
    if (onAction != null) {
      _pendingActions[id] = onAction;
      _actionTimestamps[id] = DateTime.now(); // Track creation time for cleanup
      if (actionLabel != null) {
        // Windows answers a click with no notification id, only the payload,
        // and the fallback below matches on it. A bare "Copy" was the same
        // for every pending clip, so clicking a newer notification copied the
        // oldest one. The id makes each payload name exactly one callback.
        _actionPayloads[id] = _actionPayload(actionLabel, id);
      }
    }

    // Configure platform specific details
    const androidDetails = AndroidNotificationDetails(
      'ghostcopy_notifications',
      'GhostCopy Notifications',
      channelDescription: 'General app notifications',
      importance: Importance.high,
      priority: Priority.high,
    );

    const darwinDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    );

    final linuxDetails = LinuxNotificationDetails(
      urgency: LinuxNotificationUrgency.normal,
      defaultActionName: actionLabel ?? 'Open GhostCopy',
      actions: [
        if (actionLabel != null)
          LinuxNotificationAction(key: 'perform', label: actionLabel),
      ],
    );

    final details = NotificationDetails(
      android: androidDetails,
      iOS: darwinDetails,
      macOS: darwinDetails,
      linux: linuxDetails,
      windows: const WindowsNotificationDetails(),
    );

    // Title based on type
    var title = 'GhostCopy';
    switch (type) {
      case NotificationType.success:
        title = 'Success';
        break;
      case NotificationType.error:
        title = 'Error';
        break;
      case NotificationType.warning:
        title = 'Warning';
        break;
      case NotificationType.info:
        title = 'GhostCopy'; // Default app name
        break;
    }

    // Append action hint to body if there's an action but current platform
    // might not support buttons effectively or for clarity
    var body = message;
    if (actionLabel != null) {
      // Clicked on a desktop, tapped on a phone.
      final verb = Platform.isAndroid || Platform.isIOS ? 'Tap' : 'Click';
      body = '$message\n($verb to $actionLabel)';
    }

    try {
      if (!_pluginReady.isCompleted) {
        await _pluginReady.future.timeout(const Duration(seconds: 10));
      }
      if (_systemNotificationsDisabled) {
        // Nothing will be shown to click, and the cleanup timer that would
        // otherwise expire these never started.
        _pendingActions.remove(id);
        _actionTimestamps.remove(id);
        _actionPayloads.remove(id);
        return;
      }
      debugPrint(
        '[NotificationService] Attempting to show system notification ID: $id',
      );
      await _flutterLocalNotificationsPlugin.show(
        id: id,
        title: title,
        body: body,
        notificationDetails: details,
        payload: actionLabel == null ? null : _actionPayload(actionLabel, id),
      );
      debugPrint(
        '[NotificationService] System notification command sent successfully for ID: $id',
      );
    } on Exception catch (e, stack) {
      debugPrint(
        '❌ [NotificationService] Failed to show system notification: $e',
      );
      debugPrintStack(stackTrace: stack);
    }
  }

  /// The payload that identifies one notification's action.
  static String _actionPayload(String actionLabel, int id) =>
      '$actionLabel#$id';

  /// Show toast using Flutter overlay (when Spotlight is visible)
  void _showToastInOverlay(
    String message,
    NotificationType type,
    Duration duration,
  ) {
    // Remove any existing toast first
    _removeCurrentToast();

    final overlay = _navigatorKey?.currentState?.overlay;
    if (overlay == null) {
      debugPrint('❌ [NotificationService] No overlay available');
      return;
    }

    // Create overlay entry
    _currentOverlay = OverlayEntry(
      builder: (context) => _ToastWidget(message: message, type: type),
    );

    // Insert into overlay
    overlay.insert(_currentOverlay!);

    // Auto-dismiss after duration
    _dismissTimer = Timer(duration, _removeCurrentToast);
  }

  @override
  void showClipboardNotification({
    required String content,
    required String deviceType,
  }) {
    // Truncate content for notification
    final truncatedContent = content.length > 50
        ? '${content.substring(0, 50)}...'
        : content;

    showToast(
      message: 'Clipboard from $deviceType: $truncatedContent',
      duration: const Duration(seconds: 3),
    );
  }

  @override
  Future<void> showSystemNotification({
    required String message,
    NotificationType type = NotificationType.info,
  }) async {
    // initialize() is not called on this path: it takes a navigator key, and
    // the Explorer send-file verb has no navigator because it builds no UI.
    // The plugin still has to be set up before it can raise anything, so do it
    // here rather than making every headless caller remember to.
    await _ensureLocalNotifications();
    await _showSystemNotification(message: message, type: type);
  }

  @override
  void showClickableToast({
    required String message,
    required String actionLabel,
    required VoidCallback onAction,
    Duration duration = const Duration(seconds: 3),
  }) {
    debugPrint('🔔 [NotificationService] showClickableToast: "$message"');

    // Check if Spotlight window is visible
    final isSpotlightVisible = _windowService?.isVisible ?? false;

    if (!isSpotlightVisible) {
      // Use system notification with action
      debugPrint(
        '🔔 [NotificationService] Using system notification with action',
      );
      // showClickableToast is synchronous; system notification dispatch runs fire-and-forget.
      unawaited(
        _showSystemNotification(
          message: message,
          actionLabel: actionLabel,
          onAction: onAction,
        ),
      );
    } else {
      // Use clickable overlay when Spotlight is visible
      debugPrint('🔔 [NotificationService] Using clickable overlay');
      _showClickableToastInOverlay(message, actionLabel, onAction, duration);
    }
  }

  /// Show clickable toast using Flutter overlay (when Spotlight is visible)
  void _showClickableToastInOverlay(
    String message,
    String actionLabel,
    VoidCallback onAction,
    Duration duration,
  ) {
    // Remove any existing toast first
    _removeCurrentToast();

    final overlay = _navigatorKey?.currentState?.overlay;
    if (overlay == null) {
      debugPrint('❌ [NotificationService] No overlay available');
      return;
    }

    // Create clickable overlay entry
    _currentOverlay = OverlayEntry(
      builder: (context) => _ClickableToastWidget(
        message: message,
        actionLabel: actionLabel,
        onAction: () {
          onAction();
          _removeCurrentToast();
        },
        onDismiss: _removeCurrentToast,
      ),
    );

    // Insert into overlay
    overlay.insert(_currentOverlay!);

    // Auto-dismiss after duration
    _dismissTimer = Timer(duration, _removeCurrentToast);
  }

  /// Remove the current toast overlay
  void _removeCurrentToast() {
    _dismissTimer?.cancel();
    _dismissTimer = null;

    // mounted, because remove() asserts on an entry that was never inserted -
    // which is the state left behind if overlay.insert() threw after the field
    // was assigned.
    final entry = _currentOverlay;
    _currentOverlay = null;
    if (entry != null && entry.mounted) {
      entry.remove();
    }
  }

  @override
  void dispose() {
    _removeCurrentToast();
    _actionCleanupTimer?.cancel();
    _actionCleanupTimer = null;
    _navigatorKey = null;
    _pendingActions.clear();
    _actionPayloads.clear();
    _actionTimestamps.clear();
  }
}

/// Toast widget with slide-in animation
/// Shows in TOP-MIDDLE when Spotlight is open (doesn't block UI)
class _ToastWidget extends StatefulWidget {
  const _ToastWidget({required this.message, required this.type});

  final String message;
  final NotificationType type;

  @override
  State<_ToastWidget> createState() => _ToastWidgetState();
}

class _ToastWidgetState extends State<_ToastWidget>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<Offset> _slideAnimation;
  late Animation<double> _fadeAnimation;

  @override
  void initState() {
    super.initState();

    _controller = AnimationController(
      duration: GhostAnimations.slow,
      vsync: this,
    );

    // Slide down from top (instead of up from bottom)
    _slideAnimation =
        Tween<Offset>(
          begin: const Offset(0, -1), // Start above (hidden)
          end: Offset.zero, // End at position
        ).animate(
          CurvedAnimation(
            parent: _controller,
            curve: GhostAnimations.entranceCurve,
          ),
        );

    _fadeAnimation = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(
        parent: _controller,
        curve: GhostAnimations.entranceCurve,
      ),
    );

    // Start entrance animation in initState (fire-and-forget TickerFuture).
    unawaited(_controller.forward());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Position at TOP-MIDDLE (between settings and history buttons)
    return Positioned(
      top: 16, // Just below top edge
      left: 0,
      right: 0,
      child: SlideTransition(
        position: _slideAnimation,
        child: FadeTransition(
          opacity: _fadeAnimation,
          child: Center(
            child: Material(
              color: Colors.transparent,
              child: Container(
                constraints: const BoxConstraints(maxWidth: 320),
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  // Glassmorphism matching app theme
                  color: GhostColors.surface.withValues(alpha: 0.95),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.1),
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x80000000),
                      blurRadius: 20,
                      offset: Offset(0, 8),
                    ),
                  ],
                ),
                child: Text(
                  widget.message,
                  style: GhostTypography.body.copyWith(
                    color: Colors.white.withValues(alpha: 0.95),
                    fontWeight: FontWeight.w500,
                    fontSize: 13,
                    letterSpacing: 0.2,
                  ),
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Clickable toast widget with action button
class _ClickableToastWidget extends StatefulWidget {
  const _ClickableToastWidget({
    required this.message,
    required this.actionLabel,
    required this.onAction,
    required this.onDismiss,
  });

  final String message;
  final String actionLabel;
  final VoidCallback onAction;
  final VoidCallback onDismiss;

  @override
  State<_ClickableToastWidget> createState() => _ClickableToastWidgetState();
}

class _ClickableToastWidgetState extends State<_ClickableToastWidget>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<Offset> _slideAnimation;
  late Animation<double> _fadeAnimation;

  @override
  void initState() {
    super.initState();

    _controller = AnimationController(
      duration: GhostAnimations.slow,
      vsync: this,
    );

    _slideAnimation =
        Tween<Offset>(
          begin: const Offset(0, 1), // Start below
          end: Offset.zero,
        ).animate(
          CurvedAnimation(
            parent: _controller,
            curve: GhostAnimations.entranceCurve,
          ),
        );

    _fadeAnimation = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(
        parent: _controller,
        curve: GhostAnimations.entranceCurve,
      ),
    );

    // Start entrance animation in initState (fire-and-forget TickerFuture).
    unawaited(_controller.forward());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Positioned(
      bottom: 20,
      left: 0,
      right: 0,
      child: SlideTransition(
        position: _slideAnimation,
        child: FadeTransition(
          opacity: _fadeAnimation,
          child: Center(
            child: Material(
              color: Colors.transparent,
              child: Container(
                constraints: const BoxConstraints(maxWidth: 500),
                margin: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  color: GhostColors.primary,
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.3),
                      blurRadius: 10,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // Message
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.content_copy,
                              size: 18,
                              color: Colors.white,
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                widget.message,
                                style: GhostTypography.body.copyWith(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w500,
                                  fontSize: 12,
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    // Action button
                    Material(
                      color: Colors.transparent,
                      child: InkWell(
                        onTap: widget.onAction,
                        borderRadius: const BorderRadius.only(
                          topRight: Radius.circular(8),
                          bottomRight: Radius.circular(8),
                        ),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.2),
                            borderRadius: const BorderRadius.only(
                              topRight: Radius.circular(8),
                              bottomRight: Radius.circular(8),
                            ),
                          ),
                          child: Text(
                            widget.actionLabel,
                            style: GhostTypography.body.copyWith(
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ),
                    ),
                    // Dismiss button
                    IconButton(
                      icon: const Icon(Icons.close, size: 16),
                      color: Colors.white.withValues(alpha: 0.7),
                      onPressed: widget.onDismiss,
                      constraints: const BoxConstraints(),
                      padding: const EdgeInsets.all(8),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
