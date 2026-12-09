import 'dart:async';
import 'dart:math' as math;

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:timeago/timeago.dart' as timeago;

import '../../locator.dart';
import '../../models/clip_link.dart';
import '../../models/clipboard_item.dart';
import '../../repositories/clipboard_repository.dart';
import '../../services/app_review_service.dart';
import '../../services/auth_service.dart';
import '../../services/crash_reporting_service.dart';
import '../../services/file_type_service.dart';
import '../../services/impl/encryption_service.dart';
import '../../services/settings_service.dart';
import '../../services/transformer_service.dart';
import '../../utils/platform_label.dart';
import '../coalesced_rebuild.dart';
import '../device_type_icon.dart';
import '../layout/capped_page.dart';
import '../layout/side_safe_area.dart';
import '../layout/two_pane.dart';
import '../platform_adaptive.dart';
import '../theme/appearance.dart';
import '../theme/colors.dart';
import '../theme/spacing.dart';
import '../theme/typography.dart';
import '../viewmodels/mobile_main_viewmodel.dart';
import '../widgets/cached_clipboard_image.dart';
import '../widgets/clip_link_action.dart';
import '../widgets/ghost_loading_indicator.dart';
import '../widgets/ghost_toast.dart';
import '../widgets/native_toast.dart';
import '../widgets/share_progress_overlay.dart';
import '../widgets/smart_action_buttons.dart';
import 'mobile_settings_screen.dart';

enum _HistoryFilter {
  all('All'),
  text('Text'),
  images('Images'),
  files('Files');

  const _HistoryFilter(this.label);

  final String label;

  bool matches(ClipboardItem item) => switch (this) {
    all => true,
    text => !item.isImage && !item.isFile,
    images => item.isImage,
    files => item.isFile,
  };
}

/// Width of the compose pane in the two-pane layout, for a screen [width]
/// wide.
///
/// Mostly fixed: the composer, chips and send button have a natural size that
/// does not benefit from growing with the screen, whereas the history list
/// does. It gives some back on narrower screens - a tall foldable or an iPad
/// mini - so history is never squeezed below a phone's width.
double _composePaneWidthFor(double width) => (width * 0.45).clamp(320, 400);

/// Space between a section heading and the box under it.
const double _headingGap = 6;

/// The least height the one-column page takes with history collapsed: the
/// chips, Send and the history heading plus a composer of a few lines. With
/// the keyboard up on a small phone there is less room than this, and the page
/// scrolls then rather than shrinking the composer to a sliver. Anything
/// else on the page adds to it: see _collapsedPageFloor.
const double _minCollapsedPageHeight = 420;

/// [child] in a loose [Flexible] when [grow], as is otherwise: it may take
/// up to the room left in its column, but only as much as it needs.
Widget _flexibleIf(bool grow, Widget child) =>
    grow ? Flexible(child: child) : child;

const _notificationChannel = MethodChannel(
  'com.ghostcopy.ghostcopy/notifications',
);

/// Mobile main screen with clipboard history and paste-to-send flow
///
/// Performance optimizations:
/// - RepaintBoundary around history items
/// - Cached device list
/// - Staggered animations with proper disposal
/// - const widgets where possible
/// - Decryption and content detection caching
/// - LRU cache cleanup (max 20 entries)
/// - Stable ValueKeys for list items
///
/// Features:
/// - Paste area with prominent CTA
/// - Device selector chips
/// - Send button with target selection
/// - History list (10 most recent items) with expand/collapse
/// - Pull-to-refresh
/// - Auto-copy on incoming items (temporary - will use FCM in production)
class MobileMainScreen extends StatefulWidget {
  const MobileMainScreen({super.key});

  @override
  State<MobileMainScreen> createState() => _MobileMainScreenState();
}

class _MobileMainScreenState extends State<MobileMainScreen>
    with WidgetsBindingObserver, CoalescedRebuild {
  late final MobileMainViewModel _viewModel;
  late final ITransformerService _transformerService =
      locator<ITransformerService>();
  late final IClipboardRepository _clipboardRepository =
      locator<IClipboardRepository>();
  final FocusNode _pasteFocusNode = FocusNode();
  bool _composerFocused = false;
  Timer? _reviewTimer;
  int _reviewGeneration = 0;

  // Flutter platform widgets (must stay in widget)
  final TextEditingController _pasteController = TextEditingController();
  final TextEditingController _historySearchController =
      TextEditingController();

  /// Whether history is folded away in the one-column layout, giving its room
  /// to the composer. Presentation only, so it lives here and not in the
  /// ViewModel. See [_buildSingleColumnBody].
  bool _historyCollapsed = false;
  _HistoryFilter _historyFilter = _HistoryFilter.all;

  /// Keeps the composer's field the same element across the collapsed and
  /// expanded layouts, which build it under different parents. Without it a
  /// toggle mid-typing rebuilt the field: focus, the keyboard, an IME
  /// composition and the cursor all went, and only the text survived.
  final GlobalKey _composerFieldKey = GlobalKey(debugLabel: 'composer');

  /// Past this many characters the composer stops offering Apple Pencil
  /// handwriting. See [_composerTooLongForPencil].
  static const int _pencilHandwritingMaxChars = 2000;

  /// Whether the composer holds more text than handwriting could apply to.
  ///
  /// On iOS a focused text field with handwriting enabled measures a box for
  /// every character in it after each layout (EditableText's
  /// _updateSelectionRects), one engine call per character, on the thread iOS
  /// watches. Pasting a 409 KB Jetsam log into the composer hung the app for
  /// seconds at a time (Sentry FLUTTER-8: NativeParagraph.getBoxesForRange
  /// under _updateSelectionRects) - long enough for iOS to kill it. Nobody
  /// handwrites into two thousand characters, so above that it is switched off
  /// and short text keeps it.
  final ValueNotifier<bool> _composerTooLongForPencil = ValueNotifier(false);

  // Share intent subscription
  StreamSubscription<List<SharedMediaFile>>? _intentDataStreamSubscription;
  StreamSubscription<Uri>? _linkSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    // Assign the field BEFORE starting initialize(). A cascade
    // (`_viewModel = VM()..addListener()..initialize()`) only assigns once the
    // whole expression finishes, and initialize() now calls notifyListeners()
    // before its first await - so the listener fired while _viewModel was
    // still unset and threw LateInitializationError. Splitting the statements
    // removes the dependency on initialize()'s internal await timing.
    _viewModel = MobileMainViewModel(
      authService: locator(),
      clipboardRepository: locator(),
      deviceService: locator(),
      securityService: locator(),
    );
    _viewModel.addListener(_onViewModelChanged);
    unawaited(_viewModel.initialize());

    // Focus drives the composer's border colour, so the surface itself shows
    // focus instead of the text field drawing its own outline.
    _pasteController.addListener(_syncComposerLength);

    _pasteFocusNode.addListener(() {
      if (_pasteFocusNode.hasFocus != _composerFocused && mounted) {
        setState(() => _composerFocused = _pasteFocusNode.hasFocus);
      }
    });

    _initializeShareIntentListeners();
    _setupMethodChannels();
    // initState cannot await; links that arrive later come through the stream.
    unawaited(_initDeepLinks());

    _splashTimeout = Timer(const Duration(seconds: 6), () {
      if (!mounted || _viewModel.initialLoadComplete) return;
      setState(() => _splashTimedOut = true);
    });
  }

  /// The splash waits on the first load, so anything that stops that load from
  /// ever settling would strand the user on a spinner with no way out. This is
  /// the escape hatch: show the UI regardless after a few seconds, where the
  /// normal empty and error states can explain themselves and offer a refresh.
  bool _splashTimedOut = false;
  Timer? _splashTimeout;

  Widget _buildSplash() {
    return Scaffold(
      backgroundColor: GhostColors.background,
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            // The indigo mark alone, as on the native launch screen, so
            // launch hands over to the splash without a change of look.
            SizedBox(
              width: 64,
              height: 64,
              child: Image.asset(
                'assets/icons/logo_purple.png',
                errorBuilder: (context, error, stack) => const Icon(
                  Icons.content_copy_rounded,
                  size: 36,
                  color: GhostColors.primary,
                ),
              ),
            ),
            const SizedBox(height: 28),
            SizedBox(
              width: 22,
              height: 22,
              child: Adaptive.progressIndicator(
                size: 22,
                color: GhostColors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Whether the scroll now in progress came from a finger rather than a wheel.
  bool _scrollIsDrag = false;

  /// Keeps a mouse wheel from arming pull-to-refresh.
  ///
  /// RefreshIndicator accumulates whatever overscroll it is told about, and a
  /// wheel notch at the top of the list delivers a whole notch of it at once -
  /// so on a desktop or an emulator the list refreshes almost every time the
  /// user scrolls up, without being asked. A finger drag carries dragDetails; a
  /// pointer-signal scroll does not, and that is what separates them. Scroll
  /// notifications with no drag behind them are swallowed here so the indicator
  /// never sees them. Touch is unaffected, so mobile keeps pull-to-refresh.
  bool _isPullFromDrag(ScrollNotification notification) {
    if (notification is ScrollStartNotification) {
      _scrollIsDrag = notification.dragDetails != null;
    }
    // true stops the notification here, before RefreshIndicator can act on it.
    return !_scrollIsDrag;
  }

  /// Track the composer's length for [_composerTooLongForPencil].
  ///
  /// Driven by the controller rather than set at each call site: the text is
  /// mutated from four places (typing, auto-paste, and two clears after send),
  /// and hand-syncing all of them is how this kind of flag goes stale.
  void _syncComposerLength() {
    if (_pasteController.text.isNotEmpty) _cancelReviewPrompt();
    // Synchronous with the change, so a paste flips this before the frame that
    // lays the text out - and before handwriting's measuring runs after it.
    final length = _pasteController.text.length;
    _composerTooLongForPencil.value = length > _pencilHandwritingMaxChars;
    // A paste, not typing: the size only, for a hang report to carry.
    if (length - _composerLength > 1000) {
      recordDiagnostic(
        'composer',
        'Large text entered',
        data: {'chars': length},
      );
    }
    _composerLength = length;
  }

  /// The composer's length at the last change, to tell a paste from typing.
  int _composerLength = 0;

  void _onViewModelChanged() => scheduleRebuild();

  @override
  void dispose() {
    _cancelReviewPrompt();
    _splashTimeout?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _pasteFocusNode.dispose();
    _viewModel
      ..removeListener(_onViewModelChanged)
      ..dispose();

    _pasteController
      ..removeListener(_syncComposerLength)
      ..dispose();
    _historySearchController.dispose();
    _composerTooLongForPencil.dispose();
    // dispose() cannot wait, and nothing follows that needs it finished.
    unawaited(_intentDataStreamSubscription?.cancel());
    unawaited(_linkSubscription?.cancel());

    // Remove method channel handlers to prevent memory leaks
    _notificationChannel.setMethodCallHandler(null);

    // And tell the native side, which otherwise keeps pushing taps at a channel
    // nobody is answering. It parks them instead until the next screen pulls.
    // Fire and forget: nothing here can wait, and a platform without this
    // method answers MissingPluginException, which is not a failure.
    unawaited(
      _notificationChannel
          .invokeMethod<void>('notificationHandlerDetached')
          .catchError((Object _) {}),
    );

    super.dispose();
  }

  /// Handle app lifecycle changes
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _cancelReviewPrompt();
    if (state == AppLifecycleState.paused) {
      _viewModel.onAppPaused();
      // Decoded images are the largest thing this app holds, and backgrounded
      // it has no use for any of them. Waiting for didHaveMemoryPressure is
      // waiting too long: iOS decides what to kill by the footprint an app is
      // already holding, and does not always warn first. A smaller background
      // footprint is the difference between still being alive when a push
      // arrives and being relaunched from scratch.
      //
      // Cheap to give up now that thumbnails are cached on disk - resuming
      // re-decodes a few tens of KB rather than re-deriving them from the
      // full-size images.
      imageCache
        ..clear()
        ..clearLiveImages();
    } else if (state == AppLifecycleState.resumed) {
      _viewModel.onAppResumed();
      // Deliberately no clipboard read here. Auto-pasting on every resume made
      // Android announce "GhostCopy pasted from your clipboard" each time the
      // user switched back to the app - reporting a read nobody asked for. It
      // is an explicit choice in the Attach sheet now. Desktop keeps its
      // auto-populate: the Spotlight is summoned to send something, so reading
      // the clipboard is the point of opening it.
    }
  }

  @override
  void didHaveMemoryPressure() {
    super.didHaveMemoryPressure();
    _viewModel.onMemoryPressure();

    // Clear Flutter image caches (framework-level, not in ViewModel)
    imageCache
      ..clear()
      ..clearLiveImages();
  }

  /// Returns true when something was actually pulled off the clipboard, so the
  /// caller can tell the user rather than leaving a tap with no feedback.
  Future<bool> _populateFromClipboard() async {
    final result = await _viewModel.populateFromClipboard();
    if (result == null) return false;
    if (mounted) {
      _pasteController.text = result.$1;
      _pasteController.selection = TextSelection.fromPosition(
        TextPosition(offset: result.$1.length),
      );

      // Deliberately not precached. A bare MemoryImage decodes at full
      // resolution - tens of MB for a screenshot - while the preview below
      // asks for cacheHeight 80*dpr. Those are different cache keys, so the
      // precache was never read: it allocated a full-size bitmap, missed, and
      // the widget decoded again at thumbnail size.
    }
    return true;
  }

  void _clearPendingAttachmentPreview() {
    final hasAttachment =
        (_viewModel.clipboardContent?.hasImage ?? false) ||
        (_viewModel.clipboardContent?.hasFile ?? false);
    if (!hasAttachment) {
      return;
    }

    final currentText = _pasteController.text.trim();
    final isGeneratedAttachmentText =
        currentText.startsWith('[Image: ') || currentText.startsWith('[File: ');

    _viewModel.clearPendingAttachment();
    if (isGeneratedAttachmentText) {
      _pasteController.clear();
    }
    debugPrint('[MobileMain] Cleared pending attachment preview');
  }

  /// Offer image or file in one place.
  ///
  /// Previously these were two separate controls - an icon by the paste box and
  /// a floating action button - that behaved differently: the image one staged
  /// a preview, the file one uploaded immediately and ignored the device chips.
  /// Both now stage an attachment and are sent with the Send button.
  Future<void> _showAttachSheet() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: GhostColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: GhostColors.textMutedAlpha50,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 8),
            // Clipboard paste is an explicit action here rather than something
            // that happens on every resume. The composer's text field already
            // takes a normal keyboard paste; this exists for the things it
            // cannot hold - images, files and rich text - which previously only
            // ever arrived via the auto-paste that ran on resume.
            ListTile(
              leading: const Icon(
                Icons.content_paste_outlined,
                color: GhostColors.primary,
              ),
              title: Text(
                'Paste from clipboard',
                style: TextStyle(color: GhostColors.textPrimary),
              ),
              subtitle: Text(
                'Image, file or rich text you copied',
                style: TextStyle(color: GhostColors.textMuted, fontSize: 12),
              ),
              onTap: () => Navigator.of(context).pop('paste'),
            ),
            ListTile(
              leading: const Icon(
                Icons.add_photo_alternate_outlined,
                color: GhostColors.primary,
              ),
              title: Text(
                'Image',
                style: TextStyle(color: GhostColors.textPrimary),
              ),
              subtitle: Text(
                'Pick from your gallery',
                style: TextStyle(color: GhostColors.textMuted, fontSize: 12),
              ),
              onTap: () => Navigator.of(context).pop('image'),
            ),
            ListTile(
              leading: const Icon(
                Icons.insert_drive_file_outlined,
                color: GhostColors.primary,
              ),
              title: Text(
                'File',
                style: TextStyle(color: GhostColors.textPrimary),
              ),
              subtitle: Text(
                'Any file up to 10MB',
                style: TextStyle(color: GhostColors.textMuted, fontSize: 12),
              ),
              onTap: () => Navigator.of(context).pop('file'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );

    if (!mounted || choice == null) return;

    if (choice == 'paste') {
      final pasted = await _populateFromClipboard();
      if (!mounted) return;
      showGhostToast(
        context,
        pasted ? 'Pasted - press Send' : 'Nothing on the clipboard',
        icon: pasted ? Icons.content_paste : Icons.content_paste_off,
        type: pasted ? GhostToastType.success : GhostToastType.info,
      );
      return;
    }

    if (choice == 'image') {
      await _viewModel.handleImageUpload(
        onSuccess: () {
          if (mounted) {
            showGhostToast(
              context,
              'Image attached - press Send',
              icon: Icons.image_outlined,
              type: GhostToastType.success,
            );
          }
        },
        onError: (msg) {
          if (mounted) {
            showGhostToast(
              context,
              msg,
              icon: Icons.error,
              type: GhostToastType.error,
            );
          }
        },
      );
      return;
    }

    await _viewModel.handleFilePick(
      onLargeFileConfirm: (sizeMB) async {
        if (!mounted) return false;
        return Adaptive.confirm(
          context,
          title: 'Large File',
          message:
              'This file is $sizeMB MB. Upload may take 10-20 seconds.\n\nContinue?',
          confirmText: 'Attach',
        );
      },
      onSuccess: (filename) {
        if (mounted) {
          showGhostToast(
            context,
            '$filename attached - press Send',
            icon: Icons.attach_file,
            type: GhostToastType.success,
          );
        }
      },
      onError: (msg) {
        if (mounted) {
          showGhostToast(
            context,
            msg,
            icon: Icons.error,
            type: GhostToastType.error,
          );
        }
      },
    );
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

  Future<void> _initDeepLinks() async {
    final appLinks = AppLinks();

    try {
      final initialUri = await appLinks.getInitialLink();
      if (initialUri != null) {
        unawaited(_handleDeepLink(initialUri));
      }
    } on Exception catch (e) {
      debugPrint('[MobileMain] Error getting initial link: $e');
    }

    _linkSubscription = appLinks.uriLinkStream.listen(
      _handleDeepLink,
      onError: (Object err) {
        debugPrint('[MobileMain] Link stream error: $err');
      },
    );
  }

  Future<void> _handleDeepLink(Uri uri) async {
    debugPrint('[MobileMain] Deep link received: $uri');
    if (uri.scheme == 'ghostcopy' && uri.host == 'share') {
      final clipboardId = uri.pathSegments.isNotEmpty
          ? uri.pathSegments.first
          : null;
      if (clipboardId != null) {
        await _viewModel.processShareAction(clipboardId, action: 'share');
      }
    }
  }

  void _setupMethodChannels() {
    _notificationChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'handleNotificationAction':
          // ignore: avoid_dynamic_calls
          final clipboardId = call.arguments['clipboardId'] as String?;
          // ignore: avoid_dynamic_calls
          final action = call.arguments['action'] as String?;
          return _viewModel.handleNotificationAction(
            clipboardId: clipboardId,
            action: action,
          );

        default:
          return false;
      }
    });

    // Ask for anything that arrived before this handler existed.
    //
    // Tapping a notification for an app the user swiped away cold-launches it,
    // and the native side sees that tap long before Dart is running - let alone
    // before this screen is built. A push from native would land on nobody and
    // be lost, so the native side holds it and Dart collects it here, once it
    // is actually able to answer. Pulling is the only ordering that does not
    // depend on guessing how long a cold start takes.
    unawaited(_drainPendingNotificationAction());
  }

  /// Collect a notification tap the native side parked during a cold launch.
  Future<void> _drainPendingNotificationAction() async {
    try {
      final pending = await _notificationChannel
          .invokeMapMethod<String, dynamic>('takePendingNotificationAction');
      if (pending == null || !mounted) return;

      final clipboardId = pending['clipboardId'] as String?;
      final action = pending['action'] as String?;

      debugPrint(
        '[MobileMain] Draining deferred notification tap: $clipboardId',
      );
      final handled = await _viewModel.handleNotificationAction(
        clipboardId: clipboardId,
        action: action,
      );

      // handleNotificationAction reports failure by returning false, not by
      // throwing, and the result was dropped. The native side clears its
      // parked slot the moment it hands the action over, so a clip that could
      // not be fetched or decrypted left the app opening and then doing
      // nothing at all - no copy, no sheet, no message, and nothing left to
      // retry. It is the one case this whole path exists for, so say so.
      if (!handled && mounted) {
        showGhostToast(
          context,
          'Could not open that clip - it may have been deleted',
          icon: Icons.error_outline,
          type: GhostToastType.error,
        );
      }
    } on MissingPluginException catch (e) {
      // A build whose native side does not answer this. Listed separately
      // because MissingPluginException does not extend PlatformException, so
      // the clause below - which was written for exactly this case - never
      // caught it, and the throw escaped an unawaited call as an unhandled
      // async error instead.
      debugPrint(
        '[MobileMain] No native side for a deferred tap: ${e.message}',
      );
    } on PlatformException catch (e) {
      debugPrint('[MobileMain] No deferred notification action: ${e.message}');
    }
  }

  void _initializeShareIntentListeners() {
    // Called from initState, which cannot await; a share that arrives later
    // comes through the media stream below instead.
    unawaited(
      ReceiveSharingIntent.instance.getInitialMedia().then((value) async {
        if (value.isNotEmpty) unawaited(_handleSharedFiles(value));

        // Tell the plugin the payload is consumed, as its own usage requires.
        // The iOS extension writes each share into the App Group and nothing
        // cleared it, so getInitialMedia kept returning the last one: an
        // ordinary cold launch days later re-sent a clip that had already
        // gone, with the notification to match. `value` is already in hand
        // and the files live in a temp cache, so this only drops the stored
        // payload.
        await ReceiveSharingIntent.instance.reset();
      }),
    );

    _intentDataStreamSubscription = ReceiveSharingIntent.instance
        .getMediaStream()
        .listen(
          (value) {
            if (value.isNotEmpty) {
              unawaited(_handleSharedFiles(value));
            }
          },
          onError: (Object err) {
            debugPrint('getMediaStream error: $err');
          },
        );

    debugPrint('[ShareSheet] Share intent listeners initialized');
  }

  /// Sends a shared item to the devices in Settings.
  ///
  /// One path for both platforms, the share plugin's. Android used to run a
  /// second, native one alongside it - MainActivity caught ACTION_SEND, popped
  /// a device-picker dialog and called finish() immediately, closing the
  /// activity out from under the dialog it had just asked for - while this
  /// path ran too. Both fired on the same share.
  Future<void> _handleSharedFiles(List<SharedMediaFile> files) async {
    final targets = await locator<ISettingsService>()
        .getAutoSendTargetDevices();
    if (!mounted) return;

    // The share overlay reports progress and the outcome; see
    // ShareProgressOverlay. No toast on top of it.
    await _viewModel.handleSharedFiles(files, targetDeviceTypes: targets);
  }

  Future<void> _handleSend() async {
    _cancelReviewPrompt();
    final attachment = _viewModel.clipboardContent;
    final text = _pasteController.text;
    if (attachment?.hasImage != true && attachment?.hasFile != true) {
      final content = text.trim();
      if (content.isEmpty) {
        _viewModel.setSendError('Please paste or type content to send');
        return;
      }

      final isSensitive = await _viewModel.checkSensitiveData(content);
      if (!mounted) return;
      if (isSensitive && !await _showSensitiveDataWarning()) return;

      // Check that the draft still matches the one we checked.
      if (!mounted ||
          _pasteController.text != text ||
          !identical(_viewModel.clipboardContent, attachment)) {
        return;
      }
    }

    final destination = sendDestinationLabel(_viewModel.selectedDeviceTypes);
    await _viewModel.handleSend(
      text,
      onSendSuccess: () {
        Adaptive.successFeedback();
        if (mounted) {
          if (_pasteController.text == text) _pasteController.clear();
          showGhostToast(
            context,
            'Sent to $destination',
            icon: Icons.send,
            type: GhostToastType.success,
          );
          unawaited(_scheduleReviewAfterSend());
        }
      },
    );
  }

  void _cancelReviewPrompt() {
    _reviewGeneration++;
    _reviewTimer?.cancel();
  }

  Future<void> _scheduleReviewAfterSend() async {
    final reviews = locator.maybeGet<IAppReviewService>();
    if (reviews == null) return;
    final generation = _reviewGeneration;
    await reviews.recordSuccessfulSend();
    if (!mounted || generation != _reviewGeneration) return;
    _reviewTimer?.cancel();
    _reviewTimer = Timer(const Duration(seconds: 5), () {
      unawaited(
        reviews.maybeRequestReview(
          canPresent: () =>
              mounted &&
              generation == _reviewGeneration &&
              WidgetsBinding.instance.lifecycleState ==
                  AppLifecycleState.resumed &&
              ModalRoute.of(context)?.isCurrent == true &&
              !_viewModel.isSending &&
              _pasteController.text.isEmpty &&
              _viewModel.clipboardContent?.hasImage != true &&
              _viewModel.clipboardContent?.hasFile != true &&
              MediaQuery.viewInsetsOf(context).bottom == 0,
        ),
      );
    });
  }

  /// Bounds to anchor the iPad share popover to.
  ///
  /// UIKit throws if UIActivityViewController is presented on iPad without a
  /// source rect. The screen's own bounds are a safe anchor - the sheet is
  /// reached from a list row, and pointing at the row would require plumbing a
  /// RenderBox per item for no visible gain.
  Rect? _shareOrigin() {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  Future<bool> _showSensitiveDataWarning() async {
    return Adaptive.confirm(
      context,
      title: 'Sensitive Data Detected',
      message:
          'This content may contain sensitive information (passwords, API keys, etc.). Are you sure you want to sync it?',
      confirmText: 'Send Anyway',
      icon: Icons.warning_amber_rounded,
      confirmColor: Colors.orange.shade400,
    );
  }

  Future<void> _navigateToSettings({bool openPassphraseRestore = false}) async {
    _cancelReviewPrompt();
    final authService = locator<IAuthService>();
    final userBefore = authService.currentUserId;

    await Navigator.of(context).push(
      Adaptive.pageRoute<void>(
        builder: (context) => MobileSettingsScreen(
          authService: locator(),
          deviceService: locator(),
          settingsService: locator(),
          openPassphraseRestore: openPassphraseRestore,
        ),
      ),
    );

    if (!mounted) return;

    // Signing out swaps in a fresh anonymous account. Clearing only the two
    // derived caches left the previous user's clips on screen and in memory
    // until a load replaced them, so drop the whole per-user state instead.
    if (authService.currentUserId != userBefore) {
      debugPrint('[MobileMain] Account changed - clearing user state');
      await _viewModel.reloadForCurrentUser();
      return;
    } else {
      // Same account: encryption keys may have changed, so caches are stale.
      _viewModel.clearCaches();
    }

    await _viewModel.loadHistory();
  }

  @override
  Widget build(BuildContext context) {
    // Rebuild explicit palette colors when the application's theme changes.
    Theme.of(context);
    return SideSafeArea(child: _buildContent(context));
  }

  Widget _buildContent(BuildContext context) {
    final shareProgress = _viewModel.shareProgress;
    return Stack(
      children: [
        _buildPage(context),
        // Over the splash too: a share can be what cold-started the app.
        Positioned.fill(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 180),
            child: shareProgress == null
                ? const SizedBox.shrink()
                : ShareProgressOverlay(
                    key: ValueKey(shareProgress.stage),
                    progress: shareProgress,
                    onClose: _viewModel.dismissShareProgress,
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildPage(BuildContext context) {
    // One splash, then the whole screen at once. Previously the scaffold, the
    // composer and the history list each appeared as their own data arrived, so
    // a cold start was a sequence of things popping in. Hold a single centred
    // mark until the first load settles, the way most apps do.
    if (!_viewModel.initialLoadComplete && !_splashTimedOut) {
      return _buildSplash();
    }

    return Scaffold(
      backgroundColor: GhostColors.background,
      appBar: AppBar(
        // Same colour as the body: see AppTheme.appBarTheme for why.
        backgroundColor: GhostColors.background,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        // AppBar derives its own overlay style from the background colour,
        // which would undo the transparent status bar set in main(). Pin it so
        // the header's colour shows through with matching system glyphs.
        systemOverlayStyle: appearanceOverlayStyle(
          isLight: GhostColors.isLight,
        ),
        toolbarHeight: 62,
        titleSpacing: GhostSpacing.gutter,
        title: Text(
          'GhostCopy',
          style: GhostTypography.headline.copyWith(
            fontSize: 17,
            letterSpacing: -0.2,
          ),
        ),
        actions: [
          IconButton(
            // Three dots rather than a cog: the outlined settings glyph is
            // thin and busy at 24dp, and its teeth compete with the ghost mark
            // on the other side of the bar. Vertical is also the Android
            // convention for a top-bar overflow, so it reads as "more" on sight.
            icon: const Icon(Icons.more_vert),
            onPressed: _navigateToSettings,
            color: GhostColors.textMuted,
            tooltip: 'Settings',
          ),
          // The wordmark on the left starts exactly on the 16dp gutter. The
          // settings glyph is centred in a 48px
          // IconButton, so it carries 12dp of box padding plus ~3dp of glyph
          // bearing - 1dp of trailing gap is what puts its VISIBLE edge on 16
          // too. Anything larger pushed the header's right margin past every
          // card below it and tipped the page's axis left.
          const SizedBox(width: 1),
        ],
      ),
      // Two panes side by side when the screen is both wide enough and shaped
      // for it; one capped, centred column otherwise.
      //
      // Sending and browsing history are separate tasks, so where there is room
      // they belong next to each other rather than stacked with hundreds of dp
      // of dead margin down each side. See usesTwoPanes.
      body: Stack(
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final splits = usesTwoPanes(
                width: constraints.maxWidth,
                shortestSide: MediaQuery.sizeOf(context).shortestSide,
              );
              return splits
                  ? _buildTwoPaneBody(context, constraints.maxWidth)
                  : _buildSingleColumnBody(context);
            },
          ),
          if (_viewModel.isPreparingShare) _buildPreparingShareOverlay(),
        ],
      ),
    );
  }

  /// Shown while a file is fetched for the share sheet.
  ///
  /// Tapping a notification for a file opens the app and then waits on a
  /// download before the sheet can appear. Without this the app looks like it
  /// opened and did nothing, which on a fast phone reads as a failure rather
  /// than a wait.
  ///
  /// Deliberately blocking: the sheet is about to take over the screen, so
  /// letting the user start something else in the gap only creates a race
  /// between their tap and the sheet appearing over it.
  Widget _buildPreparingShareOverlay() {
    return Positioned.fill(
      child: ColoredBox(
        color: GhostColors.background.withValues(alpha: 0.72),
        child: Center(
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: GhostColors.surface,
              shape: Adaptive.surfaceShape(radius: GhostSpacing.surfaceRadius),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const GhostLoadingIndicator(
                    size: 24,
                    label: 'Preparing to share…',
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// [_minCollapsedPageHeight] plus room for whatever else is showing.
  ///
  /// The page height is capped, so everything in it but the composer's text
  /// field has to fit under it, or the field is squeezed to nothing and the
  /// column overflows. The allowances are generous on purpose: too much only
  /// scrolls the page a little with the keyboard up, too little overflows.
  double _collapsedPageFloor(BuildContext context) {
    final content = _viewModel.clipboardContent;
    var extra = 0.0;
    // An image preview is up to ~130 with its header; a file card ~70.
    if ((content?.hasImage ?? false) || (content?.hasFile ?? false)) {
      extra += 160;
    }
    if (_viewModel.undecryptableItemCount.value > 0) extra += 90;
    // The error is capped at two lines when collapsed: see _buildPasteArea.
    if (_viewModel.sendErrorMessage != null) extra += 50;
    // Most of it is text, which grows with the user's text size.
    final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.0);
    return (_minCollapsedPageHeight + extra) * scale;
  }

  /// Phones and narrow windows: one column, capped so it stays readable.
  ///
  /// History can be folded away from its heading, and the composer can then
  /// grow past five lines with its text, up to the screen - for writing
  /// something long without a five-line box and a list of old clips under
  /// it. It still starts at three lines: folding history lifts the cap, it
  /// does not stretch an empty box. The two-pane layout has no need: there
  /// the composer already has a column of its own.
  Widget _buildSingleColumnBody(BuildContext context) {
    // One padded column for the whole page, so the composer, chips, button
    // and history share a single left edge. Bottom clears the gesture bar,
    // since the app draws edge-to-edge.
    final singleColumnPadding = EdgeInsets.fromLTRB(
      GhostSpacing.gutter,
      8,
      GhostSpacing.gutter,
      24 + MediaQuery.viewPaddingOf(context).bottom,
    );
    // The same page either way; collapsed, history is only its heading and
    // the composer may grow into the room it left - as its text needs, not
    // all at once. An empty composer stays a few lines tall rather than a
    // screen-high box with a hint at the top of it.
    final page = [
      _flexibleIf(_historyCollapsed, _buildPasteArea(grow: _historyCollapsed)),
      const SizedBox(height: 15),
      _buildDeviceSelector(),
      const SizedBox(height: 13),
      _buildSendButton(),
      const SizedBox(height: GhostSpacing.sectionLoose),
      // Kept with history folded too: it is the only prompt for a
      // passphrase this device lacks.
      _buildLockedClipsBanner(),
      if (_historyCollapsed)
        _buildHistoryHeading(collapsible: true)
      else
        _buildHistorySection(collapsible: true),
    ];
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: GhostSpacing.contentWidthFor(
            MediaQuery.sizeOf(context).width,
          ),
        ),
        child: RefreshIndicator(
          onRefresh: _viewModel.handleRefresh,
          color: GhostColors.primary,
          backgroundColor: GhostColors.surface,
          // Sit the spinner above the composer instead of on top of it. At the
          // default displacement its circular backdrop overlaps the composer's
          // top edge, which reads as a stray disc behind the card.
          displacement: 16,
          child: NotificationListener<ScrollNotification>(
            onNotification: _isPullFromDrag,
            child: LayoutBuilder(
              builder: (context, viewport) => CustomScrollView(
                physics: Adaptive.scrollPhysics,
                // Scrolling the page puts the keyboard away.
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                slivers: [
                  if (_historyCollapsed)
                    // History folded away: see CappedPage. The cap is the
                    // viewport, or the floor when that is taller, so a small
                    // phone scrolls the page rather than squash the composer.
                    SliverToBoxAdapter(
                      child: CappedPage(
                        maxHeight: math.max(
                          viewport.maxHeight,
                          _collapsedPageFloor(context),
                        ),
                        padding: singleColumnPadding,
                        children: page,
                      ),
                    )
                  else
                    SliverPadding(
                      padding: singleColumnPadding,
                      sliver: SliverList.list(children: page),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Tablets and unfolded foldables: compose on the left, history on the right.
  ///
  /// The panes scroll independently - a long history should not push the
  /// composer off screen when the whole point of the split is keeping both in
  /// view. Pull-to-refresh lives on the history pane, since that is the side it
  /// refreshes.
  Widget _buildTwoPaneBody(BuildContext context, double width) {
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    const half = GhostSpacing.gutter / 2;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          width: _composePaneWidthFor(width),
          child: SingleChildScrollView(
            physics: Adaptive.scrollPhysics,
            // Scrolling the page puts the keyboard away.
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: EdgeInsets.fromLTRB(
              GhostSpacing.gutter,
              8,
              half,
              24 + bottomInset,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Matches the history pane's heading, so the composer and
                // the search field start on the same line.
                _buildSectionHeading('New clip'),
                const SizedBox(height: _headingGap),
                _buildPasteArea(),
                const SizedBox(height: 15),
                _buildDeviceSelector(),
                const SizedBox(height: 13),
                _buildSendButton(),
              ],
            ),
          ),
        ),
        VerticalDivider(width: 1, thickness: 1, color: GhostColors.border),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _viewModel.handleRefresh,
            color: GhostColors.primary,
            backgroundColor: GhostColors.surface,
            displacement: 16,
            child: NotificationListener<ScrollNotification>(
              onNotification: _isPullFromDrag,
              child: CustomScrollView(
                physics: Adaptive.scrollPhysics,
                // Scrolling the page puts the keyboard away.
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                slivers: [
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(
                      half,
                      8,
                      GhostSpacing.gutter,
                      24 + bottomInset,
                    ),
                    sliver: SliverList.list(
                      children: [
                        _buildLockedClipsBanner(),
                        _buildHistorySection(),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Build image preview for paste area (when clipboard contains image)
  Widget _buildImagePreview() {
    if (_viewModel.clipboardContent?.hasImage != true ||
        _viewModel.clipboardContent?.imageBytes == null) {
      return const SizedBox.shrink();
    }

    final imageBytes = _viewModel.clipboardContent!.imageBytes!;
    final mimeType = _viewModel.clipboardContent!.mimeType ?? 'unknown';
    final sizeKB = (imageBytes.length / 1024).toStringAsFixed(1);

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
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

  Widget _buildFilePreview() {
    final content = _viewModel.clipboardContent;
    if (content?.hasFile != true || content?.fileBytes == null) {
      return const SizedBox.shrink();
    }

    final filename = content!.filename ?? 'file';
    final sizeKB = (content.fileBytes!.length / 1024).toStringAsFixed(1);

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: GhostColors.surfaceLight,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: GhostColors.primaryAlpha30),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.insert_drive_file_rounded,
            size: 24,
            color: GhostColors.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  filename,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GhostTypography.body.copyWith(
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '$sizeKB KB',
                  style: GhostTypography.caption.copyWith(
                    color: GhostColors.textMuted,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
          _buildAttachmentClearButton(tooltip: 'Remove file'),
        ],
      ),
    );
  }

  /// The composer: one surface holding the text field, any staged
  /// attachment, and a toolbar.
  ///
  /// Previously a card containing a separately-bordered text field - a card
  /// inside a card - under a "Paste & Send" heading that only restated the
  /// placeholder below it. The field is borderless in EVERY state: setting
  /// only `border` left focusedBorder falling back to the theme's 2px primary
  /// outline, which lit the whole box up on focus. Focus is shown by the
  /// surface border alone.
  ///
  /// It sizes to its text: three lines empty, growing as text is added.
  /// Normally it stops at five lines and scrolls; with [grow] - in a column
  /// that bounds it - it keeps growing with its text up to the height it is
  /// given, and scrolls from there.
  Widget _buildPasteArea({bool grow = false}) {
    final sendError = _viewModel.sendErrorMessage;
    final hasAttachment =
        (_viewModel.clipboardContent?.hasFile ?? false) ||
        (_viewModel.clipboardContent?.hasImage ?? false);

    return RepaintBoundary(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: GhostColors.surface,
          borderRadius: BorderRadius.circular(GhostSpacing.surfaceRadius),
          border: Border.all(
            color: _composerFocused
                ? GhostColors.accentBorder
                : GhostColors.border,
          ),
          // No drop shadow. The handoff carries one (0 8px 28px at 19% black),
          // which reads as elevation on its light mock - but on a near-black
          // background a black shadow can only darken, so it renders as a soft
          // dark halo around the card that looks like a gradient or a patch of
          // a different background colour rather than depth. The border does
          // the separating instead.
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (hasAttachment) ...[
              const SizedBox(height: GhostSpacing.sectionTight),
              if (_viewModel.clipboardContent?.hasFile ?? false)
                _buildFilePreview(),
              if (_viewModel.clipboardContent?.hasImage ?? false)
                _buildImagePreview(),
            ],
            // Its own layer: the cursor repaints this and nothing else.
            _flexibleIf(
              grow,
              // The field scrolls its own text, and those scroll events
              // bubble. The page's keyboardDismissBehavior.onDrag does not
              // check where a drag came from, so scrolling back up through a
              // long clip put the keyboard away. Stop them here; the page's
              // own scrolling and pull-to-refresh are unaffected.
              NotificationListener<ScrollNotification>(
                onNotification: (_) => true,
                child: RepaintBoundary(
                  // Rebuilds the field only when the text crosses the handwriting
                  // limit, not per keystroke.
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _composerTooLongForPencil,
                    builder: (context, tooLong, _) => TextField(
                      key: _composerFieldKey,
                      stylusHandwritingEnabled: !tooLong,
                      controller: _pasteController,
                      focusNode: _pasteFocusNode,
                      // Blink, don't fade. The iOS default animates the cursor's
                      // opacity, which asks for a frame continuously - up to 120 a
                      // second on a ProMotion screen - for as long as the field has
                      // focus. Measured on an iPhone 15 Pro: 21% of a core with the
                      // keyboard up and nothing typed, against ~0% once dismissed.
                      // A plain blink repaints twice a second.
                      cursorOpacityAnimates: false,
                      // Phones do not unfocus on a tap elsewhere by default, so there was
                      // no way to put the keyboard away and stay on this screen.
                      onTapOutside: (_) => _pasteFocusNode.unfocus(),
                      // Sized by its text from three lines up. In the
                      // scrolling page the height is unbounded, so it stops
                      // at five. With history collapsed it is bounded by the
                      // room left on screen instead, and grows to that.
                      minLines: 3,
                      maxLines: grow ? null : 5,
                      keyboardType: TextInputType.multiline,
                      style: TextStyle(
                        fontSize: 16,
                        color: GhostColors.textPrimary,
                      ),
                      decoration: InputDecoration(
                        hintText: 'Paste or type something…',
                        hintStyle: TextStyle(color: GhostColors.textMuted),
                        contentPadding: EdgeInsets.fromLTRB(16, 16, 16, 10),
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        errorBorder: InputBorder.none,
                        focusedErrorBorder: InputBorder.none,
                      ),
                      onChanged: (value) {
                        if (_viewModel.sendErrorMessage != null) {
                          _viewModel.clearSendError();
                        }
                        // Nothing else needed here: _syncComposerLength is driven by
                        // the controller, so it covers typing and the programmatic
                        // paths (auto-paste, clear after send) alike.
                        //
                        // This used to be setState(), which rebuilt the entire screen
                        // on every keystroke - and the history list is built eagerly,
                        // so that reconstructed every _HistoryRow (each doing
                        // decryption and content detection) per character typed.
                      },
                    ),
                  ),
                ),
              ),
            ),
            Divider(height: 1, color: GhostColors.border),
            _buildComposerToolbar(),
            if (sendError != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  GhostSpacing.gutter,
                  0,
                  GhostSpacing.gutter,
                  GhostSpacing.sectionTight,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.error_outline_rounded,
                      size: 15,
                      color: GhostColors.errorLight,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Semantics(
                        liveRegion: true,
                        child: Text(
                          sendError,
                          // Collapsed, the page height is capped and
                          // _collapsedPageFloor allows this two lines; a longer
                          // message wrapping freely overflowed the column.
                          maxLines: grow ? 2 : null,
                          overflow: grow ? TextOverflow.ellipsis : null,
                          style: TextStyle(
                            fontSize: 12,
                            color: GhostColors.errorLight,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Bottom toolbar of the composer.
  ///
  /// The attach control lives inside the surface it acts on rather than
  /// floating below it, and one control covers both images and files - they
  /// were once separate buttons in different places that behaved differently,
  /// which made the distinction feel arbitrary.
  Widget _buildComposerToolbar() {
    return Padding(
      // 14 here plus Material's 2dp inset inside a zero-padding
      // TextButton.icon puts the Attach glyph at 16dp - the same left edge as
      // the text above it and the history rows below. Measured from rendered
      // pixels rather than derived, because the button's internal geometry is
      // not obvious from its API.
      padding: const EdgeInsets.fromLTRB(14, 4, 0, 5),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: TextButton.icon(
          onPressed: _showAttachSheet,
          icon: const Icon(Icons.attach_file_rounded, size: 17),
          label: const Text('Attach'),
          style: TextButton.styleFrom(
            minimumSize: const Size(GhostSpacing.minTouchTarget, 40),
            padding: EdgeInsets.zero,
            foregroundColor: GhostColors.textMuted,
            textStyle: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(GhostSpacing.thumbRadius),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDeviceSelector() {
    final targets = _viewModel.deviceTypeTargets;

    // No "Send to" caption and no platform count above the row. The chips name
    // the destinations and the button restates the choice, so both were
    // labelling something already legible.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          // Scales with the label. A horizontal ListView needs a bounded
          // height, and this was a flat 38 - so the chips inside it were
          // clipped at the bigger accessibility sizes however much room they
          // asked for, and the text showed as fragments of its own glyphs.
          height: _deviceChipRowHeight(context),
          child:
              // Suppressed during pull-to-refresh: the indicator the user
              // dragged already reports that reload. See isRefreshing.
              _viewModel.devicesLoading && !_viewModel.isRefreshing
              ? Center(
                  child: Adaptive.progressIndicator(
                    size: 18,
                    color: GhostColors.primary,
                  ),
                )
              : _viewModel.deviceError != null
              ? _buildDeviceError()
              : ListView.separated(
                  scrollDirection: Axis.horizontal,
                  physics: Adaptive.scrollPhysics,
                  // Scrolling the page puts the keyboard away.
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  itemCount: targets.length + 1,
                  separatorBuilder: (context, index) =>
                      const SizedBox(width: 8),
                  itemBuilder: (context, index) {
                    if (index == 0) {
                      return _DeviceChip(
                        label: 'All devices',
                        icon: Icons.devices_rounded,
                        isSelected: _viewModel.selectedDeviceTypes.isEmpty,
                        onTap: _viewModel.clearDeviceTypeSelection,
                      );
                    }

                    // One chip per device TYPE, not per device: the backend
                    // routes on target_device_type (a platform enum array) and
                    // cannot address an individual machine. A chip per device
                    // made two Windows PCs highlight together on one tap.
                    final target = targets[index - 1];
                    return _DeviceChip(
                      label: target.label,
                      tooltip: 'Sends to ${target.deviceNames}',
                      icon: iconForDeviceType(target.deviceType),
                      isSelected: _viewModel.selectedDeviceTypes.contains(
                        target.deviceType,
                      ),
                      onTap: () =>
                          _viewModel.toggleDeviceType(target.deviceType),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildDeviceError() {
    return GestureDetector(
      onTap: () => _viewModel.loadDevices(),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 14, color: GhostColors.errorLight),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              _viewModel.deviceError ?? 'Could not load devices',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: GhostTypography.caption.copyWith(
                color: GhostColors.textMuted,
              ),
            ),
          ),
          const Icon(Icons.refresh, size: 14, color: GhostColors.primary),
        ],
      ),
    );
  }

  Widget _buildSendButton() {
    return SizedBox(
      width: double.infinity,
      // Taller than the 38px chips above it. The size difference marks this as
      // the primary action, now that it is the only saturated accent on the
      // screen.
      height: GhostSpacing.sendButtonHeight,
      child: FilledButton.icon(
        onPressed: _viewModel.isSending ? null : _handleSend,
        icon: _viewModel.isSending
            ? const GhostLoadingIndicator.compact(color: Colors.white)
            : const Icon(Icons.send_rounded, size: 18),
        label: Text(_viewModel.isSending ? 'Sending…' : _sendButtonLabel()),
        style: FilledButton.styleFrom(
          backgroundColor: GhostColors.primary,
          disabledBackgroundColor: GhostColors.accentDisabled,
          foregroundColor: Colors.white,
          textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(GhostSpacing.buttonRadius),
          ),
        ),
      ),
    );
  }

  /// Label for the send button, naming the destination the chips selected.
  ///
  /// Counting "Devices" was wrong for the same reason the chips were: a
  /// selection is a platform, and one platform can cover several machines, so
  /// "Send to 1 Device" was a miscount whenever a type had more than one.
  String _sendButtonLabel() =>
      'Send to ${sendDestinationLabel(_viewModel.selectedDeviceTypes)}';

  /// Banner shown whenever this device holds clips it cannot decrypt.
  ///
  /// Rendered above the history list rather than inside its empty state: the
  /// locked clips are removed from the list, so if anything readable exists
  /// the list is non-empty and an empty-state message would never appear.
  Widget _buildLockedClipsBanner() {
    return ValueListenableBuilder<int>(
      valueListenable: _viewModel.undecryptableItemCount,
      builder: (context, locked, _) {
        if (locked == 0) return const SizedBox.shrink();

        return Padding(
          padding: const EdgeInsets.only(bottom: GhostSpacing.sectionTight),
          child: Material(
            color: GhostColors.primary.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(GhostSpacing.surfaceRadius),
            child: InkWell(
              borderRadius: BorderRadius.circular(GhostSpacing.surfaceRadius),
              // The banner says "Tap to enter your passphrase", so it goes to
              // the passphrase flow, not to the settings list with the control
              // somewhere on it.
              onTap: () => _navigateToSettings(openPassphraseRestore: true),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Row(
                  children: [
                    const Icon(
                      Icons.lock_outline,
                      color: GhostColors.primary,
                      size: 22,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            locked == 1
                                ? '1 clip is encrypted'
                                : '$locked clips are encrypted',
                            style: GhostTypography.body.copyWith(
                              color: GhostColors.textPrimary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Tap to enter your passphrase. It is never sent '
                            'to the server, so each device needs it once.',
                            style: GhostTypography.caption.copyWith(
                              color: GhostColors.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.chevron_right,
                      color: GhostColors.textMuted,
                      size: 20,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// History: heading, always-visible search, then one grouped list.
  ///
  /// Rows were individually floating cards, which cost a margin and a border
  /// each and made fifteen clips read as fifteen separate objects. One
  /// container with hairline dividers reads as a single list and fits far more
  /// on screen.
  /// A section title, with an optional muted [detail] after it.
  ///
  /// Shared by both panes of the two-pane layout so their titles sit on one
  /// line and the composer and search field below them start level.
  Widget _buildSectionHeading(String title, {String? detail}) {
    return Row(
      children: [
        Flexible(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: GhostTypography.headline.copyWith(fontSize: 15),
          ),
        ),
        if (detail != null) ...[
          const SizedBox(width: 7),
          Text(
            detail,
            style: GhostTypography.caption.copyWith(
              color: GhostColors.textMuted,
            ),
          ),
        ],
      ],
    );
  }

  List<ClipboardItem> get _visibleHistory {
    final items = _viewModel.filteredHistoryItems;
    return _historyFilter == _HistoryFilter.all
        ? items
        : items.where(_historyFilter.matches).toList();
  }

  /// The history heading. When [collapsible], tapping it folds the section
  /// away or back, with a chevron saying which.
  Widget _buildHistoryHeading({bool collapsible = false}) {
    final count = _visibleHistory.length;
    // Saved on this phone and not refreshed - it may be behind.
    final detail = _viewModel.showingSavedHistory
        ? '$count saved · offline'
        : '$count recent';
    final heading = _buildSectionHeading('Clipboard history', detail: detail);
    if (!collapsible) return heading;

    void toggleHistory() =>
        setState(() => _historyCollapsed = !_historyCollapsed);

    // A tap here is not a tap outside the composer: without the region its
    // onTapOutside unfocused it first, and the keyboard closed on every toggle
    // that _composerFieldKey exists to keep it open across.
    return TextFieldTapRegion(
      child: _historyHeadingButton(heading, detail, toggleHistory),
    );
  }

  /// The collapsible history heading's tap target. The label keeps the count,
  /// which collapsed is the only sign of history a screen reader gets; the
  /// action is said by the tap hint and the expanded state.
  Widget _historyHeadingButton(
    Widget heading,
    String detail,
    VoidCallback toggleHistory,
  ) {
    return Semantics(
      button: true,
      expanded: !_historyCollapsed,
      label: 'Clipboard history, $detail',
      onTapHint: _historyCollapsed ? 'Show history' : 'Hide history',
      excludeSemantics: true,
      onTap: toggleHistory,
      child: InkWell(
        onTap: toggleHistory,
        borderRadius: BorderRadius.circular(GhostSpacing.thumbRadius),
        child: ConstrainedBox(
          // A full-height touch target, though the heading is one line.
          constraints: const BoxConstraints(
            minHeight: GhostSpacing.minTouchTarget,
          ),
          child: Row(
            children: [
              Expanded(child: heading),
              Icon(
                _historyCollapsed
                    ? Icons.expand_more_rounded
                    : Icons.expand_less_rounded,
                size: 20,
                color: GhostColors.textMuted,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHistorySection({bool collapsible = false}) {
    final items = _visibleHistory;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildHistoryHeading(collapsible: collapsible),
        // The tap target already pads the collapsible heading.
        if (!collapsible) const SizedBox(height: _headingGap),
        _buildHistorySearch(),
        if (_viewModel.historyItems.isNotEmpty ||
            _historyFilter != _HistoryFilter.all) ...[
          const SizedBox(height: _headingGap),
          _buildHistoryFilters(),
        ],
        const SizedBox(height: GhostSpacing.sectionTight),
        // Suppressed during pull-to-refresh: the indicator the user dragged
        // already reports that reload. See isRefreshing.
        if (_viewModel.historyLoading && !_viewModel.isRefreshing)
          const SizedBox(
            height: 120,
            child: Center(
              child: GhostLoadingIndicator(label: 'Loading history…'),
            ),
          )
        else if (_viewModel.historyError != null)
          _buildHistoryMessage(
            icon: Icons.error_outline_rounded,
            message: _viewModel.historyError!,
          )
        else if (items.isEmpty)
          _buildHistoryMessage(
            icon: Icons.content_paste_off_outlined,
            message: _viewModel.historySearchQuery.isNotEmpty
                ? 'No clips match your search'
                : _historyFilter != _HistoryFilter.all
                ? 'No clips in this category'
                : 'Nothing here yet. Send something to get started.',
          )
        else
          DecoratedBox(
            decoration: BoxDecoration(
              color: GhostColors.surface,
              borderRadius: BorderRadius.circular(GhostSpacing.surfaceRadius),
              border: Border.all(color: GhostColors.border),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(
                GhostSpacing.surfaceRadiusInner,
              ),
              child: Column(
                children: [
                  for (var index = 0; index < items.length; index++) ...[
                    if (index > 0)
                      Divider(
                        height: 1,
                        indent: 16,
                        endIndent: 16,
                        color: GhostColors.border,
                      ),
                    _buildHistoryRow(items[index]),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildHistoryFilters() {
    return Wrap(
      spacing: 6,
      children: [
        for (final filter in _HistoryFilter.values)
          ChoiceChip(
            label: Text(filter.label),
            selected: _historyFilter == filter,
            onSelected: (_) => setState(() => _historyFilter = filter),
            showCheckmark: false,
            selectedColor: GhostColors.accentSoft,
            backgroundColor: GhostColors.surface,
            labelStyle: TextStyle(
              color: _historyFilter == filter
                  ? GhostColors.accentText
                  : GhostColors.textSecondary,
            ),
            side: BorderSide(
              color: _historyFilter == filter
                  ? GhostColors.accentBorder
                  : GhostColors.border,
            ),
          ),
      ],
    );
  }

  Widget _buildHistorySearch() {
    return RepaintBoundary(
      child: TextField(
        controller: _historySearchController,
        // Same as the composer: a fading cursor keeps frames coming while the
        // search box has focus.
        cursorOpacityAnimates: false,
        onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
        onChanged: _viewModel.filterHistoryDebounced,
        style: TextStyle(fontSize: 16, color: GhostColors.textPrimary),
        decoration: InputDecoration(
          hintText: 'Search clips…',
          hintStyle: TextStyle(color: GhostColors.textMuted),
          prefixIcon: Icon(
            Icons.search_rounded,
            size: 18,
            color: GhostColors.textMuted,
          ),
          suffixIcon: _viewModel.historySearchQuery.isEmpty
              ? null
              : IconButton(
                  icon: const Icon(Icons.close_rounded, size: 17),
                  color: GhostColors.textMuted,
                  tooltip: 'Clear search',
                  onPressed: () {
                    _historySearchController.clear();
                    _viewModel.filterHistory('');
                  },
                ),
          filled: true,
          fillColor: GhostColors.surface,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 14,
            vertical: 12,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(GhostSpacing.controlRadius),
            borderSide: BorderSide(color: GhostColors.border),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(GhostSpacing.controlRadius),
            borderSide: BorderSide(color: GhostColors.border),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(GhostSpacing.controlRadius),
            borderSide: const BorderSide(color: GhostColors.accentBorder),
          ),
        ),
      ),
    );
  }

  Widget _buildHistoryMessage({
    required IconData icon,
    required String message,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 30, horizontal: 16),
      decoration: BoxDecoration(
        color: GhostColors.surface,
        borderRadius: BorderRadius.circular(GhostSpacing.surfaceRadius),
        border: Border.all(color: GhostColors.border),
      ),
      child: Column(
        children: [
          Icon(icon, color: GhostColors.textMuted),
          const SizedBox(height: 9),
          Text(
            message,
            textAlign: TextAlign.center,
            style: GhostTypography.caption.copyWith(
              fontSize: 13,
              color: GhostColors.textMuted,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryRow(ClipboardItem item) {
    return Dismissible(
      // Keyed on the clip id, not the index, so the correct row is removed
      // when the list shifts under a realtime update.
      key: ValueKey<String>('dismiss-${item.id}'),
      // Left only. A right swipe is left free for a future action, and one
      // direction makes an accidental delete less likely on a list the user
      // scrolls constantly.
      direction: DismissDirection.endToStart,
      background: _buildDeleteBackground(),
      confirmDismiss: (_) => _confirmDeleteClip(item),
      onDismissed: (_) => _deleteClip(item),
      child: RepaintBoundary(
        key: ValueKey<String>(item.id),
        child: _HistoryRow(
          item: item,
          transformerService: _transformerService,
          clipboardRepository: _clipboardRepository,
          encryptionService: _viewModel.encryptionService,
          cachedDecryptedContent: _viewModel.decryptedContentCache[item.id],
          cachedDetectionResult: _viewModel.detectionCache[item.id],
          onContentDecrypted: (content) =>
              _viewModel.cacheDecryptedContent(item.id, content),
          onContentDetected: (result) =>
              _viewModel.cacheDetectionResult(item.id, result),
          onTap: () => _copyClip(item),
          onCopy: () => _copyClip(item),
        ),
      ),
    );
  }

  /// Copy a clip to the clipboard, with platform-appropriate confirmation.
  void _copyClip(ClipboardItem item) {
    unawaited(
      _viewModel.handleHistoryItemTap(
        item,
        sharePositionOrigin: _shareOrigin(),
        onSuccess: (msg) {
          // iOS has no system toast, so the tick IS the confirmation there -
          // fire it before the mounted check.
          Adaptive.successFeedback();
          if (mounted) {
            unawaited(showNativeToast(context, msg, icon: Icons.copy));
          }
        },
        onError: (msg) {
          if (mounted) {
            showGhostToast(
              context,
              msg,
              icon: Icons.error,
              type: GhostToastType.error,
            );
          }
        },
      ),
    );
  }

  /// Red panel revealed behind a row being swiped away.
  Widget _buildDeleteBackground() {
    return Container(
      margin: const EdgeInsets.symmetric(
        horizontal: GhostSpacing.gutter,
        vertical: 6,
      ),
      padding: const EdgeInsets.only(right: 24),
      alignment: Alignment.centerRight,
      decoration: BoxDecoration(
        color: Colors.red.shade400,
        borderRadius: BorderRadius.circular(12),
      ),
      child: const Icon(Icons.delete_outline, color: Colors.white, size: 24),
    );
  }

  /// Confirm before deleting.
  ///
  /// Deliberately not a silent swipe-to-delete: this removes the clip from the
  /// server, so it vanishes from every signed-in device, not just this phone.
  /// That is not something to do on an accidental gesture mid-scroll.
  Future<bool> _confirmDeleteClip(ClipboardItem item) async {
    Adaptive.impactFeedback();
    if (!mounted) return false;
    return Adaptive.confirm(
      context,
      title: 'Delete clip?',
      message:
          'This removes it from all your devices, not just this one. It cannot be undone.',
      confirmText: 'Delete',
      isDestructive: true,
    );
  }

  Future<void> _deleteClip(ClipboardItem item) async {
    await _viewModel.handleHistoryItemDelete(
      item,
      onSuccess: (msg) {
        if (mounted) {
          unawaited(showNativeToast(context, msg, icon: Icons.delete_outline));
        }
      },
      onError: (msg) {
        if (mounted) {
          showGhostToast(
            context,
            msg,
            icon: Icons.error,
            type: GhostToastType.error,
          );
        }
      },
    );
  }
}

/// Height of the destination chip row.
///
/// Only the label's share of the chip is scaled: the icon, the padding and the
/// border are fixed sizes and do not grow with the user's text setting, so
/// scaling the whole 38 would make the row far taller than the text needs.
double _deviceChipRowHeight(BuildContext context) {
  const labelLine = 18.0;
  const chrome = GhostSpacing.chipHeight - labelLine;
  return chrome + MediaQuery.textScalerOf(context).scale(labelLine);
}

/// Destination chip: one platform, or "All devices".
class _DeviceChip extends StatelessWidget {
  const _DeviceChip({
    required this.label,
    required this.icon,
    required this.isSelected,
    required this.onTap,
    this.tooltip,
  });

  static const _radius = BorderRadius.all(
    Radius.circular(GhostSpacing.chipRadius),
  );

  final String label;
  final IconData icon;
  final bool isSelected;
  final VoidCallback onTap;

  /// Long-press reveals the actual machines behind a platform, since the chip
  /// deliberately names the platform rather than any one device.
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final chip = Semantics(
      selected: isSelected,
      button: true,
      child: Material(
        // A tint, not a fill. A solid accent chip competed with the Send
        // button, and several selected turned the row into a block that read
        // as the loudest thing on screen - which a destination picker is not.
        color: isSelected ? GhostColors.accentSoft : GhostColors.surface,
        borderRadius: _radius,
        child: InkWell(
          onTap: onTap,
          borderRadius: _radius,
          child: Container(
            // A floor, not a fixed height. This was `height: chipHeight`, so
            // the box stayed 38 tall however large the label got and the text
            // spilled straight out of it at the bigger accessibility sizes.
            // The minimum keeps the chip exactly as it was at normal sizes and
            // lets it grow past that when the label needs the room.
            constraints: const BoxConstraints(
              minHeight: GhostSpacing.chipHeight,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: _radius,
              border: Border.all(
                color: isSelected
                    ? GhostColors.accentBorder
                    : GhostColors.border,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 15,
                  color: isSelected
                      ? GhostColors.accentText
                      : GhostColors.textMuted,
                ),
                const SizedBox(width: 7),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: isSelected
                        ? GhostColors.accentText
                        : GhostColors.textMuted,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final message = tooltip;
    return message == null ? chip : Tooltip(message: message, child: chip);
  }
}

/// History item with smart transformer detection and preview mode.
/// One row in the grouped history list.
///
/// Replaces the old floating card, which gave every clip a margin, a border
/// and a full-width 120px image preview - two screenshots filled the screen
/// and pushed everything else below the fold. A row is a 52px thumbnail, two
/// lines of preview, one metadata line and a copy button.
///
/// Still stateful for the same reason the card was: content-type detection is
/// async, and its result is cached in the ViewModel so scrolling does not
/// re-run it.
class _HistoryRow extends StatefulWidget {
  const _HistoryRow({
    required this.item,
    required this.transformerService,
    required this.clipboardRepository,
    required this.onTap,
    required this.onCopy,
    this.encryptionService,
    this.cachedDecryptedContent,
    this.cachedDetectionResult,
    this.onContentDecrypted,
    this.onContentDetected,
  });

  final ClipboardItem item;
  final ITransformerService transformerService;
  final IClipboardRepository clipboardRepository;
  final EncryptionService? encryptionService;
  final String? cachedDecryptedContent;
  final ContentDetectionResult? cachedDetectionResult;
  final ValueChanged<String>? onContentDecrypted;
  final ValueChanged<ContentDetectionResult>? onContentDetected;
  final VoidCallback onTap;
  final VoidCallback onCopy;

  @override
  State<_HistoryRow> createState() => _HistoryRowState();
}

class _HistoryRowState extends State<_HistoryRow> {
  // Compiled once, not per row per rebuild.
  static final _whitespaceRun = RegExp(r'\s+');

  ContentDetectionResult? _detectionResult;

  /// The link this clip is, if it is one. Cheap and synchronous - one trimmed
  /// string against a few patterns - so it is worked out here rather than
  /// cached in the ViewModel like the transformer result.
  ClipLink? _link;

  @override
  void initState() {
    super.initState();
    _link = clipLinkFor(widget.item);
    unawaited(_detectContentType());
  }

  @override
  void didUpdateWidget(_HistoryRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final contentChanged = widget.item.content != oldWidget.item.content;
    if (contentChanged ||
        widget.item.contentType != oldWidget.item.contentType) {
      _link = clipLinkFor(widget.item);
    }
    if (contentChanged) unawaited(_detectContentType());
  }

  Future<void> _openLink(
    BuildContext context,
    ClipLink link, {
    bool alternate = false,
  }) async {
    final failed = await openClipLink(link, alternate: alternate);
    // The tick only once it opened, as Send and Copy do: not a tick and then
    // an error toast.
    if (failed == null) {
      Adaptive.successFeedback();
    } else if (context.mounted) {
      showGhostToast(context, failed, type: GhostToastType.error);
    }
  }

  Future<void> _detectContentType() async {
    if (widget.cachedDetectionResult != null) {
      _detectionResult = widget.cachedDetectionResult;
      return;
    }
    // Content is already plaintext: getHistory()/watchHistory() run
    // _decryptItems() before items reach the UI. isEncrypted is kept as
    // metadata (the home-screen widget uses it to suppress previews), so it
    // must not be used to trigger a second decrypt here.
    final result = await widget.transformerService.detectContentType(
      widget.item.content,
    );
    if (!mounted) return;
    widget.onContentDetected?.call(result);
    setState(() => _detectionResult = result);
  }

  /// What the row shows as its preview line.
  String get _previewText {
    final item = widget.item;
    if (item.isImage) {
      return item.metadata?.originalFilename ?? 'Image';
    }
    if (item.isFile) {
      return item.metadata?.originalFilename ?? 'File';
    }
    // Collapse whitespace so a multi-line clip does not waste both lines on
    // indentation.
    // Only two lines are ever shown, so collapse the head rather than
    // rewriting up to 100KB of content on every build.
    final head = item.content.length > 300
        ? item.content.substring(0, 300)
        : item.content;
    return head.replaceAll(_whitespaceRun, ' ').trim();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final link = _link;
    final hasLeading = item.isImage || item.isFile || link != null;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: widget.onTap,
        // Long-press opens the full clip with its smart actions (JSON
        // prettify, JWT decode). Those used to render inline in the expanded
        // card; a compact row has no space for them, so they move to a sheet
        // rather than being dropped.
        onLongPress: () => _showDetail(context),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: GhostSpacing.historyRowMinHeight,
          ),
          child: Padding(
            // 16dp left, matching the composer's text inset, so every card
            // on the page shares one left edge. It was 12, which put history
            // rows 4dp to the left of everything above them and made the whole
            // stack look off-centre even though the cards are exactly centred.
            // Right is 3 so the 18px icon inside its 44px touch target lands
            // its visual edge at 16 too.
            padding: const EdgeInsets.fromLTRB(16, 13, 3, 13),
            child: Row(
              children: [
                if (hasLeading) ...[_buildLeading(), const SizedBox(width: 11)],
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _previewText,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        // The clip itself is what the row is for, so it gets
                        // the largest type on the row. 14 with default leading
                        // read cramped on a tablet, where the row is wide and
                        // the text has room it was not using; the line height
                        // matters as much as the size for the two-line case.
                        style: TextStyle(
                          fontSize: 15,
                          height: 1.35,
                          color: GhostColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 8),
                      _buildMetaLine(),
                    ],
                  ),
                ),
                if (link != null && canOpenClipLink(link))
                  ClipLinkTooltip(
                    link: link,
                    child: IconButton(
                      onPressed: () => unawaited(_openLink(context, link)),
                      icon: const Icon(Icons.open_in_new_rounded, size: 18),
                      color: GhostColors.accentText,
                      constraints: const BoxConstraints(
                        minWidth: GhostSpacing.minTouchTarget,
                        minHeight: GhostSpacing.minTouchTarget,
                      ),
                    ),
                  ),
                IconButton(
                  onPressed: widget.onCopy,
                  tooltip: 'Copy clip',
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  color: GhostColors.textMuted,
                  constraints: const BoxConstraints(
                    minWidth: GhostSpacing.minTouchTarget,
                    minHeight: GhostSpacing.minTouchTarget,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Thumbnail for an image, or a typed icon tile for a file or a link.
  Widget _buildLeading() {
    final item = widget.item;
    final link = _link;

    return Container(
      width: GhostSpacing.thumbSize,
      height: GhostSpacing.thumbSize,
      // Loosens the tile's tight constraints for its child, or an app icon
      // ignores its appIconSize and is stretched to fill the whole tile.
      alignment: Alignment.center,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: GhostColors.surfaceLight,
        borderRadius: BorderRadius.circular(GhostSpacing.thumbRadius),
      ),
      child: item.isImage
          ? CachedClipboardImage(
              item: item,
              clipboardRepository: widget.clipboardRepository,
              width: GhostSpacing.thumbSize,
              height: GhostSpacing.thumbSize,
            )
          : link != null
          ? ClipLinkGlyph(
              link: link,
              size: 23,
              appIconSize: 32,
              color: GhostColors.accentText,
            )
          : Icon(_fileIcon(item), color: GhostColors.accentText, size: 23),
    );
  }

  /// Icon for a file row, by type rather than one generic page glyph.
  ///
  /// FileTypeService already maps ContentType to an icon (PDF, doc, txt, zip,
  /// audio, video) - the row was ignoring it and drawing the same sheet of
  /// paper for everything. Falls back to the filename extension when the row
  /// was stored before type detection, or came in as fileOther.
  static IconData _fileIcon(ClipboardItem item) {
    final service = FileTypeService.instance;

    if (item.contentType != ContentType.fileOther) {
      return service.getFileIcon(item.contentType);
    }

    final filename = item.metadata?.originalFilename;
    if (filename != null && filename.contains('.')) {
      return service.getFileIcon(
        service.detectFromExtension(filename).contentType,
      );
    }
    return Icons.insert_drive_file;
  }

  /// `source • time → destination`, one compact line.
  Widget _buildMetaLine() {
    final item = widget.item;

    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 5,
      runSpacing: 3,
      children: [
        Icon(
          iconForDeviceType(item.deviceType),
          size: 12,
          color: GhostColors.textMuted,
        ),
        Text(
          platformLabel(item.deviceType),
          style: TextStyle(fontSize: 12, color: GhostColors.textMuted),
        ),
        Text('•', style: TextStyle(fontSize: 12, color: GhostColors.textMuted)),
        Text(
          timeago.format(item.createdAt, locale: 'en_short'),
          style: TextStyle(fontSize: 12, color: GhostColors.textMuted),
        ),
        Text('→', style: TextStyle(fontSize: 12, color: GhostColors.textMuted)),
        // Destination is drawn the same way as the source - icon then label -
        // so both ends of the arrow read as the same kind of thing. It was
        // previously a bare word, which made "Windows → All devices" look like
        // two unrelated pieces of information rather than a route.
        Icon(
          _iconForTargets(item.targetDeviceTypes),
          size: 12,
          color: GhostColors.accentText,
        ),
        Text(
          // Always stated, including "All devices". The old UI showed a
          // generic icon only when a clip WAS targeted, so absence had to mean
          // "went everywhere" - which no missing icon can communicate.
          _targetLabel(item.targetDeviceTypes),
          style: TextStyle(fontSize: 12, color: GhostColors.accentText),
        ),
      ],
    );
  }

  /// Icon for the destination half of the meta line.
  ///
  /// A single target gets that platform's own icon, so it matches the chip the
  /// user picked when sending. Anything broader - everywhere, or a mix of
  /// platforms - gets the generic multi-device mark, since no one platform
  /// icon would be honest about where the clip actually went.
  static IconData _iconForTargets(List<String>? targets) {
    if (targets == null || targets.isEmpty) return Icons.devices;
    if (targets.length == 1) return iconForDeviceType(targets.first);
    return Icons.devices;
  }

  static String _targetLabel(List<String>? targets) {
    if (targets == null || targets.isEmpty) return 'All devices';
    if (targets.length == 1) {
      return platformLabel(targets.first);
    }
    if (targets.length == 2) {
      return targets.map(platformLabel).join(', ');
    }
    return '${targets.length} devices';
  }

  /// A full-width outlined button above the sheet's Copy button, for opening
  /// a link clip or for its second action (Text, Find on other services).
  static Widget _sheetLinkButton({
    required Widget icon,
    required Widget label,
    required VoidCallback onPressed,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: GhostSpacing.sectionTight),
      child: SizedBox(
        width: double.infinity,
        height: GhostSpacing.sendButtonHeight,
        child: OutlinedButton.icon(
          onPressed: onPressed,
          icon: icon,
          label: label,
          style: OutlinedButton.styleFrom(
            foregroundColor: GhostColors.textPrimary,
            side: BorderSide(color: GhostColors.glassBorder),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(GhostSpacing.buttonRadius),
            ),
          ),
        ),
      ),
    );
  }

  /// Full clip in a sheet: the whole content, plus the smart actions that no
  /// longer fit in a row.
  void _showDetail(BuildContext context) {
    Adaptive.impactFeedback();
    recordDiagnostic(
      'ui',
      'Clip opened',
      data: {'chars': widget.item.content.length},
    );
    final detection = _detectionResult;
    final link = _link;

    unawaited(
      showModalBottomSheet<void>(
        context: context,
        backgroundColor: GhostColors.surface,
        showDragHandle: true,
        isScrollControlled: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(GhostSpacing.surfaceRadius),
          ),
        ),
        builder: (sheetContext) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              GhostSpacing.gutter,
              0,
              GhostSpacing.gutter,
              GhostSpacing.gutter,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (widget.item.isImage)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 260),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(
                        GhostSpacing.thumbRadius,
                      ),
                      child: CachedClipboardImage(
                        item: widget.item,
                        clipboardRepository: widget.clipboardRepository,
                      ),
                    ),
                  )
                else
                  Flexible(
                    child: SingleChildScrollView(
                      physics: Adaptive.scrollPhysics,
                      // Scrolling the page puts the keyboard away.
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      child: SelectableText(
                        widget.item.content,
                        style: TextStyle(
                          fontSize: 14,
                          color: GhostColors.textPrimary,
                        ),
                      ),
                    ),
                  ),
                if (detection != null) ...[
                  const SizedBox(height: GhostSpacing.sectionTight),
                  SmartActionButtons(
                    content: widget.item.content,
                    detectionResult: detection,
                    transformerService: widget.transformerService,
                  ),
                ],
                if (link != null && canOpenClipLink(link))
                  _sheetLinkButton(
                    icon: ClipLinkGlyph(
                      link: link,
                      size: 18,
                      color: GhostColors.accentText,
                    ),
                    label: ClipLinkActionText(link: link),
                    onPressed: () {
                      Navigator.of(sheetContext).pop();
                      unawaited(_openLink(context, link));
                    },
                  ),
                if (clipLinkAlternate(link) case final alternate?)
                  _sheetLinkButton(
                    icon: Icon(
                      clipLinkAlternateIcon(alternate),
                      size: 18,
                      color: GhostColors.accentText,
                    ),
                    label: Text(alternate.label),
                    onPressed: () {
                      Navigator.of(sheetContext).pop();
                      unawaited(_openLink(context, link!, alternate: true));
                    },
                  ),
                const SizedBox(height: GhostSpacing.sectionTight),
                SizedBox(
                  width: double.infinity,
                  height: GhostSpacing.sendButtonHeight,
                  child: FilledButton.icon(
                    onPressed: () {
                      Navigator.of(sheetContext).pop();
                      widget.onCopy();
                    },
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: const Text('Copy'),
                    style: FilledButton.styleFrom(
                      backgroundColor: GhostColors.primary,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          GhostSpacing.buttonRadius,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
