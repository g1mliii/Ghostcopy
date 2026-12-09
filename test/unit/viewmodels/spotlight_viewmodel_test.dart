import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostcopy/models/clipboard_item.dart';
import 'package:ghostcopy/models/exceptions.dart';
import 'package:ghostcopy/models/spotlight_pin.dart';
import 'package:ghostcopy/repositories/clipboard_repository.dart';
import 'package:ghostcopy/services/account_prompt_store.dart';
import 'package:ghostcopy/services/auth_service.dart';
import 'package:ghostcopy/services/clipboard_service.dart';
import 'package:ghostcopy/services/clipboard_sync_service.dart';
import 'package:ghostcopy/services/encryption_service.dart';
import 'package:ghostcopy/services/notification_service.dart';
import 'package:ghostcopy/services/settings_service.dart';
import 'package:ghostcopy/services/transformer_service.dart';
import 'package:ghostcopy/services/window_service.dart';
import 'package:ghostcopy/ui/viewmodels/spotlight_viewmodel.dart';
import 'package:ghostcopy/utils/network_errors.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _MockAuthService extends Mock implements IAuthService {}

User _user({required bool anonymous}) => User(
  id: 'guest',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-01-01T00:00:00Z',
  isAnonymous: anonymous,
);

class _MockClipboardRepository extends Mock implements IClipboardRepository {}

class _MockTransformerService extends Mock implements ITransformerService {}

class _MockClipboardService extends Mock implements IClipboardService {}

class _MockSettingsService extends Mock implements ISettingsService {}

class _MockWindowService extends Mock implements IWindowService {}

class _TestClipboardSyncService implements IClipboardSyncService {
  @override
  Future<void> sendCurrentClipboard() async {}

  @override
  void ensureRealtimeConnected() {}

  @override
  bool get isMonitoring => false;

  @override
  void Function()? onClipboardReceived;

  @override
  void Function(ClipboardItem item)? onClipboardSent;

  @override
  void Function()? onPollFoundClip;

  @override
  void checkForNewClips() {}

  String? lastManualSendContent;

  @override
  Future<void> initialize() async {}

  @override
  void notifyManualSend(String content, {ClipboardContent? clipboardContent}) {
    lastManualSendContent = content;
  }

  @override
  void pauseRealtime() {}

  @override
  void reinitializeForUser() {}

  @override
  void resumeRealtime() {}

  @override
  void startClipboardMonitoring() {}

  @override
  void startPolling({Duration interval = const Duration(minutes: 5)}) {}

  @override
  void stopClipboardMonitoring() {}

  @override
  void stopPolling() {}

  int modificationTimeUpdates = 0;

  @override
  void updateClipboardModificationTime() => modificationTimeUpdates++;

  @override
  Future<void> refreshClipboardActivityWatch() async {}

  @override
  void stopClipboardActivityWatch() {}

  @override
  void dispose() {}
}

class _MockEncryptionService extends Mock implements IEncryptionService {}

class _TestNotificationService implements INotificationService {
  final List<(String message, NotificationType type)> toasts =
      <(String, NotificationType)>[];

  /// Notifications sent directly to the OS.
  final List<(String message, NotificationType type)> systemNotifications =
      <(String, NotificationType)>[];

  @override
  Future<void> showSystemNotification({
    required String message,
    NotificationType type = NotificationType.info,
  }) async => systemNotifications.add((message, type));

  @override
  void dispose() {}

  @override
  void initialize(GlobalKey<NavigatorState> navigatorKey) {}

  @override
  void showClickableToast({
    required String message,
    required String actionLabel,
    required VoidCallback onAction,
    Duration duration = const Duration(seconds: 3),
  }) {}

  @override
  void showClipboardNotification({
    required String content,
    required String deviceType,
  }) {}

  @override
  void showToast({
    required String message,
    NotificationType type = NotificationType.info,
    Duration duration = const Duration(seconds: 2),
  }) {
    toasts.add((message, type));
  }
}

void main() {
  setUpAll(() {
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(ContentType.text);
    registerFallbackValue(RichTextFormat.html);
    registerFallbackValue(SpotlightPin.off);
    registerFallbackValue(
      ClipboardItem(
        id: 'fallback',
        userId: 'fallback-user',
        content: 'fallback',
        deviceType: 'windows',
        createdAt: DateTime(2026),
      ),
    );
  });

  late _MockAuthService authService;
  late _MockClipboardRepository clipboardRepository;
  late _MockTransformerService transformerService;
  late _TestClipboardSyncService clipboardSyncService;
  late _TestNotificationService notificationService;
  late SpotlightViewModel viewModel;

  setUp(() {
    authService = _MockAuthService();
    clipboardRepository = _MockClipboardRepository();
    transformerService = _MockTransformerService();
    clipboardSyncService = _TestClipboardSyncService();
    notificationService = _TestNotificationService();

    when(() => authService.currentUserId).thenReturn(null);
    when(
      () => authService.authStateChanges,
    ).thenAnswer((_) => const Stream<AuthState>.empty());

    when(() => transformerService.detectContentType(any())).thenAnswer(
      (_) async =>
          const ContentDetectionResult(type: TransformerContentType.plainText),
    );

    viewModel = SpotlightViewModel(
      authService: authService,
      clipboardRepository: clipboardRepository,
      clipboardSyncService: clipboardSyncService,
      transformerService: transformerService,
      notificationService: notificationService,
    );
  });

  tearDown(() {
    viewModel.dispose();
  });

  group('history copy confirmation', () {
    late _MockClipboardService clipboard;
    late SpotlightViewModel copying;

    setUp(() {
      clipboard = _MockClipboardService();
      when(() => clipboard.writeText(any())).thenAnswer((_) async {});
      copying = SpotlightViewModel(
        authService: authService,
        clipboardRepository: clipboardRepository,
        clipboardSyncService: clipboardSyncService,
        transformerService: transformerService,
        notificationService: notificationService,
        clipboardService: clipboard,
      );
      addTearDown(copying.dispose);
    });

    test('a pinned window confirms the copy with a toast', () async {
      await copying.setPin(SpotlightPin.open);
      await copying.handleHistoryItemCopy(
        _clipboardItem(id: '1', content: 'hello'),
      );

      expect(notificationService.toasts, [
        ('Copied to clipboard', NotificationType.success),
      ]);
      expect(notificationService.systemNotifications, isEmpty);
    });

    test('a window hidden by the copy raises no notification', () async {
      // With no window the toast would be a system notification, for a copy
      // the user made by clicking a moment ago.
      await copying.handleHistoryItemCopy(
        _clipboardItem(id: '1', content: 'hello'),
      );

      verify(() => clipboard.writeText('hello')).called(1);
      expect(notificationService.toasts, isEmpty);
      expect(notificationService.systemNotifications, isEmpty);
      expect(clipboardSyncService.modificationTimeUpdates, 1);
    });

    test('a copy exception is reported without its details', () async {
      when(() => clipboard.writeText(any())).thenThrow(
        const FileSystemException('Access denied', r'C:\Temp\private.txt'),
      );

      await copying.handleHistoryItemCopy(
        _clipboardItem(id: '1', content: 'hello'),
      );

      expect(notificationService.toasts, isEmpty);
      expect(notificationService.systemNotifications, [
        ('Failed to copy to clipboard', NotificationType.error),
      ]);
      expect(clipboardSyncService.modificationTimeUpdates, 0);
      // Reported once: not also left under the composer for the next opening.
      expect(copying.errorMessage, isNull);
    });

    test('a pinned window shows a failure in place', () async {
      await copying.setPin(SpotlightPin.open);
      when(
        () => clipboard.writeText(any()),
      ).thenThrow(Exception('clipboard busy'));

      await copying.handleHistoryItemCopy(
        _clipboardItem(id: '1', content: 'hello'),
      );

      expect(copying.errorMessage, 'Failed to copy to clipboard');
      expect(notificationService.systemNotifications, isEmpty);
    });

    test('a failed media download is not counted as a copy', () async {
      // downloadFile answers null for a missing path, a failed download or a
      // failed decrypt. Nothing reaches the clipboard, so smart receive must
      // not start guarding it.
      when(
        () => clipboardRepository.downloadFile(any()),
      ).thenAnswer((_) async => null);
      when(
        () => clipboardRepository.lastDownloadWasOffline(any()),
      ).thenReturn(false);

      await copying.handleHistoryItemCopy(
        ClipboardItem(
          id: 'img',
          userId: 'user-123',
          content: '',
          deviceType: 'ios',
          createdAt: DateTime(2026),
          contentType: ContentType.imagePng,
          storagePath: 'user-123/img',
        ),
      );

      expect(clipboardSyncService.modificationTimeUpdates, 0);
      expect(notificationService.toasts, isEmpty);
      expect(notificationService.systemNotifications, [
        (
          'Could not copy - the file could not be downloaded',
          NotificationType.error,
        ),
      ]);
      verifyNever(() => clipboard.writeImage(any()));
    });

    test('copying a file that never downloaded, offline, says so', () async {
      // Offline history shows the clip; its file lives in storage.
      when(
        () => clipboardRepository.downloadFile(any()),
      ).thenAnswer((_) async => null);
      when(
        () => clipboardRepository.lastDownloadWasOffline(any()),
      ).thenReturn(true);

      await copying.handleHistoryItemCopy(
        ClipboardItem(
          id: 'img',
          userId: 'user-123',
          content: '',
          deviceType: 'ios',
          createdAt: DateTime(2026),
          contentType: ContentType.imagePng,
          storagePath: 'user-123/img',
        ),
      );

      expect(
        notificationService.systemNotifications.single.$1,
        offlineFileMessage,
      );
    });
  });

  testWidgets('plain typing pauses do not repeatedly rebuild the window', (
    tester,
  ) async {
    var notifications = 0;
    viewModel.addListener(() => notifications++);
    for (var i = 0; i < 20; i++) {
      viewModel.updateContent('ordinary text $i');
      await tester.pump(const Duration(milliseconds: 301));
    }
    expect(notifications, 1);
    expect(viewModel.content, 'ordinary text 19');
    viewModel.updateContent('');
    await tester.pump(const Duration(milliseconds: 301));
    expect(notifications, 2);
    expect(viewModel.detectedContentType, isNull);
  });

  testWidgets('outdated detection cannot overwrite newer input', (
    tester,
  ) async {
    final pending = Completer<ContentDetectionResult>();
    when(
      () => transformerService.detectContentType('old'),
    ).thenAnswer((_) => pending.future);
    viewModel.updateContent('old');
    await tester.pump(const Duration(milliseconds: 301));
    viewModel.updateContent('new');
    await tester.pump(const Duration(milliseconds: 301));
    pending.complete(
      const ContentDetectionResult(type: TransformerContentType.json),
    );
    await tester.pump();
    expect(
      viewModel.detectedContentType?.type,
      TransformerContentType.plainText,
    );
  });

  testWidgets('continuous typing runs detection once after the final key', (
    tester,
  ) async {
    var notifications = 0;
    viewModel.addListener(() => notifications++);
    for (var i = 1; i <= 100; i++) {
      viewModel.updateContent('a' * i);
      await tester.pump(const Duration(milliseconds: 100));
    }
    verifyNever(() => transformerService.detectContentType(any()));
    expect(notifications, 0);

    await tester.pump(const Duration(milliseconds: 201));
    verify(() => transformerService.detectContentType('a' * 100)).called(1);
    expect(notifications, 1);

    // Once settled, no recurring detection, transform or window rebuild work.
    await tester.pump(const Duration(seconds: 30));
    verifyNoMoreInteractions(transformerService);
    expect(notifications, 1);
  });

  testWidgets('selection-only changes do not restart content detection', (
    tester,
  ) async {
    viewModel.updateContent('ordinary text');
    await tester.pump(const Duration(milliseconds: 200));
    // The controller listener also runs for caret/selection changes, but the
    // text is unchanged. Detection should retain its original deadline.
    viewModel.updateContent('ordinary text');
    await tester.pump(const Duration(milliseconds: 101));
    verify(
      () => transformerService.detectContentType('ordinary text'),
    ).called(1);
    await tester.pump(const Duration(seconds: 1));
    verifyNoMoreInteractions(transformerService);
  });

  testWidgets('rich previews still refresh while their type stays the same', (
    tester,
  ) async {
    var notifications = 0;
    viewModel.addListener(() => notifications++);
    when(() => transformerService.detectContentType(any())).thenAnswer(
      (invocation) async => ContentDetectionResult(
        type: TransformerContentType.hexColor,
        metadata: {'color': invocation.positionalArguments.first as String},
      ),
    );
    for (final color in ['#fff', '#000']) {
      viewModel.updateContent(color);
      await tester.pump(const Duration(milliseconds: 301));
    }
    expect(notifications, 2);
    expect(viewModel.detectedContentType?.metadata?['color'], '#000');
  });

  test('initialize loads history and attaches realtime callback', () async {
    final history = <ClipboardItem>[_clipboardItem(id: '1', content: 'hello')];

    when(
      () => clipboardRepository.getHistory(),
    ).thenAnswer((_) async => history);

    await viewModel.initialize();

    expect(viewModel.historyItems, history);
    expect(clipboardSyncService.onClipboardReceived, isNotNull);
    verify(() => clipboardRepository.getHistory()).called(1);
  });

  test('reloads history when the desktop auth account changes', () async {
    final authEvents = StreamController<AuthState>();
    addTearDown(authEvents.close);
    when(() => authService.currentUserId).thenReturn('old-user');
    when(
      () => authService.authStateChanges,
    ).thenAnswer((_) => authEvents.stream);
    when(
      () => clipboardRepository.getHistory(),
    ).thenAnswer((_) async => <ClipboardItem>[]);

    await viewModel.initialize();
    authEvents.add(const AuthState(AuthChangeEvent.signedOut, null));
    await Future<void>.delayed(Duration.zero);

    verify(() => clipboardRepository.getHistory()).called(2);
  });

  // A guest upgrade confirmed in a browser keeps its user id, so the account
  // check above skipped it and the screen kept offering Sign Up.
  test('a confirmed upgrade redraws without reloading history', () async {
    final authEvents = StreamController<AuthState>();
    addTearDown(authEvents.close);
    when(() => authService.currentUserId).thenReturn('guest');
    when(() => authService.currentUser).thenReturn(_user(anonymous: true));
    when(
      () => authService.authStateChanges,
    ).thenAnswer((_) => authEvents.stream);
    when(
      () => clipboardRepository.getHistory(),
    ).thenAnswer((_) async => <ClipboardItem>[]);
    await viewModel.initialize();
    var notified = 0;
    viewModel.addListener(() => notified++);

    authEvents.add(
      AuthState(
        AuthChangeEvent.tokenRefreshed,
        Session(
          accessToken: 'token',
          tokenType: 'bearer',
          user: _user(anonymous: false),
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(notified, 1);
    verify(() => clipboardRepository.getHistory()).called(1);
  });

  test('window focus checks for an upgrade confirmed elsewhere', () async {
    when(
      () => authService.refreshIfAwaitingConfirmation(),
    ).thenAnswer((_) async {});

    await viewModel.onWindowFocused();

    verify(() => authService.refreshIfAwaitingConfirmation()).called(1);
  });

  test('handleSend sends text and clears state on success', () async {
    when(() => authService.currentUserId).thenReturn('user-123');
    when(() => clipboardRepository.insert(any())).thenAnswer(
      (_) async => _clipboardItem(id: '123', content: 'hello world'),
    );

    viewModel.updateContent('hello world');
    await viewModel.handleSend();

    final inserted =
        verify(() => clipboardRepository.insert(captureAny())).captured.single
            as ClipboardItem;

    expect(inserted.userId, 'user-123');
    expect(inserted.content, 'hello world');
    expect(inserted.targetDeviceTypes, isNull);
    expect(clipboardSyncService.lastManualSendContent, 'hello world');
    expect(viewModel.content, isEmpty);
    expect(notificationService.toasts.last.$1, contains('Sent to all devices'));
    expect(notificationService.toasts.last.$2, NotificationType.success);
  });

  test('send confirmation names the destination used by the upload', () async {
    when(() => authService.currentUserId).thenReturn('user-123');
    final upload = Completer<ClipboardItem>();
    when(
      () => clipboardRepository.insert(any()),
    ).thenAnswer((_) => upload.future);

    viewModel
      ..togglePlatform('macos')
      ..updateContent('hello');
    final sending = viewModel.handleSend();
    viewModel
      ..togglePlatform('macos')
      ..togglePlatform('ios');
    upload.complete(_clipboardItem(id: '123', content: 'hello'));
    await sending;

    final item =
        verify(() => clipboardRepository.insert(captureAny())).captured.single
            as ClipboardItem;
    expect(item.targetDeviceTypes, ['macos']);
    expect(notificationService.toasts.last.$1, 'Sent to macOS');
  });

  test('an offline send says there is no internet connection', () async {
    when(() => authService.currentUserId).thenReturn('user-123');
    when(
      () => clipboardRepository.insert(any()),
    ).thenThrow(NetworkException(noInternetMessage));

    viewModel.updateContent('hello');
    await viewModel.handleSend();

    expect(viewModel.errorMessage, noInternetMessage);
    expect(viewModel.isSending, isFalse);
  });

  test('handleSend sets an error when user is not authenticated', () async {
    when(() => authService.currentUserId).thenReturn(null);

    viewModel.updateContent('unauthorized send');
    await viewModel.handleSend();

    verifyNever(() => clipboardRepository.insert(any()));
    expect(viewModel.errorMessage, contains('Failed to send'));
    expect(viewModel.isSending, isFalse);
  });

  test('handleSend forwards the selected target devices for HTML', () async {
    // insertRichText took no targetDeviceTypes at all, so picking "Android
    // only" and pasting HTML broadcast the clip to every device - silently
    // ignoring the selection the user had just made in the UI.
    when(() => authService.currentUserId).thenReturn('user-123');
    when(
      () => clipboardRepository.insertRichText(
        userId: any(named: 'userId'),
        deviceType: any(named: 'deviceType'),
        deviceName: any(named: 'deviceName'),
        content: any(named: 'content'),
        format: any(named: 'format'),
        targetDeviceTypes: any(named: 'targetDeviceTypes'),
      ),
    ).thenAnswer(
      (_) async => _clipboardItem(id: 'html-1', content: '<p>x</p>'),
    );

    viewModel
      ..updateContent('')
      ..updateClipboardContent(ClipboardContent.html('<p>x</p>'))
      ..togglePlatform('android');

    await viewModel.handleSend();

    verify(
      () => clipboardRepository.insertRichText(
        userId: 'user-123',
        deviceType: any(named: 'deviceType'),
        deviceName: any(named: 'deviceName'),
        content: '<p>x</p>',
        format: RichTextFormat.html,
        targetDeviceTypes: ['android'],
      ),
    ).called(1);
  });

  test('handleSend broadcasts HTML when no target is selected', () async {
    when(() => authService.currentUserId).thenReturn('user-123');
    when(
      () => clipboardRepository.insertRichText(
        userId: any(named: 'userId'),
        deviceType: any(named: 'deviceType'),
        deviceName: any(named: 'deviceName'),
        content: any(named: 'content'),
        format: any(named: 'format'),
        targetDeviceTypes: any(named: 'targetDeviceTypes'),
      ),
    ).thenAnswer(
      (_) async => _clipboardItem(id: 'html-2', content: '<p>y</p>'),
    );

    viewModel
      ..updateContent('')
      ..updateClipboardContent(ClipboardContent.html('<p>y</p>'));

    await viewModel.handleSend();

    // null, not an empty list: null is what the schema reads as "all devices".
    verify(
      () => clipboardRepository.insertRichText(
        userId: 'user-123',
        deviceType: any(named: 'deviceType'),
        deviceName: any(named: 'deviceName'),
        content: '<p>y</p>',
        format: RichTextFormat.html,
        // Stated explicitly even though it is the default: asserting that null
        // reaches the repository IS the point of this test.
        // ignore: avoid_redundant_argument_values
        targetDeviceTypes: null,
      ),
    ).called(1);
  });

  test(
    'handleSend sends image payload when text is empty and clears state on success',
    () async {
      when(() => authService.currentUserId).thenReturn('user-123');
      when(
        () => clipboardRepository.insertImage(
          userId: any(named: 'userId'),
          deviceType: any(named: 'deviceType'),
          deviceName: any(named: 'deviceName'),
          imageBytes: any(named: 'imageBytes'),
          mimeType: any(named: 'mimeType'),
          contentType: any(named: 'contentType'),
          targetDeviceTypes: any(named: 'targetDeviceTypes'),
        ),
      ).thenAnswer((_) async => _clipboardItem(id: 'img-1', content: ''));

      final imageBytes = Uint8List.fromList(<int>[1, 2, 3, 4, 5]);
      viewModel
        ..updateContent('')
        ..updateClipboardContent(
          ClipboardContent.image(imageBytes, 'image/png'),
        );

      await viewModel.handleSend();

      verify(
        () => clipboardRepository.insertImage(
          userId: 'user-123',
          deviceType: any(named: 'deviceType'),
          deviceName: any(named: 'deviceName'),
          imageBytes: imageBytes,
          mimeType: 'image/png',
          contentType: ContentType.imagePng,
        ),
      ).called(1);

      expect(clipboardSyncService.lastManualSendContent, isEmpty);
      expect(viewModel.content, isEmpty);
      expect(viewModel.clipboardContent, isNull);
      expect(viewModel.isSending, isFalse);
      expect(
        notificationService.toasts.last.$1,
        contains('Sent to all devices'),
      );
      expect(notificationService.toasts.last.$2, NotificationType.success);
    },
  );

  group('encryption offer', () {
    const userId = 'user-123';
    late DateTime now;
    late AccountPromptStore store;
    late bool gameMode;
    late _MockEncryptionService encryption;
    late ValueNotifier<int> keyRevision;
    late SpotlightViewModel offering;

    Future<void> build({
      bool sent = true,
      bool anonymous = false,
      bool enabled = false,
      bool storedPassphrase = false,
    }) async {
      SharedPreferences.setMockInitialValues({
        if (sent) 'account_offer_has_sent': true,
      });
      now = DateTime(2026, 11, 10);
      store = AccountPromptStore(
        await SharedPreferences.getInstance(),
        clock: () => now,
      );
      gameMode = false;
      encryption = _MockEncryptionService();
      keyRevision = ValueNotifier(0);
      addTearDown(keyRevision.dispose);
      when(() => encryption.keyRevision).thenReturn(keyRevision);
      when(() => encryption.isEnabled()).thenAnswer((_) async => enabled);
      when(
        () => encryption.hasPassphrase(userId),
      ).thenAnswer((_) async => storedPassphrase);
      when(() => authService.currentUserId).thenReturn(userId);
      when(() => authService.isAnonymous).thenReturn(anonymous);
      when(
        () => authService.refreshIfAwaitingConfirmation(),
      ).thenAnswer((_) async {});
      offering = SpotlightViewModel(
        authService: authService,
        clipboardRepository: clipboardRepository,
        clipboardSyncService: clipboardSyncService,
        transformerService: transformerService,
        notificationService: notificationService,
        accountPromptStore: store,
        encryptionService: encryption,
        isGameModeActive: () => gameMode,
      );
      addTearDown(offering.dispose);
    }

    test('shows on opening when encryption is off', () async {
      await build();

      await offering.onWindowFocused();

      expect(offering.showEncryptionOffer, isTrue);
    });

    test('never shows when encryption is already on', () async {
      await build(enabled: true);
      await offering.onWindowFocused();
      expect(offering.showEncryptionOffer, isFalse);
    });

    test('a stored passphrase not yet derived counts as on', () async {
      // At startup the key can still be on its way.
      await build(storedPassphrase: true);
      await offering.onWindowFocused();
      expect(offering.showEncryptionOffer, isFalse);
    });

    test('waits for the first send', () async {
      await build(sent: false);
      await offering.onWindowFocused();
      expect(offering.showEncryptionOffer, isFalse);
    });

    test('stays quiet during Game Mode', () async {
      await build();
      gameMode = true;
      await offering.onWindowFocused();
      expect(offering.showEncryptionOffer, isFalse);
    });

    test(
      'Game Mode starting during the check leaves the offer available',
      () async {
        await build();
        when(() => encryption.hasPassphrase(userId)).thenAnswer((_) async {
          gameMode = true;
          return false;
        });

        await offering.onWindowFocused();
        expect(offering.showEncryptionOffer, isFalse);

        gameMode = false;
        when(
          () => encryption.hasPassphrase(userId),
        ).thenAnswer((_) async => false);
        await offering.offerEncryptionIfDue();
        expect(offering.showEncryptionOffer, isTrue);
      },
    );

    test(
      'discards the passphrase check after the active account changes',
      () async {
        await build();
        when(() => encryption.hasPassphrase(userId)).thenAnswer((_) async {
          when(() => authService.currentUserId).thenReturn('another-user');
          return false;
        });

        await offering.onWindowFocused();

        expect(offering.showEncryptionOffer, isFalse);
      },
    );

    test('a guest is asked for an account, not for both', () async {
      await build(anonymous: true);

      await offering.onWindowFocused();

      expect(offering.showAccountOffer, isTrue);
      expect(offering.showEncryptionOffer, isFalse);

      // Nor on the next opening of the same run.
      offering
        ..dismissAccountOffer()
        ..onSpotlightHidden();
      await offering.onWindowFocused();
      expect(offering.showEncryptionOffer, isFalse);
    });

    test('a guest who snoozed the account card is not asked either', () async {
      await build(anonymous: true);
      await store.snoozeOffer();

      await offering.onWindowFocused();

      expect(offering.showAccountOffer, isFalse);
      expect(offering.showEncryptionOffer, isFalse);
    });

    test('following the card to Settings does not snooze it', () async {
      await build();
      await offering.onWindowFocused();

      offering.hideEncryptionOffer();
      await Future<void>.delayed(Duration.zero);

      expect(offering.showEncryptionOffer, isFalse);
      expect(store.isEncryptionOfferSnoozed, isFalse);
    });

    test('"Not now" keeps it away for thirty days', () async {
      await build();
      await offering.onWindowFocused();
      offering.dismissEncryptionOffer();
      expect(offering.showEncryptionOffer, isFalse);
      await Future<void>.delayed(Duration.zero);

      now = now.add(const Duration(days: 29));
      expect(store.isEncryptionOfferSnoozed, isTrue);
      now = now.add(const Duration(days: 2));
      expect(store.isEncryptionOfferSnoozed, isFalse);
    });

    test('shows once per run, not on every opening', () async {
      await build();
      await offering.onWindowFocused();
      offering.onSpotlightHidden();

      await offering.onWindowFocused();

      expect(offering.showEncryptionOffer, isFalse);
    });

    test('turning encryption on takes the card away', () async {
      await build();
      await offering.onWindowFocused();
      expect(offering.showEncryptionOffer, isTrue);

      keyRevision.value++;

      expect(offering.showEncryptionOffer, isFalse);
    });

    test('a panel opened during the check keeps the card back', () async {
      await build();
      var composerVisible = true;
      when(() => encryption.isEnabled()).thenAnswer((_) async {
        composerVisible = false;
        return false;
      });

      await offering.onWindowFocused(composerVisible: () => composerVisible);

      expect(offering.showEncryptionOffer, isFalse);
    });
  });

  group('account offer', () {
    late DateTime now;
    late AccountPromptStore store;
    late bool gameMode;
    late SpotlightViewModel offering;

    Future<void> build({
      bool sent = true,
      bool anonymous = true,
      bool disposeAfter = true,
    }) async {
      SharedPreferences.setMockInitialValues({
        if (sent) 'account_offer_has_sent': true,
      });
      now = DateTime(2026, 9, 30);
      store = AccountPromptStore(
        await SharedPreferences.getInstance(),
        clock: () => now,
      );
      gameMode = false;
      when(() => authService.isAnonymous).thenReturn(anonymous);
      when(
        () => authService.refreshIfAwaitingConfirmation(),
      ).thenAnswer((_) async {});
      offering = SpotlightViewModel(
        authService: authService,
        clipboardRepository: clipboardRepository,
        clipboardSyncService: clipboardSyncService,
        transformerService: transformerService,
        notificationService: notificationService,
        accountPromptStore: store,
        isGameModeActive: () => gameMode,
      );
      if (disposeAfter) addTearDown(offering.dispose);
    }

    test('shows on opening once the guest has sent a clip', () async {
      await build();
      expect(offering.showAccountOffer, isFalse);

      await offering.onWindowFocused();

      expect(offering.showAccountOffer, isTrue);
      expect(offering.showGuestBadge, isTrue);
    });

    test('waits for the first send, and that send is remembered', () async {
      await build(sent: false);
      await offering.onWindowFocused();
      expect(offering.showAccountOffer, isFalse);

      when(() => authService.currentUserId).thenReturn('guest');
      when(
        () => clipboardRepository.insert(any()),
      ).thenAnswer((_) async => _clipboardItem(id: '1', content: 'hi'));
      offering.updateContent('hi');
      await offering.handleSend();
      await Future<void>.delayed(Duration.zero);

      expect(store.hasSent, isTrue);
      // The send hid Spotlight; the card waits for the next opening.
      offering.onSpotlightHidden();
      await offering.onWindowFocused();
      expect(offering.showAccountOffer, isTrue);
    });

    test(
      'an upgrade clears the card, so a later guest does not inherit it',
      () async {
        final auth = StreamController<AuthState>.broadcast();
        addTearDown(auth.close);
        await build();
        when(() => authService.authStateChanges).thenAnswer((_) => auth.stream);
        when(() => authService.currentUserId).thenReturn('guest');
        when(
          () => clipboardRepository.getHistory(),
        ).thenAnswer((_) async => <ClipboardItem>[]);
        await offering.initialize();
        await offering.onWindowFocused();
        expect(offering.showAccountOffer, isTrue);

        Session session(User user) =>
            Session(accessToken: 'a', tokenType: 'bearer', user: user);
        auth.add(
          AuthState(
            AuthChangeEvent.userUpdated,
            session(_user(anonymous: false)),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        // Signed out to a fresh guest, without restarting.
        when(() => authService.isAnonymous).thenReturn(true);
        expect(offering.showAccountOffer, isFalse);
      },
    );

    test('waits for the confirmation check before offering', () async {
      await build();
      final check = Completer<void>();
      when(
        () => authService.refreshIfAwaitingConfirmation(),
      ).thenAnswer((_) => check.future);

      final focusing = offering.onWindowFocused();
      await Future<void>.delayed(Duration.zero);
      expect(offering.showAccountOffer, isFalse);

      // The check found the upgrade confirmed in the browser.
      when(() => authService.isAnonymous).thenReturn(false);
      check.complete();
      await focusing;
      expect(offering.showAccountOffer, isFalse);
    });

    test('chains the callbacks that were already there', () async {
      var lifecycleSent = 0;
      var lifecycleReceived = 0;
      clipboardSyncService
        ..onClipboardSent = ((_) => lifecycleSent++)
        ..onClipboardReceived = (() => lifecycleReceived++);
      await build(sent: false, disposeAfter: false);
      when(
        () => clipboardRepository.getHistory(),
      ).thenAnswer((_) async => <ClipboardItem>[]);
      await offering.initialize();

      clipboardSyncService.onClipboardSent!(
        _clipboardItem(id: '1', content: 'auto'),
      );
      clipboardSyncService.onClipboardReceived!();
      expect(lifecycleSent, 1);
      expect(lifecycleReceived, 1);

      final original = clipboardSyncService.onClipboardSent;
      offering.dispose();
      expect(clipboardSyncService.onClipboardSent, isNot(same(original)));
      clipboardSyncService.onClipboardSent!(
        _clipboardItem(id: '2', content: 'auto'),
      );
      expect(lifecycleSent, 2);
    });

    test('a panel opened during the confirmation check wins', () async {
      await build();
      final check = Completer<void>();
      when(
        () => authService.refreshIfAwaitingConfirmation(),
      ).thenAnswer((_) => check.future);
      var panelOpen = false;

      final focusing = offering.onWindowFocused(
        composerVisible: () => !panelOpen,
      );
      panelOpen = true;
      check.complete();
      await focusing;

      expect(offering.showAccountOffer, isFalse);
    });

    test('initializing again does not stack the callbacks', () async {
      var lifecycleSent = 0;
      clipboardSyncService.onClipboardSent = (_) => lifecycleSent++;
      await build(sent: false);
      when(
        () => clipboardRepository.getHistory(),
      ).thenAnswer((_) async => <ClipboardItem>[]);
      await offering.initialize();
      final installed = clipboardSyncService.onClipboardSent;

      // A new SpotlightScreen binding, as after the Windows tray menu.
      await offering.initialize();

      expect(clipboardSyncService.onClipboardSent, same(installed));
      clipboardSyncService.onClipboardSent!(
        _clipboardItem(id: '1', content: 'auto'),
      );
      expect(lifecycleSent, 1);
    });

    test('an auto-send counts as the first send', () async {
      await build(sent: false);
      when(
        () => clipboardRepository.getHistory(),
      ).thenAnswer((_) async => <ClipboardItem>[]);
      await offering.initialize();

      clipboardSyncService.onClipboardSent!(
        _clipboardItem(id: '1', content: 'auto'),
      );
      await Future<void>.delayed(Duration.zero);

      expect(store.hasSent, isTrue);
    });

    test('not used up behind a panel; shown when the panel closes', () async {
      await build();
      await offering.onWindowFocused(composerVisible: () => false);
      expect(offering.showAccountOffer, isFalse);

      offering.offerAccountIfDue();
      expect(offering.showAccountOffer, isTrue);
    });

    test('Create Account from the badge snoozes with no card up', () async {
      await build();
      expect(offering.showAccountOffer, isFalse);

      offering.dismissAccountOffer();
      await Future<void>.delayed(Duration.zero);

      expect(store.isOfferSnoozed, isTrue);
      await offering.onWindowFocused();
      expect(offering.showAccountOffer, isFalse);
    });

    test('once per run: left alone, it does not come back', () async {
      await build();
      await offering.onWindowFocused();
      // Focus moving around inside one opening keeps it up.
      await offering.onWindowFocused();
      expect(offering.showAccountOffer, isTrue);

      offering.onSpotlightHidden();
      await offering.onWindowFocused();
      expect(offering.showAccountOffer, isFalse);
    });

    test('Not now keeps it away for a week', () async {
      await build();
      await offering.onWindowFocused();
      offering.dismissAccountOffer();
      await Future<void>.delayed(Duration.zero);
      expect(offering.showAccountOffer, isFalse);

      now = now.add(const Duration(days: 6));
      expect(store.isOfferSnoozed, isTrue);
      now = now.add(const Duration(days: 2));
      expect(store.isOfferSnoozed, isFalse);
    });

    test('not during Game Mode', () async {
      await build();
      gameMode = true;
      await offering.onWindowFocused();
      expect(offering.showAccountOffer, isFalse);

      // Not used up either: the next opening outside Game Mode still gets it.
      gameMode = false;
      await offering.onWindowFocused();
      expect(offering.showAccountOffer, isTrue);
    });

    test('never for a signed-in account', () async {
      await build(anonymous: false);
      await offering.onWindowFocused();
      expect(offering.showAccountOffer, isFalse);
      expect(offering.showGuestBadge, isFalse);
    });

    test('an upgrade finishing takes the card and badge away', () async {
      await build();
      await offering.onWindowFocused();
      expect(offering.showAccountOffer, isTrue);

      when(() => authService.isAnonymous).thenReturn(false);
      expect(offering.showAccountOffer, isFalse);
      expect(offering.showGuestBadge, isFalse);
    });

    test('off entirely without a store', () async {
      when(() => authService.isAnonymous).thenReturn(true);
      when(
        () => authService.refreshIfAwaitingConfirmation(),
      ).thenAnswer((_) async {});
      await viewModel.onWindowFocused();
      expect(viewModel.showAccountOffer, isFalse);
      expect(viewModel.showGuestBadge, isFalse);
    });
  });

  group('pin', () {
    late _MockSettingsService settings;
    late _MockWindowService window;
    late StreamController<bool> gameModeChanges;
    late bool gameMode;
    late SpotlightViewModel pinning;

    setUp(() {
      settings = _MockSettingsService();
      window = _MockWindowService();
      gameModeChanges = StreamController<bool>.broadcast();
      addTearDown(gameModeChanges.close);
      gameMode = false;
      when(() => settings.setSpotlightPin(any())).thenAnswer((_) async => true);
      when(
        () => window.setPinned(
          pinned: any(named: 'pinned'),
          onTop: any(named: 'onTop'),
        ),
      ).thenAnswer((_) async {});
      pinning = SpotlightViewModel(
        authService: authService,
        clipboardRepository: clipboardRepository,
        clipboardSyncService: clipboardSyncService,
        transformerService: transformerService,
        notificationService: notificationService,
        isGameModeActive: () => gameMode,
        gameModeChanges: gameModeChanges.stream,
        settingsService: settings,
        windowService: window,
      );
      addTearDown(pinning.dispose);
    });

    test('starts unpinned, and a saved pin comes back on the window', () async {
      when(
        () => settings.getSpotlightPin(),
      ).thenAnswer((_) async => SpotlightPin.open);
      expect(pinning.isPinned, isFalse);

      await pinning.loadPinned();

      expect(pinning.isPinned, isTrue);
      expect(pinning.keepsOpen, isTrue);
      verify(() => window.setPinned(pinned: true, onTop: false)).called(1);
    });

    test('pinning and unpinning reach the window and are saved', () async {
      await pinning.setPin(SpotlightPin.open);
      expect(pinning.isPinned, isTrue);
      verify(() => window.setPinned(pinned: true, onTop: false)).called(1);
      verify(() => settings.setSpotlightPin(SpotlightPin.open)).called(1);

      await pinning.setPin(SpotlightPin.off);
      verify(() => window.setPinned(pinned: false, onTop: false)).called(1);
      verify(() => settings.setSpotlightPin(SpotlightPin.off)).called(1);
    });

    test(
      'a pin that cannot be saved still pins the window for this run',
      () async {
        when(
          () => settings.setSpotlightPin(any()),
        ).thenThrow(Exception('prefs unavailable'));

        await pinning.setPin(SpotlightPin.open);

        expect(pinning.isPinned, isTrue);
        verify(() => window.setPinned(pinned: true, onTop: false)).called(1);
      },
    );

    test('a write that does not persist still pins for this run', () async {
      when(
        () => settings.setSpotlightPin(any()),
      ).thenAnswer((_) async => false);

      await pinning.setPin(SpotlightPin.open);

      expect(pinning.isPinned, isTrue);
      verify(() => window.setPinned(pinned: true, onTop: false)).called(1);
    });

    test('an error saving still leaves the window pinned', () async {
      when(
        () => settings.setSpotlightPin(any()),
      ).thenThrow(StateError('not initialized'));

      await expectLater(
        pinning.setPin(SpotlightPin.open),
        throwsA(isA<StateError>()),
      );

      expect(pinning.isPinned, isTrue);
      verify(() => window.setPinned(pinned: true, onTop: false)).called(1);
    });

    test('a saved pin that cannot be read leaves it unpinned', () async {
      when(
        () => settings.getSpotlightPin(),
      ).thenThrow(Exception('prefs unavailable'));

      await pinning.loadPinned();

      expect(pinning.isPinned, isFalse);
      verifyNever(
        () => window.setPinned(
          pinned: any(named: 'pinned'),
          onTop: any(named: 'onTop'),
        ),
      );
    });

    test(
      'the pin is read once, so a remount cannot undo an unsaved pin',
      () async {
        when(
          () => settings.getSpotlightPin(),
        ).thenAnswer((_) async => SpotlightPin.off);
        await pinning.loadPinned();
        when(
          () => settings.setSpotlightPin(any()),
        ).thenAnswer((_) async => false);
        await pinning.setPin(SpotlightPin.open);

        // The screen binding again, behind the Windows tray menu.
        await pinning.loadPinned();

        expect(pinning.isPinned, isTrue);
        verify(() => settings.getSpotlightPin()).called(1);
      },
    );

    test('a pin made while the saved one is read is not undone', () async {
      final read = Completer<SpotlightPin>();
      when(() => settings.getSpotlightPin()).thenAnswer((_) => read.future);
      final loading = pinning.loadPinned();

      await pinning.setPin(SpotlightPin.open);
      read.complete(SpotlightPin.off);
      await loading;

      expect(pinning.isPinned, isTrue);
    });

    test('Game Mode lifts the pin off the window, and puts it back', () async {
      await pinning.setPin(SpotlightPin.open);
      clearInteractions(window);

      gameMode = true;
      gameModeChanges.add(true);
      await pumpEventQueue();
      expect(pinning.isPinned, isTrue);
      expect(pinning.keepsOpen, isFalse);
      verify(() => window.setPinned(pinned: false, onTop: false)).called(1);

      gameMode = false;
      gameModeChanges.add(false);
      await pumpEventQueue();
      expect(pinning.keepsOpen, isTrue);
      verify(() => window.setPinned(pinned: true, onTop: false)).called(1);
    });

    test('pinning during Game Mode leaves the window unpinned', () async {
      gameMode = true;

      await pinning.setPin(SpotlightPin.open);

      expect(pinning.isPinned, isTrue);
      expect(pinning.keepsOpen, isFalse);
      verify(() => window.setPinned(pinned: false, onTop: false)).called(1);
    });

    test('Game Mode changes nothing while unpinned', () async {
      gameMode = true;
      gameModeChanges.add(true);
      await pumpEventQueue();

      verifyNever(
        () => window.setPinned(
          pinned: any(named: 'pinned'),
          onTop: any(named: 'onTop'),
        ),
      );
    });

    test('works without settings or a window, for this run only', () async {
      await viewModel.setPin(SpotlightPin.open);
      expect(viewModel.isPinned, isTrue);
      await viewModel.loadPinned();
      expect(viewModel.isPinned, isTrue);
    });
    test('one button cycles off, pinned, on top, and off again', () async {
      await pinning.cyclePin();
      expect(pinning.pin, SpotlightPin.open);
      expect(pinning.staysOnTop, isFalse);
      verify(() => window.setPinned(pinned: true, onTop: false)).called(1);

      await pinning.cyclePin();
      expect(pinning.pin, SpotlightPin.onTop);
      expect(pinning.staysOnTop, isTrue);
      verify(() => window.setPinned(pinned: true, onTop: true)).called(1);
      verify(() => settings.setSpotlightPin(SpotlightPin.onTop)).called(1);

      await pinning.cyclePin();
      expect(pinning.pin, SpotlightPin.off);
      verify(() => window.setPinned(pinned: false, onTop: false)).called(1);
    });

    test('a saved on-top pin comes back on top', () async {
      when(
        () => settings.getSpotlightPin(),
      ).thenAnswer((_) async => SpotlightPin.onTop);

      await pinning.loadPinned();

      verify(() => window.setPinned(pinned: true, onTop: true)).called(1);
    });

    test('Game Mode lifts an on-top pin entirely', () async {
      await pinning.setPin(SpotlightPin.onTop);
      clearInteractions(window);

      gameMode = true;
      gameModeChanges.add(true);
      await pumpEventQueue();

      expect(pinning.staysOnTop, isFalse);
      verify(() => window.setPinned(pinned: false, onTop: false)).called(1);
    });
  });

  group('drafts', () {
    late _MockClipboardService clipboard;
    late DateTime now;
    late SpotlightViewModel composer;
    late Directory tmp;

    setUp(() {
      clipboard = _MockClipboardService();
      when(
        () => authService.refreshIfAwaitingConfirmation(),
      ).thenAnswer((_) async {});
      now = DateTime(2026, 10, 1, 9);
      tmp = Directory.systemTemp.createTempSync('draft_test');
      addTearDown(() => tmp.deleteSync(recursive: true));
      composer = SpotlightViewModel(
        authService: authService,
        clipboardRepository: clipboardRepository,
        clipboardSyncService: clipboardSyncService,
        transformerService: transformerService,
        notificationService: notificationService,
        clipboardService: clipboard,
      );
      addTearDown(composer.dispose);
    });

    // Every draft test runs on a clock it can move.
    void draftTest(String description, FutureOr<void> Function() body) =>
        test(description, () => withClock(Clock(() => now), body));

    Future<ClipboardItem> anyFileInsert() => clipboardRepository.insertFile(
      userId: any(named: 'userId'),
      deviceType: any(named: 'deviceType'),
      deviceName: any(named: 'deviceName'),
      fileBytes: any(named: 'fileBytes'),
      mimeType: any(named: 'mimeType'),
      contentType: any(named: 'contentType'),
      originalFilename: any(named: 'originalFilename'),
      targetDeviceTypes: any(named: 'targetDeviceTypes'),
    );

    void clipboardHolds(String text) => when(
      () => clipboard.read(),
    ).thenAnswer((_) async => ClipboardContent.text(text));

    // An opening, in the order the screen runs it: the focus clears the
    // hidden flag, then its post-frame callback fills the composer.
    Future<void> reopen() {
      unawaited(composer.onWindowFocused());
      return composer.restoreOrPopulateComposer();
    }

    File stage(List<int> bytes) {
      final file = File('${tmp.path}/notes.txt')..writeAsBytesSync(bytes);
      composer.setFileContent(
        ClipboardContent.file(Uint8List.fromList(bytes), 'notes.txt'),
        'File ready to send: notes.txt',
        sourcePath: file.path,
      );
      return file;
    }

    draftTest(
      'auto-paste fills an empty composer, and a hide clears it',
      () async {
        clipboardHolds('from clipboard');
        await reopen();
        expect(composer.content, 'from clipboard');
        expect(composer.hasDraft, isFalse);

        composer.onSpotlightHidden();
        expect(composer.content, isEmpty);
      },
    );

    draftTest(
      'typed text survives a hide and is not auto-pasted over',
      () async {
        clipboardHolds('from clipboard');
        composer
          ..updateContent('half a message')
          ..onSpotlightHidden();
        expect(composer.content, 'half a message');

        await reopen();
        expect(composer.content, 'half a message');
        verifyNever(() => clipboard.read());
      },
    );

    draftTest(
      'a staged file keeps its path, not its bytes, while hidden',
      () async {
        clipboardHolds('from clipboard');
        stage([1, 2, 3]);

        composer.onSpotlightHidden();
        expect(composer.clipboardContent, isNull);
        expect(composer.content, 'File ready to send: notes.txt');

        await reopen();
        expect(composer.clipboardContent?.fileBytes, [1, 2, 3]);
        expect(composer.clipboardContent?.filename, 'notes.txt');
      },
    );

    draftTest(
      'a kept file that was deleted is dropped for auto-paste',
      () async {
        clipboardHolds('from clipboard');
        stage([1, 2, 3]).deleteSync();

        composer.onSpotlightHidden();
        await reopen();

        expect(composer.hasDraft, isFalse);
        expect(composer.clipboardContent, isNull);
        expect(composer.content, 'from clipboard');
        // Not silently: the clipboard in its place reads as the app losing it.
        expect(composer.errorMessage, contains('notes.txt'));
      },
    );

    draftTest(
      'a kept file that becomes empty cannot send its preview',
      () async {
        clipboardHolds('');
        when(() => authService.currentUserId).thenReturn('user-123');
        when(
          () => clipboardRepository.insert(any()),
        ).thenAnswer((_) async => _clipboardItem(id: '1', content: 'preview'));
        final file = stage([1, 2, 3]);

        composer.onSpotlightHidden();
        await file.writeAsBytes([]);
        await reopen();
        await composer.handleSend();

        verifyNever(() => clipboardRepository.insert(any()));
        verifyNever(anyFileInsert);
        expect(clipboardSyncService.lastManualSendContent, isNull);
        expect(composer.hasDraft, isFalse);
        expect(composer.clipboardContent, isNull);
        expect(composer.content, isEmpty);
        expect(composer.errorMessage, contains('notes.txt'));
      },
    );

    draftTest('a draft expires after ten minutes in the tray', () async {
      clipboardHolds('from clipboard');
      composer
        ..updateContent('half a message')
        ..onSpotlightHidden();

      now = now.add(SpotlightViewModel.draftLifetime);
      await reopen();

      expect(composer.hasDraft, isFalse);
      expect(composer.content, 'from clipboard');
      // Expiry is how a draft is meant to end; it is not an error.
      expect(composer.errorMessage, isNull);
    });

    draftTest('an image with no file behind it is not kept', () {
      composer
        ..updateClipboardContent(
          ClipboardContent.image(Uint8List.fromList([9, 9]), 'image/png'),
        )
        ..updateContent('caption')
        ..onSpotlightHidden();

      expect(composer.clipboardContent, isNull);
      expect(composer.content, isEmpty);
      expect(composer.hasDraft, isFalse);
    });

    draftTest('very long typed text is not kept', () {
      composer
        ..updateContent('x' * (SpotlightViewModel.maxKeptDraftChars + 1))
        ..onSpotlightHidden();

      expect(composer.content, isEmpty);
      expect(composer.hasDraft, isFalse);
    });

    draftTest('focus without a hide leaves a draft alone', () async {
      // Closing the file picker refocuses the window: it used to auto-paste
      // over the file that had just been picked.
      clipboardHolds('from clipboard');
      stage([1, 2, 3]);

      await reopen();

      expect(composer.clipboardContent?.fileBytes, [1, 2, 3]);
      verifyNever(() => clipboard.read());
    });

    draftTest('clicking back into a pinned window keeps typed text', () async {
      // Pinned, the window never hides: the user types, copies something in
      // another app, and clicks back in.
      composer.updateContent('half a message');
      clipboardHolds('copied elsewhere');

      await reopen();

      expect(composer.content, 'half a message');
      verifyNever(() => clipboard.read());
    });

    draftTest(
      'clicking back into a pinned window refreshes auto-paste',
      () async {
        clipboardHolds('first');
        await reopen();
        clipboardHolds('copied elsewhere');

        await reopen();

        expect(composer.content, 'copied elsewhere');
      },
    );

    draftTest('clearing the composer ends the draft', () async {
      clipboardHolds('from clipboard');
      stage([1, 2, 3]);

      composer.clearClipboardPayload();
      expect(composer.hasDraft, isFalse);

      await reopen();
      expect(composer.content, 'from clipboard');
    });

    draftTest('nothing sends while a kept file is still being read', () async {
      clipboardHolds('from clipboard');
      stage([1, 2, 3]);
      composer.onSpotlightHidden();
      expect(composer.isRestoringDraft, isTrue);

      // Enter before the bytes are back would have sent the placeholder line.
      await composer.handleSend();

      verifyNever(() => clipboardRepository.insert(any()));
      verifyNever(anyFileInsert);
    });

    draftTest(
      'a file read that finishes after another hide is dropped',
      () async {
        clipboardHolds('from clipboard');
        stage([1, 2, 3]);
        composer.onSpotlightHidden();

        final restoring = reopen();
        composer.onSpotlightHidden();
        await restoring;

        expect(composer.clipboardContent, isNull);
        expect(composer.hasDraft, isTrue);
        // Still timed from the first hide, and still restorable later.
        await reopen();
        expect(composer.clipboardContent?.fileBytes, [1, 2, 3]);
      },
    );

    draftTest('a repeated hide does not renew the ten minutes', () async {
      clipboardHolds('from clipboard');
      composer
        ..updateContent('half a message')
        ..onSpotlightHidden();

      now = now.add(SpotlightViewModel.draftLifetime);
      // Windows remounting the screen behind the tray menu.
      composer.onSpotlightHidden();
      await reopen();

      expect(composer.content, 'from clipboard');
    });

    draftTest('an expired draft takes its previews with it', () async {
      when(
        () => clipboard.read(),
      ).thenAnswer((_) async => ClipboardContent.text(''));
      composer
        ..updateContent('#ff0000')
        ..onSpotlightHidden();

      now = now.add(SpotlightViewModel.draftLifetime);
      await reopen();
      // Past the detection debounce: it was cancelled, not just pending.
      await Future<void>.delayed(const Duration(milliseconds: 350));

      expect(composer.content, isEmpty);
      expect(composer.detectedContentType, isNull);
      expect(composer.transformationResult, isNull);
    });

    draftTest('typing during a file restore wins over the old file', () async {
      clipboardHolds('from clipboard');
      stage([1, 2, 3]);
      composer.onSpotlightHidden();

      final restoring = reopen();
      composer.updateContent('typed instead');
      await restoring;

      expect(composer.clipboardContent, isNull);
      expect(composer.content, 'typed instead');
      // A text draft now, so Send is not held waiting for a file.
      expect(composer.isRestoringDraft, isFalse);
      expect(composer.hasDraft, isTrue);
    });

    draftTest(
      'text typed over a restoring file gets its own ten minutes',
      () async {
        clipboardHolds('from clipboard');
        stage([1, 2, 3]);
        composer.onSpotlightHidden();

        // Nine minutes on, the file starts coming back - and the user types
        // over it before it has, then hides again.
        now = now.add(const Duration(minutes: 9));
        final restoring = reopen();
        composer
          ..updateContent('typed instead')
          ..onSpotlightHidden();
        await restoring;

        // Eleven minutes after the file's hide, two after the text's: the
        // text is still within its own lifetime.
        now = now.add(const Duration(minutes: 2));
        await reopen();

        expect(composer.content, 'typed instead');
      },
    );

    draftTest(
      'typing over a restoring file tells the screen at once',
      () async {
        clipboardHolds('from clipboard');
        stage([1, 2, 3]);
        composer.onSpotlightHidden();
        final restoring = reopen();
        expect(composer.isRestoringDraft, isTrue);
        var notified = 0;
        composer
          ..addListener(() => notified++)
          ..updateContent('typed instead');

        // Synchronously: Send must stop showing busy for a file not coming.
        expect(composer.isRestoringDraft, isFalse);
        expect(notified, greaterThan(0));
        await restoring;
      },
    );

    draftTest('a hide during a send records what was sent', () async {
      final inserting = Completer<ClipboardItem>();
      when(() => authService.currentUserId).thenReturn('user-123');
      when(
        () => clipboardRepository.insert(any()),
      ).thenAnswer((_) => inserting.future);
      clipboardHolds('hello');
      await reopen();

      final sending = composer.handleSend();
      composer.onSpotlightHidden();
      inserting.complete(_clipboardItem(id: '1', content: 'hello'));
      await sending;

      // What stops auto-send from sending the unchanged clipboard again.
      expect(clipboardSyncService.lastManualSendContent, 'hello');
    });

    draftTest('a send that finishes late leaves newer work alone', () async {
      final inserting = Completer<ClipboardItem>();
      when(() => authService.currentUserId).thenReturn('user-123');
      when(
        () => clipboardRepository.insert(any()),
      ).thenAnswer((_) => inserting.future);
      composer.updateContent('first message');
      var hidWindow = false;

      final sending = composer.handleSend(
        onSendSuccess: () => hidWindow = true,
      );
      composer.updateContent('second message');
      inserting.complete(_clipboardItem(id: '1', content: 'first message'));
      await sending;

      expect(composer.content, 'second message');
      expect(composer.hasDraft, isTrue);
      expect(hidWindow, isFalse);
    });

    draftTest(
      'a file staged after the hide is released like one before',
      () async {
        clipboardHolds('from clipboard');
        composer.onSpotlightHidden();

        stage([1, 2, 3]);

        expect(composer.clipboardContent, isNull);
        await reopen();
        expect(composer.clipboardContent?.fileBytes, [1, 2, 3]);
      },
    );

    draftTest('a restored file keeps the name it was staged under', () async {
      clipboardHolds('from clipboard');
      // A picker cache copy: the path's name is not the file's.
      final cached = File('${tmp.path}/cache-7f3a.tmp')
        ..writeAsBytesSync([1, 2, 3]);
      composer
        ..setFileContent(
          ClipboardContent.file(Uint8List.fromList([1, 2, 3]), 'Report.pdf'),
          'File ready to send: Report.pdf',
          sourcePath: cached.path,
        )
        ..onSpotlightHidden();

      await reopen();

      expect(composer.clipboardContent?.filename, 'Report.pdf');
    });

    draftTest('a restore queued before a hide does nothing after it', () async {
      clipboardHolds('from clipboard');
      composer.updateContent('half a message');
      unawaited(composer.onWindowFocused());
      // Escape before the focus's post-frame restore runs.
      composer.onSpotlightHidden();

      await composer.restoreOrPopulateComposer();
      verifyNever(() => clipboard.read());

      // The ten minutes were not reset by the restore that did not happen.
      now = now.add(SpotlightViewModel.draftLifetime);
      await reopen();
      expect(composer.content, 'from clipboard');
    });

    draftTest('an edited HTML preview sends as the edited text', () async {
      when(
        () => clipboard.read(),
      ).thenAnswer((_) async => ClipboardContent.html('<b>original</b>'));
      await composer.populateFromClipboard();
      expect(composer.clipboardContent?.hasHtml, isTrue);

      composer.updateContent('edited');
      expect(composer.clipboardContent, isNull);
      expect(composer.hasDraft, isTrue);

      composer.onSpotlightHidden();
      await reopen();
      expect(composer.content, 'edited');
      expect(composer.clipboardContent, isNull);
    });

    draftTest('sending ends the draft', () async {
      when(() => authService.currentUserId).thenReturn('user-123');
      when(
        () => clipboardRepository.insert(any()),
      ).thenAnswer((_) async => _clipboardItem(id: '1', content: 'hi'));
      composer.updateContent('hi');

      await composer.handleSend();

      expect(composer.hasDraft, isFalse);
    });

    draftTest('a send finishing during a file restore does not bring the file '
        'back', () async {
      final inserting = Completer<ClipboardItem>();
      when(() => authService.currentUserId).thenReturn('user-123');
      when(anyFileInsert).thenAnswer((_) => inserting.future);
      clipboardHolds('from clipboard');
      stage([1, 2, 3]);

      // Send, click away during the upload, and come back: the reopening
      // starts reading the kept file while the upload is still out.
      final sending = composer.handleSend();
      composer.onSpotlightHidden();
      final restoring = reopen();
      inserting.complete(_clipboardItem(id: '1', content: ''));
      await sending;
      await restoring;

      expect(composer.clipboardContent, isNull);
      expect(composer.content, isEmpty);
    });

    draftTest(
      'a second focus for the same opening reads the file once',
      () async {
        clipboardHolds('from clipboard');
        stage([1, 2, 3]);
        composer.onSpotlightHidden();
        var restored = 0;
        Uint8List? installed;
        composer.addListener(() {
          final bytes = composer.clipboardContent?.fileBytes;
          if (bytes != null && !identical(bytes, installed)) restored++;
          installed = bytes;
        });

        // A remount's focus and showSpotlight's, both for one opening.
        unawaited(composer.onWindowFocused());
        final first = composer.restoreOrPopulateComposer();
        final second = composer.restoreOrPopulateComposer();
        await Future.wait([first, second]);

        expect(composer.clipboardContent?.fileBytes, [1, 2, 3]);
        expect(restored, 1);
      },
    );

    draftTest('a hide that releases nothing does not redraw', () async {
      var notified = 0;
      composer
        ..addListener(() => notified++)
        // Nothing in the composer, then a kept draft whose text stays put.
        ..onSpotlightHidden()
        ..updateContent('half a message');
      notified = 0;
      composer
        ..onSpotlightHidden()
        // Windows remounting the screen behind the tray menu.
        ..onSpotlightHidden();
      expect(notified, 0);

      clipboardHolds('from clipboard');
      composer.clearClipboardPayload();
      await reopen();
      notified = 0;
      composer.onSpotlightHidden();
      expect(notified, 1);
      expect(composer.content, isEmpty);
    });
  });
}

ClipboardItem _clipboardItem({required String id, required String content}) {
  return ClipboardItem(
    id: id,
    userId: 'user-123',
    content: content,
    deviceType: 'windows',
    createdAt: DateTime(2026),
  );
}
