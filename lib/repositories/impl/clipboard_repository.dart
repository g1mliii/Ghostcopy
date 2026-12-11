import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:ghostcopy_agent/agent_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../models/clipboard_item.dart';
import '../../models/clipboard_limits.dart';
import '../../models/exceptions.dart';
import '../../services/clipboard_cache_manager.dart';
import '../../services/cloud_consent_service.dart';
import '../../services/encryption_service.dart';
import '../../services/history_disk_cache.dart';
import '../../services/impl/encryption_service.dart';
import '../../services/install_id.dart';
import '../../services/media_disk_cache.dart';
import '../../services/media_memory_cache.dart';
import '../../services/storage_service.dart';
import '../../services/thumbnail_disk_cache.dart';
import '../../utils/network_errors.dart';
import '../../utils/platform_label.dart';
import '../clipboard_repository.dart';

/// Implementation of ClipboardRepository with security hardening
///
/// Security Features:
/// - Input validation and sanitization
/// - Content length limits (max 100KB)
/// - Device type validation
/// - SQL injection prevention via parameterized queries
/// - RLS policy enforcement through Supabase auth
/// - Client-side end-to-end encryption (AES-256-GCM)
/// - Encrypted content stored in Supabase (admins cannot read)
///
/// **SINGLETON PATTERN**: Use ClipboardRepository.instance to prevent redundant
/// EncryptionService initialization that causes UI jank (41 frame skips).
class ClipboardRepository implements IClipboardRepository {
  /// Factory constructor for backwards compatibility and testing
  factory ClipboardRepository({
    SupabaseClient? client,
    IEncryptionService? encryptionService,
    IStorageService? storageService,
    CloudConsentService? cloudConsent,
  }) {
    // For testing with custom dependencies, create a new instance
    if (client != null ||
        encryptionService != null ||
        storageService != null ||
        cloudConsent != null) {
      return ClipboardRepository._internal(
        client: client,
        encryptionService: encryptionService,
        storageService: storageService,
        cloudConsent: cloudConsent,
      );
    }
    // Otherwise, return singleton
    return instance;
  }
  // Private constructor for singleton
  ClipboardRepository._internal({
    SupabaseClient? client,
    IEncryptionService? encryptionService,
    IStorageService? storageService,
    CloudConsentService? cloudConsent,
  }) : _client = client ?? Supabase.instance.client,
       _encryptionService = encryptionService ?? EncryptionService.instance,
       _storageService = storageService ?? StorageService.instance,
       _cloudConsent = cloudConsent ?? CloudConsentService.instance {
    _watchAccount();
  }

  // Singleton instance
  static final ClipboardRepository instance = ClipboardRepository._internal();

  final SupabaseClient _client;
  final IEncryptionService _encryptionService;
  final IStorageService _storageService;
  final CloudConsentService _cloudConsent;
  bool _encryptionInitialized = false;

  /// Resets whenever the signed-in account changes, however it changed.
  ///
  /// The explicit paths - sign-out, account switch, deletion - call [reset]
  /// themselves. A session Supabase ends on its own, such as a revoked
  /// refresh token, reaches none of them, so the previous account's caches -
  /// the thumbnails among them, plaintext even for encrypted clips - stayed on
  /// disk after it was left. Keyed on the user id, so upgrading a guest,
  /// which keeps its id, clears nothing.
  StreamSubscription<AuthState>? _accountWatch;
  String? _watchedUserId;

  /// Who the on-disk caches were last filled for, kept across launches.
  ///
  /// The watch above only sees changes within one run. A launch whose saved
  /// session was already dead starts with no user at all, so the account the
  /// caches belong to is never seen leaving - and the fresh guest that
  /// recovery then signs in inherited its thumbnails. Recording the owner
  /// lets that launch tell a new account from the one the caches were for.
  ///
  /// No owner recorded clears too. That is a fresh install, with nothing to
  /// clear, or the first launch of a version that records one - whose caches
  /// may hold a previous account's plaintext media and can be claimed for
  /// nobody. Costs the same account one re-download, once.
  static const String _cacheOwnerKey = 'media_cache_owner';

  Future<void> _claimCaches(String userId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final owner = prefs.getString(_cacheOwnerKey);
      if (owner == userId) return;
      reset();
      await prefs.setString(_cacheOwnerKey, userId);
    } on Object catch (e) {
      debugPrint('[ClipboardRepository] Could not check cache owner: $e');
    }
  }

  void _watchAccount() {
    _watchedUserId = _client.auth.currentUser?.id;
    final initial = _watchedUserId;
    if (initial != null) unawaited(_claimCaches(initial));
    _accountWatch = _client.auth.onAuthStateChange.listen(
      (state) {
        final userId = state.session?.user.id;
        if (_watchedUserId != null && userId != _watchedUserId) reset();
        _watchedUserId = userId;
        if (userId != null) unawaited(_claimCaches(userId));
      },
      onError: (Object e) =>
          debugPrint('[ClipboardRepository] Auth state stream error: $e'),
    );
  }

  /// User the loaded encryption state belongs to, so a sign-in as someone
  /// else re-keys instead of silently reusing the previous account's state.
  String? _encryptionUserId;

  /// Items in the last history load that could not be decrypted. See
  /// IClipboardRepository.undecryptableItemCount.
  final ValueNotifier<int> _undecryptableItemCount = ValueNotifier<int>(0);

  /// Downloads currently in progress, keyed by storage_path.
  ///
  /// Several widgets routinely ask for the same image at once - a history tile
  /// and an expanded preview, or two tiles across a rebuild. Without this they
  /// all miss the cache (nothing is in it yet) and each runs its own signed-URL
  /// request, R2 fetch and AES decrypt for identical bytes. Observed in the
  /// logs as the same object downloaded and "Decrypted to N bytes" twice,
  /// milliseconds apart, which is most of the first-load latency on mobile.
  ///
  /// Thumbnail builds share it under their own `thumb:` keys.
  final Map<String, Future<Uint8List?>> _inFlight =
      <String, Future<Uint8List?>>{};

  /// Bumped by [reset]. A thumbnail build that began before a sign-out must
  /// not write its plaintext preview back into caches that reset has just
  /// emptied for the account being left.
  int _cacheGeneration = 0;

  /// Storage paths deleted while their thumbnail was still being built. The
  /// build checks this before it writes, so a deleted clip's preview is not
  /// cached again after delete() removed it. Only ever holds paths with a
  /// build in flight, and each is dropped when that build finishes.
  final Set<String> _deletedWhileBuilding = <String>{};

  @override
  ValueListenable<int> get undecryptableItemCount => _undecryptableItemCount;

  // Security constants
  // Shared with the `ghostcopy` command line, which checks before sending.
  static const int maxContentLength = agentMaxTextLength; // 100KB
  static const int maxDeviceNameLength = 255;
  static const List<String> validDeviceTypes = deviceTypes;

  /// Initialize encryption with user ID (call once per session)
  Future<void> _ensureEncryptionInitialized() async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) {
      throw SecurityException('User must be authenticated for encryption');
    }

    // Keyed on the user, not just a bool. reset() runs on sign-OUT, but nothing
    // resets this on sign-IN - so after signing back in without restarting, a
    // bare `if (_encryptionInitialized) return;` skipped the re-key and left
    // the anonymous account's keyless state in place, showing every clip as
    // encrypted. EncryptionService.initialize() makes the same check itself;
    // this one keeps us from skipping the call that would perform it.
    if (_encryptionInitialized && _encryptionUserId == userId) return;

    await _encryptionService.initialize(userId);
    _encryptionInitialized = true;
    _encryptionUserId = userId;
  }

  /// Every send entry point, including headless/Finder sharing, reaches here
  /// before content can leave the device. UI gating alone cannot protect them.
  Future<bool> _encryptionForSend() async {
    await _ensureEncryptionInitialized();
    final enabled = await _encryptionService.isEnabled();
    var authorization = CloudConsentService.authorization.value;
    // Production wires this session getter at startup. Check this session
    // (renewing after a token refresh) instead of using another one's flags.
    if (CloudConsentService.currentAccessToken != null) {
      final token = _client.auth.currentSession?.accessToken;
      if (token == null) {
        throw SecurityException('Check account permission before sending.');
      }
      try {
        authorization = await _cloudConsent.authorizeSend(token);
      } on Exception catch (e) {
        if (isNetworkError(e)) rethrow;
        throw SecurityException('Check account permission before sending.');
      }
      if (_client.auth.currentSession?.accessToken != token) {
        throw SecurityException('Account changed before sending.');
      }
    }
    if (authorization != null &&
        authorization.parentManaged &&
        (!authorization.allowed || !enabled)) {
      throw SecurityException(
        'Set or restore your passphrase before sending from this parent-managed account.',
      );
    }
    return enabled;
  }

  @override
  Future<ClipboardItem> insert(ClipboardItem item) async {
    // Validate and sanitize input before sending to Supabase
    _validateClipboardItem(item);

    try {
      final userId = _requireOwner(item.userId, 'clipboard items');

      // Initialize encryption if not already done
      final isEncryptionEnabled = await _encryptionForSend();

      // Encrypt content only if encryption is enabled
      final sanitizedContent = _sanitizeContent(item.content);
      final contentToStore = isEncryptionEnabled
          ? await _encryptionService.encrypt(sanitizedContent)
          : sanitizedContent;

      // Insert into clipboard table (content is now in the same table)
      // RLS policies will enforce user_id = auth.uid()
      // Cleanup happens automatically via database trigger (no client-side overhead)
      // Use .select() to get the inserted record with generated ID
      final response = await _client
          .from('clipboard')
          .insert({
            'user_id': userId,
            'device_name': _sanitizeDeviceName(item.deviceName),
            'device_type': _validateDeviceType(item.deviceType),
            'target_device_type': item.targetDeviceTypes
                ?.map(_validateDeviceType)
                .toList(), // null = broadcast to all devices
            'content': contentToStore,
            'is_public':
                false, // Force to false for security - no public sharing
            'is_encrypted':
                isEncryptionEnabled, // Track if content is encrypted
          })
          .select()
          .single();

      // Return the inserted item with generated ID
      return ClipboardItem(
        id: response['id'].toString(),
        userId: userId,
        // The sanitized text, which is what was stored. Returning the raw
        // input meant the caller's echo differed from the row by whatever
        // _sanitizeContent trimmed.
        content: sanitizedContent,
        deviceName: item.deviceName,
        deviceType: item.deviceType,
        targetDeviceTypes: item.targetDeviceTypes,
        isEncrypted: isEncryptionEnabled,
        createdAt: DateTime.parse(response['created_at'] as String),
      );
    } catch (e) {
      _fail(e, 'insert clipboard item');
    }
  }

  @override
  Future<ClipboardItem> insertFile({
    required String userId,
    required String deviceType,
    required String? deviceName,
    required Uint8List fileBytes,
    required String mimeType,
    required ContentType contentType,
    String? originalFilename,
    int? width,
    int? height,
    List<String>? targetDeviceTypes,
  }) async {
    try {
      _requireOwner(userId, 'file items');

      if (fileBytes.length > ClipboardLimits.maxFileBytes) {
        throw ValidationException(
          'File exceeds ${ClipboardLimits.maxFileLabel} limit: '
          '${fileBytes.length} bytes',
        );
      }

      // Validate content type requires storage
      if (!contentType.requiresStorage) {
        throw ValidationException(
          'Content type must require storage, got: ${contentType.value}',
        );
      }

      // Build metadata with original filename
      final metadata = <String, dynamic>{
        'width': ?width,
        'height': ?height,
        'original_filename': ?originalFilename,
      };

      // FIXED: Upload file FIRST to avoid race condition with realtime INSERT event
      // Use timestamp for storage path (doesn't need to match database ID)
      final storageId = DateTime.now().millisecondsSinceEpoch.toString();
      final filename =
          originalFilename ??
          'file.${ContentType.fromMimeType(mimeType)?.fileExtension ?? 'bin'}';

      // Store the original payload. Thumbnail resizing belongs only in the
      // image widget: exports, drag-and-drop and receiving devices must get
      // the same bytes, dimensions and format that were selected for sending.
      var uploadBytes = fileBytes;

      // Encrypt the bytes themselves before they leave the device.
      //
      // Files and images used to be stored in the clear even with a passphrase
      // set - the comment said "too large, would exceed 10MB limit after
      // base64". That is true of the base64 string path, but encrypting raw
      // bytes costs a flat 32 bytes (IV + GCM tag), reserved under the wire cap.
      // Without this, turning on end-to-end encryption protected your text and
      // left your screenshots and documents readable to anyone with R2 access.
      //
      // Initialize FIRST. isEnabled() only reports whether a key is loaded, and
      // the key is loaded by initialize(). Asking cold answers "no encryption"
      // and uploads the bytes in the clear with is_encrypted = false -
      // permanently, and with no error. insert() and insertRichText() have
      // always initialized here; these two file paths did not, so the headless
      // `--send-file` launch (Explorer's "Send with GhostCopy", which loads no
      // history and shows no UI) uploaded every file unencrypted regardless of
      // the passphrase.
      final filesEncrypted = await _encryptionForSend();
      if (fileBytes.length >
          ClipboardLimits.maxPlaintextFileBytes(encrypted: filesEncrypted)) {
        throw ValidationException(
          'Encrypted file exceeds the ${ClipboardLimits.maxFileLabel} upload limit. Choose a slightly smaller file.',
        );
      }
      if (filesEncrypted) {
        uploadBytes = await _encryptionService.encryptBytes(uploadBytes);
        debugPrint(
          '[Repository] 🔒 Encrypted ${uploadBytes.length} bytes for upload',
        );
      }

      debugPrint(
        '[Repository] ↑ Uploading to storage (${uploadBytes.length} bytes): $filename',
      );

      // 1. Upload to Storage first
      final uploadResult = await _storageService.uploadFile(
        userId: userId,
        clipboardId: storageId,
        bytes: uploadBytes,
        filename: filename,
        mimeType: mimeType,
      );

      // 2. Insert to database with correct storage path (no placeholder, no UPDATE!)
      debugPrint('[Repository] ↑ Inserting database record');

      try {
        final response = await _client
            .from('clipboard')
            .insert({
              'user_id': userId,
              'device_name': _sanitizeDeviceName(deviceName),
              'device_type': _validateDeviceType(deviceType),
              'target_device_type': targetDeviceTypes
                  ?.map(_validateDeviceType)
                  .toList(), // null = broadcast to all devices
              // content is NOT NULL and used to hold a public r2.dev URL.
              // The bucket is private now, so that URL 401s and is worse than
              // useless - history search matches on content, so it made every
              // image match a search for "r2". The filename is what a user
              // would actually search for; the bytes live at storage_path.
              'content': originalFilename ?? filename,
              'content_type': contentType.value,
              'mime_type': mimeType,
              'file_size_bytes': uploadBytes.length,
              'storage_path': uploadResult.storagePath,
              if (metadata.isNotEmpty) 'metadata': metadata,
              // The R2 object is encrypted; the row's `content` (a filename)
              // is not, which is why this is not gated on content.
              'is_encrypted': filesEncrypted,
            })
            .select()
            .single();

        final clipId = response['id'].toString();

        debugPrint('[Repository] ✓ File uploaded successfully: $filename');

        return ClipboardItem(
          id: clipId,
          userId: userId,
          content: originalFilename ?? filename,
          deviceName: deviceName,
          deviceType: deviceType,
          targetDeviceTypes: targetDeviceTypes,
          contentType: contentType,
          storagePath: uploadResult.storagePath,
          isEncrypted: filesEncrypted,
          // Match the stored size, including encryption overhead when enabled.
          fileSizeBytes: uploadBytes.length,
          mimeType: mimeType,
          metadata: metadata.isNotEmpty
              ? ClipboardMetadata(
                  width: width,
                  height: height,
                  originalFilename: originalFilename,
                )
              : null,
          createdAt: DateTime.parse(response['created_at'] as String),
        );
      } on Exception catch (e) {
        // FIXED: Clean up orphaned storage file if database insert fails
        debugPrint(
          '[Repository] ✗ Database insert failed, cleaning up storage: $e',
        );
        try {
          await _storageService.deleteFile(uploadResult.storagePath);
          debugPrint('[Repository] ✓ Cleaned up orphaned storage file');
        } on Exception catch (deleteError) {
          debugPrint('[Repository] ⚠ Failed to clean up storage: $deleteError');
        }
        rethrow;
      }
    } catch (e) {
      _fail(e, 'insert file');
    }
  }

  @override
  Future<ClipboardItem> insertImage({
    required String userId,
    required String deviceType,
    required String? deviceName,
    required Uint8List imageBytes,
    required String mimeType,
    required ContentType contentType,
    int? width,
    int? height,
    List<String>? targetDeviceTypes,
  }) async {
    // Validate content type is an image
    if (!contentType.isImage) {
      throw ValidationException(
        'Content type must be an image type, got: ${contentType.value}',
      );
    }

    // Delegate to insertFile (convenience wrapper for backward compatibility)
    return insertFile(
      userId: userId,
      deviceType: deviceType,
      deviceName: deviceName,
      fileBytes: imageBytes,
      mimeType: mimeType,
      contentType: contentType,
      width: width,
      height: height,
      targetDeviceTypes: targetDeviceTypes,
    );
  }

  @override
  Future<ClipboardItem> insertRichText({
    required String userId,
    required String deviceType,
    required String? deviceName,
    required String content,
    required RichTextFormat format,
    List<String>? targetDeviceTypes,
  }) async {
    try {
      _requireOwner(userId, 'rich text items');

      // Validate content
      final sanitizedContent = _sanitizeContent(content);

      // Initialize encryption
      final isEncryptionEnabled = await _encryptionForSend();

      // Encrypt content if encryption is enabled
      final contentToStore = isEncryptionEnabled
          ? await _encryptionService.encrypt(sanitizedContent)
          : sanitizedContent;

      // Determine content type and mime type
      final contentType = format == RichTextFormat.html
          ? ContentType.html
          : ContentType.markdown;
      final mimeType = format == RichTextFormat.html
          ? 'text/html'
          : 'text/markdown';

      debugPrint(
        '[Repository] ↑ Inserting rich text (${format.value}, ${sanitizedContent.length} chars)',
      );

      final response = await _client
          .from('clipboard')
          .insert({
            'user_id': userId,
            'device_name': _sanitizeDeviceName(deviceName),
            'device_type': _validateDeviceType(deviceType),
            // Rich text used to ignore this entirely, so choosing "send to
            // Android only" and then pasting HTML broadcast to every device.
            'target_device_type': targetDeviceTypes
                ?.map(_validateDeviceType)
                .toList(),
            'content': contentToStore,
            'content_type': contentType.value,
            'mime_type': mimeType,
            'rich_text_format': format.value,
            'is_encrypted': isEncryptionEnabled,
          })
          .select()
          .single();

      debugPrint('[Repository] ✓ Rich text inserted successfully');

      return ClipboardItem(
        id: response['id'].toString(),
        userId: userId,
        content: sanitizedContent, // Return original unencrypted content
        deviceName: deviceName,
        deviceType: deviceType,
        targetDeviceTypes: targetDeviceTypes,
        contentType: contentType,
        mimeType: mimeType,
        richTextFormat: format,
        isEncrypted: isEncryptionEnabled,
        createdAt: DateTime.parse(response['created_at'] as String),
      );
    } catch (e) {
      _fail(e, 'insert rich text');
    }
  }

  @override
  Future<Uint8List?> downloadFile(ClipboardItem item) async {
    if (item.storagePath == null) {
      debugPrint('[Repository] ○ No storage path for item ${item.id}');
      return null;
    }

    final storagePath = item.storagePath!;

    // Serve from RAM when we already have the bytes. Downloads now go through
    // a freshly signed URL every time (the bucket is private), so nothing
    // upstream caches them - without this, scrolling history re-downloads the
    // same image from R2 on every rebuild and bills egress for it.
    final cached = MediaMemoryCache.instance.get(storagePath);
    if (cached != null) {
      debugPrint(
        '[Repository] ⚡ Cache hit: $storagePath (${cached.length} bytes)',
      );
      return cached;
    }

    // The disk lookup lives inside _resolveBytes so that it, too, is covered
    // by the in-flight join - otherwise two tiles rebuilding at once would
    // both read and decrypt the same file.
    return _joinInFlight(storagePath, () async {
      final bytes = await _resolveBytes(item, storagePath);
      // Cache the PLAINTEXT in RAM: that cache is in-process and cleared on
      // sign-out and memory pressure, so re-running AES on every hit would be
      // pure waste. The disk copy stays as stored - encrypted when the clip is.
      if (bytes != null) MediaMemoryCache.instance.put(storagePath, bytes);
      return bytes;
    });
  }

  /// Join an identical request already running rather than starting a second.
  ///
  /// [onSettled] runs once, for the request that started the work, in the
  /// same step that stops [key] counting as in flight.
  Future<Uint8List?> _joinInFlight(
    String key,
    Future<Uint8List?> Function() start, {
    void Function()? onSettled,
  }) async {
    final inFlight = _inFlight[key];
    if (inFlight != null) {
      debugPrint('[Repository] ⏳ Joining in-flight request: $key');
      return inFlight;
    }

    // Registered before any await so a concurrent caller sees it immediately.
    final future = start();
    _inFlight[key] = future;
    try {
      return await future;
    } finally {
      // remove() hands back the Future we just awaited; discarding it here is
      // the point of the cleanup.
      // ignore: unawaited_futures
      _inFlight.remove(key);
      onSettled?.call();
    }
  }

  @override
  Future<Uint8List?> loadThumbnail(ClipboardItem item) async {
    final storagePath = item.storagePath;
    if (storagePath == null || !item.isImage) return null;

    final memoryKey = _thumbnailKey(storagePath);
    final cached = MediaMemoryCache.instance.get(memoryKey);
    if (cached != null) return cached;

    // Joined like downloadFile does, so a list of tiles rebuilding at once
    // cannot all decode the same picture.
    return _joinInFlight(
      memoryKey,
      () => _resolveThumbnail(item, storagePath, memoryKey),
      onSettled: () => _deletedWhileBuilding.remove(storagePath),
    );
  }

  Future<Uint8List?> _resolveThumbnail(
    ClipboardItem item,
    String storagePath,
    String memoryKey,
  ) async {
    final generation = _cacheGeneration;
    final onDisk = await ThumbnailDiskCache.instance.get(storagePath);
    if (!_thumbnailStillWanted(storagePath, generation)) return null;
    if (onDisk != null) {
      MediaMemoryCache.instance.put(memoryKey, onDisk);
      debugPrint('[Repository] 🖼 Thumbnail disk hit: $storagePath');
      return onDisk;
    }

    // Only now is the real image needed - and this is the one time it is, for
    // this clip, on this device. _resolveBytes applies the disk cache and
    // decryption, so an encrypted clip is handled exactly as anywhere else;
    // what is written below is already plaintext.
    //
    // Not through downloadFile: that keeps the full image in the RAM cache,
    // and a list of tiles building their thumbnails would fill it with
    // full-size pictures needed for one decode each, evicting what is really
    // on screen. Taken from RAM only if something else already put it there.
    final full =
        MediaMemoryCache.instance.get(storagePath) ??
        await _joinInFlight(
          storagePath,
          () => _resolveBytes(item, storagePath),
        );
    if (full == null || full.isEmpty) return null;

    final thumbnail = await _encodeThumbnail(full);
    // Checked in the same synchronous run as the writes below, so a delete
    // or sign-out either lands first and is seen here, or lands after and
    // queues its removal behind these writes.
    if (thumbnail == null || !_thumbnailStillWanted(storagePath, generation)) {
      return null;
    }

    unawaited(ThumbnailDiskCache.instance.put(storagePath, thumbnail));
    MediaMemoryCache.instance.put(memoryKey, thumbnail);
    debugPrint(
      '[Repository] 🖼 Thumbnail built for $storagePath '
      '(${full.length} -> ${thumbnail.length} bytes)',
    );
    return thumbnail;
  }

  /// Downscale the longest edge to [ThumbnailDiskCache.maxEdge] and
  /// re-encode as PNG.
  ///
  /// Only one dimension is ever given: supplying both scales to exactly those
  /// and would distort anything that is not square. With one, the codec keeps
  /// the aspect ratio. Which one depends on the source - capping only the
  /// width let a full-page screenshot through at 512x9000 - and nothing is
  /// scaled up, so a small icon is not re-encoded larger than it came.
  static Future<Uint8List?> _encodeThumbnail(Uint8List full) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      // Handed over, not shared: instantiateImageCodecWithSize disposes it.
      final buffer = await ui.ImmutableBuffer.fromUint8List(full);
      codec = await ui.instantiateImageCodecWithSize(
        buffer,
        getTargetSize: thumbnailTargetSize,
      );
      final frame = await codec.getNextFrame();
      image = frame.image;
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      return data?.buffer.asUint8List();
    } on Exception catch (e) {
      // Not an image, or an encoding this build cannot decode. The caller
      // falls back to the full image, which is what happened before.
      debugPrint('[Repository] Thumbnail encode failed: $e');
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  /// False once the account the build started under has signed out, or the
  /// clip has been deleted.
  bool _thumbnailStillWanted(String storagePath, int generation) =>
      generation == _cacheGeneration &&
      !_deletedWhileBuilding.contains(storagePath);

  /// The decode size for a thumbnail of a [width] x [height] image.
  @visibleForTesting
  static ui.TargetImageSize thumbnailTargetSize(int width, int height) {
    const maxEdge = ThumbnailDiskCache.maxEdge;
    if (width <= maxEdge && height <= maxEdge) return ui.TargetImageSize();
    return width >= height
        ? ui.TargetImageSize(width: maxEdge)
        : ui.TargetImageSize(height: maxEdge);
  }

  /// Namespaced so a thumbnail can never be handed back by downloadFile,
  /// which looks the raw storage path up in the same RAM cache.
  String _thumbnailKey(String storagePath) => 'thumb:$storagePath';

  /// Disk cache first, network second. Returns plaintext bytes either way,
  /// and leaves the RAM cache to the caller.
  Future<Uint8List?> _resolveBytes(
    ClipboardItem item,
    String storagePath,
  ) async {
    final cached = await MediaDiskCache.instance.get(storagePath);
    if (cached != null) {
      debugPrint(
        '[Repository] 💾 Disk cache hit: $storagePath (${cached.length} bytes)',
      );
      return _decryptDownloaded(item, cached);
    }
    return _downloadAndDecrypt(item, storagePath);
  }

  /// Storage paths whose last download failed for want of a connection.
  final _offlineDownloads = <String>{};

  @override
  bool lastDownloadWasOffline(ClipboardItem item) {
    final storagePath = item.storagePath;
    return storagePath != null && _offlineDownloads.contains(storagePath);
  }

  Future<Uint8List?> _downloadAndDecrypt(
    ClipboardItem item,
    String storagePath,
  ) async {
    try {
      debugPrint('[Repository] ↓ Downloading: $storagePath');
      final timer = Stopwatch()..start();

      final raw = await _storageService.downloadFile(storagePath);
      _offlineDownloads.remove(storagePath);

      debugPrint(
        '[Repository] ✓ Downloaded: ${raw.length} bytes '
        'in ${timer.elapsedMilliseconds}ms',
      );

      // Persist the bytes EXACTLY as received - still encrypted when the clip
      // is encrypted - so a restart does not pay for this download again.
      // Fire and forget: a cache write must never delay showing the image.
      unawaited(MediaDiskCache.instance.put(storagePath, raw));

      return await _decryptDownloaded(item, raw);
    } on Exception catch (e) {
      debugPrint('[Repository] ✗ Download failed: $e');
      // Reflects this attempt only. A later failure that reached the server -
      // a 404, a refusal - must not keep reporting "no internet connection".
      if (isNetworkError(e)) {
        _offlineDownloads.add(storagePath);
      } else {
        _offlineDownloads.remove(storagePath);
      }
      return null;
    }
  }

  /// Turn raw stored bytes into plaintext.
  ///
  /// Decrypts only when the row says the object is encrypted. Objects uploaded
  /// before file encryption existed are stored in the clear and carry
  /// is_encrypted = false, so they pass straight through - this must stay keyed
  /// on the flag rather than on whether a passphrase is set.
  Future<Uint8List?> _decryptDownloaded(
    ClipboardItem item,
    Uint8List raw,
  ) async {
    if (!item.isEncrypted) return raw;

    await _ensureEncryptionInitialized();
    if (!await _encryptionService.isEnabled()) {
      debugPrint(
        '[Repository] 🔒 ${item.storagePath} is encrypted but no '
        'passphrase is set on this device',
      );
      return null;
    }
    final timer = Stopwatch()..start();
    final bytes = await _encryptionService.decryptBytes(raw);
    debugPrint(
      '[Repository] 🔓 Decrypted to ${bytes.length} bytes '
      'in ${timer.elapsedMilliseconds}ms',
    );
    return bytes;
  }

  @override
  Future<List<ClipboardItem>> searchHistory(
    String query, {
    int limit = 15,
  }) async {
    // Return all history if query is empty
    if (query.trim().isEmpty) {
      return getHistory(limit: limit);
    }

    // Validate limit parameter
    final safeLimit = _validateLimit(limit);

    try {
      debugPrint('[Repository] 🔍 Local search: "$query" (limit: $safeLimit)');

      // Get all history items (they're cached locally via watchHistory stream)
      final allItems = await getHistory(
        limit: 100,
      ); // Search more items locally

      // Lightweight local search - case-insensitive substring match
      final lowerQuery = query.toLowerCase();
      final results = allItems
          .where((item) => item.matchesQuery(lowerQuery))
          .take(safeLimit)
          .toList();

      debugPrint('[Repository] ✓ Found ${results.length} results locally');

      return results;
    } catch (e) {
      _fail(e, 'search history');
    }
  }

  @override
  Stream<List<ClipboardItem>> watchHistory({int limit = 15}) {
    // Validate limit parameter
    final safeLimit = _validateLimit(limit);

    try {
      // Get current authenticated user
      final userId = _client.auth.currentUser?.id;
      if (userId == null) {
        throw SecurityException(
          'User must be authenticated to watch clipboard history',
        );
      }

      // Subscribe to lightweight private Broadcast signals (`clipboard:<userId>`)
      // rather than Postgres Changes WAL polling, and fetch the current page via
      // getHistory() under full table RLS on initial listen and each signal.
      RealtimeChannel? channel;
      var inFlight = false;
      var refreshQueued = false;
      var closed = false;
      late final StreamController<List<ClipboardItem>> controller;

      Future<void> refresh() async {
        if (closed) return;
        if (inFlight) {
          refreshQueued = true;
          return;
        }
        inFlight = true;
        try {
          do {
            refreshQueued = false;
            if (closed || _client.auth.currentUser?.id != userId) return;
            final items = await getHistory(limit: safeLimit);
            if (!closed) controller.add(items);
          } while (refreshQueued && !closed);
        } on Exception catch (e, stack) {
          if (!closed) controller.addError(e, stack);
        } finally {
          inFlight = false;
        }
      }

      controller = StreamController<List<ClipboardItem>>(
        onListen: () {
          unawaited(refresh());
          channel = _client
              .channel(
                'clipboard:$userId',
                opts: const RealtimeChannelConfig(private: true),
              )
              .onBroadcast(
                event: '*',
                callback: (_) {
                  if (!closed) unawaited(refresh());
                },
              )
              .subscribe();
        },
        onCancel: () async {
          closed = true;
          final active = channel;
          channel = null;
          if (active != null) {
            try {
              await active.unsubscribe();
            } on Exception catch (e) {
              debugPrint(
                '[Repository] Could not unsubscribe history channel: $e',
              );
            }
          }
          if (!controller.isClosed) await controller.close();
        },
      );

      return controller.stream;
    } catch (e) {
      _fail(e, 'watch clipboard history');
    }
  }

  @override
  Future<ClipboardItem?> getById(String id) async {
    _validateId(id);

    try {
      final userId = _client.auth.currentUser?.id;
      if (userId == null) {
        throw SecurityException(
          'User must be authenticated to get a clipboard item',
        );
      }

      // One row, one decrypt. The callers that want a specific clip - a
      // notification tap, a deep link - used to fetch a page of history and
      // scan it, which meant up to 100 rows off the network and 100 AES
      // decrypts to serve a single clip on a latency-critical path.
      final response = await _client
          .from('clipboard')
          .select()
          .eq('id', id)
          .eq('user_id', userId) // Explicit filter for defense in depth
          .maybeSingle();

      if (response == null) return null;

      final items = await _parseClipboardItemsAsync([response]);
      if (items.isEmpty) return null;

      final decrypted = await _decryptItems(items);
      return decrypted.isEmpty ? null : decrypted.first;
    } catch (e) {
      _fail(e, 'get clipboard item');
    }
  }

  @override
  Future<String?> getLatestItemId() async {
    try {
      final userId = _client.auth.currentUser?.id;
      if (userId == null) {
        throw SecurityException('User must be authenticated to poll clipboard');
      }
      final row = await _client
          .from('clipboard')
          .select('id')
          .eq('user_id', userId)
          .order('created_at', ascending: false)
          .order('id', ascending: false)
          .limit(1)
          .maybeSingle();
      return row?['id'].toString();
    } catch (e) {
      _fail(e, 'poll clipboard');
    }
  }

  @override
  Future<List<ClipboardItem>> getHistory({int limit = 15}) async {
    // Validate limit parameter
    final safeLimit = _validateLimit(limit);

    try {
      // Get current authenticated user
      final userId = _client.auth.currentUser?.id;
      if (userId == null) {
        throw SecurityException(
          'User must be authenticated to get clipboard history',
        );
      }

      // Fetch history with RLS enforcement (content is now in the same table)
      final response = await _client
          .from('clipboard')
          .select()
          .eq('user_id', userId) // Explicit filter for defense in depth
          .order('created_at', ascending: false) // Newest first
          .limit(safeLimit);

      // Parse items (use isolate for large responses)
      final responseList = response as List<dynamic>;
      final items = await _parseClipboardItemsAsync(
        responseList.cast<Map<String, dynamic>>(),
      );

      final decryptedItems = await _decryptItems(items);

      // Both cache sweeps below delete everything outside the rows just
      // returned, so they are only meaningful for a full-history fetch. Sync
      // and widget paths poll with limit: 1 and limit: 5 on every realtime
      // event; pruning against those would empty the cache continuously and
      // re-download (and re-bill) every image. Only a successful full fetch
      // may prune - doing it after a failure would wipe the cache over a
      // dropped connection. Note this still prunes against the rows actually
      // returned (15 by default) while the server retains 20, so a clip that
      // falls off the client's list loses its cached bytes and would be
      // re-fetched if it ever came back.
      if (safeLimit >= _defaultHistoryLimit) {
        // Raw rows, before decryption: see HistoryDiskCache.
        _saveOfflineHistory(userId, responseList.cast<Map<String, dynamic>>());

        // Clean up orphaned cache entries (async, don't await)
        _cleanupOrphanedCache(decryptedItems);

        // Drop disk-cached media for clips that no longer exist. Both
        // stores, from one set: a thumbnail of a clip whose bytes have been
        // pruned is just as stale.
        final livePaths = decryptedItems
            .map((i) => i.storagePath)
            .whereType<String>()
            .where((p) => p.isNotEmpty)
            .toSet();
        unawaited(ThumbnailDiskCache.instance.prune(livePaths));
        unawaited(MediaDiskCache.instance.prune(livePaths));
      }

      return decryptedItems;
    } catch (e) {
      _fail(e, 'get clipboard history');
    }
  }

  /// Clean up orphaned cache entries in background
  ///
  /// Removes cached images that are no longer in visible history
  void _cleanupOrphanedCache(List<ClipboardItem> currentHistory) {
    // Run in background, don't block history fetch. Best effort: the body
    // catches its own failures.
    unawaited(
      Future(() async {
        try {
          // Get URLs of all images in current history
          final validUrls = currentHistory
              .where((item) => item.isImage && item.content.isNotEmpty)
              .map((item) => item.content)
              .toSet();

          // Clean up cache entries not in current history
          await ClipboardCacheManager.instance.cleanupOrphaned(validUrls);
        } on Exception catch (e) {
          debugPrint('[Repository] ⚠ Background cache cleanup failed: $e');
          // Swallow exception - cache cleanup is best effort
        }
      }),
    );
  }

  /// Only the phones read the offline copy back, so only they write one. A
  /// desktop keeps its history in memory for as long as it runs and would be
  /// leaving a copy of every clip on disk for nothing.
  static bool get _keepsOfflineHistory => Platform.isIOS || Platform.isAndroid;

  void _saveOfflineHistory(String userId, List<Map<String, dynamic>> rows) {
    if (!_keepsOfflineHistory) return;
    // A save queued behind a sign-out would otherwise land after the clear.
    if (_client.auth.currentUser?.id != userId) return;
    unawaited(HistoryDiskCache.instance.save(userId, rows));
  }

  @override
  Future<List<ClipboardItem>> getCachedHistory() async {
    try {
      final userId = _client.auth.currentUser?.id;
      if (userId == null) return const [];
      final rows = await HistoryDiskCache.instance.load(userId);
      if (rows.isEmpty) return const [];
      final items = _parseClipboardItems(rows)
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      // Same path as a live fetch, so an encrypted clip without a key is
      // handled - dropped or kept as a file row - exactly as it is online.
      return await _decryptItems(items);
    } on Object catch (e) {
      debugPrint('[Repository] Offline history unavailable: $e');
      return const [];
    }
  }

  /// Parse clipboard items with optional isolate for large responses
  Future<List<ClipboardItem>> _parseClipboardItemsAsync(
    List<Map<String, dynamic>> data,
  ) async {
    // For small/medium responses (<100 items), parse synchronously (Fix #23)
    // Isolate overhead makes parse slower for typical payloads
    if (data.length < 100) {
      return _parseClipboardItems(data);
    }

    // For large responses (>=100 items), parse in background isolate
    return compute(_parseClipboardItemsInIsolate, data);
  }

  @override
  Future<void> delete(String id) async {
    // Validate ID format
    _validateId(id);

    try {
      // Get current authenticated user
      final userId = _client.auth.currentUser?.id;
      if (userId == null) {
        throw SecurityException(
          'User must be authenticated to delete clipboard items',
        );
      }

      // FIXED: Fetch item first to get URL for cache cleanup
      ClipboardItem? item;
      try {
        final response = await _client
            .from('clipboard')
            .select()
            .eq('id', id)
            .eq('user_id', userId)
            .maybeSingle();

        if (response != null) {
          item = ClipboardItem.fromJson(response);
        }
      } on Exception catch (e) {
        debugPrint('[Repository] ⚠ Failed to fetch item before delete: $e');
        // Continue with deletion even if fetch fails
      }

      // Delete with RLS enforcement
      // RLS policy ensures user can only delete their own items
      //
      // Returning the row's storage_path, so cleaning its caches below does
      // not depend on the best-effort fetch above: when that failed but the
      // delete went through, the clip's plaintext thumbnail stayed on disk.
      final deletedRows = await _client
          .from('clipboard')
          .delete()
          .eq('id', id)
          .eq('user_id', userId) // Explicit filter for defense in depth
          .select('storage_path');

      // Drop the downloaded bytes for this clip from RAM and from disk. The
      // disk copy especially: it outlives the process, so without this a
      // deleted clip's image stayed readable in the profile directory
      // indefinitely. R2 itself is handled server-side by the
      // cleanup_storage_on_clipboard_delete trigger.
      final returnedPath = deletedRows.isEmpty
          ? null
          : deletedRows.first['storage_path'] as String?;
      unawaited(HistoryDiskCache.instance.remove(id));

      final deletedPath = returnedPath ?? item?.storagePath;
      if (deletedPath != null && deletedPath.isNotEmpty) {
        if (_inFlight.containsKey(_thumbnailKey(deletedPath))) {
          _deletedWhileBuilding.add(deletedPath);
        }
        MediaMemoryCache.instance
          ..remove(deletedPath)
          ..remove(_thumbnailKey(deletedPath));
        unawaited(MediaDiskCache.instance.remove(deletedPath));
        unawaited(ThumbnailDiskCache.instance.remove(deletedPath));
      }

      // FIXED: Remove from image cache if it's an image
      if (item != null && item.isImage && item.content.isNotEmpty) {
        try {
          await ClipboardCacheManager.instance.removeFile(item.content);
          debugPrint('[Repository] ✓ Removed from cache: ${item.id}');
        } on Exception catch (e) {
          debugPrint('[Repository] ⚠ Cache removal failed: $e');
          // Don't throw - cache cleanup is best effort
        }
      }
    } catch (e) {
      _fail(e, 'delete clipboard item');
    }
  }

  @override
  Future<void> cleanupOldItems({int keepCount = 15}) async {
    try {
      // Get current authenticated user
      final userId = _client.auth.currentUser?.id;
      if (userId == null) {
        throw SecurityException(
          'User must be authenticated to cleanup clipboard items',
        );
      }

      if (keepCount < 0) {
        throw ValidationException('keepCount must be non-negative');
      }
      // Bound both the response and the DELETE query string. Repeat the same
      // offset after deletion, because older rows move into that page.
      const batchSize = 100;
      while (true) {
        final batch = await _client
            .from('clipboard')
            .select('id')
            .eq('user_id', userId)
            .order('created_at', ascending: false)
            .order('id', ascending: false)
            .range(keepCount, keepCount + batchSize - 1);
        if (batch.isEmpty) break;
        await _client
            .from('clipboard')
            .delete()
            .eq('user_id', userId)
            .inFilter('id', batch.map((row) => row['id'] as Object).toList());
        if (batch.length < batchSize) break;
      }
    } catch (e) {
      _fail(e, 'cleanup old items');
    }
  }

  /// The authenticated user, verified to be [claimedUserId].
  ///
  /// Every insert path opened with its own copy of these two checks. Shared so
  /// the defense-in-depth ownership test cannot be forgotten on a new one.
  String _requireOwner(String claimedUserId, String noun) {
    final currentUserId = _client.auth.currentUser?.id;
    if (currentUserId == null) {
      throw SecurityException('User must be authenticated to insert $noun');
    }
    if (claimedUserId != currentUserId) {
      throw SecurityException('Cannot insert $noun for another user');
    }
    return currentUserId;
  }

  /// The single error boundary for every public repository method.
  ///
  /// Each method used to end with its own copy of this ladder, and the copies
  /// had already drifted: only the upload path mapped [SocketException], so an
  /// identical network failure surfaced as a [NetworkException] on one route
  /// and a stringified [RepositoryException] on another, and only `insert`
  /// decoded the Postgres constraint codes. One place to add a new error class.
  Never _fail(Object error, String operation) {
    // Domain exceptions already say exactly what went wrong.
    if (error is Exception &&
        (error is SecurityException ||
            error is ValidationException ||
            error is EncryptionException ||
            error is NetworkException)) {
      throw error;
    }

    if (error is PostgrestException) {
      // CHECK constraint violation - the content failed a database rule.
      if (error.code == '23514') {
        throw ValidationException(
          'Content validation failed: ${error.message}',
        );
      }
      // Foreign key violation - the user_id does not exist.
      if (error.code == '23503') {
        throw SecurityException('Invalid user ID');
      }
      debugPrint('[Repository] Database error: ${error.message}');
      throw RepositoryException('Database error: ${error.message}');
    }

    if (isNetworkError(error)) {
      throw NetworkException(noInternetMessage);
    }

    debugPrint('[Repository] Failed to $operation: $error');
    throw RepositoryException('Failed to $operation: $error');
  }

  // ========== Private validation and sanitization methods ==========

  /// Validates all fields of a ClipboardItem
  void _validateClipboardItem(ClipboardItem item) {
    // Validate content length and check for whitespace-only content
    if (item.content.isEmpty || item.content.trim().isEmpty) {
      throw ValidationException('Content cannot be empty');
    }
    if (item.content.length > maxContentLength) {
      throw ValidationException(
        'Content exceeds maximum length of $maxContentLength characters',
      );
    }

    // Validate device type
    _validateDeviceType(item.deviceType);

    // Validate device name length
    if (item.deviceName != null &&
        item.deviceName!.length > maxDeviceNameLength) {
      throw ValidationException(
        'Device name exceeds maximum length of $maxDeviceNameLength characters',
      );
    }

    // Validate user ID format (basic UUID validation)
    if (item.userId.isEmpty) {
      throw ValidationException('User ID cannot be empty');
    }
  }

  /// Sanitizes content to prevent injection attacks
  ///
  /// Note: Supabase uses parameterized queries which prevent SQL injection,
  /// but we sanitize to prevent other issues and enforce content policies.
  String _sanitizeContent(String content) {
    // Remove null bytes (can cause issues in some databases)
    var sanitized = content.replaceAll('\u0000', '');

    // Trim whitespace
    sanitized = sanitized.trim();

    // Validate after sanitization
    if (sanitized.isEmpty) {
      throw ValidationException('Content is empty after sanitization');
    }
    if (sanitized.length > maxContentLength) {
      throw ValidationException('Content too large after sanitization');
    }

    return sanitized;
  }

  /// Sanitizes device name
  String? _sanitizeDeviceName(String? deviceName) {
    if (deviceName == null) return null;

    // Remove null bytes and trim
    var sanitized = deviceName.replaceAll('\u0000', '').trim();

    if (sanitized.isEmpty) return null;

    // Truncate if too long
    if (sanitized.length > maxDeviceNameLength) {
      sanitized = sanitized.substring(0, maxDeviceNameLength);
    }

    return sanitized;
  }

  /// Validates and normalizes device type
  String _validateDeviceType(String deviceType) {
    final normalized = deviceType.toLowerCase().trim();

    if (!validDeviceTypes.contains(normalized)) {
      throw ValidationException(
        'Invalid device type: $deviceType. Must be one of: ${validDeviceTypes.join(", ")}',
      );
    }

    return normalized;
  }

  /// Validates limit parameter for queries
  /// Default history page size, matching [IClipboardRepository.getHistory].
  ///
  /// A fetch of at least this many rows is treated as a full-history fetch and
  /// is the only kind allowed to prune the media caches.
  static const int _defaultHistoryLimit = 15;

  int _validateLimit(int limit) {
    if (limit < 1) {
      throw ValidationException('Limit must be at least 1');
    }
    if (limit > 1000) {
      throw ValidationException('Limit cannot exceed 1000');
    }
    return limit;
  }

  /// Validates ID format
  void _validateId(String id) {
    if (id.isEmpty) {
      throw ValidationException('ID cannot be empty');
    }
    // Basic validation - ID should be numeric (bigint)
    if (int.tryParse(id) == null) {
      throw ValidationException('Invalid ID format');
    }
  }

  /// Parses raw JSON data into ClipboardItem list
  /// Content is now in the same table (no more join needed)
  static List<ClipboardItem> _parseClipboardItems(
    List<Map<String, dynamic>> data,
  ) {
    // Skip rows that will not parse instead of failing the batch. The catch
    // below used to throw, which the comment said was "continue with other
    // items" but was not: one malformed row aborted the whole history load,
    // and because watchHistory() runs this inside .asyncMap, that throw became
    // a stream error that permanently killed realtime sync for the session.
    final items = <ClipboardItem>[];
    var skipped = 0;

    for (final json in data) {
      try {
        // Extract encrypted content directly from clipboard table
        final encryptedContent = json['content'] as String?;

        // If no content found, throw error
        if (encryptedContent == null) {
          throw RepositoryException(
            'No content found for clipboard item ${json['id']}',
          );
        }

        final targetDeviceTypes = ClipboardItem.parseTargetDeviceTypes(
          json['target_device_type'],
        );

        // Parse content_type (default to text for backwards compatibility)
        final contentTypeStr = json['content_type'] as String? ?? 'text';
        final contentType = ContentType.fromString(contentTypeStr);

        // Parse rich_text_format if present
        final richTextFormatStr = json['rich_text_format'] as String?;
        final richTextFormat = richTextFormatStr != null
            ? RichTextFormat.fromString(richTextFormatStr)
            : null;

        // Parse metadata if present
        final metadataJson = json['metadata'] as Map<String, dynamic>?;
        final metadata = metadataJson != null
            ? ClipboardMetadata.fromJson(metadataJson)
            : null;

        // Create ClipboardItem with content directly from clipboard table
        final item = ClipboardItem(
          id: json['id'].toString(),
          userId: json['user_id'] as String,
          content: encryptedContent, // This may be encrypted or plaintext
          deviceName: json['device_name'] as String?,
          deviceType: json['device_type'] as String,
          targetDeviceTypes: targetDeviceTypes,
          isPublic: json['is_public'] as bool? ?? false,
          isEncrypted: json['is_encrypted'] as bool? ?? false,
          contentType: contentType,
          storagePath: json['storage_path'] as String?,
          fileSizeBytes: json['file_size_bytes'] as int?,
          mimeType: json['mime_type'] as String?,
          metadata: metadata,
          richTextFormat: richTextFormat,
          createdAt: DateTime.parse(json['created_at'] as String),
        );

        items.add(item);
      } on Object catch (e) {
        // Object, not Exception: a bad cast throws TypeError, which is an
        // Error - and that is the most likely way a row fails to parse.
        skipped++;
        debugPrint('[Repository] ⚠ Skipping unparseable row ${json['id']}: $e');
      }
    }

    if (skipped > 0) {
      debugPrint('[Repository] ⚠ Skipped $skipped unparseable row(s)');
    }

    return items;
  }

  /// Decrypt clipboard items content (only if encrypted)
  Future<List<ClipboardItem>> _decryptItems(List<ClipboardItem> items) async {
    // canDecrypt gates every item below, because EncryptionService.decrypt()
    // returns its input UNCHANGED when no key is loaded
    // (encryption_service.dart: `if (_keyBytes == null) return ciphertext;`)
    // rather than throwing. Without this an encrypted item on a device with no
    // passphrase sails through as "successfully decrypted" and the raw
    // `IV:ciphertext` string is rendered in history, copied to the clipboard,
    // and shown in the widget.
    //
    // Resolving it must not throw: this runs inside watchHistory()'s asyncMap,
    // so ANY throw here becomes a stream error that terminates the realtime
    // subscription for good. A momentarily-null session during a token refresh
    // is not a reason to kill sync - treat it as "cannot decrypt right now"
    // and show whatever is readable.
    var canDecrypt = false;
    try {
      await _ensureEncryptionInitialized();
      canDecrypt = await _encryptionService.isEnabled();
    } on Exception catch (e) {
      debugPrint('[Repository] Encryption unavailable for this batch: $e');
    }

    final decryptedItems = <ClipboardItem>[];
    var undecryptable = 0;

    for (final item in items) {
      try {
        // For file and image rows, is_encrypted describes the R2 OBJECT, not
        // the row's `content` - which holds the filename in the clear so it
        // stays searchable. Running decrypt() over a filename would throw and
        // silently drop every image from history the moment encryption was
        // enabled. The bytes are decrypted in downloadFile() instead.
        final isStoredObject = (item.storagePath ?? '').isNotEmpty;

        if (item.isEncrypted && !canDecrypt) {
          undecryptable++;
          // Text rows are dropped: their content IS the ciphertext and there
          // is nothing meaningful to show. File and image rows are kept - the
          // row itself holds a readable filename, size and timestamp, and only
          // the bytes in R2 are unreadable. Hiding them would make files
          // silently disappear from history the moment encryption was enabled
          // on another device.
          if (!isStoredObject) continue;
        }

        // Only decrypt if item is marked as encrypted
        final contentToShow = (item.isEncrypted && !isStoredObject)
            ? await _encryptionService.decrypt(item.content)
            : item.content; // Return plaintext as-is

        decryptedItems.add(
          ClipboardItem(
            id: item.id,
            userId: item.userId,
            content: contentToShow,
            deviceName: item.deviceName,
            deviceType: item.deviceType,
            targetDeviceTypes: item.targetDeviceTypes,
            isEncrypted: item.isEncrypted,
            contentType: item.contentType,
            storagePath: item.storagePath,
            fileSizeBytes: item.fileSizeBytes,
            mimeType: item.mimeType,
            metadata: item.metadata,
            richTextFormat: item.richTextFormat,
            createdAt: item.createdAt,
          ),
        );
      } on Exception catch (e) {
        debugPrint('Failed to decrypt item ${item.id}: $e');
        // Skip items that fail to decrypt, but COUNT them. Dropping them
        // silently meant a user signing in on a new device (or with a
        // mismatched passphrase) saw a completely empty history with no
        // explanation - the content is there, it just cannot be opened.
        //
        // Catches Exception, not just EncryptionException: decrypt() also
        // throws FormatException on a payload that is not valid base64 (a row
        // written before the current format, say). That is not an
        // EncryptionException, so it escaped this handler, propagated through
        // asyncMap and permanently killed the realtime stream - one unreadable
        // row took down sync for the whole session.
        undecryptable++;
        continue;
      }
    }

    _undecryptableItemCount.value = undecryptable;
    if (undecryptable > 0) {
      debugPrint(
        '[Repository] ⚠️ $undecryptable encrypted item(s) could not be '
        'decrypted - passphrase missing or does not match',
      );
    }
    return decryptedItems;
  }

  /// Get clipboard count for the current authenticated user
  @override
  Future<int> getClipboardCountForCurrentUser() async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) return 0;

    try {
      final response = await _client
          .from('clipboard')
          .select('id')
          .eq('user_id', userId)
          .count();

      // The count method returns a PostgrestQueryResponse with count property
      return response.count;
    } on RepositoryException {
      rethrow;
    } on Exception catch (e) {
      debugPrint('[ClipboardRepository] Error getting clipboard count: $e');
      // An unknown count must never authorize leaving a guest account.
      throw RepositoryException(
        'Unable to check your saved clips. Please try signing in again.',
      );
    }
  }

  /// Dispose resources to prevent memory leaks
  /// NOTE: Since this is a singleton, this should rarely be called.
  /// EncryptionService is also a singleton and should not be disposed.
  @override
  /// Reset repository state for user switch or sign out
  @override
  void reset() {
    debugPrint('[ClipboardRepository] Resetting repository state');
    _cacheGeneration++;
    _encryptionInitialized = false;
    _encryptionUserId = null;
    // Belongs to the signed-out user's history. Leaving it set would show the
    // next user a "N encrypted clips" prompt for clips that are not theirs.
    _undecryptableItemCount.value = 0;
    // Same reasoning for the downloaded bytes, in RAM and on disk. The disk
    // copy especially: it outlives the process, and for an account without
    // encryption enabled those bytes are plaintext media sitting in the
    // profile directory. Signing out must not leave them for the next user.
    MediaMemoryCache.instance.clear();
    unawaited(MediaDiskCache.instance.clear());
    // Plaintext previews of this account's clips; they must not outlive it.
    unawaited(ThumbnailDiskCache.instance.clear());
    // The offline copy of the history itself - the clips, not just previews.
    unawaited(HistoryDiskCache.instance.clear());
  }

  @override
  void dispose() {
    // NOTE: EncryptionService is a singleton - do NOT dispose it here
    unawaited(_accountWatch?.cancel());
    _accountWatch = null;
    _encryptionInitialized = false;
    _encryptionUserId = null;
    _undecryptableItemCount.value = 0;
  }

  /// Gets current device type based on platform
  static String getCurrentDeviceType() {
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isLinux) return 'linux';
    throw UnsupportedError('Unsupported platform');
  }

  /// Gets current device name
  /// Resolved once. The hostname does not change while the app runs, and this
  /// is read on every send and on every realtime callback.
  static String? _cachedDeviceName;
  static bool _deviceNameResolved = false;

  /// Resolve the device name once, before anything reads it.
  ///
  /// [getCurrentDeviceName] is synchronous and read on every send and every
  /// realtime callback, but a phone's model name only comes back
  /// asynchronously. Called from main() so the answer is cached before the
  /// first send; if it is skipped the synchronous getter still returns a
  /// usable fallback, just a generic one.
  static Future<void> initializeDeviceName() async {
    if (_deviceNameResolved) return;

    // Desktop is handled by the fallback at the end: it has a hostname, which
    // is already specific to the machine and is what the user calls it, and
    // neither branch below fires there. It had its own early return, which did
    // nothing the fallback does not.
    try {
      final info = DeviceInfoPlugin();
      String? name;

      if (Platform.isAndroid) {
        final android = await info.androidInfo;
        // "Pixel 8" rather than "sdk_gphone64_arm64": model is what the user
        // would call it, and brand disambiguates identical model numbers
        // across manufacturers.
        final model = android.model.trim();
        final brand = android.brand.trim();
        final installId = await getOrCreateInstallId();
        if (model.isNotEmpty) {
          final label = model.toLowerCase().startsWith(brand.toLowerCase())
              ? model
              : '${_capitalize(brand)} $model'.trim();
          name = '$label · ${installId.substring(0, 8)}';
        }
      } else if (Platform.isIOS) {
        final ios = await info.iosInfo;
        // What the user called the phone - "Subaig's iPhone" - through the
        // user-assigned-device-name entitlement (Runner.entitlements). Without
        // it iOS 16+ returns only the model ("iPhone"), which is what a build
        // signed without the entitlement still shows. The suffix stays either
        // way: the unique index is on the name, and two phones can share one
        // ("iPhone", or two both set up as "Subaig's iPhone"); one would
        // overwrite the other's row and push token. Device.displayName hides
        // it. DeviceService uses the stable suffix to rename the existing row
        // in place, including when notification permission is denied.
        final model = ios.utsname.machine.trim();
        final readable = ios.name.trim();
        final stableId =
            ios.identifierForVendor ?? await getOrCreateInstallId();
        final shortId = stableId.replaceAll('-', '');
        final label = readable.isNotEmpty ? readable : model;
        name = label.isNotEmpty
            ? '$label · ${shortId.substring(0, min(8, shortId.length))}'
            : null;
      }

      if (name != null && name.isNotEmpty) {
        _cachedDeviceName = name;
        _deviceNameResolved = true;
        debugPrint('[Repository] Device name resolved: $name');
        return;
      }
    } on Object catch (e) {
      // Never fatal: a generic name still works, it just collides with another
      // device of the same platform.
      debugPrint('[Repository] Could not read device info: $e');
    }

    // Fall through to the platform-label fallback.
    getCurrentDeviceName();
  }

  static String _capitalize(String value) =>
      value.isEmpty ? value : value[0].toUpperCase() + value.substring(1);

  /// Whether a clip sent by [senderName] to [targets] is this device's to
  /// receive. Desktop and mobile both ask this before copying a clip unasked,
  /// so the rule lives in one place: they had drifted apart once already.
  ///
  /// The sender check is a plain inequality: a device never receives its own
  /// clip, and an unnamed sender is someone else unless this device is
  /// unnamed too. Null or empty targets mean every device - an empty list is
  /// never a deliberate "nobody".
  ///
  /// Known limit: devices are told apart by name, so two machines sharing a
  /// hostname, or two phones of the same platform, do not receive from each
  /// other. Fixing that needs a device id on the clipboard row.
  static bool isForThisDevice(String? senderName, List<String>? targets) =>
      senderName != getCurrentDeviceName() &&
      (targets == null ||
          targets.isEmpty ||
          targets.contains(getCurrentDeviceType()));

  static String? getCurrentDeviceName() {
    if (_deviceNameResolved) return _cachedDeviceName;

    _deviceNameResolved = true;
    try {
      // Try to get hostname (available on desktop platforms)
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        final hostname = Platform.localHostname;
        _cachedDeviceName = hostname.isNotEmpty ? hostname : null;
      } else {
        // Mobile has no hostname to read, and this used to return null - so
        // every clip sent from a phone landed with device_name NULL and the
        // history could not say where it came from. DeviceService already
        // falls back to this exact string when registering the device, so
        // using it here keeps the clipboard row and the devices row agreeing.
        //
        // This is a placeholder, not an identity: two phones on the same
        // platform both answer "Android Device". See the note on
        // registerCurrentDevice - the devices table is uniquely keyed on
        // (user_id, device_type, device_name), so telling them apart needs a
        // real per-device name, which is a larger change.
        _cachedDeviceName = '${platformLabel(getCurrentDeviceType())} Device';
      }
    } on Exception {
      // Handle any exceptions when accessing hostname
      _cachedDeviceName = null;
    }
    return _cachedDeviceName;
  }
}

/// Top-level function for clipboard items parsing in isolate
/// Must be top-level to work with compute()
List<ClipboardItem> _parseClipboardItemsInIsolate(
  List<Map<String, dynamic>> data,
) {
  return ClipboardRepository._parseClipboardItems(data);
}
