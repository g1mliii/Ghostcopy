import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:super_drag_and_drop/super_drag_and_drop.dart';
import 'package:timeago/timeago.dart' as timeago;
import 'package:window_manager/window_manager.dart';

import '../../locator.dart';
import '../../models/clip_link.dart';
import '../../models/clipboard_item.dart';
import '../../models/clipboard_limits.dart';
import '../../models/spotlight_pin.dart';
import '../../repositories/clipboard_repository.dart';
import '../../services/auth_service.dart';
import '../../services/auto_start_service.dart';
import '../../services/clipboard_service.dart';
import '../../services/clipboard_sync_service.dart';
import '../../services/command_line_tool_service.dart';
import '../../services/device_service.dart';
import '../../services/file_type_service.dart';
import '../../services/hotkey_service.dart';
import '../../services/impl/encryption_service.dart';
import '../../services/impl/temp_file_service.dart';
import '../../services/lifecycle_controller.dart';
import '../../services/media_memory_cache.dart';
import '../../services/notification_service.dart';
import '../../services/settings_service.dart';
import '../../services/transformer_service.dart';
import '../../services/window_service.dart';
import '../../utils/network_errors.dart';
import '../../utils/platform_label.dart';
import '../coalesced_rebuild.dart';
import '../device_type_icon.dart';
import '../platform_adaptive.dart';
import '../theme/animations.dart';
import '../theme/colors.dart';
import '../theme/typography.dart';
import '../viewmodels/spotlight_viewmodel.dart';
import '../widgets/auth_panel.dart';
import '../widgets/cached_clipboard_image.dart';
import '../widgets/clip_link_action.dart';
import '../widgets/file_preview_widget.dart';
import '../widgets/ghost_loading_indicator.dart';
import '../widgets/settings_panel.dart';

/// Platform types for device selection
enum PlatformType {
  all('All Devices', Icons.devices),
  windows('Windows', Icons.desktop_windows),
  macos('macOS', Icons.laptop_mac),
  android('Android', Icons.phone_android),
  ios('iOS', Icons.phone_iphone);

  const PlatformType(this.label, this.icon);

  final String label;
  final IconData icon;
}

/// Navigation panel state for Spotlight window
/// Enforces mutual exclusivity - only one panel can be open at a time
enum SpotlightPanel { none, settings, history, auth }

/// Spotlight window for sending clipboard content
/// Discord/Blip-inspired design with glassmorphism
class SpotlightScreen extends StatefulWidget {
  const SpotlightScreen({
    this.openSettingsOnShow = false,
    this.onSettingsOpened,
    super.key,
  });

  /// Cached panel decorations to avoid recreation on every build
  static final _leftPanelDecoration = BoxDecoration(
    color: GhostColors.surfaceLight,
    boxShadow: const [
      BoxShadow(
        color: Color(0x80000000), // Colors.black with alpha 0.5
        blurRadius: 20,
        offset: Offset(5, 0),
      ),
    ],
  );

  static final _rightPanelDecoration = BoxDecoration(
    color: GhostColors.surfaceLight,
    boxShadow: const [
      BoxShadow(
        color: Color(0x80000000),
        blurRadius: 20,
        offset: Offset(-5, 0),
      ),
    ],
  );

  final bool openSettingsOnShow;
  final VoidCallback? onSettingsOpened;

  @override
  State<SpotlightScreen> createState() => _SpotlightScreenState();
}

class _SpotlightScreenState extends State<SpotlightScreen>
    with TickerProviderStateMixin, WindowListener, CoalescedRebuild {
  // Animation controllers
  late AnimationController _animationController;
  late Animation<double> _fadeAnimation;
  late Animation<double> _scaleAnimation;
  late AnimationController _historySlideController;
  late Animation<Offset> _historySlideAnimation;
  late AnimationController _settingsSlideController;
  late Animation<Offset> _settingsSlideAnimation;
  late AnimationController _authSlideController;
  late Animation<Offset> _authSlideAnimation;

  // Pausable wrappers for lifecycle management (Task 12.1)
  late PausableAnimationController _pausableAnimationController;
  late PausableAnimationController _pausableHistorySlideController;
  late PausableAnimationController _pausableSettingsSlideController;
  late PausableAnimationController _pausableAuthSlideController;
  late final ValueNotifier<bool> _loadingMotionEnabled = ValueNotifier(
    !_lifecycleController.isInTrayMode,
  );
  late final _HiddenListener _hiddenListener = _HiddenListener(
    onHidden: () {
      _loadingMotionEnabled.value = false;
      _hiddenSinceFocus = true;
      _viewModel.onSpotlightHidden();
    },
    onShown: () => _loadingMotionEnabled.value = true,
  );

  /// Whether the window went back to the tray since it last had focus. A
  /// pinned window regains focus every time it is clicked into, and the
  /// opening animation is for an opening, not for each of those.
  bool _hiddenSinceFocus = true;

  // Text controllers
  final TextEditingController _textController = TextEditingController();

  /// What prettifying last produced, to tell an offer from a done job.
  ///
  /// Compared against the field's current contents rather than kept as a "has
  /// been prettified" flag, so editing or pasting over it re-offers the action
  /// without anything having to remember to clear this.
  String? _prettifiedJson;
  final FocusNode _textFieldFocusNode = FocusNode();

  // ViewModel - handles business logic and state
  late final SpotlightViewModel _viewModel;

  // Cached locator lookups for UI services
  late final IAuthService _authService = locator<IAuthService>();
  late final IWindowService _windowService = locator<IWindowService>();
  late final ISettingsService _settingsService = locator<ISettingsService>();
  late final INotificationService _notificationService =
      locator<INotificationService>();
  late final IClipboardSyncService _syncService =
      locator<IClipboardSyncService>();
  late final IClipboardRepository _clipboardRepo =
      locator<IClipboardRepository>();
  late final ITransformerService _transformerService =
      locator<ITransformerService>();
  late final ILifecycleController _lifecycleController =
      locator<ILifecycleController>();
  late final IAutoStartService? _autoStartService =
      locator.isRegistered<IAutoStartService>()
      ? locator<IAutoStartService>()
      : null;
  late final IHotkeyService? _hotkeyService =
      locator.isRegistered<IHotkeyService>() ? locator<IHotkeyService>() : null;
  late final ICommandLineToolService? _commandLineToolService =
      locator.isRegistered<ICommandLineToolService>()
      ? locator<ICommandLineToolService>()
      : null;
  late final IDeviceService? _deviceService =
      locator.isRegistered<IDeviceService>() ? locator<IDeviceService>() : null;

  // UI-only state (not in ViewModel)
  SpotlightPanel _activePanel = SpotlightPanel.none;
  bool get _showHistory => _activePanel == SpotlightPanel.history;
  bool get _showSettings => _activePanel == SpotlightPanel.settings;
  bool get _showAuth => _activePanel == SpotlightPanel.auth;

  /// Whether the auth panel opens on Create Account. Set by the prompts that
  /// asked for one; the settings entry opens it on Sign In.
  bool _authStartsInSignUp = false;

  // Text controller listener for cleanup (Task: Memory leak fix)
  VoidCallback? _textControllerListener;

  // ViewModel listener for cleanup (CRITICAL: prevents memory leak)
  late VoidCallback _viewModelListener;

  // Track focus time to prevent immediate blur (debounce)
  DateTime? _lastFocusTime;

  // Cached preview data to avoid recomputation on every build
  ClipboardItem? _cachedFilePreviewItem;
  ClipboardContent? _cachedFilePreviewSourceContent;

  // Settings state (for UI display only - actual values in SettingsService)
  bool _autoSendEnabled = false;
  int _staleDurationMinutes = 5;
  AutoReceiveBehavior _autoReceiveBehavior = AutoReceiveBehavior.smart;

  @override
  void initState() {
    super.initState();

    // Get singleton ViewModel from locator
    _viewModel = locator<SpotlightViewModel>();

    // Listen to ViewModel changes and trigger UI rebuild
    // Store listener for removal in dispose (CRITICAL: prevents memory leak)
    _viewModelListener = () {
      if (mounted) {
        // Sync text controller with ViewModel content (fixes clipboard populate issue)
        if (_textController.text != _viewModel.content) {
          _textController.text = _viewModel.content;
          // Move cursor to end
          _textController.selection = TextSelection.fromPosition(
            TextPosition(offset: _textController.text.length),
          );
        }
        // Now, not at the next build: a hide releases the payload, and a
        // hidden window may not draw again to drop this reference to it.
        if (_viewModel.clipboardContent == null) {
          _cachedFilePreviewItem = null;
          _cachedFilePreviewSourceContent = null;
        }
        scheduleRebuild();
      }
    };
    _viewModel.addListener(_viewModelListener);
    // Loads history and sets up the realtime callback. initState cannot
    // await; the listener above rebuilds as each part lands.
    unawaited(_viewModel.initialize());

    // Load settings for UI state
    // initState cannot await; each load updates the state when it lands.
    unawaited(_initializeSettings());
    unawaited(_viewModel.loadPinned());

    // Set up animations (100ms, ease-out - snappy spotlight appear)
    _animationController = AnimationController(
      duration: const Duration(milliseconds: 100),
      vsync: this,
    );

    _fadeAnimation = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(parent: _animationController, curve: Curves.easeOut),
    );

    _scaleAnimation = Tween<double>(begin: 0.95, end: 1).animate(
      CurvedAnimation(parent: _animationController, curve: Curves.easeOut),
    );

    // The three panels slide in identically - 120ms, ease-out - and differ only
    // in which edge they come from. History enters from the right, Settings and
    // Auth from the left.
    final (historyController, historyAnimation) = _buildSlide(fromX: 1);
    _historySlideController = historyController;
    _historySlideAnimation = historyAnimation;

    final (settingsController, settingsAnimation) = _buildSlide(fromX: -1);
    _settingsSlideController = settingsController;
    _settingsSlideAnimation = settingsAnimation;

    final (authController, authAnimation) = _buildSlide(fromX: -1);
    _authSlideController = authController;
    _authSlideAnimation = authAnimation;

    // Wrap AnimationControllers in Pausable wrappers and register with LifecycleController
    // for Tray Mode. These will be paused when window is hidden, resumed when shown.
    _pausableAnimationController = PausableAnimationController(
      _animationController,
    );
    _pausableHistorySlideController = PausableAnimationController(
      _historySlideController,
    );
    _pausableSettingsSlideController = PausableAnimationController(
      _settingsSlideController,
    );
    _pausableAuthSlideController = PausableAnimationController(
      _authSlideController,
    );

    final lifecycle = _lifecycleController;
    final pausables = [
      _pausableAnimationController,
      _pausableHistorySlideController,
      _pausableSettingsSlideController,
      _pausableAuthSlideController,
      _hiddenListener,
    ];

    for (final pausable in pausables) {
      if (!lifecycle.addPausable(pausable)) {
        // Run unmanaged rather than disposing. Disposing here left a `late`
        // field holding a dead controller that the rest of this State still
        // drives - the very next `_animationController.forward()` would throw,
        // and dispose() would then dispose it a second time. Losing tray-mode
        // pausing for this screen is a far smaller problem than a crash, and
        // reaching the limit at all means something else is leaking.
        debugPrint(
          '[Spotlight] ⚠️ Could not register pausable - lifecycle limit '
          'reached. Animations will run unmanaged in tray mode.',
        );
      }
    }

    // Listen to text changes and update ViewModel
    _textControllerListener = () {
      final text = _textController.text;
      // Update ViewModel content (triggers debounced content detection)
      _viewModel.updateContent(text);
    };
    _textController.addListener(_textControllerListener!);

    // Add window listener
    windowManager.addListener(this);

    // Note: hCaptcha is initialized once in main.dart, not here
    // Note: Realtime subscription and clipboard monitoring are handled
    // by ClipboardSyncService (runs persistently in background)

    // Check if we should open settings on startup
    if (widget.openSettingsOnShow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // A post-frame callback cannot await; the panel opens when ready.
        unawaited(_openSettings());
      });
    }

    // Fix for empty UI on first launch:
    // Check if window is already focused when widget mounts.
    // If so, trigger the entry animation manually because onWindowFocus listener
    // might have been registered after the focus event already fired.
    // All of the focus, not just its animation and restore: the view model
    // outlives this widget, and a restore without the focus that clears its
    // hidden flag after a hide does nothing.
    // Not in tray mode, though: a remount behind the tray menu finds the
    // menu's window focused while the Spotlight is still hidden. Going to
    // the Spotlight from there runs showSpotlight, whose own focus follows;
    // answering this one too would open a composer in a hidden window.
    // Lifecycle callbacks cannot await; a late answer is checked against
    // mounted and tray mode before it acts.
    unawaited(
      windowManager.isFocused().then((isFocused) {
        if (isFocused && mounted && !_lifecycleController.isInTrayMode) {
          onWindowFocus();
        }
      }),
    );
  }

  @override
  void didUpdateWidget(SpotlightScreen oldWidget) {
    super.didUpdateWidget(oldWidget);

    // Check if openSettingsOnShow changed to true
    if (!oldWidget.openSettingsOnShow && widget.openSettingsOnShow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // A post-frame callback cannot await; the panel opens when ready.
        unawaited(_openSettings());
      });
    }
  }

  Future<void> _openSettings() async {
    if (!_showSettings) {
      setState(() => _activePanel = SpotlightPanel.settings);
      await _settingsSlideController.forward();
    }
    // Consume every tray request, including one for an already-open panel,
    // so the next request can trigger another false-to-true transition.
    if (mounted) widget.onSettingsOpened?.call();
  }

  // _viewModel.refreshHistory and _debouncedLoadHistory removed - now in ViewModel

  /// Close any active panel with animation, then update state after completion.
  /// Awaits the reverse animation to prevent the panel from being removed
  /// from the widget tree before the slide-out animation finishes.
  /// A panel slide-in from the given edge: -1 is off-screen left, 1 is right.
  (AnimationController, Animation<Offset>) _buildSlide({
    required double fromX,
  }) {
    final controller = AnimationController(
      duration: const Duration(milliseconds: 120),
      vsync: this,
    );
    final animation = Tween<Offset>(begin: Offset(fromX, 0), end: Offset.zero)
        .animate(
          CurvedAnimation(
            parent: controller,
            curve: GhostAnimations.entranceCurve,
          ),
        );
    return (controller, animation);
  }

  Future<void> _closeActivePanel() async {
    final panel = _activePanel;
    if (panel == SpotlightPanel.none) return;

    switch (panel) {
      case SpotlightPanel.auth:
        await _authSlideController.reverse();
      case SpotlightPanel.settings:
        await _settingsSlideController.reverse();
      case SpotlightPanel.history:
        await _historySlideController.reverse();
      case SpotlightPanel.none:
        return;
    }
    if (mounted) {
      setState(() => _activePanel = SpotlightPanel.none);
      // The composer is showing again. Not after Create Account, which
      // opened a panel of its own and has already had its answer.
      if (panel == SpotlightPanel.history) _textFieldFocusNode.requestFocus();
      if (panel != SpotlightPanel.auth) {
        unawaited(
          _viewModel.offerCardsIfDue(
            composerVisible: () =>
                mounted && _activePanel == SpotlightPanel.none,
          ),
        );
      }
    }
  }

  /// Initialize settings service and load saved settings
  Future<void> _initializeSettings() async {
    try {
      await _settingsService.initialize();

      // Load saved settings
      final autoSend = await _settingsService.getAutoSendEnabled();
      final staleDuration = await _settingsService
          .getClipboardStaleDurationMinutes();
      final autoReceive = await _settingsService.getAutoReceiveBehavior();

      if (mounted) {
        setState(() {
          _autoSendEnabled = autoSend;
          _staleDurationMinutes = staleDuration;
          _autoReceiveBehavior = autoReceive;
        });
      }
    } on Exception catch (e) {
      debugPrint('Failed to load settings: $e');
    }
  }

  @override
  void dispose() {
    // Wrap in try-catch to ensure all resources are disposed even if one fails
    // This prevents cascading failures and memory leaks

    // Note: ClipboardSyncService handles realtime subscription and clipboard monitoring
    // We don't need to clean those up here - they persist in the background

    // CRITICAL: Remove ViewModel listener before disposing screen resources.
    // The ViewModel itself is a singleton and is not disposed here.
    try {
      _viewModel.removeListener(_viewModelListener);
    } on Exception catch (e) {
      debugPrint('Error removing ViewModel listener: $e');
    }

    try {
      // Remove Pausable wrappers from LifecycleController before disposing (Task 12.1)
      // This prevents memory leaks from unbounded Set growth
      _lifecycleController
        ..removePausable(_hiddenListener)
        ..removePausable(_pausableAuthSlideController)
        ..removePausable(_pausableSettingsSlideController)
        ..removePausable(_pausableHistorySlideController)
        ..removePausable(_pausableAnimationController);
    } on Exception catch (e) {
      debugPrint('Error removing pausable controllers: $e');
    }
    _loadingMotionEnabled.dispose();

    try {
      // Dispose in reverse order of creation
      windowManager.removeListener(this);
    } on Exception catch (e) {
      debugPrint('Error removing window manager listener: $e');
    }

    // Clear file picker flag if still set
    try {
      if (_viewModel.isFilePickerOpen) {
        _viewModel.setFilePickerOpen(isOpen: false);
      }
    } on Exception catch (e) {
      debugPrint('Error clearing file picker flag: $e');
    }

    // Dispose animation controllers individually to prevent cascading failures
    final controllers = [
      ('authSlide', _authSlideController),
      ('settingsSlide', _settingsSlideController),
      ('historySlide', _historySlideController),
      ('animation', _animationController),
    ];

    for (final (name, controller) in controllers) {
      try {
        controller.dispose();
      } on Exception catch (e) {
        debugPrint('Error disposing $name controller: $e');
      }
    }

    // Dispose text controllers and focus nodes (unlikely to throw, but wrapped for safety)
    try {
      // Remove text controller listener before disposal (Memory leak fix)
      if (_textControllerListener != null) {
        _textController.removeListener(_textControllerListener!);
      }
      _textController.dispose();
      _textFieldFocusNode.dispose();
    } on Exception catch (e) {
      debugPrint('Error disposing controllers and focus nodes: $e');
    }

    super.dispose();
  }

  @override
  void onWindowFocus() {
    _lastFocusTime = DateTime.now();
    unawaited(
      _viewModel.onWindowFocused(
        composerVisible: () => mounted && _activePanel == SpotlightPanel.none,
      ),
    );
    // Wait for window to be fully sized/positioned before animating
    // This prevents warped appearance on first few launches
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        // Trigger animation after window is ready
        final reopened = _hiddenSinceFocus;
        if (!_viewModel.isPinned || reopened) {
          // The animation runs on its own; nothing waits for it to finish.
          unawaited(_animationController.forward(from: 0));
        }
        _hiddenSinceFocus = false;

        // Clicked back into a pinned window with a panel up: the panel still
        // has its field focused, and the composer behind it is not what the
        // user came back to. Auto-paste there would put whatever they just
        // copied - a password from a manager, say - under it, ready to send.
        if (!reopened && _activePanel != SpotlightPanel.none) return;

        // Populate from clipboard and focus
        unawaited(_viewModel.restoreOrPopulateComposer());
        _textFieldFocusNode.requestFocus();
      }
    });
  }

  @override
  void onWindowBlur() {
    // First, before anything returns: the tray click asks when this was.
    _windowService.noteBlur();

    // Debounce: Ignore blur events immediately after focus (prevents flicker/auto-close)
    if (_lastFocusTime != null &&
        DateTime.now().difference(_lastFocusTime!) <
            const Duration(milliseconds: 500)) {
      return;
    }

    // Don't hide window if file picker is open (file picker takes focus)
    if (_viewModel.isFilePickerOpen) {
      return;
    }

    // Pinned: the window stays, so none of the tray optimizations below
    // apply either - they clear images and payloads from a window that is
    // still on screen. Escape, the tray icon and unpinning still hide it.
    if (_viewModel.keepsOpen) return;

    // Hide window when it loses focus (user clicks outside)
    // A focus callback cannot await; the window service owns the hide.
    unawaited(_windowService.hideSpotlight());

    // Aggressive Tray Optimization:
    // 1. The composer's payload is released by SpotlightViewModel.
    //    onSpotlightHidden, which every way of hiding reaches: auto-paste's
    //    content goes, and a draft keeps only its text and a file's path.

    // 2. Clear Image Cache to release texture memory immediately
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();

    // 3. Unfocus text fields to release IME resources
    FocusManager.instance.primaryFocus?.unfocus();

    // 4. Trim downloaded media rather than dropping it.
    //
    // This used to clear() the whole 24MB cache on the reasoning that it is
    // overhead while hidden. It is not much of one: hidden, the process sits
    // at ~107MB that is dominated by mapped modules - 44.8MB of GPU driver
    // and 20.5MB of Flutter engine - so clearing every image reclaimed about
    // 5MB. What it did reliably buy was a slow reopen. The disk copy is
    // stored encrypted, deliberately, so every thumbnail that came back paid
    // a disk read, an isolate spawn, an AES pass and a decode. Keeping the
    // few most recently used images costs a few MB against a number no cache
    // moves, and they are the ones about to be on screen again.
    //
    // Measurements behind this: docs/windows-performance.md.
    MediaMemoryCache.instance.trimTo(MediaMemoryCache.idleBytes);

    // Handing the working set back to Windows happens in
    // LifecycleController.enterTrayMode, which every way of hiding reaches -
    // not only this one.

    debugPrint('[Spotlight] 📦 Tray Optimizations Applied (Memory Cleared)');
  }

  // _populateFromClipboard and _handleSend removed - now in ViewModel

  /// Wrapper for ViewModel.handleSend that clears text controller and hides window
  Future<void> _handleSend() async {
    await _viewModel.handleSend(
      onSendSuccess: () async {
        if (!mounted) return;

        _textController.clear();

        // Close window after brief delay - unless it is pinned, and staying
        // up for the next one is the point.
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (mounted && !_viewModel.keepsOpen) {
          await _windowService.hideSpotlight();
        }
      },
    );
  }

  void _clearPendingAttachmentPreview() {
    final hasAttachment =
        (_viewModel.clipboardContent?.hasFile ?? false) ||
        (_viewModel.clipboardContent?.hasImage ?? false);
    if (!hasAttachment) {
      return;
    }

    _viewModel.clearClipboardPayload();
    _textController.clear();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _textFieldFocusNode.requestFocus();
      }
    });

    debugPrint('[Spotlight] Cleared pending attachment preview');
  }

  Widget _buildAttachmentClearButton({required String tooltip}) {
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: GhostColors.surfaceAlpha85,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: GhostColors.glassBorder),
      ),
      child: IconButton(
        onPressed: _clearPendingAttachmentPreview,
        icon: const Icon(Icons.close_rounded, size: 14),
        color: GhostColors.textMuted,
        tooltip: tooltip,
        splashRadius: 14,
        padding: EdgeInsets.zero,
      ),
    );
  }

  /// Load a file into the composer preview, ready for the user to press Send.
  ///
  /// Shared by the upload button and by drag-and-drop. They had grown two
  /// copies of this tail - size check, read, type detection, the display
  /// string, the toast - and the copies had already diverged: only the picker
  /// asked for confirmation above the warning threshold, so dragging in an 8MB
  /// file skipped the prompt that picking the same file showed.
  ///
  /// [successMessage] is optional: a drop needs no toast, because the staged
  /// file is already named in the text field.
  Future<bool> _stageFile(
    File fileObj,
    String filename, {
    String? successMessage,
  }) async {
    // Checked before reading, so a huge file is rejected without ever being
    // pulled into memory.
    final fileSizeBytes = await fileObj.length();
    if (fileSizeBytes > ClipboardLimits.maxFileBytes) {
      if (mounted) {
        _notificationService.showToast(
          message:
              'File too large: $filename (max ${ClipboardLimits.maxFileLabel})',
          type: NotificationType.error,
        );
      }
      return false;
    }

    if (fileSizeBytes > ClipboardLimits.largeFileWarningBytes) {
      if (!mounted) return false;
      final sizeMB = (fileSizeBytes / 1048576).toStringAsFixed(1);
      final shouldContinue = await Adaptive.confirm(
        context,
        title: 'Large File Warning',
        message:
            'This file is $sizeMB MB. Upload may take 10-20 seconds.\n\nContinue?',
        confirmText: 'Upload',
      );
      if (!shouldContinue) return false;
    }

    final bytes = await fileObj.readAsBytes();
    final fileTypeInfo = FileTypeService.instance.detectFromBytes(
      bytes,
      filename,
    );

    if (!mounted) return false;

    final sizeKB = (bytes.length / 1024).toStringAsFixed(1);
    final displayText = 'File ready to send: $filename ($sizeKB KB)';
    _viewModel.setFileContent(
      ClipboardContent.file(bytes, filename, fileTypeInfo.mimeType),
      displayText,
      sourcePath: fileObj.path,
    );
    _textController.text = displayText;

    if (successMessage != null) {
      _notificationService.showToast(
        message: successMessage,
        type: NotificationType.success,
      );
    }

    debugPrint('[Spotlight] File staged: $filename (${bytes.length} bytes)');
    return true;
  }

  Future<void> _handleFileUpload() async {
    try {
      // Set flag to prevent window blur from closing window
      _viewModel.setFilePickerOpen(isOpen: true);

      final result = await FilePicker.pickFiles(
        onFileLoading: (status) => debugPrint('File loading: $status'),
      );

      // Clear flag after file picker closes
      if (mounted) {
        _viewModel.setFilePickerOpen(isOpen: false);
      }

      if (result == null || result.files.isEmpty) {
        // User cancelled
        return;
      }

      final file = result.files.first;
      final path = file.path;

      if (path == null) {
        throw Exception('File path is null');
      }

      await _stageFile(
        File(path),
        file.name,
        successMessage: 'File ready: ${file.name}',
      );
    } on Exception catch (e) {
      debugPrint('[SpotlightScreen] Failed to load file: $e');
      if (mounted) {
        // Clear file picker flag on error
        _viewModel.setFilePickerOpen(isOpen: false);

        _notificationService.showToast(
          message: 'Failed to load file: $e',
          type: NotificationType.error,
        );
      }
    } finally {
      // Ensure flag is always cleared
      if (mounted && _viewModel.isFilePickerOpen) {
        _viewModel.setFilePickerOpen(isOpen: false);
      }
    }
  }

  /// Stage a file that arrived by drag-and-drop, exactly as the upload button
  /// does: load it into the preview and let the user press Send.
  Future<void> _stageDroppedFile(String path) async {
    try {
      final fileObj = File(path);
      if (!fileObj.existsSync()) return;

      final filename = path.split(Platform.pathSeparator).last;
      await _stageFile(fileObj, filename);
    } on Object catch (e) {
      debugPrint('[Spotlight] Failed to stage dropped file: $e');
      if (mounted) {
        _notificationService.showToast(
          message: 'Could not read dropped file',
          type: NotificationType.error,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Accept files and images dropped onto the window, so dragging something in
    // works as well as the upload button - and mirrors dragging clips out.
    return DropRegion(
      formats: const [...Formats.standardFormats],
      hitTestBehavior: HitTestBehavior.opaque,
      onDropOver: (event) {
        // Only offer a copy cursor for things we can actually accept.
        final item = event.session.items.firstOrNull;
        if (item == null) return DropOperation.none;
        return item.canProvide(Formats.fileUri)
            ? DropOperation.copy
            : DropOperation.none;
      },
      onPerformDrop: (event) async {
        for (final item in event.session.items) {
          final reader = item.dataReader;
          if (reader == null) continue;
          if (!reader.canProvide(Formats.fileUri)) continue;

          // getValue is callback-based; bridge it to a Future so drops are
          // staged one at a time rather than racing each other.
          final completer = Completer<Uri?>();
          reader.getValue(
            Formats.fileUri,
            completer.complete,
            onError: (_) => completer.complete(null),
          );
          final uri = await completer.future;
          if (uri == null) continue;

          await _stageDroppedFile(uri.toFilePath());
          // One attachment at a time: the send flow stages a single file.
          break;
        }
      },
      child: Shortcuts(
        shortcuts: <ShortcutActivator, Intent>{
          const SingleActivator(LogicalKeyboardKey.escape):
              const DismissIntent(),
        },
        child: Actions(
          actions: <Type, Action<Intent>>{
            DismissIntent: CallbackAction<DismissIntent>(
              onInvoke: (intent) {
                // Handle Escape key - close active panel or hide window
                if (_activePanel != SpotlightPanel.none) {
                  // A synchronous handler; the panel closes on its own.
                  unawaited(_closeActivePanel());
                } else {
                  // The hide releases the composer's memory, as on blur.
                  // A synchronous handler; the window service hides it.
                  unawaited(_windowService.hideSpotlight());
                }
                return null;
              },
            ),
          },
          child: Focus(
            autofocus: true,
            descendantsAreFocusable: true,
            child: Scaffold(
              backgroundColor: GhostColors.surface,
              body: Stack(
                children: [
                  // Main content - wrapped in IgnorePointer when a panel is open
                  // to skip hit-testing the entire main content tree (perf: reduces
                  // hit-test depth from ~123 to ~40 layers when panels are open)
                  IgnorePointer(
                    ignoring: _activePanel != SpotlightPanel.none,
                    child: RepaintBoundary(
                      child: FadeTransition(
                        opacity: _fadeAnimation,
                        child: ScaleTransition(
                          scale: _scaleAnimation,
                          child: Center(
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(
                                20,
                                50,
                                20,
                                20,
                              ), // Extra top padding for buttons
                              // Only the content area scrolls. Everything used
                              // to sit in one scroll view, so pasting enough
                              // text pushed Send off the bottom and the user
                              // had to scroll a 500x400 window to reach the
                              // one control the window exists for. The
                              // destination chips and Send are outside it now
                              // and cannot move.
                              //
                              // Flexible, not Expanded: with a short clip the
                              // column still shrinks to its content and stays
                              // centred, which is the ordinary case. It only
                              // takes the remaining height when there is more
                              // text than fits, and the field scrolls inside
                              // that.
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _buildHeader(),
                                  const SizedBox(height: 12),
                                  Flexible(
                                    child: SingleChildScrollView(
                                      physics: const ClampingScrollPhysics(),
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          // Inside the scroll view, so at
                                          // large text sizes its extra height
                                          // scrolls instead of overflowing.
                                          if (_viewModel.showAccountOffer) ...[
                                            _buildAccountOffer(),
                                            const SizedBox(height: 10),
                                          ],
                                          if (_viewModel
                                              .showEncryptionOffer) ...[
                                            _buildEncryptionOffer(),
                                            const SizedBox(height: 10),
                                          ],
                                          _buildTextField(),
                                          const SizedBox(height: 10),
                                          // Empty for JSON and plain text, so
                                          // this spreads to nothing rather
                                          // than reserving space for a preview
                                          // that is not coming.
                                          ..._buildTransformerUI(),
                                        ],
                                      ),
                                    ),
                                  ),
                                  // Outside the scroll view, so nothing that
                                  // grows the footer - an error, a larger
                                  // text size - can scroll it out of sight.
                                  if (_buildComposerActions()
                                      case final actions?) ...[
                                    actions,
                                    const SizedBox(height: 8),
                                  ],
                                  _buildPlatformSelector(),
                                  const SizedBox(height: 12),
                                  _buildSendButton(),
                                  if (_viewModel.errorMessage != null) ...[
                                    const SizedBox(height: 10),
                                    _buildErrorMessage(),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ), // Close IgnorePointer
                  // The strip above the content moves the window: it has no
                  // title bar, and a pinned one is otherwise stuck in front
                  // of whatever the user clicked into. Under the buttons, so
                  // they still take their own clicks.
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: 50,
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onPanStart: (_) =>
                          unawaited(_windowService.startDragging()),
                    ),
                  ),
                  // Settings button - Top Left
                  Positioned(top: 12, left: 12, child: _buildSettingsButton()),
                  // Beside it, centred on the 42px button
                  if (_viewModel.showGuestBadge)
                    Positioned(top: 21, left: 60, child: _buildGuestBadge()),
                  // History button - Top Right
                  Positioned(top: 12, right: 12, child: _buildHistoryButton()),
                  // Pin - beside History, where window controls sit
                  Positioned(top: 12, right: 60, child: _buildPinButton()),
                  // Click-outside overlay to close any active panel
                  // Uses HitTestBehavior.opaque to catch taps without walking
                  // child tree (perf: stops hit-test traversal immediately)
                  if (_activePanel != SpotlightPanel.none)
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _closeActivePanel,
                      ),
                    ),
                  // Auth panel overlay (left side, wider than settings)
                  if (_showAuth) _buildAuthPanel(),
                  // Settings panel overlay (left side)
                  if (_showSettings) _buildSettingsPanel(),
                  // History panel overlay (right side)
                  if (_showHistory) _buildHistoryPanel(),
                ],
              ), // Close Stack (body)
            ), // Close Scaffold
          ), // Close Focus
        ), // Close Actions
      ), // Close Shortcuts
    ); // Close DropRegion
  }

  /// Build header: the wordmark alone, centred.
  ///
  /// The logo image sat beside it, which pushed the pair off-centre (the Row
  /// centred icon+text as a unit, so the word itself never lined up with the
  /// window). The mark is already on the tray icon and the taskbar, so it was
  /// restating what the user can see anyway.
  Widget _buildHeader() {
    return Center(
      child: Text(
        'GhostCopy',
        style: GhostTypography.headline.copyWith(
          color: GhostColors.textPrimary,
        ),
      ),
    );
  }

  /// Open the auth panel on Create Account, from whichever panel is up.
  Future<void> _openCreateAccount() async {
    _viewModel.dismissAccountOffer();
    if (_showAuth) return;
    await _closeActivePanel();
    if (!mounted) return;
    setState(() {
      _authStartsInSignUp = true;
      _activePanel = SpotlightPanel.auth;
    });
    unawaited(_authSlideController.forward());
  }

  /// Open Settings from the encryption card. The switch is there, with the
  /// passphrase dialog and its checks; this does not grow a second way in.
  /// Opens Settings scrolled to the switch, rather than at the top of the
  /// list. Hides the card without snoozing it: following its button is not
  /// "not now", and the run's one showing is used either way.
  Future<void> _openEncryptionSettings() async {
    _viewModel.hideEncryptionOffer();
    _revealEncryptionOnOpen = true;
    await _openSettings();
  }

  /// Read by the next settings panel built, then cleared.
  bool _revealEncryptionOnOpen = false;

  /// The card suggesting encryption. The rules for when it shows live in
  /// SpotlightViewModel.offerEncryptionIfDue.
  Widget _buildEncryptionOffer() {
    return _buildOfferCard(
      icon: Icons.lock_outline,
      message:
          'Use end-to-end encryption for new clips you sync from this device.',
      actionLabel: 'Turn on in Settings',
      onAction: _openEncryptionSettings,
      onDismiss: _viewModel.dismissEncryptionOffer,
    );
  }

  /// The card asking a guest to make an account. The rules for when it shows
  /// live in SpotlightViewModel.showAccountOffer.
  Widget _buildAccountOffer() {
    return _buildOfferCard(
      icon: Icons.cloud_done_outlined,
      message: 'Keep your clips if you reinstall or switch computers.',
      actionLabel: 'Create account',
      onAction: _openCreateAccount,
      onDismiss: _viewModel.dismissAccountOffer,
    );
  }

  /// One quiet card above the composer: a line of why, "Not now", and the
  /// action.
  Widget _buildOfferCard({
    required IconData icon,
    required String message,
    required String actionLabel,
    required VoidCallback onAction,
    required VoidCallback onDismiss,
  }) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
      decoration: BoxDecoration(
        color: GhostColors.primaryAlpha10,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: GhostColors.primaryAlpha30),
      ),
      // Message above, actions below in a Wrap: one row could not fit both
      // buttons beside the text at large text sizes in a 500px window.
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 18, color: GhostColors.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  message,
                  style: GhostTypography.caption.copyWith(
                    color: GhostColors.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 4,
            children: [
              TextButton(
                onPressed: onDismiss,
                style: TextButton.styleFrom(
                  foregroundColor: GhostColors.textMuted,
                  visualDensity: VisualDensity.compact,
                ),
                child: const Text('Not now'),
              ),
              FilledButton(
                onPressed: onAction,
                style: FilledButton.styleFrom(
                  backgroundColor: GhostColors.primary,
                  visualDensity: VisualDensity.compact,
                ),
                child: Text(actionLabel),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// "Guest" beside the settings button: a standing way to an account for a
  /// user who is not one yet, which never asks for anything by itself.
  Widget _buildGuestBadge() {
    return Tooltip(
      message: 'Using a guest account. Create one to keep your clips.',
      child: InkWell(
        onTap: _openCreateAccount,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: GhostColors.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.person_outline,
                size: 13,
                color: GhostColors.textMuted,
              ),
              const SizedBox(width: 4),
              Text(
                'Guest',
                style: GhostTypography.caption.copyWith(
                  color: GhostColors.textMuted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Build settings button for top-left corner
  Widget _buildSettingsButton() {
    return _HoverableIconButton(
      icon: Icons.settings,
      tooltip: 'Settings',
      isActive: _showSettings,
      onTap: () {
        if (_showSettings) {
          // Tap handlers are synchronous; the panel animates on its own.
          unawaited(_closeActivePanel());
        } else {
          setState(() => _activePanel = SpotlightPanel.settings);
          unawaited(_settingsSlideController.forward());
        }
      },
    );
  }

  /// Pinned, the Spotlight behaves like a window: it stays open and on top
  /// when focus moves elsewhere. The control lives here, at the moment the
  /// auto-hide gets in the way, rather than as a setting to go looking for.
  /// One button, three states, cycled by clicking: off, pinned (stays open,
  /// other windows can cover it), pinned on top. Each has its own icon and
  /// a tooltip that says what the next click does.
  Widget _buildPinButton() {
    final (icon, badge, tooltip) = switch (_viewModel.pin) {
      SpotlightPin.off => (
        Icons.push_pin_outlined,
        null,
        'Keep open when clicking away',
      ),
      SpotlightPin.open => (
        Icons.push_pin,
        null,
        'Pinned: stays open like a normal window - '
            '${Platform.isMacOS ? 'Cmd-Tab' : 'Alt-Tab'} back to it.\n'
            'Click to keep it on top',
      ),
      SpotlightPin.onTop => (
        Icons.push_pin,
        Icons.arrow_upward_rounded,
        'Pinned on top of other windows.\nClick to unpin',
      ),
    };
    return _HoverableIconButton(
      icon: icon,
      badge: badge,
      tooltip: tooltip,
      isActive: _viewModel.isPinned,
      onTap: () => unawaited(_viewModel.cyclePin()),
    );
  }

  /// Build history button for top-right corner
  Widget _buildHistoryButton() {
    return _HoverableIconButton(
      icon: Icons.history,
      tooltip: 'Clipboard history',
      isActive: _showHistory,
      onTap: () {
        if (_showHistory) {
          // Tap handlers are synchronous; the panel animates on its own.
          unawaited(_closeActivePanel());
        } else {
          setState(() => _activePanel = SpotlightPanel.history);
          unawaited(_historySlideController.forward());
        }
      },
    );
  }

  /// Build image preview (shown when clipboard contains image)
  Widget? _buildImagePreview() {
    final content = _viewModel.clipboardContent;
    // Check for null content, no image flag, or missing bytes
    if (content == null || !content.hasImage || content.imageBytes == null) {
      return null;
    }

    final imageBytes = content.imageBytes!;
    final mimeType = content.mimeType ?? 'unknown';
    // Calculate size safely
    final sizeKB = (imageBytes.length / 1024).toStringAsFixed(1);

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: GhostColors.surfaceLight,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: GhostColors.primaryAlpha30),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Image ready to send',
                  style: GhostTypography.caption.copyWith(
                    color: GhostColors.textMuted,
                    fontSize: 11,
                  ),
                ),
              ),
              _buildAttachmentClearButton(tooltip: 'Remove image'),
            ],
          ),
          const SizedBox(height: 8),
          // Image thumbnail
          // Perf: Container with clipBehavior instead of ClipRRect to
          // avoid saveLayer on raster thread
          Container(
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(6)),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 80),
              child: Image.memory(
                imageBytes,
                fit: BoxFit.contain,
                // Cap DPI scaling at 2x to prevent excessive memory usage on high-DPI displays
                cacheHeight:
                    (80 *
                            MediaQuery.devicePixelRatioOf(
                              context,
                            ).clamp(1.0, 2.0))
                        .round(),
                errorBuilder: (context, error, stackTrace) {
                  return Container(
                    height: 80,
                    alignment: Alignment.center,
                    child: Icon(
                      Icons.broken_image,
                      size: 40,
                      color: GhostColors.textMuted,
                    ),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: 8),
          // Image info
          Text(
            '${mimeType.split('/').last.toUpperCase()} • $sizeKB KB',
            style: GhostTypography.caption.copyWith(
              color: GhostColors.textMuted,
              fontSize: 11,
            ),
          ),
        ],
      ),
    );
  }

  /// Build file preview (shown when clipboard contains file)
  /// Caches the temp ClipboardItem to avoid re-detecting file type on every build
  Widget? _buildFilePreview() {
    final content = _viewModel.clipboardContent;
    // Check for null content, no file flag, or missing bytes
    if (content == null || !content.hasFile || content.fileBytes == null) {
      _cachedFilePreviewItem = null;
      _cachedFilePreviewSourceContent = null;
      return null;
    }

    // Recompute when clipboard content instance changes to avoid stale metadata.
    if (_cachedFilePreviewItem == null ||
        !identical(_cachedFilePreviewSourceContent, content)) {
      final fileBytes = content.fileBytes!;
      final filename = content.filename ?? 'file';

      final fileTypeInfo = FileTypeService.instance.detectFromBytes(
        fileBytes,
        filename,
      );

      _cachedFilePreviewItem = ClipboardItem(
        id: '0',
        userId: '',
        content: '',
        deviceType: '',
        createdAt: DateTime.now(),
        contentType: fileTypeInfo.contentType,
        fileSizeBytes: fileBytes.length,
        metadata: ClipboardMetadata(originalFilename: filename),
      );
      _cachedFilePreviewSourceContent = content;
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'File ready to send',
                  style: GhostTypography.caption.copyWith(
                    color: GhostColors.textMuted,
                    fontSize: 11,
                  ),
                ),
              ),
              _buildAttachmentClearButton(tooltip: 'Remove file'),
            ],
          ),
          const SizedBox(height: 8),
          FilePreviewWidget(item: _cachedFilePreviewItem!),
        ],
      ),
    );
  }

  Widget _buildTextField() {
    // Cache preview widgets to avoid double construction (performance: build once, use twice)
    final cachedFilePreview = _buildFilePreview();
    final cachedImagePreview = _buildImagePreview();

    final hasFile = _viewModel.clipboardContent?.hasFile ?? false;
    final hasImage = _viewModel.clipboardContent?.hasImage ?? false;

    return RepaintBoundary(
      // Isolate text field repaints
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // File preview (if clipboard has file) - cached to avoid double construction
          ?cachedFilePreview,
          // Image preview (if clipboard has image) - cached to avoid double construction
          ?cachedImagePreview,
          // FIXED: Hide text field when file/image present (text is ignored anyway)
          if (!hasFile && !hasImage)
            TextField(
              controller: _textController,
              focusNode: _textFieldFocusNode,
              autofocus: true,
              maxLines: 6,
              minLines: 3,
              style: GhostTypography.body.copyWith(
                color: GhostColors.textPrimary,
              ),
              decoration: InputDecoration(
                hintText: 'Paste or type your content...',
                hintStyle: TextStyle(color: GhostColors.textMuted),
                filled: true,
                fillColor: GhostColors.surfaceLight,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none,
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(
                    color: GhostColors.primary,
                    width: 2,
                  ),
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
              ),
              onSubmitted: (_) => _handleSend(),
            ),
        ],
      ),
    );
  }

  /// Upload, and Prettify JSON when it applies, in the fixed footer above
  /// the chips. Null while a file or image is loaded, which replaces both.
  ///
  /// It used to sit under the text field, inside the scroll view - the last
  /// thing in it, so anything that made the footer taller scrolled it out of
  /// a 400px window first. A "Sending to ... only" line above Send did that
  /// whenever a chip was picked.
  Widget? _buildComposerActions() {
    final content = _viewModel.clipboardContent;
    if ((content?.hasFile ?? false) || (content?.hasImage ?? false)) {
      return null;
    }
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Row(
        children: [
          IconButton(
            onPressed: _handleFileUpload,
            icon: const Icon(Icons.upload_file),
            color: GhostColors.primary,
            iconSize: 20,
            tooltip: 'Upload file',
            padding: const EdgeInsets.all(8),
            constraints: const BoxConstraints(),
            splashRadius: 18,
          ),
          // Prettifying JSON rewrites the field in place - it shows nothing
          // of its own, so it does not need a panel. It had a full-width
          // button in the transformer block, which cost about 66px of a 400px
          // window on top of a text field that pasted JSON already fills to
          // its six-line maximum. Here it costs nothing: the row exists
          // either way.
          if (_viewModel.detectedContentType?.type ==
              TransformerContentType.json) ...[
            const SizedBox(width: 6),
            _buildPrettifyJsonButton(),
          ],
        ],
      ),
    );
  }

  /// Build platform selector chips (multi-select)
  Widget _buildPlatformSelector() {
    return RepaintBoundary(
      // Isolate platform selector repaints
      child: SizedBox(
        height: 36,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 2),
          itemCount: PlatformType.values.length,
          separatorBuilder: (context, index) => const SizedBox(width: 6),
          itemBuilder: (context, index) {
            final platform = PlatformType.values[index];
            final isSelected = platform == PlatformType.all
                ? _viewModel.selectedPlatforms.isEmpty
                : _viewModel.selectedPlatforms.contains(platform.name);

            return RepaintBoundary(
              // Isolate each chip repaint
              child: _PlatformChip(
                label: platform.label,
                icon: platform.icon,
                isSelected: isSelected,
                onTap: () {
                  if (platform == PlatformType.all) {
                    // Selecting "All" clears all selections
                    _viewModel.clearPlatformSelection();
                  } else {
                    // Toggle individual platform
                    _viewModel.togglePlatform(platform.name);
                  }
                },
              ),
            );
          },
        ),
      ),
    );
  }

  /// Build transformer UI (JSON prettify, JWT decode, color preview)
  /// Previews that have something of their own to show.
  ///
  /// JSON is not here: it is an action, not a preview, and lives beside the
  /// upload button under the field. Returns an empty list when there is nothing
  /// to render, rather than a pair of SizedBoxes around nothing - the spacing
  /// used to be added for any transformable type, so JSON left 26px of blank
  /// column behind after its button moved.
  List<Widget> _buildTransformerUI() {
    final Widget preview;
    switch (_viewModel.detectedContentType?.type) {
      case TransformerContentType.jwt:
        preview = _buildJwtTransformer();
      case TransformerContentType.hexColor:
        preview = _buildHexColorPreview();
      case TransformerContentType.json:
      case TransformerContentType.plainText:
      case null:
        return const [];
    }

    return [
      const SizedBox(height: 10),
      preview,
      // Spacing after, so the preview does not sit against the device selector.
      const SizedBox(height: 16),
    ];
  }

  /// The prettify action, offered until it has been taken.
  ///
  /// Tinted while there is something to do, and plain once the field already
  /// holds the formatted text - at that point it is just another tool sitting
  /// beside Upload, and an accent on it would be drawing attention to work that
  /// is already done.
  ///
  /// Whether it has been taken is a comparison, not a flag: the field is
  /// formatted when its current contents are exactly what prettifying last
  /// produced. So editing a character, or pasting different JSON, brings the
  /// offer back on its own, with nothing to remember to reset.
  Widget _buildPrettifyJsonButton() {
    final isFormatted =
        _prettifiedJson != null && _prettifiedJson == _viewModel.content;

    final button = IconButton(
      onPressed: _handlePrettifyJson,
      icon: const Icon(Icons.data_object),
      // Matches the Upload icon beside it once there is nothing to offer.
      color: isFormatted ? GhostColors.primary : GhostColors.accentText,
      iconSize: 20,
      // Says what was noticed as well as what pressing does. A bare "Prettify
      // JSON" does not explain why an icon the user has not seen before just
      // appeared.
      tooltip: isFormatted
          ? 'JSON formatted'
          : 'JSON detected - tap to format it',
      padding: const EdgeInsets.all(8),
      constraints: const BoxConstraints(),
      splashRadius: 18,
    );

    if (isFormatted) return button;

    // accentSoft is the selected-control fill - present without competing with
    // Send, which stays the only saturated purple on screen.
    return DecoratedBox(
      decoration: BoxDecoration(
        color: GhostColors.accentSoft,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: GhostColors.accentBorder),
      ),
      child: button,
    );
  }

  /// Rewrite the field with the prettified form.
  Future<void> _handlePrettifyJson() async {
    final result = await _transformerService.transform(
      _viewModel.content,
      TransformerContentType.json,
    );
    if (!mounted) return;
    if (result.isSuccess && result.transformedContent != null) {
      setState(() {
        _textController.text = result.transformedContent!;
        _prettifiedJson = result.transformedContent;
      });
    }
  }

  /// Build JWT decoder preview
  Widget _buildJwtTransformer() {
    // Use ViewModel's JWT future (managed by content detection)
    // The ViewModel prefetches this when JWT is detected, so trust that.
    // Don't create inline Futures - they can complete after widget disposal.
    final jwtFuture = _viewModel.jwtTransformFuture;
    return FutureBuilder<TransformationResult>(
      future: jwtFuture,
      builder: (context, snapshot) {
        final result = snapshot.data;

        return RepaintBoundary(
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: GhostColors.surfaceLight,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: GhostColors.primaryAlpha30),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.vpn_key,
                      size: 16,
                      color: GhostColors.warning,
                    ),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        'JWT Token',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: GhostColors.warning,
                        ),
                      ),
                    ),
                    GestureDetector(
                      onTap: () async {
                        // Refresh JWT transformation
                        await _transformerService.transform(
                          _viewModel.content,
                          TransformerContentType.jwt,
                        );
                        // Transformation state managed by ViewModel
                      },
                      child: const Icon(
                        Icons.refresh,
                        size: 14,
                        color: Colors.white60,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (snapshot.connectionState == ConnectionState.waiting)
                  const SizedBox(
                    height: 20,
                    width: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else if (result?.error != null)
                  Text(
                    result!.error!,
                    style: TextStyle(
                      fontSize: 11,
                      color: GhostColors.errorLight,
                    ),
                  )
                else if (result?.preview != null)
                  Text(
                    result!.preview!,
                    style: GhostTypography.mono.copyWith(
                      fontSize: 10,
                      color: Colors.white70,
                    ),
                    maxLines: 6,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Build hex color preview
  Widget _buildHexColorPreview() {
    final colorValue =
        _viewModel.detectedContentType!.metadata?['color'] as String?;
    if (colorValue == null) return const SizedBox.shrink();

    try {
      // Parse hex color (support #RGB, #RRGGBB, #RRGGBBAA)
      final colorStr = colorValue.replaceFirst('#', '');
      final hexPrefix = colorStr.length == 6
          ? 'FF$colorStr'
          : colorStr.length == 8
          ? colorStr
          : colorStr.padRight(8, 'F');
      final rgbValue = int.parse(hexPrefix, radix: 16);

      return RepaintBoundary(
        child: Row(
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: Color(rgbValue),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: GhostColors.surfaceLight, width: 2),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Color',
                    style: TextStyle(fontSize: 10, color: Colors.white60),
                  ),
                  Text(
                    colorValue.toUpperCase(),
                    style: GhostTypography.mono.copyWith(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    } on Exception {
      return const SizedBox.shrink();
    }
  }

  /// Build send button
  ///
  /// No "Sending to ... only" line above it: the chips already say where a
  /// clip is going.
  Widget _buildSendButton() {
    // Also busy while a kept file is read back, which would otherwise
    // swallow the press: its bytes are not there to send yet.
    final busy = _viewModel.isSending || _viewModel.isRestoringDraft;

    return RepaintBoundary(
      // Isolate send button repaints
      child: ElevatedButton(
        onPressed: busy ? null : _handleSend,
        style: ElevatedButton.styleFrom(
          backgroundColor: GhostColors.primary,
          minimumSize: const Size(double.infinity, 48),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (busy)
              _withLoadingMotion(
                const GhostLoadingIndicator.compact(color: Colors.white),
              )
            else
              const Icon(Icons.send, size: 18, color: Colors.white),
            const SizedBox(width: 8),
            Text(
              _viewModel.isRestoringDraft
                  ? 'Restoring draft…'
                  : busy
                  ? 'Sending…'
                  : 'Send',
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
            if (!busy) ...[
              const SizedBox(width: 16),
              Text(
                '⏎',
                style: TextStyle(fontSize: 12, color: GhostColors.whiteAlpha70),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _withLoadingMotion(Widget child) => ValueListenableBuilder<bool>(
    valueListenable: _loadingMotionEnabled,
    child: child,
    builder: (context, enabled, child) =>
        TickerMode(enabled: enabled, child: child!),
  );

  /// Build error message
  Widget _buildErrorMessage() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: GhostColors.redDarkAlpha20,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: GhostColors.redLightAlpha30),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 16, color: Colors.red.shade400),
          const SizedBox(width: 8),
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Text(
                _viewModel.errorMessage!,
                style: TextStyle(fontSize: 12, color: Colors.red.shade400),
              ),
            ),
          ),
        ],
      ),
    );
  }

  bool _consumeRevealEncryption() {
    final reveal = _revealEncryptionOnOpen;
    _revealEncryptionOnOpen = false;
    return reveal;
  }

  /// Build settings panel (slide-in from left)
  Widget _buildSettingsPanel() {
    // Cache settings panel content to prevent rebuilds during animation
    // Perf: HitTestBehavior.opaque stops hit-test propagation to the
    // dismiss overlay behind this panel without walking extra tree nodes
    final panelContent = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {}, // Prevent closing when clicking inside panel
      child: Container(
        width: 280,
        decoration: SpotlightScreen._leftPanelDecoration,
        child: Column(
          children: [
            // Header
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  const Icon(
                    Icons.settings,
                    size: 18,
                    color: GhostColors.primary,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'Settings',
                    style: GhostTypography.body.copyWith(
                      fontWeight: FontWeight.w600,
                      color: GhostColors.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    color: GhostColors.textSecondary,
                    tooltip: 'Close settings', // FIX #27: Accessibility
                    onPressed: _closeActivePanel,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: GhostColors.surface),
            // Settings content - now using SettingsPanel widget
            Expanded(
              child: SettingsPanel(
                authService: _authService,
                settingsService: _settingsService,
                autoSendEnabled: _autoSendEnabled,
                staleDurationMinutes: _staleDurationMinutes,
                autoReceiveBehavior: _autoReceiveBehavior,
                autoStartService: _autoStartService,
                hotkeyService: _hotkeyService,
                commandLineToolService: _commandLineToolService,
                deviceService: _deviceService,
                encryptionService: EncryptionService.instance,
                revealEncryption: _consumeRevealEncryption(),
                onEncryptionChanged: _viewModel.refreshHistory,
                onClose: _handleSettingsClose,
                onOpenAuth: () async {
                  // Close settings panel first, then open auth
                  await _settingsSlideController.reverse();
                  if (!mounted) return;
                  setState(() {
                    _authStartsInSignUp = false;
                    _activePanel = SpotlightPanel.auth;
                  });
                  unawaited(_authSlideController.forward());
                },
                onCreateAccount: _openCreateAccount,
                onAutoSendChanged: (value) {
                  setState(() => _autoSendEnabled = value);
                  // Start/stop clipboard monitoring in background service
                  if (value) {
                    _syncService.startClipboardMonitoring();
                  } else {
                    _syncService.stopClipboardMonitoring();
                  }
                },
                onStaleDurationChanged: (value) {
                  setState(() => _staleDurationMinutes = value);
                },
                onAutoReceiveBehaviorChanged: (value) {
                  setState(() => _autoReceiveBehavior = value);
                  // The staleness watch runs only for smart receive.
                  unawaited(_syncService.refreshClipboardActivityWatch());
                },
              ),
            ),
          ],
        ),
      ),
    );

    return Positioned(
      left: 0,
      top: 0,
      bottom: 0,
      child: SlideTransition(
        position: _settingsSlideAnimation,
        child: panelContent,
      ),
    );
  }

  Widget _buildAuthPanel() {
    // Cache auth panel content to prevent rebuilds
    final panelContent = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {}, // Prevent closing when clicking inside panel
      child: Container(
        width: 400, // Wider than Settings (280px)
        decoration: SpotlightScreen._leftPanelDecoration,
        child: Column(
          children: [
            // Header
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  const Icon(Icons.lock, size: 18, color: GhostColors.primary),
                  const SizedBox(width: 8),
                  Text(
                    _authService.isAnonymous
                        ? 'Upgrade Account'
                        : 'Account Settings',
                    style: GhostTypography.body.copyWith(
                      fontWeight: FontWeight.w600,
                      color: GhostColors.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    color: GhostColors.textSecondary,
                    tooltip: 'Close panel',
                    onPressed: _closeActivePanel,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: GhostColors.surface),
            // Auth form - now using AuthPanel widget
            Expanded(
              child: AuthPanel(
                authService: _authService,
                notificationService: _notificationService,
                clipboardSyncService: _syncService,
                onClose: _handleAuthClose,
                startInSignUp: _authStartsInSignUp,
              ),
            ),
          ],
        ),
      ),
    );

    return Positioned(
      left: 0,
      top: 0,
      bottom: 0,
      child: SlideTransition(
        position: _authSlideAnimation,
        child: panelContent,
      ),
    );
  }

  /// Handle copying a history item to clipboard
  /// Wrapper for history item copy - closes panel then delegates to ViewModel
  Future<void> _handleHistoryItemCopy(ClipboardItem item) async {
    // Pinned to keep history in view: the copy's toast is the feedback, and
    // the window and panel stay where they are.
    final hide = !_viewModel.keepsOpen;

    // 1. Instant Feedback: Close panel and hide window immediately
    // We don't wait for the animation or the copy operation
    if (hide) {
      if (mounted) setState(() => _activePanel = SpotlightPanel.none);
      // Hide window immediately (Optimistic UI)
      unawaited(_windowService.hideSpotlight());
    }

    // 2. Perform copy in background. The ViewModel reports its own
    // failures: under the composer when pinned, as a system notification
    // when the window is hiding.
    await _viewModel.handleHistoryItemCopy(item);

    // Reset panel state for next time
    if (hide && mounted) {
      unawaited(_historySlideController.reverse());
    }
  }

  /// Wrapper for history item delete - delegates to ViewModel
  void _handleHistoryItemDelete(ClipboardItem item) {
    // The view model reports a failed delete itself.
    unawaited(_viewModel.handleHistoryItemDelete(item));
  }

  /// Handle closing the settings panel
  void _handleSettingsClose() => _closeActivePanel();

  /// Handle closing the auth panel.
  ///
  /// Auth changes happen while this screen stays mounted. Refresh after the
  /// panel's post-login work has completed so a desktop sign-in cannot leave
  /// the anonymous account's empty history on screen until encryption is
  /// toggled.
  void _handleAuthClose() {
    // The panel animates closed on its own.
    unawaited(_closeActivePanel());
    unawaited(_viewModel.refreshHistory());
  }

  /// Handle closing the history panel
  Future<void> _handleHistoryClose() async => _closeActivePanel();

  /// Build history panel (slide-in from right)
  Widget _buildHistoryPanel() {
    // Cache the panel content to prevent rebuilds during animation (performance)
    final panelContent = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {}, // Prevent closing when clicking inside panel
      child: Container(
        width: 280,
        decoration: SpotlightScreen._rightPanelDecoration,
        child: FocusScope(
          child: SpotlightHistoryPanel(
            historyItems: _viewModel.historyItems,
            isLoading: _viewModel.isLoadingHistory,
            clipboardRepository: _clipboardRepo,
            notificationService: _notificationService,
            onClose: _handleHistoryClose,
            onItemTap: _handleHistoryItemCopy,
            onItemDelete: _handleHistoryItemDelete,
          ),
        ),
      ),
    );

    return Positioned(
      right: 0,
      top: 0,
      bottom: 0,
      child: SlideTransition(
        position: _historySlideAnimation,
        child: _withLoadingMotion(panelContent),
      ),
    );
  }
}

/// Platform selection chip widget
/// Perf: StatelessWidget since it has no mutable state - avoids State allocation
class _PlatformChip extends StatelessWidget {
  const _PlatformChip({
    required this.label,
    required this.icon,
    required this.isSelected,
    required this.onTap,
  });

  static const _borderRadius = BorderRadius.all(Radius.circular(6));

  final String label;
  final IconData icon;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: isSelected ? GhostColors.primary : Colors.transparent,
      borderRadius: _borderRadius,
      child: InkWell(
        onTap: onTap,
        borderRadius: _borderRadius,
        // Never null: InkWell would fall back to the theme's hover colour,
        // which is a white overlay on a dark theme and reads as the selected
        // chip flashing white under the cursor.
        hoverColor: isSelected
            ? GhostColors.primaryHover
            : GhostColors.surfaceLight,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: _borderRadius,
            border: Border.all(
              color: isSelected ? Colors.transparent : GhostColors.surfaceLight,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 14,
                color: isSelected ? Colors.white : GhostColors.textSecondary,
              ),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: isSelected ? Colors.white : GhostColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// History panel content - manages its own search/filter state to prevent
/// parent setState rebuilds from cascading into the history list.
class SpotlightHistoryPanel extends StatefulWidget {
  const SpotlightHistoryPanel({
    required this.historyItems,
    required this.isLoading,
    required this.clipboardRepository,
    required this.onClose,
    required this.onItemTap,
    required this.onItemDelete,
    this.notificationService,
    super.key,
  });

  final List<ClipboardItem> historyItems;
  final bool isLoading;
  final IClipboardRepository clipboardRepository;
  final INotificationService? notificationService;
  final Future<void> Function() onClose;
  final void Function(ClipboardItem item) onItemTap;
  final void Function(ClipboardItem item) onItemDelete;

  @override
  State<SpotlightHistoryPanel> createState() => _HistoryPanelContentState();
}

class _HistoryPanelContentState extends State<SpotlightHistoryPanel> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'History search');
  final FocusNode _firstClipFocus = FocusNode(debugLabel: 'First clip');
  final ScrollController _resultsScroll = ScrollController();
  String _searchQuery = '';
  List<ClipboardItem> _filteredItems = [];
  Timer? _filterTimer;
  static const _searchDebounceDelay = Duration(milliseconds: 200);

  @override
  void initState() {
    super.initState();
    _filteredItems = widget.historyItems;
    _searchFocus.requestFocus();
  }

  @override
  void didUpdateWidget(SpotlightHistoryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Re-apply filter when source items actually change
    // Check reference equality (fast path for most updates)
    if (!identical(widget.historyItems, oldWidget.historyItems)) {
      _applyFilter();
    }
  }

  @override
  void dispose() {
    _filterTimer?.cancel();
    _searchController.dispose();
    _searchFocus.dispose();
    _firstClipFocus.dispose();
    _resultsScroll.dispose();
    super.dispose();
  }

  void _filterHistory(String _) {
    _filterTimer?.cancel();
    _filterTimer = Timer(_searchDebounceDelay, _applyPendingQuery);
  }

  void _applyPendingQuery() {
    _filterTimer?.cancel();
    final query = _searchController.text.trim();
    if (!mounted || query == _searchQuery) return;
    setState(() {
      _searchQuery = query;
      _applyFilter();
    });
    if (_resultsScroll.hasClients) _resultsScroll.jumpTo(0);
  }

  void _focusFirstClip() {
    _applyPendingQuery();
    if (widget.isLoading || _filteredItems.isEmpty) return;
    if (_resultsScroll.hasClients) _resultsScroll.jumpTo(0);
    // Applying a pending query or scrolling can mount a new first row.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searchFocus.hasPrimaryFocus) {
        _firstClipFocus.requestFocus();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _copyFirstClip() {
    _applyPendingQuery();
    if (!widget.isLoading && _filteredItems.isNotEmpty) {
      widget.onItemTap(_filteredItems.first);
    }
  }

  String? _headingFor(BuildContext context, int index) {
    final day = _filteredItems[index].createdAt.toLocal();
    if (index > 0 &&
        DateUtils.isSameDay(
          day,
          _filteredItems[index - 1].createdAt.toLocal(),
        )) {
      return null;
    }
    final now = DateTime.now();
    if (DateUtils.isSameDay(day, now)) return 'Today';
    if (DateUtils.isSameDay(day, DateUtils.addDaysToDate(now, -1))) {
      return 'Yesterday';
    }
    return MaterialLocalizations.of(context).formatShortDate(day);
  }

  void _applyFilter() {
    if (_searchQuery.trim().isEmpty) {
      _filteredItems = widget.historyItems;
    } else {
      final lowerQuery = _searchQuery.toLowerCase();
      _filteredItems = widget.historyItems
          .where((item) => item.matchesQuery(lowerQuery))
          .toList();
    }
  }

  int? _findFilteredIndexByKey(Key key) {
    if (key is! ValueKey<String>) return null;
    final index = _filteredItems.indexWhere((item) => item.id == key.value);
    return index == -1 ? null : index;
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        // Header
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              const Icon(Icons.history, size: 18, color: GhostColors.primary),
              const SizedBox(width: 8),
              Text(
                'Recent Clips',
                style: GhostTypography.body.copyWith(
                  fontWeight: FontWeight.w600,
                  color: GhostColors.textPrimary,
                ),
              ),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.close, size: 18),
                color: GhostColors.textSecondary,
                tooltip: 'Close history', // FIX #27: Accessibility
                onPressed: widget.onClose,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: GhostColors.surface),
        // Search bar
        _HistorySearchBar(
          controller: _searchController,
          focusNode: _searchFocus,
          onChanged: _filterHistory,
          onBrowse: _focusFirstClip,
          onCopy: _copyFirstClip,
        ),
        // Locked-clips banner. Outside the list for the same reason as mobile:
        // undecryptable clips are removed from the list, so when readable ones
        // exist the empty-state never renders and they would vanish silently.
        ValueListenableBuilder<int>(
          valueListenable: widget.clipboardRepository.undecryptableItemCount,
          builder: (context, locked, _) {
            if (locked == 0) return const SizedBox.shrink();
            return Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: GhostColors.primary.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.lock_outline,
                    size: 16,
                    color: GhostColors.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      locked == 1
                          ? '1 clip is encrypted - enter your passphrase in '
                                'Settings to unlock it'
                          : '$locked clips are encrypted - enter your '
                                'passphrase in Settings to unlock them',
                      style: TextStyle(
                        color: GhostColors.textSecondary,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
        // History list
        Expanded(
          child: widget.isLoading
              ? const Center(
                  child: GhostLoadingIndicator(label: 'Loading history…'),
                )
              : _filteredItems.isEmpty
              ? Center(
                  // Encrypted clips this device has no passphrase for are
                  // dropped from the list, so "no history" would be wrong -
                  // the clips exist and simply cannot be read here yet. Same
                  // treatment as mobile; this is the normal state on any
                  // device that has not had the passphrase entered, since it
                  // is deliberately never synced through the server.
                  child: ValueListenableBuilder<int>(
                    valueListenable:
                        widget.clipboardRepository.undecryptableItemCount,
                    builder: (context, locked, _) {
                      if (locked > 0 && _searchQuery.isEmpty) {
                        return Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.lock_outline,
                                size: 32,
                                color: GhostColors.primary,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                locked == 1
                                    ? '1 encrypted clip'
                                    : '$locked encrypted clips',
                                style: TextStyle(
                                  color: GhostColors.textPrimary,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'Enter your passphrase in Settings to unlock '
                                'them. It is never sent to the server, so it '
                                'has to be entered on each device.',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: GhostColors.textMuted,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        );
                      }

                      return Text(
                        _searchQuery.isNotEmpty
                            ? 'No results found'
                            : 'No clipboard history yet',
                        style: TextStyle(
                          color: GhostColors.textMuted,
                          fontSize: 13,
                        ),
                      );
                    },
                  ),
                )
              : RepaintBoundary(
                  child: ListView.builder(
                    controller: _resultsScroll,
                    padding: const EdgeInsets.only(bottom: 8),
                    physics: const ClampingScrollPhysics(),
                    scrollCacheExtent: const ScrollCacheExtent.pixels(
                      200,
                    ), // Pre-build items 200px offscreen
                    findChildIndexCallback: _findFilteredIndexByKey,
                    itemCount: _filteredItems.length,
                    itemBuilder: (context, index) {
                      final item = _filteredItems[index];
                      final heading = _headingFor(context, index);
                      return RepaintBoundary(
                        key: ValueKey<String>(item.id),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (heading != null)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  8,
                                  16,
                                  4,
                                ),
                                child: Semantics(
                                  header: true,
                                  child: Text(
                                    heading,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: GhostColors.textMuted,
                                    ),
                                  ),
                                ),
                              ),
                            _HistoryItemContent(
                              item: item,
                              focusNode: index == 0 ? _firstClipFocus : null,
                              clipboardRepository: widget.clipboardRepository,
                              notificationService: widget.notificationService,
                              timeAgo: timeago.format(
                                item.createdAt,
                                locale: 'en_short',
                              ),
                              device: platformLabel(item.deviceType),
                              onDelete: () => widget.onItemDelete(item),
                              onTap: () => widget.onItemTap(item),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
        ),
        if (!widget.isLoading && _filteredItems.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
            child: Semantics(
              label:
                  'Arrow keys to browse, Enter to copy, Shift F10 for actions',
              excludeSemantics: true,
              child: Text(
                '↑ ↓  Browse    ↵  Copy    ⇧ F10  Actions',
                style: TextStyle(fontSize: 11, color: GhostColors.textMuted),
              ),
            ),
          ),
      ],
    );
  }
}

/// Search bar widget that manages its own state to prevent parent rebuilds
class _HistorySearchBar extends StatefulWidget {
  const _HistorySearchBar({
    required this.controller,
    required this.focusNode,
    required this.onChanged,
    required this.onBrowse,
    required this.onCopy,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onChanged;
  final VoidCallback onBrowse;
  final VoidCallback onCopy;

  @override
  State<_HistorySearchBar> createState() => _HistorySearchBarState();
}

class _HistorySearchBarState extends State<_HistorySearchBar> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_handleTextChange);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleTextChange);
    super.dispose();
  }

  void _handleTextChange() {
    // Rebuild local widget when text changes (for clear button)
    // allowing parent to avoid rebuilding on every keystroke
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowDown): widget.onBrowse,
        },
        child: TextField(
          controller: widget.controller,
          focusNode: widget.focusNode,
          onEditingComplete: widget.controller.clearComposing,
          onSubmitted: (_) => widget.onCopy(),
          onChanged: widget.onChanged,
          style: TextStyle(color: GhostColors.textPrimary, fontSize: 13),
          decoration: InputDecoration(
            hintText: 'Search clips...',
            hintStyle: TextStyle(color: GhostColors.textMuted, fontSize: 13),
            prefixIcon: Icon(
              Icons.search,
              size: 18,
              color: GhostColors.textMuted,
            ),
            suffixIcon: widget.controller.text.isNotEmpty
                ? IconButton(
                    icon: const Icon(Icons.clear, size: 16),
                    color: GhostColors.textMuted,
                    tooltip: 'Clear search',
                    onPressed: () {
                      widget.controller.clear();
                      widget.onChanged('');
                      widget.focusNode.requestFocus();
                    },
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  )
                : null,
            filled: true,
            fillColor: GhostColors.surface,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 8,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: BorderSide.none,
            ),
          ),
        ),
      ),
    );
  }
}

/// Content widget for history item that isolates hover state
class _HistoryItemContent extends StatefulWidget {
  const _HistoryItemContent({
    required this.item,
    required this.focusNode,
    required this.clipboardRepository,
    required this.notificationService,
    required this.timeAgo,
    required this.device,
    required this.onTap,
    required this.onDelete,
  });

  final ClipboardItem item;
  final FocusNode? focusNode;
  final IClipboardRepository clipboardRepository;
  final INotificationService? notificationService;
  final String timeAgo;
  final String device;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  State<_HistoryItemContent> createState() => _HistoryItemContentState();
}

class _HistoryItemContentState extends State<_HistoryItemContent> {
  final ValueNotifier<bool> _isHovered = ValueNotifier(false);
  final MenuController _menuController = MenuController();
  final FocusNode _menuFocus = FocusNode(
    debugLabel: 'Clip actions',
    skipTraversal: true,
  );
  bool _isExpanded = false;
  // Perf: Cache lowercase device string to avoid creating new String per build
  late String _deviceLower = widget.device.toLowerCase();
  late ClipLink? _link = clipLinkFor(widget.item);

  @override
  void didUpdateWidget(covariant _HistoryItemContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.device != widget.device) {
      _deviceLower = widget.device.toLowerCase();
    }
    // A history refresh hands every row a new item with equal text: the
    // identity check skips comparing that text character by character.
    if (!identical(oldWidget.item, widget.item) &&
        (oldWidget.item.content != widget.item.content ||
            oldWidget.item.contentType != widget.item.contentType)) {
      _link = clipLinkFor(widget.item);
    }
  }

  Future<void> _openLink(ClipLink link, {bool alternate = false}) async {
    // Read before the launch: the row can be disposed by a history refresh
    // or the window closing while it is out, and widget is gone then.
    final notifications = widget.notificationService;
    final failed = await openClipLink(link, alternate: alternate);
    if (failed != null) {
      notifications?.showToast(message: failed, type: NotificationType.error);
    }
  }

  @override
  void dispose() {
    _isHovered.dispose();
    _menuFocus.dispose();
    super.dispose();
  }

  /// Build content preview based on content type
  Widget _buildContentPreview() {
    if (widget.item.isFile) {
      return FilePreviewWidget(item: widget.item, compact: true);
    }
    if (widget.item.isImage) {
      return _buildImagePreview();
    }
    if (widget.item.isRichText) {
      return _buildRichTextPreview();
    }
    final text = Text(
      widget.item.content,
      maxLines: _isExpanded ? null : 2,
      overflow: _isExpanded ? TextOverflow.visible : TextOverflow.ellipsis,
      style: TextStyle(fontSize: 13, color: GhostColors.textPrimary),
    );
    final link = _link;
    if (link == null) return text;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          // Sits on the first line's centre: 13px text at its default
          // leading is about 17px tall.
          padding: const EdgeInsets.only(top: 1, right: 6),
          child: ClipLinkGlyph(
            link: link,
            size: 15,
            appIconSize: 16,
            color: GhostColors.primaryAlpha80,
          ),
        ),
        Expanded(child: text),
      ],
    );
  }

  /// Build image preview widget
  Widget _buildImagePreview() {
    return CachedClipboardImage(
      item: widget.item,
      clipboardRepository: widget.clipboardRepository,
      height: 80,
      width: double.infinity,
      borderRadius: 6,
      fit: BoxFit.contain,
    );
  }

  /// Build rich text preview widget
  Widget _buildRichTextPreview() {
    final format = widget.item.richTextFormat;
    final icon = format == RichTextFormat.html ? Icons.code : Icons.text_fields;
    final label = format == RichTextFormat.html ? 'HTML' : 'Markdown';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 11, color: GhostColors.primaryAlpha80),
            const SizedBox(width: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w600,
                color: GhostColors.primaryAlpha80,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          widget.item.content,
          maxLines: _isExpanded ? null : 2,
          overflow: _isExpanded ? TextOverflow.visible : TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            color: GhostColors.textSecondary,
            fontStyle: FontStyle.italic,
          ),
        ),
      ],
    );
  }

  Future<void> _handleSaveToComputer() async {
    try {
      if (!widget.item.requiresDownload) return;

      // contentType.value is an enum name like `file_pdf`, so using it as an
      // extension suggested "file.file_pdf" in the save dialog. mimeType maps
      // to a real extension.
      final filename =
          widget.item.metadata?.originalFilename ??
          'file.${widget.item.contentType.fileExtension}';

      final savePath = await FilePicker.saveFile(
        dialogTitle: 'Save File',
        fileName: filename,
      );

      if (savePath != null) {
        final bytes = await widget.clipboardRepository.downloadFile(
          widget.item,
        );

        if (bytes == null || bytes.isEmpty) {
          throw Exception('Failed to download file');
        }

        final file = File(savePath);
        await file.writeAsBytes(bytes);

        widget.notificationService?.showToast(
          message: 'File saved successfully',
          type: NotificationType.success,
        );
      }
    } on Exception catch (e) {
      debugPrint('[History] Save failed: $e');
      widget.notificationService?.showToast(
        message: widget.clipboardRepository.lastDownloadWasOffline(widget.item)
            ? offlineFileMessage
            : 'Failed to save file',
        type: NotificationType.error,
      );
    }
  }

  /// Best-effort file extension for a clip with no original filename.
  Future<void> _handleDelete() async {
    try {
      await widget.clipboardRepository.delete(widget.item.id);
      widget.onDelete();
      widget.notificationService?.showToast(
        message: 'Item deleted',
        type: NotificationType.success,
      );
    } on Exception catch (e) {
      debugPrint('[History] Delete failed: $e');
      widget.notificationService?.showToast(
        message: 'Failed to delete item',
        type: NotificationType.error,
      );
    }
  }

  /// Build the payload for dragging this clip out of the app.
  ///
  /// Files and images are offered as real files so Explorer/Finder accept a
  /// drop onto the desktop: the bytes are fetched (decrypted on the way
  /// through by downloadFile) and written to a temp file, then offered as a
  /// file URI. Text clips are offered as plain text so they can be dropped
  /// into an editor.
  ///
  /// Returns null when there is nothing draggable, which cancels the drag.
  Future<DragItem?> _buildDragItem(DragItemRequest request) async {
    final item = widget.item;

    if (item.requiresDownload) {
      final bytes = await widget.clipboardRepository.downloadFile(item);
      if (bytes == null || bytes.isEmpty) return null;

      final filename =
          item.metadata?.originalFilename ??
          'ghostcopy-${item.id}.${item.contentType.fileExtension}';

      // Reuses the temp file service, which already sweeps these up
      // periodically, so dragging does not leak files.
      final file = await TempFileService.instance.saveTempFile(bytes, filename);

      return DragItem(
        localData: {'clipboard_id': item.id},
        suggestedName: filename,
      )..add(Formats.fileUri(file.uri));
    }

    if (item.content.isEmpty) return null;

    return DragItem(
      localData: {'clipboard_id': item.id},
      suggestedName: 'clip.txt',
    )..add(Formats.plainText(item.content));
  }

  @override
  Widget build(BuildContext context) {
    // Perf: Merged GestureDetector+MouseRegion+InkWell into single InkWell
    // with onSecondaryTapDown. Reduces hit-test layers from 5 to 2 per item.
    final row = Material(
      color: Colors.transparent,
      child: InkWell(
        focusNode: widget.focusNode,
        focusColor: GhostColors.accentSoft,
        onTap: widget.onTap,
        onSecondaryTapDown: (details) {
          _menuController.open(position: details.localPosition);
        },
        onHover: (hovering) => _isHovered.value = hovering,
        hoverColor: GhostColors.surfaceAlpha70,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: _buildContentPreview()),
                  if (_link case final link? when canOpenClipLink(link)) ...[
                    const SizedBox(width: 8),
                    ClipLinkTooltip(
                      link: link,
                      child: InkResponse(
                        onTap: () => unawaited(_openLink(link)),
                        radius: 20,
                        child: Padding(
                          padding: const EdgeInsets.all(9),
                          child: ValueListenableBuilder<bool>(
                            valueListenable: _isHovered,
                            builder: (context, hovered, _) => Icon(
                              Icons.open_in_new,
                              size: 15,
                              color: GhostColors.primary.withValues(
                                alpha: hovered ? 1 : 0.6,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (!widget.item.isImage &&
                      !widget.item.isFile &&
                      widget.item.content.length > 100) ...[
                    const SizedBox(width: 8),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _isExpanded = !_isExpanded),
                      child: AnimatedRotation(
                        turns: _isExpanded ? 0.5 : 0,
                        duration: GhostAnimations.normal,
                        child: ValueListenableBuilder<bool>(
                          valueListenable: _isHovered,
                          builder: (context, hovered, _) => Icon(
                            Icons.expand_more,
                            size: 16,
                            color: GhostColors.primary.withValues(
                              alpha: hovered ? 1 : 0.6,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                  IconButton(
                    focusNode: _menuFocus,
                    tooltip: 'Clip actions',
                    constraints: const BoxConstraints.tightFor(
                      width: 32,
                      height: 32,
                    ),
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      Icons.more_horiz,
                      size: 17,
                      color: GhostColors.textSecondary,
                    ),
                    onPressed: () {
                      if (_menuController.isOpen) {
                        _menuController.close();
                      } else {
                        _menuController.open();
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Icon(
                    iconForDeviceType(_deviceLower),
                    size: 12,
                    color: GhostColors.textMuted,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    widget.device,
                    style: TextStyle(
                      fontSize: 11,
                      color: GhostColors.textMuted,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    Icons.arrow_forward,
                    size: 10,
                    color: GhostColors.primaryAlpha70,
                  ),
                  const SizedBox(width: 6),
                  if (widget.item.targetDeviceTypes == null ||
                      widget.item.targetDeviceTypes!.isEmpty)
                    const Text(
                      'All',
                      style: TextStyle(
                        fontSize: 11,
                        color: GhostColors.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    )
                  else if (widget.item.targetDeviceTypes!.length == 1)
                    Icon(
                      iconForDeviceType(widget.item.targetDeviceTypes!.first),
                      size: 12,
                      color: GhostColors.primary,
                    )
                  else
                    Text(
                      '${widget.item.targetDeviceTypes!.length}',
                      style: const TextStyle(
                        fontSize: 10,
                        color: GhostColors.primary,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  const SizedBox(width: 8),
                  Text(
                    '\u2022',
                    style: TextStyle(
                      fontSize: 11,
                      color: GhostColors.textMuted,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    widget.timeAgo,
                    style: TextStyle(
                      fontSize: 11,
                      color: GhostColors.textMuted,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    final content = MenuAnchor(
      controller: _menuController,
      childFocusNode: _menuFocus,
      consumeOutsideTap: true,
      style: const MenuStyle(alignment: AlignmentDirectional.bottomEnd),
      menuChildren: [
        if (_link case final link? when canOpenClipLink(link))
          MenuItemButton(
            autofocus: true,
            leadingIcon: const Icon(Icons.open_in_new, size: 16),
            onPressed: () => unawaited(_openLink(link)),
            child: ClipLinkActionText(link: link),
          ),
        if ((_link, clipLinkAlternate(_link)) case (
          final link?,
          final alternate?,
        ))
          MenuItemButton(
            leadingIcon: Icon(clipLinkAlternateIcon(alternate), size: 16),
            onPressed: () => unawaited(_openLink(link, alternate: true)),
            child: Text(alternate.label),
          ),
        MenuItemButton(
          autofocus: _link == null || !canOpenClipLink(_link!),
          leadingIcon: const Icon(Icons.content_copy, size: 16),
          onPressed: widget.onTap,
          child: const Text('Copy to Clipboard'),
        ),
        if (widget.item.requiresDownload)
          MenuItemButton(
            leadingIcon: const Icon(Icons.save_alt, size: 16),
            onPressed: _handleSaveToComputer,
            child: const Text('Save to Computer…'),
          ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.delete_outline, size: 16),
          onPressed: _handleDelete,
          style: MenuItemButton.styleFrom(
            foregroundColor: GhostColors.errorLight,
          ),
          child: const Text('Delete'),
        ),
      ],
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.f10, shift: true):
              _menuController.open,
          const SingleActivator(LogicalKeyboardKey.contextMenu):
              _menuController.open,
        },
        child: row,
      ),
    );

    // No drag-out on Linux. The window is XWayland, and KWin 6.7's
    // XWayland-to-Wayland drag bridge sends a foreign object in
    // wl_data_device.enter when the drag crosses plasmashell, which kills
    // plasmashell's connection and restarts the desktop. Dolphin survives it,
    // the desktop does not. Save to computer still covers the use.
    if (Platform.isLinux) return content;

    return DragItemWidget(
      allowedOperations: () => const [DropOperation.copy],
      dragItemProvider: _buildDragItem,
      child: DraggableWidget(child: content),
    );
  }
}

/// Hoverable icon button with local hover state management
///
/// This widget manages its own hover state to prevent parent widget rebuilds
/// when the user hovers over the button. This is a significant performance
/// optimization for large parent widgets like SpotlightScreen.
/// Tells the ViewModel when Spotlight goes back to the tray. A Pausable
/// because that is the one hook every hideSpotlight goes through.
class _HiddenListener implements Pausable {
  _HiddenListener({required this.onHidden, required this.onShown});

  final VoidCallback onHidden;
  final VoidCallback onShown;

  @override
  void pause() => onHidden();

  @override
  void resume() => onShown();
}

class _HoverableIconButton extends StatefulWidget {
  const _HoverableIconButton({
    required this.icon,
    required this.isActive,
    required this.onTap,
    required this.tooltip,
    this.badge,
  });

  final IconData icon;

  /// A small second icon on the corner, for a state the main icon cannot
  /// show by itself - the pin that also stays on top.
  final IconData? badge;
  final bool isActive;
  final VoidCallback onTap;

  /// Required, not optional. This is an icon with no text beside it, so
  /// without a label it reads as nothing at all to a screen reader - and on
  /// desktop, where the whole window is icons in a row, there was no hover
  /// tooltip either. Making it required means a new one cannot be added
  /// without saying what it does.
  final String tooltip;

  @override
  State<_HoverableIconButton> createState() => _HoverableIconButtonState();
}

class _HoverableIconButtonState extends State<_HoverableIconButton> {
  Widget _withBadge(Widget icon) {
    final badge = widget.badge;
    if (badge == null) return icon;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        icon,
        Positioned(
          right: -5,
          top: -5,
          child: Container(
            padding: const EdgeInsets.all(1),
            decoration: const BoxDecoration(
              color: GhostColors.primary,
              shape: BoxShape.circle,
            ),
            child: Icon(badge, size: 10, color: GhostColors.surface),
          ),
        ),
      ],
    );
  }

  static const _borderRadius = BorderRadius.all(Radius.circular(8));
  final ValueNotifier<bool> _isHovered = ValueNotifier(false);

  @override
  void dispose() {
    _isHovered.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => _isHovered.value = true,
      onExit: (_) => _isHovered.value = false,
      child: ValueListenableBuilder<bool>(
        valueListenable: _isHovered,
        builder: (context, isHovered, _) {
          final isHighlighted = widget.isActive || isHovered;
          return Tooltip(
            message: widget.tooltip,
            child: InkWell(
              onTap: widget.onTap,
              borderRadius: _borderRadius,
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: isHighlighted
                      ? GhostColors.primaryAlpha10
                      : Colors.transparent,
                  borderRadius: _borderRadius,
                ),
                child: _withBadge(
                  Icon(
                    widget.icon,
                    size: 22,
                    color: isHighlighted
                        ? GhostColors.primary
                        : GhostColors.textSecondary,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
