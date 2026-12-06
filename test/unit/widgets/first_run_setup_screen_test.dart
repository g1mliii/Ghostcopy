import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/models/clipboard_item.dart';
import 'package:ghostcopy/models/exceptions.dart';
import 'package:ghostcopy/repositories/clipboard_repository.dart';
import 'package:ghostcopy/services/account_prompt_store.dart';
import 'package:ghostcopy/services/auth_service.dart';
import 'package:ghostcopy/services/auto_start_service.dart';
import 'package:ghostcopy/services/clipboard_sync_service.dart';
import 'package:ghostcopy/services/encryption_service.dart';
import 'package:ghostcopy/services/notification_service.dart';
import 'package:ghostcopy/services/settings_service.dart';
import 'package:ghostcopy/ui/screens/first_run_setup_screen.dart';
import 'package:ghostcopy/ui/theme/app_theme.dart';
import 'package:ghostcopy/ui/theme/appearance.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockAuthService extends Mock implements IAuthService {}

class _MockEncryptionService extends Mock implements IEncryptionService {}

class _MockSettingsService extends Mock implements ISettingsService {}

class _MockAutoStartService extends Mock implements IAutoStartService {}

class _MockClipboardRepository extends Mock implements IClipboardRepository {}

class _MockClipboardSyncService extends Mock implements IClipboardSyncService {}

class _MockNotificationService extends Mock implements INotificationService {}

ClipboardItem _clip({required bool isEncrypted}) => ClipboardItem(
  id: '1',
  userId: 'user-1',
  content: isEncrypted ? 'iv:cipher' : 'hello',
  deviceType: 'windows',
  createdAt: DateTime(2026),
  isEncrypted: isEncrypted,
);

void main() {
  late _MockAuthService auth;
  late _MockEncryptionService encryption;
  late _MockSettingsService settings;
  late _MockAutoStartService autoStart;
  late _MockClipboardRepository repo;
  late _MockClipboardSyncService sync;
  late _MockNotificationService notifications;

  setUpAll(() {
    registerFallbackValue(AppThemeMode.system);
    registerFallbackValue(AutoReceiveBehavior.smart);
  });

  setUp(() {
    appAppearance.value = AppThemeMode.system;
    auth = _MockAuthService();
    encryption = _MockEncryptionService();
    settings = _MockSettingsService();
    autoStart = _MockAutoStartService();
    repo = _MockClipboardRepository();
    sync = _MockClipboardSyncService();
    notifications = _MockNotificationService();

    when(() => auth.isAnonymous).thenReturn(true);
    when(() => auth.currentUserId).thenReturn('guest-1');

    when(() => encryption.initialize(any())).thenAnswer((_) async {});
    when(() => encryption.isEnabled()).thenAnswer((_) async => false);
    when(() => encryption.hasPassphrase(any())).thenAnswer((_) async => false);
    when(() => encryption.setPassphrase(any())).thenAnswer((_) async => true);

    when(
      () => repo.getHistory(limit: any(named: 'limit')),
    ).thenAnswer((_) async => const []);

    when(
      () => settings.getThemeMode(),
    ).thenAnswer((_) async => AppThemeMode.system);
    when(() => settings.setThemeMode(any())).thenAnswer((_) async {});
    when(
      () => settings.getAutoReceiveBehavior(),
    ).thenAnswer((_) async => AutoReceiveBehavior.smart);
    when(() => settings.setAutoReceiveBehavior(any())).thenAnswer((_) async {});
    when(() => settings.getAutoSendEnabled()).thenAnswer((_) async => false);
    when(
      () => settings.setAutoSendEnabled(enabled: any(named: 'enabled')),
    ).thenAnswer((_) async {});
    when(() => settings.getAutoStartEnabled()).thenAnswer((_) async => false);
    when(
      () => settings.setAutoStartEnabled(enabled: any(named: 'enabled')),
    ).thenAnswer((_) async {});
    when(
      () => settings.getScreenshotProtection(),
    ).thenAnswer((_) async => true);
    when(
      () => settings.setScreenshotProtection(enabled: any(named: 'enabled')),
    ).thenAnswer((_) async {});

    when(() => autoStart.enable()).thenAnswer((_) async {});
    when(() => autoStart.disable()).thenAnswer((_) async {});
  });

  tearDown(() {
    appAppearance.value = AppThemeMode.system;
  });

  Future<void> pumpSetup(
    WidgetTester tester, {
    required VoidCallback onComplete,
    bool isDesktop = true,
    bool isAndroid = false,
    bool? includeAccountStep,
  }) async {
    await tester.pumpWidget(
      AppearanceBuilder(
        builder: (_) => MaterialApp(
          theme: AppTheme.platformTheme,
          home: FirstRunSetupScreen(
            authService: auth,
            encryptionService: encryption,
            settingsService: settings,
            autoStartService: isDesktop ? autoStart : null,
            clipboardRepository: repo,
            clipboardSyncService: isDesktop ? sync : null,
            notificationService: isDesktop ? notifications : null,
            isDesktop: isDesktop,
            isAndroid: isAndroid,
            includeAccountStep: includeAccountStep,
            hotkeyLabel: 'Ctrl+Shift+S',
            onComplete: onComplete,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('shouldShowFirstRunSetup', () {
    test('returns true only for fresh adult interactive launches', () {
      expect(
        shouldShowFirstRunSetup(
          completed: false,
          parentManaged: false,
          launchedAtStartup: false,
          hasSent: false,
        ),
        isTrue,
      );
      expect(
        shouldShowFirstRunSetup(
          completed: true,
          parentManaged: false,
          launchedAtStartup: false,
          hasSent: false,
        ),
        isFalse,
      );
      expect(
        shouldShowFirstRunSetup(
          completed: false,
          parentManaged: true,
          launchedAtStartup: false,
          hasSent: false,
        ),
        isFalse,
      );
      expect(
        shouldShowFirstRunSetup(
          completed: false,
          parentManaged: false,
          launchedAtStartup: true,
          hasSent: false,
        ),
        isFalse,
      );
      expect(
        shouldShowFirstRunSetup(
          completed: false,
          parentManaged: false,
          launchedAtStartup: false,
          hasSent: true,
        ),
        isFalse,
      );
    });

    test('AccountPromptStore persists completion flag', () async {
      SharedPreferences.setMockInitialValues({});
      final store = AccountPromptStore(await SharedPreferences.getInstance());
      expect(store.isFirstRunSetupCompleted, isFalse);
      await store.markFirstRunSetupCompleted();
      expect(store.isFirstRunSetupCompleted, isTrue);
    });
  });

  testWidgets(
    'desktop guest flow has no sign-up wall, sets passphrase, and saves defaults',
    (tester) async {
      var completed = 0;
      await pumpSetup(tester, onComplete: () => completed++);

      // Step 1: Quick Start (no forced sign-up)
      expect(find.text('Start syncing in seconds'), findsOneWidget);
      expect(find.text('Start right away'), findsOneWidget);
      expect(find.text('Already use GhostCopy? Sign in'), findsOneWidget);

      await tester.tap(find.text('Start right away'));
      await tester.pumpAndSettle();

      // Step 2: Optional encryption on guest userId
      expect(find.text('Add a passphrase (optional)'), findsOneWidget);
      await tester.enterText(find.byType(TextField).at(0), 'my-secret-pass');
      await tester.enterText(find.byType(TextField).at(1), 'my-secret-pass');
      await tester.tap(find.text('Enable encryption'));
      await tester.pumpAndSettle();

      verify(() => encryption.initialize('guest-1')).called(greaterThan(0));
      verify(() => encryption.setPassphrase('my-secret-pass')).called(1);

      // Step 3: Desktop defaults
      expect(find.text('Set your defaults'), findsOneWidget);
      expect(find.textContaining('Ctrl+Shift+S'), findsOneWidget);
      await tester.tap(find.text('Launch at startup'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Finish setup'));
      await tester.tap(find.text('Finish setup'));
      await tester.pumpAndSettle();

      verify(() => settings.setAutoStartEnabled(enabled: true)).called(1);
      verify(() => autoStart.enable()).called(1);
      verify(() => settings.setAutoSendEnabled(enabled: false)).called(1);
      expect(completed, 1);
    },
  );

  testWidgets(
    'returning account with encrypted clips enters Restore mode automatically',
    (tester) async {
      when(() => auth.isAnonymous).thenReturn(false);
      when(() => auth.currentUserId).thenReturn('existing-user');
      when(
        () => repo.getHistory(limit: any(named: 'limit')),
      ).thenAnswer((_) async => [_clip(isEncrypted: true)]);

      var completed = 0;
      await pumpSetup(
        tester,
        onComplete: () => completed++,
        isDesktop: false,
        isAndroid: true,
        includeAccountStep: false,
      );

      // Starts directly at Encryption in Restore mode (single field)
      expect(find.text('Unlock your encrypted clips'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('Unlock & continue'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'existing-passphrase');
      await tester.tap(find.text('Unlock & continue'));
      await tester.pumpAndSettle();

      verify(() => encryption.setPassphrase('existing-passphrase')).called(1);

      // Mobile Android defaults step shows screenshot protection toggle
      expect(find.text('Hide from screenshots & recents'), findsOneWidget);
      await tester.tap(find.text('Finish setup'));
      await tester.pumpAndSettle();

      verify(() => settings.setScreenshotProtection(enabled: true)).called(1);
      expect(completed, 1);
    },
  );

  testWidgets('encryption validation errors and skip path work cleanly', (
    tester,
  ) async {
    var completed = 0;
    await pumpSetup(
      tester,
      onComplete: () => completed++,
      isDesktop: false,
      includeAccountStep: false,
    );

    // Too short
    await tester.enterText(find.byType(TextField).at(0), 'short');
    await tester.enterText(find.byType(TextField).at(1), 'short');
    await tester.tap(find.text('Enable encryption'));
    await tester.pumpAndSettle();
    expect(
      find.text('Passphrase must be at least 8 characters.'),
      findsOneWidget,
    );

    // Mismatch
    await tester.enterText(find.byType(TextField).at(0), 'longpass1');
    await tester.enterText(find.byType(TextField).at(1), 'longpass2');
    await tester.tap(find.text('Enable encryption'));
    await tester.pumpAndSettle();
    expect(find.text('Passphrases do not match.'), findsOneWidget);

    // Storage failure shows friendly error
    when(
      () => encryption.setPassphrase(any()),
    ).thenThrow(PassphraseStorageException('keychain locked'));
    await tester.enterText(find.byType(TextField).at(1), 'longpass1');
    await tester.tap(find.text('Enable encryption'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('could not store the passphrase'),
      findsOneWidget,
    );

    // Skipping advances cleanly to defaults
    await tester.ensureVisible(find.text('Skip for now'));
    await tester.tap(find.text('Skip for now'));
    await tester.pumpAndSettle();
    expect(find.text('Set your defaults'), findsOneWidget);
    await tester.tap(find.text('Finish setup'));
    await tester.pumpAndSettle();
    expect(completed, 1);
  });

  testWidgets('already-encrypted device skips passphrase form cleanly', (
    tester,
  ) async {
    when(() => encryption.isEnabled()).thenAnswer((_) async => true);

    var completed = 0;
    await pumpSetup(
      tester,
      onComplete: () => completed++,
      isDesktop: false,
      includeAccountStep: false,
    );

    expect(find.text('Encryption is active'), findsOneWidget);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Set your defaults'), findsOneWidget);
    await tester.tap(find.text('Finish setup'));
    await tester.pumpAndSettle();
    expect(completed, 1);
  });
}
