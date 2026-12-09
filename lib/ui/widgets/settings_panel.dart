import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthState;

import '../../main.dart';
import '../../repositories/clipboard_repository.dart';
import '../../services/auth_service.dart';
import '../../services/auto_start_service.dart';
import '../../services/command_line_tool_service.dart';
import '../../services/device_service.dart';
import '../../services/encryption_service.dart';
import '../../services/hotkey_service.dart';
import '../../services/settings_service.dart';
import '../../utils/device_selection.dart';
import '../../utils/platform_label.dart';
import '../coalesced_rebuild.dart';
import '../device_type_icon.dart';
import '../platform_adaptive.dart';
import '../theme/animations.dart';
import '../theme/colors.dart';
import '../theme/typography.dart';
import 'adaptive_switch.dart';
import 'device_panel.dart';
import 'hotkey_capture_field.dart';
import 'link_device_dialog.dart';
import 'passphrase_dialog.dart';

/// Settings panel for app configuration and account access
///
/// Extracted from SpotlightScreen to reduce widget complexity.
/// Displays settings toggles/sliders and provides access to auth panel.
class SettingsPanel extends StatefulWidget {
  const SettingsPanel({
    required this.authService,
    required this.settingsService,
    required this.autoSendEnabled,
    required this.staleDurationMinutes,
    required this.autoReceiveBehavior,
    required this.onClose,
    required this.onOpenAuth,
    required this.onAutoSendChanged,
    required this.onStaleDurationChanged,
    required this.onAutoReceiveBehaviorChanged,

    this.onEncryptionChanged,
    this.autoStartService,
    this.hotkeyService,
    this.commandLineToolService,
    this.deviceService,
    this.encryptionService,
    this.onCreateAccount,
    this.revealEncryption = false,
    super.key,
  });

  /// Scroll the encryption section into view on opening - for the
  /// Spotlight's encryption card, whose button would otherwise land the
  /// user at the top of a long list.
  final bool revealEncryption;

  final IAuthService authService;
  final ISettingsService settingsService;
  final IAutoStartService? autoStartService;
  final IHotkeyService? hotkeyService;

  /// macOS only: puts the bundled `ghostcopy` command on the PATH.
  final ICommandLineToolService? commandLineToolService;
  final IDeviceService? deviceService;
  final IEncryptionService? encryptionService;
  final bool autoSendEnabled;
  final int staleDurationMinutes;
  final AutoReceiveBehavior autoReceiveBehavior;
  final VoidCallback onClose;
  final VoidCallback onOpenAuth;

  /// Open the account panel on Create Account. Falls back to [onOpenAuth].
  final VoidCallback? onCreateAccount;
  final ValueChanged<bool> onAutoSendChanged;
  final ValueChanged<int> onStaleDurationChanged;
  final ValueChanged<AutoReceiveBehavior> onAutoReceiveBehaviorChanged;
  final VoidCallback? onEncryptionChanged;

  @override
  State<SettingsPanel> createState() => _SettingsPanelState();
}

class _SettingsPanelState extends State<SettingsPanel> with CoalescedRebuild {
  Set<String> _autoSendTargetDevices = {};
  bool _autoStartEnabled = false;
  AutoStartLock _autoStartLock = AutoStartLock.none;
  bool _encryptionEnabled = false;
  bool _hasBackup = false;
  bool _autoShortenUrls = false;
  bool _webhookEnabled = false;
  bool _agentAccessEnabled = false;
  CommandLineToolState _commandLineTool = CommandLineToolState.unavailable;
  String _webhookUrl = '';
  bool _obsidianEnabled = false;
  String _obsidianVaultPath = '';
  String _obsidianFileName = 'clipboard.md';
  HotKey? _sendHotkey;
  HotKey? _currentHotkey;

  // Text controllers
  final _webhookUrlController = TextEditingController();
  final _obsidianVaultPathController = TextEditingController();
  final _obsidianFileNameController = TextEditingController();

  // Cache expensive computations
  String? _cachedDeviceText;
  late final ValueNotifier<int> _staleDurationMinutesNotifier;

  /// Collapsed by default: it is set once and then only checked, so the summary
  /// line is enough most of the time.
  bool _deviceSelectorExpanded = false;

  /// The account section reads isAnonymous straight from the service, so
  /// without this the panel kept showing "anonymous" after a sign-in that
  /// completed while it was open - it only corrected itself when reopened.
  StreamSubscription<AuthState>? _authStateSub;

  /// The account the panel is currently drawn for, so a replayed or
  /// token-refresh event for the same user can be dropped.
  String? _lastAuthUserId;
  bool? _lastAuthAnonymous;

  // Separate debounce timers per field to prevent data loss
  Timer? _webhookDebounceTimer;
  Timer? _vaultPathDebounceTimer;
  Timer? _fileNameDebounceTimer;

  @override
  void initState() {
    super.initState();
    _staleDurationMinutesNotifier = ValueNotifier<int>(
      widget.staleDurationMinutes,
    );
    // Load async data immediately without waiting
    // initState cannot await; each load updates the state when it lands.
    unawaited(_loadTargetDevices());
    unawaited(_loadAutoStartSetting());
    unawaited(_loadHotkey());
    unawaited(_loadEncryptionStatus());
    unawaited(_loadUrlShorteningStatus());
    unawaited(_loadWebhookStatus());
    unawaited(_loadAgentAccess());
    unawaited(_loadCommandLineTool());
    if (widget.revealEncryption) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealEncryption());
    }
    unawaited(_loadObsidianStatus());

    // Filtered to actual identity changes, for two reasons.
    //
    // gotrue's onAuthStateChange is an UNBOUNDED ReplaySubject, so subscribing
    // replays every auth event this process has ever seen. The app is always
    // resident and the session auto-refreshes roughly hourly, so after a week
    // of uptime opening Settings replayed a few hundred events, each one
    // rebuilding the panel and re-running both loaders.
    //
    // And tokenRefreshed fires on that same hourly timer while the panel is
    // open, for a session whose user has not changed. Comparing the user id
    // drops both: a replayed event and a refresh both land on the id we are
    // already showing. A guest upgrade keeps its id but stops being
    // anonymous, which the panel has to show, so that is compared too - on
    // the live user, not the event's: the replay holds the guest's events
    // too, and reading those flipped the panel back and forth on every open.
    _lastAuthUserId = widget.authService.currentUser?.id;
    _lastAuthAnonymous = widget.authService.currentUser?.isAnonymous;
    _authStateSub = widget.authService.authStateChanges.listen((_) {
      if (!mounted) return;

      final user = widget.authService.currentUser;
      if (user?.id == _lastAuthUserId &&
          user?.isAnonymous == _lastAuthAnonymous) {
        return;
      }
      _lastAuthUserId = user?.id;
      _lastAuthAnonymous = user?.isAnonymous;

      scheduleRebuild();
      // Encryption and device state are per-account, so they are stale too.
      // A listener cannot await; each load updates the state when it lands.
      unawaited(_loadEncryptionStatus());
      unawaited(_loadTargetDevices());
    });
  }

  @override
  void didUpdateWidget(covariant SettingsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.staleDurationMinutes != _staleDurationMinutesNotifier.value) {
      _staleDurationMinutesNotifier.value = widget.staleDurationMinutes;
    }
  }

  @override
  void dispose() {
    // Flush any pending writes before disposing (fire-and-forget safe pattern)
    // Note: We intentionally don't await to prevent blocking dispose
    // Settings are persisted to SharedPreferences which is synchronous internally
    _flushPendingWrites();
    _listController.dispose();

    // Cancel all timers
    _webhookDebounceTimer?.cancel();
    _vaultPathDebounceTimer?.cancel();
    _fileNameDebounceTimer?.cancel();
    unawaited(_authStateSub?.cancel());

    // Dispose controllers
    _webhookUrlController.dispose();
    _obsidianVaultPathController.dispose();
    _obsidianFileNameController.dispose();
    _staleDurationMinutesNotifier.dispose();
    super.dispose();
  }

  /// Flush all pending debounced writes immediately (fire-and-forget)
  ///
  /// Safe to call in dispose() because:
  /// 1. SharedPreferences writes are synchronous internally (cached in memory)
  /// 2. These are "best effort" persists - if they fail, user can re-enter
  /// 3. Blocking dispose() with await would be worse (janky UI, delayed cleanup)
  void _flushPendingWrites() {
    // Execute any pending webhook write
    if (_webhookDebounceTimer?.isActive ?? false) {
      _webhookDebounceTimer?.cancel();
      // Fire-and-forget: SharedPreferences caches writes synchronously
      unawaited(
        widget.settingsService.setWebhookUrl(_webhookUrlController.text),
      );
    }

    // Execute any pending vault path write
    if (_vaultPathDebounceTimer?.isActive ?? false) {
      _vaultPathDebounceTimer?.cancel();
      unawaited(
        widget.settingsService.setObsidianVaultPath(
          _obsidianVaultPathController.text,
        ),
      );
    }

    // Execute any pending file name write
    if (_fileNameDebounceTimer?.isActive ?? false) {
      _fileNameDebounceTimer?.cancel();
      unawaited(
        widget.settingsService.setObsidianFileName(
          _obsidianFileNameController.text,
        ),
      );
    }
  }

  Future<void> _loadTargetDevices() async {
    final devices = await widget.settingsService.getAutoSendTargetDevices();
    if (!mounted) return;
    _autoSendTargetDevices = devices;
    _cachedDeviceText = null; // Reset cache
    scheduleRebuild();
  }

  /// Show the shortcut that is actually registered, not the compile-time
  /// default - otherwise the panel reports Ctrl+Shift+S to a user who set
  /// something else.
  Future<void> _loadHotkey() async {
    if (widget.hotkeyService == null) return;

    // Registered rather than saved: a saved shortcut another app held at
    // login is not live, and showing it would also make re-choosing it a
    // no-op in [_handleHotkeyChanged].
    final registered = await registeredHotkeys();
    if (!mounted) return;
    _sendHotkey = registered.send;
    _currentHotkey = registered.spotlight;
    scheduleRebuild();
  }

  Future<void> _loadAutoStartSetting() async {
    final autoStart = widget.autoStartService;
    if (autoStart == null) return;

    final lock = await autoStart.lock();
    // Always what the system will actually do. The saved preference is only
    // what was last asked for, and a request can fail without anything
    // holding the setting - an unavailable task, a login item that did not
    // register - which showed a switch that was on for an app that did not
    // start.
    final enabled = await autoStart.isEnabled();
    if (!mounted) return;
    _autoStartLock = lock;
    _autoStartEnabled = enabled;
    scheduleRebuild();
  }

  String get _autoStartSubtitle => switch (_autoStartLock) {
    AutoStartLock.none => 'Start GhostCopy when you log in',
    AutoStartLock.disabledByUser =>
      'Turned off in Task Manager - turn it back on under Startup apps',
    AutoStartLock.byPolicy => 'Set by your organization',
  };

  Future<void> _loadEncryptionStatus() async {
    final encryptionService = widget.encryptionService;
    if (encryptionService == null) return;

    final user = widget.authService.currentUser;

    // Re-key for whoever is signed in NOW, before reading any state off the
    // service. isEnabled() only reports whether a key is loaded in memory, so
    // asking first answers for the PREVIOUS account: when this panel stayed
    // open while an encryption-enabled user was replaced by another, the auth
    // callback read enabled=true from the outgoing user's key, skipped the
    // branch below that does the initialize, and left the panel telling the
    // new account encryption was on when it had no key at all. initialize()
    // returns immediately when it is already set up for this user, so calling
    // it every time costs nothing.
    if (user != null) {
      await encryptionService.initialize(user.id);
    }

    var enabled = await encryptionService.isEnabled();

    // Check for backup if encryption is disabled
    var hasBackup = false;

    if (!enabled && user != null) {
      hasBackup = await encryptionService.hasCloudBackup();

      // If we have a backup, try to auto-restore immediately (user convenience)
      if (hasBackup) {
        debugPrint(
          '[SettingsPanel] Backup found, attempting auto-restore on load...',
        );
        try {
          final restored = await encryptionService.autoRestoreFromCloud();
          if (restored) {
            // If restored successfully, we are now enabled!
            enabled = true;
            // Notify parent to refresh history
            widget.onEncryptionChanged?.call();
          }
        } on Exception catch (e) {
          debugPrint('[SettingsPanel] Auto-restore on load failed: $e');
          // Silent failure on load - let user click Restore button to retry/manual
        }
      }
    }

    if (!mounted) return;
    _encryptionEnabled = enabled;
    _hasBackup = hasBackup;
    scheduleRebuild();
  }

  Future<void> _loadUrlShorteningStatus() async {
    final enabled = await widget.settingsService.getAutoShortenUrls();
    if (!mounted) return;
    _autoShortenUrls = enabled;
    scheduleRebuild();
  }

  Future<void> _loadWebhookStatus() async {
    final (enabled, url) = await (
      widget.settingsService.getWebhookEnabled(),
      widget.settingsService.getWebhookUrl(),
    ).wait;
    if (!mounted) return;
    _webhookEnabled = enabled;
    _webhookUrl = url ?? '';
    _webhookUrlController.text = _webhookUrl;
    scheduleRebuild();
  }

  Future<void> _loadAgentAccess() async {
    final enabled = await widget.settingsService.getAgentAccessEnabled();
    if (!mounted) return;
    _agentAccessEnabled = enabled;
    scheduleRebuild();
  }

  Future<void> _loadCommandLineTool() async {
    final service = widget.commandLineToolService;
    if (service == null) return;
    final state = await service.state();
    if (!mounted) return;
    _commandLineTool = state;
    scheduleRebuild();
  }

  Future<void> _installCommandLineTool() async {
    final installed = await widget.commandLineToolService!.install();
    await _loadCommandLineTool();
    if (installed || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('The ghostcopy command was not installed.')),
    );
  }

  Future<void> _loadObsidianStatus() async {
    final (enabled, vaultPath, fileName) = await (
      widget.settingsService.getObsidianEnabled(),
      widget.settingsService.getObsidianVaultPath(),
      widget.settingsService.getObsidianFileName(),
    ).wait;
    if (!mounted) return;
    _obsidianEnabled = enabled;
    _obsidianVaultPath = vaultPath ?? '';
    _obsidianFileName = fileName;
    _obsidianVaultPathController.text = _obsidianVaultPath;
    _obsidianFileNameController.text = _obsidianFileName;
    scheduleRebuild();
  }

  Future<void> _toggleEncryption() async {
    if (widget.encryptionService == null) return;

    if (_encryptionEnabled) {
      // Disable encryption - show confirmation dialog
      final confirmed = await Adaptive.confirm(
        context,
        title: 'Disable Encryption?',
        message:
            'This will disable encryption for new clipboard items. '
            'Existing encrypted items will remain encrypted.',
        confirmText: 'Disable',
        isDestructive: true,
      );

      if (confirmed) {
        try {
          await widget.encryptionService!.clearPassphrase();
        } on Object catch (err) {
          debugPrint('[SettingsPanel] Failed to disable encryption: $err');
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Could not turn encryption off - try again'),
              backgroundColor: Colors.red,
            ),
          );
          return;
        }
        if (mounted) {
          setState(() => _encryptionEnabled = false);
          widget.onEncryptionChanged?.call();
        }
      }
    } else {
      // Enable encryption - show passphrase dialog
      // Get current user ID
      final userId = widget.authService.currentUserId;
      if (userId == null) {
        // User not authenticated - should not happen
        debugPrint(
          '[SettingsPanel] Cannot enable encryption: user not authenticated',
        );
        return;
      }

      // If this account already has clips this desktop cannot read, the user
      // needs to ENTER their existing passphrase, not invent a new one. Two
      // desktops is the common case for that. The old route into restore mode
      // was gated on _hasBackup i.e. hasCloudBackup(), which always returns
      // false now that cloud backup is removed - so Set mode was the only
      // possible outcome and a second machine would silently create a second,
      // incompatible key.
      final repo = ClipboardRepository.instance;
      final lockedBefore = repo.undecryptableItemCount.value;
      final hasExistingEncrypted = lockedBefore > 0;

      final success = await showPassphraseDialog(
        context,
        widget.encryptionService!,
        userId,
        isRestoreMode: hasExistingEncrypted,
      );

      if (!success || !mounted) return;

      // Verify against real data: setPassphrase() accepts anything, so only
      // decrypting an actual clip proves the passphrase is right. Success is a
      // DROP in the locked count, not reaching zero - history can hold clips
      // under several passphrases and those stay locked by design.
      if (hasExistingEncrypted) {
        try {
          await repo.getHistory();
        } on Object catch (e) {
          // getHistory throws RepositoryException on any network or Postgrest
          // error; unguarded it escaped this handler as an unhandled async
          // error and the user heard nothing about the passphrase they just
          // entered.
          debugPrint('[SettingsPanel] Passphrase check failed: $e');
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Could not check your passphrase - try again'),
              backgroundColor: Colors.red,
            ),
          );
          return;
        }
        if (!mounted) return;

        final lockedAfter = repo.undecryptableItemCount.value;
        debugPrint(
          '[SettingsPanel] Passphrase check: locked $lockedBefore -> $lockedAfter',
        );

        if (lockedAfter >= lockedBefore) {
          try {
            await widget.encryptionService!.clearPassphrase();
          } on Object catch (err) {
            debugPrint('[SettingsPanel] Failed to clear passphrase: $err');
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  'That passphrase did not unlock any clips, and it could not '
                  'be cleared - try again',
                ),
                backgroundColor: Colors.red,
              ),
            );
            return;
          }
          if (!mounted) return;
          setState(() => _encryptionEnabled = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('That passphrase did not unlock any of your clips'),
              backgroundColor: Colors.red,
            ),
          );
          return;
        }

        setState(() => _encryptionEnabled = true);
        widget.onEncryptionChanged?.call();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              lockedAfter > 0
                  ? '${lockedBefore - lockedAfter} clip(s) unlocked. '
                        '$lockedAfter still use a different passphrase.'
                  : 'Passphrase accepted - your clips are unlocked',
            ),
          ),
        );
        return;
      }

      setState(() => _encryptionEnabled = true);
      widget.onEncryptionChanged?.call();
    }
  }

  Future<void> _restoreFromBackup() async {
    if (widget.encryptionService == null) return;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => const Center(child: CircularProgressIndicator()),
    );

    try {
      // 1. Attempt auto-restore from cloud
      final success = await widget.encryptionService!.autoRestoreFromCloud();

      if (mounted) {
        Navigator.pop(context); // Close loading dialog

        if (success) {
          setState(() {
            _encryptionEnabled = true;
            _hasBackup = true;
          });

          widget.onEncryptionChanged?.call();

          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Encryption passphrase restored!')),
          );
        } else {
          // 2. Fallback to manual entry if restore fails
          if (mounted) {
            unawaited(_showManualRestoreDialog());
          }
        }
      }
    } on Exception catch (e) {
      if (mounted) {
        Navigator.pop(context); // Close loading dialog
        // Fallback to manual entry on error too
        unawaited(_showManualRestoreDialog());
        debugPrint('Auto-restore failed: $e');
      }
    }
  }

  Future<void> _showManualRestoreDialog() async {
    final userId = widget.authService.currentUserId;
    if (userId == null) return;

    // We reuse the set passphrase dialog but change the title/intent conceptually
    // In this app reuse context, setting the passphrase again IS restoring it manually
    // because it derives the same key if the passphrase is the same.
    final success = await showPassphraseDialog(
      context,
      widget.encryptionService!,
      userId,
      isRestoreMode: true,
    );

    if (success && mounted) {
      setState(() => _encryptionEnabled = true);
      widget.onEncryptionChanged?.call();

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Passphrase set manually. History decrypted.'),
        ),
      );
    }
  }

  /// Every destination a clip can be sent to.
  ///
  /// Read from the canonical list rather than written out again, so a platform
  /// added there is offered here too. The copy this replaced omitted linux.
  static const _allDeviceTypes = ClipboardRepository.validDeviceTypes;

  Future<void> _toggleDevice(String deviceType) async {
    final normalized = nextDeviceSelection(
      current: _autoSendTargetDevices,
      allDeviceTypes: _allDeviceTypes,
      toggled: deviceType,
    );
    // Null means the toggle would have emptied the set, which reads as "all".
    if (normalized == null) return;

    // Local state first, then persist. Two chips clicked in quick succession
    // both computed from the same _autoSendTargetDevices while the first write
    // was still in flight, so each removed only its own device and whichever
    // write landed last discarded the other click.
    if (mounted) {
      setState(() {
        _autoSendTargetDevices = normalized;
        _cachedDeviceText = null; // Reset cache
      });
    }

    await widget.settingsService.setAutoSendTargetDevices(normalized);
  }

  /// Cache expensive string operation
  String _getDeviceText() {
    if (_cachedDeviceText != null) return _cachedDeviceText!;

    _cachedDeviceText = _autoSendTargetDevices.isEmpty
        ? 'All devices'
        : _autoSendTargetDevices.map(platformLabel).join(', ');

    return _cachedDeviceText!;
  }

  final ScrollController _listController = ScrollController();
  final GlobalKey _encryptionSectionKey = GlobalKey();

  /// Bring the encryption section on screen. The list builds lazily, so a
  /// section far down has no context to scroll to until the list has moved
  /// near it: step down a screen at a time until it is built, then settle
  /// it into view.
  Future<void> _revealEncryption([int attempt = 0]) async {
    if (!mounted || !_listController.hasClients) return;
    final section = _encryptionSectionKey.currentContext;
    if (section != null) {
      await Scrollable.ensureVisible(
        section,
        alignment: 0.1,
        duration: GhostAnimations.normal,
        curve: GhostAnimations.defaultCurve,
      );
      return;
    }
    final position = _listController.position;
    if (attempt >= 10 || position.pixels >= position.maxScrollExtent) return;
    _listController.jumpTo(
      (position.pixels + position.viewportDimension).clamp(
        0,
        position.maxScrollExtent,
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _revealEncryption(attempt + 1),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = Adaptive.isDesktop;

    // NOTE: Individual builder methods (_buildSettingToggle, _buildTextField, etc.)
    // already wrap their content in RepaintBoundary. No need for additional wrapping here.
    final settingsList = ListView(
      controller: _listController,
      padding: const EdgeInsets.all(12),
      physics: isDesktop
          ? const ClampingScrollPhysics()
          : const BouncingScrollPhysics(
              parent: AlwaysScrollableScrollPhysics(),
            ),
      scrollCacheExtent: const ScrollCacheExtent.pixels(
        300,
      ), // Pre-build settings items offscreen for smooth scroll
      children: [
        // 1. Most Important: Feature Toggles
        // Auto-send toggle
        _buildSettingToggle(
          title: 'Auto-send clipboard',
          subtitle: 'Automatically sync when you copy',
          value: widget.autoSendEnabled,
          onChanged: (value) async {
            await widget.settingsService.setAutoSendEnabled(enabled: value);
            widget.onAutoSendChanged(value);
          },
        ),
        const SizedBox(height: 10),
        // Always shown, not gated on auto-send: these devices are also where
        // the right-click menu sends, so hiding it with auto-send off would
        // strand a setting that is still in effect.
        _buildDeviceSelector(),
        if (widget.hotkeyService != null) ...[
          const SizedBox(height: 10),
          if (widget.hotkeyService!.managedBySystem)
            ListTile(
              title: const Text('Send current clipboard'),
              subtitle: const Text('Assign a shortcut in KDE Plasma'),
              onTap: _configureSystemShortcut,
            )
          else ...[
            HotkeyCapture(
              title: 'Send current clipboard',
              currentHotkey: _sendHotkey,
              onHotkeyChanged: _changeSendHotkey,
            ),
            if (_sendHotkey != null)
              TextButton(
                onPressed: () => _changeSendHotkey(null),
                child: const Text('Clear send shortcut'),
              ),
          ],
        ],
        const SizedBox(height: 10),
        // URL shortening toggle
        _buildSettingToggle(
          title: 'Auto-shorten URLs',
          subtitle: 'Automatically shorten long URLs before sending',
          value: _autoShortenUrls,
          onChanged: (value) async {
            await widget.settingsService.setAutoShortenUrls(enabled: value);
            if (mounted) {
              setState(() => _autoShortenUrls = value);
            }
          },
        ),
        const SizedBox(height: 10),
        // Webhook toggle & settings
        Column(
          children: [
            _buildSettingToggle(
              title: 'Webhook Integration',
              subtitle: 'Send clipboard data to external services',
              value: _webhookEnabled,
              onChanged: (value) async {
                await widget.settingsService.setWebhookEnabled(enabled: value);
                if (mounted) {
                  setState(() => _webhookEnabled = value);
                }
              },
            ),
            if (_webhookEnabled) ...[
              const SizedBox(height: 10),
              _buildTextField(
                label: 'Webhook URL',
                controller: _webhookUrlController,
                hintText: 'https://hooks.example.com/ghostcopy',
                keyboardType: TextInputType.url,
                onChanged: (value) async {
                  await widget.settingsService.setWebhookUrl(value);
                },
                getTimer: () => _webhookDebounceTimer,
                setTimer: (timer) => _webhookDebounceTimer = timer,
              ),
            ],
          ],
        ),
        const SizedBox(height: 10),
        // Obsidian toggle & settings
        Column(
          children: [
            _buildSettingToggle(
              title: 'Obsidian Integration',
              subtitle: 'Auto-append to Obsidian vault',
              value: _obsidianEnabled,
              onChanged: (value) async {
                await widget.settingsService.setObsidianEnabled(enabled: value);
                if (mounted) {
                  setState(() => _obsidianEnabled = value);
                }
              },
            ),
            if (_obsidianEnabled) ...[
              const SizedBox(height: 10),
              _buildTextField(
                label: 'Vault Path',
                controller: _obsidianVaultPathController,
                hintText: '/Users/you/Documents/ObsidianVault',
                onChanged: (value) async {
                  await widget.settingsService.setObsidianVaultPath(value);
                },
                getTimer: () => _vaultPathDebounceTimer,
                setTimer: (timer) => _vaultPathDebounceTimer = timer,
              ),
              const SizedBox(height: 10),
              _buildTextField(
                label: 'File Name',
                controller: _obsidianFileNameController,
                hintText: 'clipboard.md',
                onChanged: (value) async {
                  await widget.settingsService.setObsidianFileName(value);
                },
                getTimer: () => _fileNameDebounceTimer,
                setTimer: (timer) => _fileNameDebounceTimer = timer,
              ),
            ],
          ],
        ),

        const SizedBox(height: 20),
        Divider(height: 1, color: GhostColors.glassBorder),
        const SizedBox(height: 20),

        // 2. Configuration & Behavior
        // Stale duration slider (only show if in smart mode)
        if (widget.autoReceiveBehavior == AutoReceiveBehavior.smart) ...[
          ValueListenableBuilder<int>(
            valueListenable: _staleDurationMinutesNotifier,
            builder: (context, staleDurationMinutes, _) =>
                _buildStaleDurationSelector(
                  selected: staleDurationMinutes,
                  onSelected: (value) async {
                    _staleDurationMinutesNotifier.value = value;
                    if (widget.staleDurationMinutes != value) {
                      widget.onStaleDurationChanged(value);
                    }
                    await widget.settingsService
                        .setClipboardStaleDurationMinutes(value);
                  },
                ),
          ),
          const SizedBox(height: 10),
        ],
        // Auto-receive behavior selector
        _buildAutoReceiveBehaviorSelector(),
        const SizedBox(height: 12),
        // Info text
        _buildInfoCard(),
        const SizedBox(height: 20),

        // 3. Device Management
        if (widget.deviceService != null) ...[
          DevicePanel(deviceService: widget.deviceService!),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              icon: const Icon(Icons.qr_code_2, size: 18),
              label: const Text('Link New Device'),
              style: FilledButton.styleFrom(
                backgroundColor: GhostColors.primary,
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
              onPressed: () async {
                final createAccount = await showLinkDeviceDialog(
                  context,
                  widget.authService,
                  widget.encryptionService!,
                );
                if (createAccount && mounted) {
                  (widget.onCreateAccount ?? widget.onOpenAuth)();
                }
              },
            ),
          ),
          const SizedBox(height: 20),
        ],

        Divider(height: 1, color: GhostColors.glassBorder),
        const SizedBox(height: 20),

        // 4. Set and Forget (System Settings)
        if (isDesktop) ...[
          Text(
            'SYSTEM',
            style: GhostTypography.caption.copyWith(
              color: GhostColors.textMuted,
            ),
          ),
          const SizedBox(height: 12),
          if (widget.autoStartService != null) ...[
            _buildSettingToggle(
              title: 'Launch at startup',
              subtitle: _autoStartSubtitle,
              value: _autoStartEnabled,
              // Windows ignores the request while it is locked, so a live
              // switch would only pretend to work.
              onChanged: _autoStartLock != AutoStartLock.none
                  ? null
                  : (value) async {
                      final autoStart = widget.autoStartService!;
                      if (value) {
                        await autoStart.enable();
                      } else {
                        await autoStart.disable();
                      }
                      // The request is what is saved, so turning it back on
                      // in Task Manager later is not undone at the next launch.
                      await widget.settingsService.setAutoStartEnabled(
                        enabled: value,
                      );
                      // An enable can come back refused - the entry was turned
                      // off in Task Manager, or the request simply failed - and
                      // the switch must say so. A failed request stays saved,
                      // so the next launch's sync asks again.
                      final lock = await autoStart.lock();
                      final actual = await autoStart.isEnabled();
                      if (mounted) {
                        setState(() {
                          _autoStartLock = lock;
                          _autoStartEnabled = actual;
                        });
                      }
                    },
            ),
            const SizedBox(height: 10),
          ],
          // Off by default: anything running as this user could otherwise send
          // from the account. See packages/ghostcopy_agent.
          _buildSettingToggle(
            title: 'Command line & AI tools',
            subtitle:
                'Let the ghostcopy command and AI assistants send through '
                'this app',
            value: _agentAccessEnabled,
            onChanged: (value) async {
              final saved = await widget.settingsService.setAgentAccessEnabled(
                enabled: value,
              );
              // The handler reads the saved value on every request, so the
              // switch shows that, not what was asked for.
              if (mounted && saved) setState(() => _agentAccessEnabled = value);
            },
          ),
          if (_commandLineTool != CommandLineToolState.unavailable)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('ghostcopy command'),
              subtitle: Text(
                _commandLineTool == CommandLineToolState.installed
                    ? 'Installed in /usr/local/bin'
                    : 'Add it to your PATH (asks for your password)',
              ),
              trailing: _commandLineTool == CommandLineToolState.installed
                  ? null
                  : TextButton(
                      onPressed: _installCommandLineTool,
                      child: const Text('Install'),
                    ),
            ),
          const SizedBox(height: 10),
          if (widget.hotkeyService != null) ...[
            if (widget.hotkeyService!.managedBySystem)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Global shortcut'),
                subtitle: const Text('Managed by KDE Plasma'),
                trailing: TextButton(
                  onPressed: _configureSystemShortcut,
                  child: const Text('Configure'),
                ),
              )
            else
              HotkeyCapture(
                currentHotkey: _currentHotkey,
                onHotkeyChanged: _handleHotkeyChanged,
              ),
            const SizedBox(height: 20),
          ],
        ],

        // 5. Security
        if (widget.encryptionService != null) ...[
          Text(
            'SECURITY',
            style: GhostTypography.caption.copyWith(
              color: GhostColors.textMuted,
            ),
          ),
          const SizedBox(height: 12),
          _buildEncryptionSection(),
          const SizedBox(height: 20),
        ],

        // 6. Account
        Text(
          'ACCOUNT',
          style: GhostTypography.caption.copyWith(color: GhostColors.textMuted),
        ),
        const SizedBox(height: 12),
        _buildAccountButton(),
      ],
    );

    if (!isDesktop) {
      return settingsList;
    }

    return ScrollbarTheme(
      data: ScrollbarTheme.of(context).copyWith(
        thickness: const WidgetStatePropertyAll<double>(4),
        radius: const Radius.circular(3),
      ),
      child: settingsList,
    );
  }

  Widget _buildSettingToggle({
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    return RepaintBoundary(
      child: Container(
        decoration: BoxDecoration(
          color: GhostColors.surface,
          borderRadius: BorderRadius.circular(8),
        ),
        child: ListTile(
          title: Text(
            title,
            style: GhostTypography.body.copyWith(
              fontSize: 13,
              color: GhostColors.textPrimary,
            ),
          ),
          subtitle: Text(
            subtitle,
            style: GhostTypography.caption.copyWith(
              color: GhostColors.textMuted,
            ),
          ),
          trailing: AdaptiveSwitch(value: value, onChanged: onChanged),
          onTap: onChanged == null ? null : () => onChanged(!value),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 4,
          ),
        ),
      ),
    );
  }

  Widget _buildTextField({
    required String label,
    required TextEditingController controller,
    required ValueChanged<String> onChanged,
    required Timer? Function() getTimer,
    required void Function(Timer?) setTimer,
    String? hintText,
    TextInputType keyboardType = TextInputType.text,
  }) {
    const inputRadius = BorderRadius.all(Radius.circular(6));
    final inputBorder = OutlineInputBorder(
      borderRadius: inputRadius,
      borderSide: BorderSide(color: GhostColors.glassBorder),
    );
    const focusedInputBorder = OutlineInputBorder(
      borderRadius: inputRadius,
      borderSide: BorderSide(color: GhostColors.primary, width: 1.5),
    );

    return RepaintBoundary(
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: GhostColors.surface,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: GhostTypography.body.copyWith(
                fontSize: 13,
                color: GhostColors.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: controller,
              keyboardType: keyboardType,
              cursorColor: GhostColors.primary,
              style: GhostTypography.body.copyWith(
                fontSize: 12,
                color: GhostColors.textPrimary,
              ),
              decoration: InputDecoration(
                hintText: hintText,
                hintStyle: GhostTypography.caption.copyWith(
                  color: GhostColors.textMutedAlpha70,
                ),
                isDense: true,
                filled: true,
                fillColor: GhostColors.surfaceLight,
                border: inputBorder,
                enabledBorder: inputBorder,
                focusedBorder: focusedInputBorder,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 10,
                ),
              ),
              onChanged: (value) {
                // Use field-specific timer to prevent data loss
                getTimer()?.cancel();
                setTimer(
                  Timer(
                    const Duration(milliseconds: 500),
                    () => onChanged(value),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  /// Preset delays, in minutes. A slider here was hard to read at a glance -
  /// its track sat on a same-coloured card and 59 divisions drew 59 ticks -
  /// and the exact minute never mattered, only the rough wait.
  static const _staleDurationPresets = [1, 5, 15, 30, 60];

  Widget _buildStaleDurationSelector({
    required int selected,
    required ValueChanged<int> onSelected,
  }) {
    // A value saved by the old 1-60 minute slider will usually not be a preset.
    // Rounding it to the nearest one for display made Settings misreport the
    // app: a saved 10 minutes is still what auto-receive waits, while the panel
    // highlighted "5 min", and the two only agreed once the user happened to
    // tap something. The saved value is shown as its own option instead, so the
    // highlighted chip is always the delay actually in force. It disappears as
    // soon as a preset is chosen.
    final options = _staleDurationPresets.contains(selected)
        ? _staleDurationPresets
        : ([..._staleDurationPresets, selected]..sort());

    return RepaintBoundary(
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: GhostColors.surface,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.timer_outlined,
                  size: 14,
                  color: GhostColors.primary,
                ),
                const SizedBox(width: 6),
                Text(
                  'Clipboard staleness',
                  style: GhostTypography.body.copyWith(
                    fontSize: 13,
                    color: GhostColors.textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Auto-paste once your clipboard has sat unused this long',
              style: GhostTypography.caption.copyWith(
                color: GhostColors.textMuted,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                for (final minutes in options) ...[
                  Expanded(
                    child: _DurationOption(
                      label: minutes == 60 ? '1 hr' : '$minutes min',
                      isSelected: minutes == selected,
                      onTap: () => onSelected(minutes),
                    ),
                  ),
                  if (minutes != options.last) const SizedBox(width: 6),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAutoReceiveBehaviorSelector() {
    return RepaintBoundary(
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: GhostColors.surface,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.download,
                  size: 14,
                  color: GhostColors.primary,
                ),
                const SizedBox(width: 6),
                Text(
                  'Auto-receive from other devices',
                  style: GhostTypography.body.copyWith(
                    fontSize: 13,
                    color: GhostColors.textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            ...AutoReceiveBehavior.values.map(
              (behavior) => _AutoReceiveBehaviorOption(
                behavior: behavior,
                isSelected: widget.autoReceiveBehavior == behavior,
                onTap: () async {
                  await widget.settingsService.setAutoReceiveBehavior(behavior);
                  widget.onAutoReceiveBehaviorChanged(behavior);
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInfoCard() {
    return RepaintBoundary(
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: GhostColors.surface,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.info_outline, size: 14, color: GhostColors.primary),
                SizedBox(width: 6),
                Text(
                  'About Auto-Receive',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: GhostColors.textPrimary,
                  ),
                ),
              ],
            ),
            SizedBox(height: 6),
            Text(
              'Smart mode auto-copies when your clipboard is idle. Never mode shows a clickable notification instead.',
              style: TextStyle(
                fontSize: 11,
                color: GhostColors.textMuted,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAccountButton() {
    return RepaintBoundary(
      child: InkWell(
        onTap: widget.onOpenAuth,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: GhostColors.surface,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              Icon(
                widget.authService.isAnonymous
                    ? Icons.person_outline
                    : Icons.verified_user,
                size: 18,
                color: GhostColors.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.authService.isAnonymous
                          ? 'Anonymous User'
                          : widget.authService.currentUser?.email ?? '',
                      style: GhostTypography.body.copyWith(
                        fontSize: 13,
                        color: GhostColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.authService.isAnonymous
                          ? 'Tap to upgrade account'
                          : 'Manage account',
                      style: GhostTypography.caption.copyWith(
                        color: GhostColors.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, size: 16, color: GhostColors.textMuted),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDeviceSelector() {
    // Icon and label come from the shared helpers, so a platform cannot show
    // one icon here and a different one on the clip it produced.
    const devices = _allDeviceTypes;

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: GhostColors.surface,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: () => setState(
              () => _deviceSelectorExpanded = !_deviceSelectorExpanded,
            ),
            borderRadius: BorderRadius.circular(6),
            hoverColor: GhostColors.surfaceLight,
            child: Row(
              children: [
                const Icon(Icons.devices, size: 14, color: GhostColors.primary),
                const SizedBox(width: 6),
                Text(
                  'Default devices',
                  style: GhostTypography.body.copyWith(
                    fontSize: 13,
                    color: GhostColors.textPrimary,
                  ),
                ),
                const SizedBox(width: 8),
                // The summary stays visible while collapsed, so the current
                // targets can be checked without expanding.
                //
                // Expanded rather than a Spacer with a loose Text: the summary
                // grows with the selection, and three or four explicit targets
                // read as "Windows, macOS, Android". In a 280px panel that,
                // plus the icon, title and chevron, exceeds the row and
                // overflows. Taking the remaining width and ellipsising keeps
                // the row intact at any panel size.
                Expanded(
                  child: Text(
                    _getDeviceText(),
                    textAlign: TextAlign.end,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: GhostTypography.caption.copyWith(
                      color: GhostColors.primary,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  _deviceSelectorExpanded
                      ? Icons.expand_less
                      : Icons.expand_more,
                  size: 18,
                  color: GhostColors.textMuted,
                ),
              ],
            ),
          ),
          // One guard for the whole expanded section. Three separate ones
          // made adding an element a coin flip on which guard it joined.
          if (_deviceSelectorExpanded) ...[
            const SizedBox(height: 4),
            Text(
              'Where auto-send and the right-click menu send to. Picking '
              'devices in the Spotlight window overrides this for that send.',
              style: GhostTypography.caption.copyWith(
                color: GhostColors.textMuted,
              ),
            ),
            const SizedBox(height: 12),
            // Device checkboxes
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: devices.map((type) {
                final isSelected =
                    _autoSendTargetDevices.isEmpty ||
                    _autoSendTargetDevices.contains(type);

                return InkWell(
                  onTap: () => _toggleDevice(type),
                  borderRadius: BorderRadius.circular(6),
                  // Explicit on both branches: a null hover colour falls back to
                  // the theme's white overlay, which flashes on these dark
                  // surfaces.
                  hoverColor: isSelected
                      ? GhostColors.primaryHover
                      : GhostColors.surfaceLight,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: isSelected
                          ? GhostColors.primaryAlpha20
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: isSelected
                            ? GhostColors.primary
                            : GhostColors.surfaceLight,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          iconForDeviceType(type),
                          size: 14,
                          color: isSelected
                              ? GhostColors.primary
                              : GhostColors.textMuted,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          platformLabel(type),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: isSelected
                                ? GhostColors.primary
                                : GhostColors.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 8),
            // Inside the guard: it describes the chips, so while they were
            // collapsed it told the user to tap something not on screen.
            Text(
              'Tap to select specific devices or leave all selected',
              style: TextStyle(
                fontSize: 10,
                color: GhostColors.textMuted,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildEncryptionSection() {
    return Container(
      key: _encryptionSectionKey,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: GhostColors.surface,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                _encryptionEnabled ? Icons.lock : Icons.lock_open,
                size: 18,
                color: _encryptionEnabled
                    ? GhostColors.success
                    : GhostColors.textMuted,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'End-to-End Encryption',
                      style: GhostTypography.body.copyWith(
                        fontSize: 13,
                        color: GhostColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _encryptionEnabled
                          ? 'Clipboard encrypted with your passphrase'
                          : _hasBackup
                          ? 'Backup found - restore to decrypt items'
                          : 'Protect clipboard with passphrase',
                      style: GhostTypography.caption.copyWith(
                        color: GhostColors.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              if (!_encryptionEnabled && _hasBackup)
                FilledButton(
                  onPressed: _restoreFromBackup,
                  style: FilledButton.styleFrom(
                    backgroundColor: GhostColors.primary,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    minimumSize: Size.zero,
                  ),
                  child: const Text('Restore', style: TextStyle(fontSize: 12)),
                )
              else
                FilledButton(
                  onPressed: _toggleEncryption,
                  style: FilledButton.styleFrom(
                    backgroundColor: _encryptionEnabled
                        ? GhostColors.textMuted
                        : GhostColors.primary,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    minimumSize: Size.zero,
                  ),
                  child: Text(
                    _encryptionEnabled ? 'Disable' : 'Enable',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
            ],
          ),
          if (!_encryptionEnabled) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: GhostColors.primaryAlpha10,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: GhostColors.primaryAlpha30),
              ),
              child: const Row(
                children: [
                  Icon(
                    Icons.info_outline,
                    size: 14,
                    color: GhostColors.primary,
                  ),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Passphrase stored securely in system keychain',
                      style: TextStyle(
                        fontSize: 11,
                        color: GhostColors.primary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _configureSystemShortcut() async {
    try {
      await widget.hotkeyService!.openSystemShortcutSettings();
    } on Exception catch (error) {
      debugPrint('[Settings] Could not configure Linux shortcut: $error');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Open System Settings → Keyboard → Shortcuts to configure GhostCopy.',
          ),
        ),
      );
    }
  }

  Future<void> _changeSendHotkey(HotKey? key) async {
    try {
      await applySendHotkey(key);
      if (mounted) setState(() => _sendHotkey = key);
    } on HotkeyInUseException {
      _showShortcutError(
        '${formatHotkey(key!)} already opens GhostCopy. '
        'Choose another combination.',
      );
    } on Exception {
      _showShortcutError(
        'Could not apply send shortcut. Try another combination.',
      );
    }
  }

  void _showShortcutError(String message, {Color? background}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: background),
    );
  }

  /// Apply a newly captured hotkey: register it, persist it, and only then
  /// show it as current.
  ///
  /// This handler used to unregister the old hotkey and never register the new
  /// one, so changing the shortcut silently left the app with no global hotkey
  /// at all until the next restart.
  Future<void> _handleHotkeyChanged(HotKey newHotkey) async {
    if (newHotkey == _currentHotkey) return;

    try {
      await applyHotkey(newHotkey);
    } on UnsupportedHotkeyException catch (e) {
      final why = e is HotkeyInUseException
          ? 'already sends the clipboard'
          : 'cannot be used as a shortcut';
      _showShortcutError(
        '${formatHotkey(newHotkey)} $why. '
        'Your previous shortcut is still active.',
        background: Colors.red,
      );
      return;
    } on Object catch (e) {
      debugPrint('Failed to apply hotkey: $e');
      _showShortcutError(
        'Could not change the shortcut. Your previous one is still active.',
        background: Colors.red,
      );
      return;
    }

    if (!mounted) return;
    setState(() => _currentHotkey = newHotkey);
    debugPrint('Hotkey changed to: ${formatHotkey(newHotkey)}');
  }
}

/// One preset in the clipboard-staleness row.
class _DurationOption extends StatelessWidget {
  const _DurationOption({
    required this.label,
    required this.isSelected,
    required this.onTap,
  });

  final String label;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      // Explicit on both branches: a null hover colour falls back to the
      // theme's white overlay, which flashes against these dark surfaces.
      hoverColor: isSelected
          ? GhostColors.primaryHover
          : GhostColors.surfaceLight,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 7),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: isSelected ? GhostColors.primaryAlpha15 : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: isSelected ? GhostColors.primary : GhostColors.surfaceLight,
            width: 1.5,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
            color: isSelected
                ? GhostColors.textPrimary
                : GhostColors.textSecondary,
          ),
        ),
      ),
    );
  }
}

/// Auto-receive behavior radio button option.
class _AutoReceiveBehaviorOption extends StatelessWidget {
  const _AutoReceiveBehaviorOption({
    required this.behavior,
    required this.isSelected,
    required this.onTap,
  });

  final AutoReceiveBehavior behavior;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: isSelected ? GhostColors.primaryAlpha15 : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: isSelected ? GhostColors.primary : GhostColors.surface,
              width: 1.5,
            ),
          ),
          child: Row(
            children: [
              Icon(
                isSelected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                size: 18,
                color: isSelected ? GhostColors.primary : GhostColors.textMuted,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  behavior.label,
                  style: TextStyle(
                    fontSize: 12,
                    color: isSelected
                        ? GhostColors.textPrimary
                        : GhostColors.textSecondary,
                    fontWeight: isSelected
                        ? FontWeight.w600
                        : FontWeight.normal,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
