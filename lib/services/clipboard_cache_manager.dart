import 'package:flutter/foundation.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:path/path.dart' as path;

/// Custom cache manager for clipboard images with aggressive cleanup
///
/// Features:
/// - Max [_maxCacheObjects] cached images (lightweight for background app)
/// - 1-day expiry (vs default 7 days)
/// - Synced with clipboard history (auto-cleanup on delete)
/// - Orphan removal on history refresh, via [cleanupOrphaned]
///
/// Usage:
/// ```dart
/// final cacheManager = ClipboardCacheManager.instance;
/// await cacheManager.removeFile(url); // Delete specific image
/// await cacheManager.cleanupOrphaned(validUrls); // Remove unused cache
/// ```
// ignore: prefer_constructors_over_static_methods
class ClipboardCacheManager {
  /// Singleton instance via factory constructor
  factory ClipboardCacheManager() {
    _instance ??= ClipboardCacheManager._();
    return _instance!;
  }

  ClipboardCacheManager._() {
    // Initialize cache manager once
    _initCacheManager();
  }

  static ClipboardCacheManager? _instance;
  late final CacheManager _cacheManager;
  late final JsonCacheInfoRepository _infoRepository;

  /// Upper bound the library enforces on its own. Named so the log lines and
  /// the stats below cannot drift from the configured value the way the old
  /// hardcoded "20" in those messages had.
  static const int _maxCacheObjects = 10;

  /// Static accessor for convenience
  // ignore: prefer_constructors_over_static_methods
  static ClipboardCacheManager get instance => ClipboardCacheManager();

  /// Initialize cache manager (called once in constructor)
  void _initCacheManager() {
    // Held as a field, not constructed inline: CacheStore keeps its repository
    // private, so this is the only handle on what the cache is actually
    // tracking - which orphan cleanup needs in order to delete anything.
    _infoRepository = JsonCacheInfoRepository(
      databaseName: 'ghostcopy_image_cache',
    );

    _cacheManager = CacheManager(
      Config(
        'ghostcopy_clipboard_images',
        stalePeriod: const Duration(days: 1), // 1 day instead of 7
        maxNrOfCacheObjects: _maxCacheObjects,
        repo: _infoRepository,
        fileService: HttpFileService(),
      ),
    );
  }

  /// Every URL the cache is currently tracking.
  ///
  /// open() is reference-counted by the repository, so calling it here shares
  /// the connection CacheStore already holds rather than opening a second one.
  Future<List<String>> _trackedUrls() async {
    await _infoRepository.open();
    final objects = await _infoRepository.getAllObjects();
    return objects.map((object) => object.url).toList();
  }

  /// Custom cache manager with lightweight configuration
  CacheManager get cacheManager => _cacheManager;

  /// Remove a single image from cache by URL
  ///
  /// Call this when a clipboard item is deleted
  Future<void> removeFile(String url) async {
    try {
      if (url.isEmpty) return;

      await cacheManager.removeFile(url);
      debugPrint('[ClipboardCache] ✓ Removed from cache: ${_shortUrl(url)}');
    } on Exception catch (e) {
      debugPrint('[ClipboardCache] ⚠ Failed to remove from cache: $e');
      // Don't throw - cache cleanup is best effort
    }
  }

  /// Remove cached images whose clipboard item is gone from history.
  ///
  /// [validUrls] is the set of URLs that should survive; everything the cache
  /// is tracking that is not in it gets dropped.
  ///
  /// This used to log three lines and delete nothing, on the reasoning that the
  /// library's size cap and expiry would get there eventually. They do not do
  /// the same job: a deleted clip's image stayed readable on disk for up to a
  /// day, and the cap only evicts once the cache is already full.
  Future<void> cleanupOrphaned(Set<String> validUrls) async {
    try {
      final orphans = (await _trackedUrls())
          .where((url) => url.isNotEmpty && !validUrls.contains(url))
          .toSet();

      if (orphans.isEmpty) {
        debugPrint('[ClipboardCache] ✓ No orphaned cache entries');
        return;
      }

      for (final url in orphans) {
        await cacheManager.removeFile(url);
      }

      debugPrint(
        '[ClipboardCache] 🧹 Removed ${orphans.length} orphaned entr'
        '${orphans.length == 1 ? 'y' : 'ies'}',
      );
    } on Exception catch (e) {
      debugPrint('[ClipboardCache] ⚠ Orphan cleanup failed: $e');
      // Don't throw - cleanup is best effort
    }
  }

  /// Shorten URL for logging (show filename only)
  String _shortUrl(String url) {
    try {
      final uri = Uri.parse(url);
      return path.basename(uri.path);
    } on Exception {
      return url.substring(0, url.length > 50 ? 50 : url.length);
    }
  }
}
