import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../models/exceptions.dart';
import '../../repositories/clipboard_repository.dart';
import '../../services/auth_service.dart';
import '../../services/auto_start_service.dart';
import '../../services/clipboard_sync_service.dart';
import '../../services/encryption_service.dart';
import '../../services/notification_service.dart';
import '../../services/settings_service.dart';
import '../layout/side_safe_area.dart';
import '../platform_adaptive.dart';
import '../theme/appearance.dart';
import '../theme/colors.dart';
import '../theme/typography.dart';
import '../widgets/auth_panel.dart';

/// Post-consent adult onboarding wizard with no forced sign-up wall.
///
/// Order:
/// 1. Quick Start / Optional Sign In (desktop anonymous installs only — mobile
///    already handles Sign In / QR / Guest on MobileWelcomeScreen). New users
///    tap "Start right away" with zero account friction; returning 2nd-device
///    users can sign into their existing account first so Step 2 keys against
///    their real `user_id` instead of a throwaway guest UUID.
/// 2. Optional End-to-End Encryption — works on anonymous guest accounts and
///    stays valid if the user upgrades in-place later (`updateUser` /
///    `linkIdentity` preserve `user_id`). Automatically switches to Restore
///    mode if the signed-in account already has encrypted clips.
/// 3. Quick Defaults — one compact screen with sensible defaults pre-selected.
class FirstRunSetupScreen extends StatefulWidget {
  const FirstRunSetupScreen({
    required this.authService,
    required this.encryptionService,
    required this.settingsService,
    required this.onComplete,
    this.autoStartService,
    this.clipboardRepository,
    this.clipboardSyncService,
    this.notificationService,
    this.isDesktop,
    this.isAndroid,
    this.includeAccountStep,
    this.hotkeyLabel,
    super.key,
  });

  final IAuthService authService;
  final IEncryptionService encryptionService;
  final ISettingsService settingsService;
  final VoidCallback onComplete;
  final IAutoStartService? autoStartService;
  final IClipboardRepository? clipboardRepository;
  final IClipboardSyncService? clipboardSyncService;
  final INotificationService? notificationService;

  /// Platform overrides for deterministic widget tests.
  final bool? isDesktop;
  final bool? isAndroid;

  /// Whether to show the Quick Start / optional Sign In step before
  /// encryption. Defaults to true on desktop when signed in as a guest.
  final bool? includeAccountStep;

  /// Shortcut label shown on the desktop defaults step (e.g. `Ctrl+Shift+S`).
  final String? hotkeyLabel;

  @override
  State<FirstRunSetupScreen> createState() => _FirstRunSetupScreenState();
}

enum _SetupStep { account, encryption, defaults }

class _FirstRunSetupScreenState extends State<FirstRunSetupScreen> {
  static const int _minPassphraseLength = 8;

  late final bool _desktop = widget.isDesktop ?? Adaptive.isDesktop;
  late final bool _android = widget.isAndroid ?? Platform.isAndroid;
  late final List<_SetupStep> _steps = _buildSteps();
  int _stepIndex = 0;

  // Step 1 (optional sign-in toggle)
  bool _showingSignIn = false;

  // Step 2 (encryption)
  final TextEditingController _passphraseController = TextEditingController();
  final TextEditingController _confirmController = TextEditingController();
  final FocusNode _confirmFocus = FocusNode();
  bool _obscurePassphrase = true;
  bool _obscureConfirm = true;
  bool _checkingEncryption = false;
  bool _alreadyEncrypted = false;
  bool _restoreMode = false;
  bool _savingEncryption = false;
  String? _encryptionError;

  // Step 3 (defaults)
  bool _loadingDefaults = false;
  bool _savingDefaults = false;
  AppThemeMode _themeMode = AppThemeMode.system;
  bool _autoStart = false;
  bool _autoSend = false;
  AutoReceiveBehavior _autoReceive = AutoReceiveBehavior.smart;
  bool _screenshotProtection = true;
  String? _defaultsError;

  List<_SetupStep> _buildSteps() {
    final showAccount =
        widget.includeAccountStep ??
        (_desktop && widget.authService.isAnonymous);
    return [
      if (showAccount) _SetupStep.account,
      _SetupStep.encryption,
      _SetupStep.defaults,
    ];
  }

  _SetupStep get _currentStep => _steps[_stepIndex];

  String get _shortcutDisplay =>
      widget.hotkeyLabel ??
      (Platform.isMacOS ? 'Option+Space' : 'Ctrl+Shift+S');

  @override
  void initState() {
    super.initState();
    _themeMode = appAppearance.value;
    if (_currentStep == _SetupStep.encryption) {
      unawaited(_inspectEncryptionState());
    }
    unawaited(_loadDefaults());
  }

  @override
  void dispose() {
    _passphraseController
      ..clear()
      ..dispose();
    _confirmController
      ..clear()
      ..dispose();
    _confirmFocus.dispose();
    super.dispose();
  }

  Future<void> _loadDefaults() async {
    if (mounted) setState(() => _loadingDefaults = true);
    try {
      final theme = await widget.settingsService.getThemeMode();
      final autoReceive = await widget.settingsService.getAutoReceiveBehavior();
      final autoSend = await widget.settingsService.getAutoSendEnabled();
      final autoStart =
          _desktop && await widget.settingsService.getAutoStartEnabled();
      final screenshotProtection =
          !_android || await widget.settingsService.getScreenshotProtection();
      if (!mounted) return;
      setState(() {
        _themeMode = theme;
        _autoReceive = autoReceive;
        _autoSend = autoSend;
        _autoStart = autoStart;
        _screenshotProtection = screenshotProtection;
        _loadingDefaults = false;
      });
    } on Exception catch (e) {
      debugPrint('[FirstRunSetup] Could not read default settings: $e');
      if (mounted) setState(() => _loadingDefaults = false);
    }
  }

  Future<void> _inspectEncryptionState() async {
    final userId = widget.authService.currentUserId;
    if (userId == null) return;
    if (mounted) {
      setState(() {
        _checkingEncryption = true;
        _encryptionError = null;
      });
    }
    try {
      await widget.encryptionService.initialize(userId);
      final enabled =
          await widget.encryptionService.isEnabled() ||
          await widget.encryptionService.hasPassphrase(userId);
      var hasEncryptedClips = false;
      if (!enabled && widget.clipboardRepository != null) {
        try {
          final recent = await widget.clipboardRepository!.getHistory(limit: 5);
          hasEncryptedClips = recent.any((item) => item.isEncrypted);
        } on Exception catch (e) {
          // Offline or empty history: default cleanly to create mode.
          debugPrint('[FirstRunSetup] Could not inspect recent clips: $e');
        }
      }
      if (!mounted) return;
      setState(() {
        _alreadyEncrypted = enabled;
        _restoreMode = !enabled && hasEncryptedClips;
        _checkingEncryption = false;
      });
    } on Exception catch (e) {
      debugPrint('[FirstRunSetup] Encryption check failed: $e');
      if (mounted) {
        setState(() {
          _checkingEncryption = false;
        });
      }
    }
  }

  void _advanceStep() {
    if (_stepIndex + 1 >= _steps.length) {
      widget.onComplete();
      return;
    }
    setState(() {
      _stepIndex++;
      _showingSignIn = false;
      _encryptionError = null;
      _defaultsError = null;
    });
    if (_currentStep == _SetupStep.encryption) {
      unawaited(_inspectEncryptionState());
    }
  }

  Future<void> _savePassphrase() async {
    final passphrase = _passphraseController.text;
    final confirm = _confirmController.text;
    if (passphrase.isEmpty) {
      setState(() => _encryptionError = 'Passphrase cannot be empty.');
      return;
    }
    if (passphrase.length < _minPassphraseLength) {
      setState(
        () => _encryptionError =
            'Passphrase must be at least $_minPassphraseLength characters.',
      );
      return;
    }
    if (!_restoreMode && passphrase != confirm) {
      setState(() => _encryptionError = 'Passphrases do not match.');
      return;
    }

    final userId = widget.authService.currentUserId;
    if (userId == null) {
      setState(
        () => _encryptionError =
            'Session not ready yet. Skip for now and enable encryption in Settings.',
      );
      return;
    }

    setState(() {
      _savingEncryption = true;
      _encryptionError = null;
    });

    try {
      await widget.encryptionService.initialize(userId);
      final ok = await widget.encryptionService.setPassphrase(passphrase);
      if (!mounted) return;
      if (ok) {
        _passphraseController.clear();
        _confirmController.clear();
        setState(() => _savingEncryption = false);
        _advanceStep();
      } else {
        setState(() {
          _savingEncryption = false;
          _encryptionError = _restoreMode
              ? 'Could not restore passphrase. Please try again.'
              : 'Could not save passphrase. Please try again.';
        });
      }
    } on PassphraseStorageException catch (e) {
      debugPrint('[FirstRunSetup] Keychain refused passphrase: $e');
      if (!mounted) return;
      setState(() {
        _savingEncryption = false;
        _encryptionError =
            'This device could not store the passphrase. Skip for now and try again in Settings after restarting.';
      });
    } on Exception catch (e) {
      debugPrint('[FirstRunSetup] Passphrase save error: $e');
      if (!mounted) return;
      setState(() {
        _savingEncryption = false;
        _encryptionError = 'Could not enable encryption. Please try again.';
      });
    }
  }

  Future<void> _saveDefaultsAndFinish() async {
    setState(() {
      _savingDefaults = true;
      _defaultsError = null;
    });
    try {
      await widget.settingsService.setThemeMode(_themeMode);
      appAppearance.value = _themeMode;
      if (_desktop) {
        await widget.settingsService.setAutoReceiveBehavior(_autoReceive);
        await widget.settingsService.setAutoSendEnabled(enabled: _autoSend);
        if (_autoSend) {
          widget.clipboardSyncService?.startClipboardMonitoring();
        } else {
          widget.clipboardSyncService?.stopClipboardMonitoring();
        }
        await widget.settingsService.setAutoStartEnabled(enabled: _autoStart);
        final autoStartService = widget.autoStartService;
        if (autoStartService != null) {
          try {
            if (_autoStart) {
              await autoStartService.enable();
            } else {
              await autoStartService.disable();
            }
          } on Exception catch (e) {
            debugPrint('[FirstRunSetup] Could not apply auto-start: $e');
          }
        }
      } else if (_android) {
        await widget.settingsService.setScreenshotProtection(
          enabled: _screenshotProtection,
        );
      }
      if (!mounted) return;
      setState(() => _savingDefaults = false);
      widget.onComplete();
    } on Exception catch (e) {
      debugPrint('[FirstRunSetup] Failed to save defaults: $e');
      if (!mounted) return;
      setState(() {
        _savingDefaults = false;
        _defaultsError = 'Could not save preferences. Please try again.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    Theme.of(context);
    return PopScope(
      canPop: false,
      child: SideSafeArea(
        child: Scaffold(
          backgroundColor: GhostColors.background,
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: SingleChildScrollView(
                  physics: Adaptive.scrollPhysics,
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildHeader(context),
                      const SizedBox(height: 20),
                      switch (_currentStep) {
                        _SetupStep.account => _buildAccountStep(context),
                        _SetupStep.encryption => _buildEncryptionStep(context),
                        _SetupStep.defaults => _buildDefaultsStep(context),
                      },
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final icon = switch (_currentStep) {
      _SetupStep.account => Icons.bolt_rounded,
      _SetupStep.encryption => Icons.lock_outline_rounded,
      _SetupStep.defaults => Icons.tune_rounded,
    };
    final title = switch (_currentStep) {
      _SetupStep.account =>
        _showingSignIn ? 'Sign in to your account' : 'Start syncing in seconds',
      _SetupStep.encryption =>
        _alreadyEncrypted
            ? 'Encryption is active'
            : _restoreMode
            ? 'Unlock your encrypted clips'
            : 'Add a passphrase (optional)',
      _SetupStep.defaults => 'Set your defaults',
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Icon(icon, size: 36, color: GhostColors.actionText),
        ),
        const SizedBox(height: 16),
        Text(
          'Step ${_stepIndex + 1} of ${_steps.length}',
          style: GhostTypography.caption.copyWith(
            color: GhostColors.textSecondary,
          ),
        ),
        const SizedBox(height: 6),
        Text(title, style: Theme.of(context).textTheme.headlineSmall),
      ],
    );
  }

  Widget _buildAccountStep(BuildContext context) {
    if (_showingSignIn &&
        widget.notificationService != null &&
        widget.clipboardSyncService != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Sign in to link this computer with your existing GhostCopy account before setting up encryption.',
            style: GhostTypography.body.copyWith(
              color: GhostColors.textSecondary,
            ),
          ),
          const SizedBox(height: 12),
          Container(
            decoration: ShapeDecoration(
              color: GhostColors.surface,
              shape: Adaptive.surfaceShape(
                radius: 12,
                side: BorderSide(color: GhostColors.glassBorder),
              ),
            ),
            child: AuthPanel(
              authService: widget.authService,
              notificationService: widget.notificationService!,
              clipboardSyncService: widget.clipboardSyncService!,
              onClose: _advanceStep,
            ),
          ),
          const SizedBox(height: 12),
          TextButton(
            onPressed: () => setState(() => _showingSignIn = false),
            child: const Text('Back — start without an account'),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'No account is required to try GhostCopy. Start right away as a guest — if you create an account later, your clips and encryption passphrase stay with you.',
          style: GhostTypography.body.copyWith(
            color: GhostColors.textSecondary,
          ),
        ),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: _advanceStep,
          child: const Text('Start right away'),
        ),
        if (widget.notificationService != null &&
            widget.clipboardSyncService != null) ...[
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () => setState(() => _showingSignIn = true),
            child: const Text('Already use GhostCopy? Sign in'),
          ),
        ],
      ],
    );
  }

  Widget _buildEncryptionStep(BuildContext context) {
    if (_checkingEncryption) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 32),
        child: Center(child: CircularProgressIndicator()),
      );
    }

    if (_alreadyEncrypted) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: ShapeDecoration(
              color: GhostColors.surface,
              shape: Adaptive.surfaceShape(
                radius: 12,
                side: BorderSide(color: GhostColors.glassBorder),
              ),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.verified_user_outlined,
                  color: GhostColors.success,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'End-to-end encryption is already active on this device.',
                    style: GhostTypography.body.copyWith(
                      color: GhostColors.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          FilledButton(onPressed: _advanceStep, child: const Text('Continue')),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          _restoreMode
              ? 'This account already has encrypted clips. Enter your existing passphrase to unlock them on this device.'
              : 'Encrypt clips on your device before they reach the cloud. Works even without an account, and carries over automatically if you create an account later.',
          style: GhostTypography.body.copyWith(
            color: GhostColors.textSecondary,
          ),
        ),
        if (!_restoreMode) ...[
          const SizedBox(height: 12),
          Text(
            'Keep your passphrase safe — GhostCopy cannot recover encrypted clips if it is lost.',
            style: GhostTypography.caption.copyWith(
              color: GhostColors.warningText,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
        const SizedBox(height: 20),
        TextField(
          controller: _passphraseController,
          obscureText: _obscurePassphrase,
          enabled: !_savingEncryption,
          decoration: InputDecoration(
            labelText: 'Passphrase',
            hintText: 'At least $_minPassphraseLength characters',
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              icon: Icon(
                _obscurePassphrase ? Icons.visibility : Icons.visibility_off,
              ),
              tooltip: _obscurePassphrase
                  ? 'Show passphrase'
                  : 'Hide passphrase',
              onPressed: () =>
                  setState(() => _obscurePassphrase = !_obscurePassphrase),
            ),
          ),
          onSubmitted: (_) {
            if (_restoreMode) {
              if (!_savingEncryption) unawaited(_savePassphrase());
            } else {
              _confirmFocus.requestFocus();
            }
          },
        ),
        if (!_restoreMode) ...[
          const SizedBox(height: 12),
          TextField(
            controller: _confirmController,
            focusNode: _confirmFocus,
            obscureText: _obscureConfirm,
            enabled: !_savingEncryption,
            decoration: InputDecoration(
              labelText: 'Confirm passphrase',
              hintText: 'Re-enter passphrase',
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscureConfirm ? Icons.visibility : Icons.visibility_off,
                ),
                tooltip: _obscureConfirm
                    ? 'Show confirmation'
                    : 'Hide confirmation',
                onPressed: () =>
                    setState(() => _obscureConfirm = !_obscureConfirm),
              ),
            ),
            onSubmitted: (_) {
              if (!_savingEncryption) unawaited(_savePassphrase());
            },
          ),
        ],
        if (_encryptionError != null) ...[
          const SizedBox(height: 12),
          Text(
            _encryptionError!,
            style: GhostTypography.caption.copyWith(
              color: GhostColors.errorText,
            ),
          ),
        ],
        const SizedBox(height: 20),
        FilledButton(
          onPressed: _savingEncryption
              ? null
              : () => unawaited(_savePassphrase()),
          child: Text(
            _savingEncryption
                ? 'Saving…'
                : _restoreMode
                ? 'Unlock & continue'
                : 'Enable encryption',
          ),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: _savingEncryption ? null : _advanceStep,
          child: const Text('Skip for now'),
        ),
      ],
    );
  }

  Widget _buildDefaultsStep(BuildContext context) {
    if (_loadingDefaults) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 32),
        child: Center(child: CircularProgressIndicator()),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Everything works out of the box — adjust anything you like or change it later in Settings.',
          style: GhostTypography.body.copyWith(
            color: GhostColors.textSecondary,
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'Appearance',
          style: GhostTypography.caption.copyWith(
            color: GhostColors.textSecondary,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        SegmentedButton<AppThemeMode>(
          segments: const [
            ButtonSegment(value: AppThemeMode.system, label: Text('System')),
            ButtonSegment(value: AppThemeMode.light, label: Text('Light')),
            ButtonSegment(value: AppThemeMode.dark, label: Text('Dark')),
          ],
          selected: {_themeMode},
          onSelectionChanged: _savingDefaults
              ? null
              : (selected) {
                  final mode = selected.first;
                  setState(() => _themeMode = mode);
                  appAppearance.value = mode;
                },
        ),
        const SizedBox(height: 16),
        if (_desktop) ...[
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Launch at startup'),
            subtitle: const Text(
              'Start quietly in the system tray when you sign in.',
            ),
            value: _autoStart,
            onChanged: _savingDefaults
                ? null
                : (v) => setState(() => _autoStart = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Auto-send copied text'),
            subtitle: const Text(
              'Off by default — send manually unless you want automatic sync.',
            ),
            value: _autoSend,
            onChanged: _savingDefaults
                ? null
                : (v) => setState(() => _autoSend = v),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<AutoReceiveBehavior>(
            initialValue: _autoReceive,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'Incoming clips',
              border: OutlineInputBorder(),
            ),
            items: [
              for (final behavior in AutoReceiveBehavior.values)
                DropdownMenuItem(
                  value: behavior,
                  child: Text(behavior.label, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: _savingDefaults
                ? null
                : (v) {
                    if (v != null) setState(() => _autoReceive = v);
                  },
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: ShapeDecoration(
              color: GhostColors.surface,
              shape: Adaptive.surfaceShape(
                radius: 10,
                side: BorderSide(color: GhostColors.glassBorder),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.keyboard_outlined,
                  size: 20,
                  color: GhostColors.actionText,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Press $_shortcutDisplay anytime to open GhostCopy. Customize it in Settings.',
                    style: GhostTypography.caption.copyWith(
                      color: GhostColors.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ] else ...[
          if (_android)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Hide from screenshots & recents'),
              subtitle: const Text(
                'Keeps synced clips private in app switcher previews.',
              ),
              value: _screenshotProtection,
              onChanged: _savingDefaults
                  ? null
                  : (v) => setState(() => _screenshotProtection = v),
            ),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: ShapeDecoration(
              color: GhostColors.surface,
              shape: Adaptive.surfaceShape(
                radius: 10,
                side: BorderSide(color: GhostColors.glassBorder),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.ios_share_rounded,
                  size: 20,
                  color: GhostColors.actionText,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Tip: Share links, photos, or files directly to GhostCopy from any app using your Share menu.',
                    style: GhostTypography.caption.copyWith(
                      color: GhostColors.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (_defaultsError != null) ...[
          const SizedBox(height: 12),
          Text(
            _defaultsError!,
            style: GhostTypography.caption.copyWith(
              color: GhostColors.errorText,
            ),
          ),
        ],
        const SizedBox(height: 20),
        FilledButton(
          onPressed: _savingDefaults
              ? null
              : () => unawaited(_saveDefaultsAndFinish()),
          child: Text(_savingDefaults ? 'Finishing…' : 'Finish setup'),
        ),
      ],
    );
  }
}
