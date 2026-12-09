import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:tayra/core/api/api_client.dart';
import 'package:tayra/core/api/api_utils.dart';
import 'package:tayra/core/api/models.dart';
import 'package:tayra/core/cache/cache_database.dart';
import 'package:tayra/core/cache/image_integrity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tayra/core/analytics/analytics.dart';

/// Isolate entry for decoding large metadata JSON off the UI thread.
Map<String, dynamic>? _decodeJsonMapIsolate(String jsonStr) {
  try {
    final parsed = jsonDecode(jsonStr);
    if (parsed is Map<String, dynamic>) return parsed;
    if (parsed is Map) return Map<String, dynamic>.from(parsed);
  } catch (_) {}
  return null;
}

/// Isolate entry for encoding large metadata maps off the UI thread.
String _encodeJsonMapIsolate(Map<String, dynamic> data) => jsonEncode(data);

/// Payloads larger than this are json-decoded/encoded via [compute].
const int _kLargeJsonThresholdBytes = 48 * 1024;

/// Cache types for different kinds of data
enum CacheType {
  album,
  artist,
  track,
  playlist,
  recentAlbums,
  recentArtists,
  searchResults,
  tags,
  radio,
  channel,
  library,
}

/// File types for cached files
enum FileType { audio, coverArt }

/// Configuration for cache limits
class CacheConfig {
  /// Maximum total cache size in bytes (default: 500 MB)
  final int maxTotalSizeBytes;

  /// Maximum size for audio files in bytes (default: 300 MB)
  final int maxAudioSizeBytes;

  /// Maximum size for metadata and images in bytes (default: 200 MB)
  final int maxMetadataSizeBytes;

  const CacheConfig({
    // Use decimal bytes for alignment with UI slider (1 MB = 1,000,000 bytes)
    this.maxTotalSizeBytes = 500 * 1000000, // 500 MB
    this.maxAudioSizeBytes = 300 * 1000000, // 300 MB
    this.maxMetadataSizeBytes = 200 * 1000000, // 200 MB
  });

  /// Load config from SharedPreferences
  static Future<CacheConfig> load() async {
    final prefs = await SharedPreferences.getInstance();
    // Read stored preference. Older versions mistakenly stored the value in
    // bytes instead of MB — detect that and normalize to MB.
    final rawValue = prefs.getInt('cache_max_size_mb');
    int maxSizeMB;
    if (rawValue == null) {
      maxSizeMB = 500;
    } else if (rawValue > 1000000) {
      // Looks like bytes were stored. Older versions used base-1024 when
      // converting MB->bytes (MB * 1024 * 1024). Detect that and recover
      // the original MB if possible, otherwise fall back to decimal MB.
      final mbFromBinary = rawValue / (1024 * 1024);
      final roundedBinary = mbFromBinary.roundToDouble();
      if ((mbFromBinary - roundedBinary).abs() < 0.01) {
        // Very close to an integer — assume it was binary MB
        maxSizeMB = roundedBinary.toInt();
      } else {
        // Otherwise treat stored value as decimal bytes
        maxSizeMB = (rawValue / 1000000).round();
      }
    } else {
      maxSizeMB = rawValue;
    }

    // Convert MB (decimal) to bytes
    final maxTotalBytes = maxSizeMB * 1000000;

    // Allocate 60% to audio, 40% to metadata/images
    final maxAudioBytes = (maxTotalBytes * 0.6).toInt();
    final maxMetadataBytes = (maxTotalBytes * 0.4).toInt();

    return CacheConfig(
      maxTotalSizeBytes: maxTotalBytes,
      maxAudioSizeBytes: maxAudioBytes,
      maxMetadataSizeBytes: maxMetadataBytes,
    );
  }

  /// Save config to SharedPreferences
  static Future<void> save(int maxSizeMB) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('cache_max_size_mb', maxSizeMB);
  }
}

/// Main cache manager with LRU eviction
class CacheManager {
  final CacheDatabase _db = CacheDatabase.instance;
  CacheConfig _config = const CacheConfig();
  // Queue used to serialize calls to the eviction routine. Multiple
  // concurrent writes may call the eviction logic; chaining via this
  // future ensures only one eviction runs at a time and avoids races.
  Future<void> _enforceQueue = Future.value();

  /// Pending LRU touch timestamps keyed by cache_key. Flushed in batches so
  /// every metadata *read* does not immediately issue a SQLite write (which
  /// contended with scrolling UI work).
  final Map<String, int> _pendingLastAccessed = {};
  Timer? _lastAccessedFlushTimer;
  static const Duration _lastAccessedFlushInterval = Duration(seconds: 5);

  final StreamController<int> _removedAudioTrackIds =
      StreamController<int>.broadcast();

  /// Track ids whose last cached audio file was just deleted through
  /// [deleteFile] — in practice by eviction, which runs here out of sight of
  /// the code that tracks "which tracks are downloaded" in memory.
  Stream<int> get removedAudioTrackIds => _removedAudioTrackIds.stream;

  /// Monotonic counter for staging temp filenames during atomic [putFile].
  int _putFileSeq = 0;

  /// Incremented whenever [clearAll] runs so downstream services (such as
  /// [AudioCacheService]) can discard stale in-memory path memos.
  int _clearGeneration = 0;
  int get clearGeneration => _clearGeneration;

  /// Optional cache root directory override for unit tests.
  @visibleForTesting
  Directory? debugCacheRootDir;

  // Singleton pattern
  CacheManager._();
  static final CacheManager instance = CacheManager._();

  /// Initialize the cache manager — loads config only.
  ///
  /// Call [backgroundInitialize] after the app is visible to perform the
  /// more expensive reconcile + eviction steps without blocking the splash.
  /// On web, offline cache is disabled (online-only).
  Future<void> initialize() async {
    if (kIsWeb) {
      _config = const CacheConfig();
      return;
    }
    _config = await CacheConfig.load();
  }

  /// Run the expensive startup work in the background after the app is
  /// visible.  Safe to call after [initialize] has completed.
  Future<void> backgroundInitialize() async {
    if (kIsWeb) return;
    // Reconcile any files left on disk with the DB in case previous runs
    // copied files but failed to insert DB rows (prevents cached files from
    // being invisible to the UI).
    try {
      await reconcileAudioFiles();
    } catch (e) {
      debugPrint('CacheManager: reconcileAudioFiles failed: $e');
    }
    // Purge legacy hashCode-keyed cover art (which may include corrupted JPEGs
    // from the pre-fix temp-file race), stale staging files, and any corrupt
    // or orphaned cover files on disk.
    try {
      await reconcileAndValidateCoverArt();
    } catch (e) {
      debugPrint('CacheManager: reconcileAndValidateCoverArt failed: $e');
    }
    // After reconciling files that may have been left on disk, ensure the
    // cache size limits are enforced. This handles the case where files
    // existed on disk (or old DB rows) and the total size now exceeds the
    // configured limit on startup.
    try {
      await _enforceLimit();
    } catch (e) {
      debugPrint('CacheManager: _enforceLimit failed during initialize: $e');
    }
  }

  /// Update cache configuration
  Future<void> updateConfig(int maxSizeMB) async {
    await CacheConfig.save(maxSizeMB);
    _config = await CacheConfig.load();
    await _enforceLimit();
  }

  // ── Metadata cache operations ──────────────────────────────────────────

  void _scheduleLastAccessedTouch(String key) {
    _pendingLastAccessed[key] = DateTime.now().millisecondsSinceEpoch;
    _lastAccessedFlushTimer ??= Timer(
      _lastAccessedFlushInterval,
      () => unawaited(_flushLastAccessed()),
    );
  }

  /// Flush batched LRU timestamps. Safe to call multiple times.
  Future<void> _flushLastAccessed() async {
    _lastAccessedFlushTimer?.cancel();
    _lastAccessedFlushTimer = null;
    if (_pendingLastAccessed.isEmpty) return;

    final batch = Map<String, int>.from(_pendingLastAccessed);
    _pendingLastAccessed.clear();

    try {
      final db = await _db.database;
      final batchOp = db.batch();
      for (final entry in batch.entries) {
        batchOp.update(
          'cache_metadata',
          {'last_accessed': entry.value},
          where: 'cache_key = ?',
          whereArgs: [entry.key],
        );
      }
      await batchOp.commit(noResult: true);
    } catch (e) {
      debugPrint('CacheManager: flush last_accessed failed: $e');
      // Re-queue failed touches so they are not lost forever.
      batch.forEach((k, v) => _pendingLastAccessed.putIfAbsent(k, () => v));
    }
  }

  Future<Map<String, dynamic>?> _decodeMetadataJson(String jsonStr) async {
    if (jsonStr.length < _kLargeJsonThresholdBytes) {
      return _decodeJsonMapIsolate(jsonStr);
    }
    return compute(_decodeJsonMapIsolate, jsonStr);
  }

  Future<String> _encodeMetadataJson(Map<String, dynamic> data) async {
    // Prefer isolate for paginated payloads and albums that embed tracks.
    final results = data['results'];
    final tracks = data['tracks'];
    final isLarge =
        (results is List && results.length >= 10) ||
        (tracks is List && tracks.length >= 20);
    if (!isLarge) {
      return jsonEncode(data);
    }
    try {
      return await compute(_encodeJsonMapIsolate, data);
    } catch (_) {
      return jsonEncode(data);
    }
  }

  /// Get metadata from cache
  Future<Map<String, dynamic>?> getMetadata(String key) async {
    if (kIsWeb) return null;
    final db = await _db.database;
    final results = await db.query(
      'cache_metadata',
      where: 'cache_key = ?',
      whereArgs: [key],
    );

    if (results.isEmpty) return null;

    final row = results.first;
    final expiresAt = row['expires_at'] as int?;

    // Check if expired — return null but do NOT delete the row.
    // The stale row is kept so getMetadataStale() can serve it as an
    // offline fallback.  LRU eviction in _enforceLimit() handles removal.
    if (expiresAt != null &&
        expiresAt < DateTime.now().millisecondsSinceEpoch) {
      return null;
    }

    // Debounced LRU touch — do not write on every read.
    _scheduleLastAccessedTouch(key);

    final jsonStr = row['data'] as String;
    final parsed = await _decodeMetadataJson(jsonStr);
    // Return null on parse failure so callers do not treat corrupt data as a
    // cache hit.
    return parsed;
  }

  /// Put metadata into cache
  Future<void> putMetadata(
    String key,
    CacheType type,
    Map<String, dynamic> data, {
    Duration? ttl,
  }) async {
    if (kIsWeb) return;
    final db = await _db.database;
    final jsonStr = await _encodeMetadataJson(data);
    // Use UTF-8 byte length for accurate size accounting (jsonStr.length
    // returns UTF-16 code units which doesn't reflect actual storage bytes).
    final sizeBytes = utf8.encode(jsonStr).length;
    final now = DateTime.now().millisecondsSinceEpoch;
    final expiresAt = ttl != null ? now + ttl.inMilliseconds : null;

    // A write is itself an access — drop any pending touch for this key.
    _pendingLastAccessed.remove(key);

    await db.insert('cache_metadata', {
      'cache_key': key,
      'cache_type': type.name,
      'data': jsonStr,
      'size_bytes': sizeBytes,
      'created_at': now,
      'last_accessed': now,
      'expires_at': expiresAt,
    }, conflictAlgorithm: ConflictAlgorithm.replace);

    await _enforceLimit();
  }

  /// Get metadata from cache, ignoring TTL expiration (for offline fallback)
  Future<Map<String, dynamic>?> getMetadataStale(String key) async {
    if (kIsWeb) return null;
    final db = await _db.database;
    final results = await db.query(
      'cache_metadata',
      where: 'cache_key = ?',
      whereArgs: [key],
    );

    if (results.isEmpty) return null;

    final row = results.first;
    _scheduleLastAccessedTouch(key);

    final jsonStr = row['data'] as String;
    return _decodeMetadataJson(jsonStr);
  }

  /// Delete metadata from cache
  Future<void> deleteMetadata(String key) async {
    if (kIsWeb) return;
    final db = await _db.database;
    await db.delete('cache_metadata', where: 'cache_key = ?', whereArgs: [key]);
  }

  /// Delete all metadata entries whose key matches a SQL LIKE pattern.
  /// Use `%` as the wildcard, e.g. `'tracks_%_al42_%'`.
  Future<void> deleteMetadataLike(String likePattern) async {
    if (kIsWeb) return;
    final db = await _db.database;
    await db.delete(
      'cache_metadata',
      where: 'cache_key LIKE ?',
      whereArgs: [likePattern],
    );
  }

  /// List metadata cache keys matching a SQL LIKE pattern (e.g. `'playlists_p%'`).
  Future<List<String>> listMetadataKeysLike(String likePattern) async {
    if (kIsWeb) return const [];
    final db = await _db.database;
    final results = await db.query(
      'cache_metadata',
      columns: ['cache_key'],
      where: 'cache_key LIKE ?',
      whereArgs: [likePattern],
    );
    return results.map((r) => r['cache_key'] as String).toList();
  }

  // ── File cache operations ──────────────────────────────────────────────

  /// Get file path from cache
  Future<File?> getFile(String key) async {
    if (kIsWeb) return null;
    final db = await _db.database;
    final results = await db.query(
      'cache_files',
      where: 'cache_key = ?',
      whereArgs: [key],
    );

    if (results.isEmpty) return null;

    final row = results.first;
    final filePath = row['file_path'] as String;
    final file = File(filePath);

    if (!await file.exists()) {
      await deleteFile(key);
      return null;
    }

    // Update last accessed time
    await db.update(
      'cache_files',
      {'last_accessed': DateTime.now().millisecondsSinceEpoch},
      where: 'cache_key = ?',
      whereArgs: [key],
    );

    return file;
  }

  /// Put file into cache
  Future<void> putFile(
    String key,
    FileType type,
    File sourceFile, {
    int? resourceId,
    CacheType? resourceParentType,
    int? resourceParentId,
    bool isProtected = false,

    /// When caching album audio, pass slim album fields for the offline index.
    String? albumTitle,
    String? albumArtistName,
    String? albumCoverUrl,
  }) async {
    if (kIsWeb) return;
    final db = await _db.database;
    final cacheDir = await _getCacheDir(type);
    final extension = p.extension(sourceFile.path);
    final filename = '$key$extension';
    final destPath = p.join(cacheDir.path, filename);

    // Ensure the destination directory exists (belt-and-suspenders — _getCacheDir
    // should have created it, but on macOS the directory may not be present if
    // the app container is newly created or the path_provider returns an
    // unexpected temp directory that shares the same cache root).
    await Directory(p.dirname(destPath)).create(recursive: true);

    // Stage into a unique sibling temp file and atomically rename into place
    // so concurrent readers or mid-write crashes never observe a truncated
    // file at destPath.
    final stagingPath = p.join(
      cacheDir.path,
      '.$filename.${++_putFileSeq}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    final stagingFile = File(stagingPath);
    late final File destFile;
    try {
      await sourceFile.copy(stagingPath);
      destFile = await stagingFile.rename(destPath);
    } catch (_) {
      try {
        if (await stagingFile.exists()) await stagingFile.delete();
      } catch (_) {}
      rethrow;
    }
    final sizeBytes = await destFile.length();
    final now = DateTime.now().millisecondsSinceEpoch;

    // Ensure optional columns exist (defensive migration for very old DBs)
    await _ensureCacheFilesColumns();

    // Insert DB row. If the DB insert fails for any reason, remove the
    // copied file to avoid leaving orphaned files on disk and rethrow so
    // callers can handle the failure.
    try {
      await db.insert('cache_files', {
        'cache_key': key,
        'file_type': type.name,
        'file_path': destPath,
        'size_bytes': sizeBytes,
        'created_at': now,
        'last_accessed': now,
        'resource_id': resourceId,
        'resource_parent_type': resourceParentType?.name,
        'resource_parent_id': resourceParentId,
        'is_protected': isProtected ? 1 : 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    } catch (e) {
      // Attempt best-effort cleanup of the copied file
      try {
        if (await destFile.exists()) await destFile.delete();
      } catch (_) {}
      rethrow;
    }

    // Maintain denormalized offline album index when audio is linked to an album.
    if (type == FileType.audio &&
        resourceParentType == CacheType.album &&
        resourceParentId != null) {
      try {
        await upsertOfflineAlbumIndex(
          albumId: resourceParentId,
          title: albumTitle ?? 'Album $resourceParentId',
          artistName: albumArtistName,
          coverUrl: albumCoverUrl,
        );
      } catch (e) {
        debugPrint('CacheManager: offline album index upsert failed: $e');
      }
    }

    await _enforceLimit();
  }

  /// Upsert a slim row used by offline album browsing.
  Future<void> upsertOfflineAlbumIndex({
    required int albumId,
    required String title,
    String? artistName,
    String? coverUrl,
  }) async {
    final db = await _db.database;
    await db.insert('offline_album_index', {
      'album_id': albumId,
      'title': title,
      'artist_name': artistName,
      'cover_url': coverUrl,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Drop the offline index row if no cached audio remains for [albumId].
  Future<void> maybeRemoveOfflineAlbumIndex(int albumId) async {
    final db = await _db.database;
    final remaining = await db.rawQuery(
      '''
      SELECT 1 FROM cache_files
      WHERE file_type = ?
        AND resource_parent_type = ?
        AND resource_parent_id = ?
      LIMIT 1
      ''',
      [FileType.audio.name, CacheType.album.name, albumId],
    );
    if (remaining.isEmpty) {
      await db.delete(
        'offline_album_index',
        where: 'album_id = ?',
        whereArgs: [albumId],
      );
    }
  }

  /// Delete file from cache
  Future<void> deleteFile(String key) async {
    final db = await _db.database;
    final results = await db.query(
      'cache_files',
      columns: [
        'file_path',
        'file_type',
        'resource_id',
        'resource_parent_type',
        'resource_parent_id',
      ],
      where: 'cache_key = ?',
      whereArgs: [key],
    );

    int? parentAlbumId;
    int? audioTrackId;
    if (results.isNotEmpty) {
      final row = results.first;
      final filePath = row['file_path'] as String;
      final file = File(filePath);
      if (await file.exists()) {
        await file.delete();
      }
      if (row['resource_parent_type'] == CacheType.album.name) {
        parentAlbumId = row['resource_parent_id'] as int?;
      }
      if (row['file_type'] == FileType.audio.name) {
        audioTrackId = row['resource_id'] as int?;
      }
    }

    await db.delete('cache_files', where: 'cache_key = ?', whereArgs: [key]);
    if (parentAlbumId != null) {
      await maybeRemoveOfflineAlbumIndex(parentAlbumId);
    }
    if (audioTrackId != null) {
      // Another quality of the same track may still be cached.
      final remaining = await db.query(
        'cache_files',
        columns: ['cache_key'],
        where: 'file_type = ? AND resource_id = ?',
        whereArgs: [FileType.audio.name, audioTrackId],
        limit: 1,
      );
      if (remaining.isEmpty) _removedAudioTrackIds.add(audioTrackId);
    }
  }

  /// Mark cache file protected/unprotected by cache key.
  Future<void> setFileProtected(String key, bool protected) async {
    final db = await _db.database;
    await _ensureCacheFilesColumns();
    try {
      await db.update(
        'cache_files',
        {'is_protected': protected ? 1 : 0},
        where: 'cache_key = ?',
        whereArgs: [key],
      );
    } catch (e) {
      // Defensive migration: older DBs may lack the is_protected column.
      // Try to add the column and retry once.
      debugPrint(
        'setFileProtected failed, attempting to add is_protected column: $e',
      );
      try {
        await db.execute(
          "ALTER TABLE cache_files ADD COLUMN is_protected INTEGER DEFAULT 0",
        );
      } catch (_) {}
      // Retry update (ignore errors on retry)
      try {
        await db.update(
          'cache_files',
          {'is_protected': protected ? 1 : 0},
          where: 'cache_key = ?',
          whereArgs: [key],
        );
      } catch (_) {}
    }
  }

  /// Bulk set protection flag for all files that reference a given parent
  /// resource (album/playlist). This is faster than iterating per-file.
  Future<void> bulkSetFilesProtectedForParent(
    CacheType parentType,
    int parentId,
    bool protected,
  ) async {
    final db = await _db.database;
    await _ensureCacheFilesColumns();
    try {
      await db.update(
        'cache_files',
        {'is_protected': protected ? 1 : 0},
        where: 'resource_parent_type = ? AND resource_parent_id = ?',
        whereArgs: [parentType.name, parentId],
      );
    } catch (e) {
      // Defensive migration: add missing column then retry once.
      debugPrint(
        'bulkSetFilesProtectedForParent failed, attempting to add is_protected column: $e',
      );
      try {
        await db.execute(
          "ALTER TABLE cache_files ADD COLUMN is_protected INTEGER DEFAULT 0",
        );
      } catch (_) {}
      try {
        await db.update(
          'cache_files',
          {'is_protected': protected ? 1 : 0},
          where: 'resource_parent_type = ? AND resource_parent_id = ?',
          whereArgs: [parentType.name, parentId],
        );
      } catch (_) {}
    }
  }

  // ── Manual downloads operations ───────────────────────────────────────

  /// Mark or unmark a resource (track/album/playlist) as manually downloaded.
  Future<void> setManualDownloaded(
    CacheType type,
    int resourceId,
    bool value,
  ) async {
    final db = await _db.database;
    if (value) {
      await db.insert('cache_manual_downloads', {
        'resource_type': type.name,
        'resource_id': resourceId,
        'added_at': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    } else {
      try {
        await db.delete(
          'cache_manual_downloads',
          where: 'resource_id = ? AND resource_type = ?',
          whereArgs: [resourceId, type.name],
        );
      } catch (e) {
        debugPrint('setManualDownloaded delete failed: $e');
        // If delete fails due to missing table (very old DB), attempt to create
        try {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS cache_manual_downloads (
              resource_type TEXT NOT NULL,
              resource_id INTEGER NOT NULL,
              added_at INTEGER NOT NULL,
              PRIMARY KEY (resource_type, resource_id)
            )
          ''');
          await db.delete(
            'cache_manual_downloads',
            where: 'resource_id = ? AND resource_type = ?',
            whereArgs: [resourceId, type.name],
          );
        } catch (_) {}
      }
    }
    // Telemetry: manual download flag changed (fires for both add and remove)
    Analytics.track('manual_download_toggled', {
      'resource_type': type.name,
      'enabled': value,
    });
  }

  /// Check if a resource is manually downloaded
  Future<bool> isManualDownloaded(CacheType type, int resourceId) async {
    final db = await _db.database;
    final results = await db.query(
      'cache_manual_downloads',
      where: 'resource_id = ? AND resource_type = ?',
      whereArgs: [resourceId, type.name],
    );
    return results.isNotEmpty;
  }

  /// Return all track IDs that have been marked as manually downloaded.
  Future<List<int>> getManualDownloadedTrackIds() async {
    return getManualDownloadedIds(CacheType.track);
  }

  /// Return all resource IDs of [type] marked as manually downloaded.
  Future<List<int>> getManualDownloadedIds(CacheType type) async {
    final db = await _db.database;
    final results = await db.query(
      'cache_manual_downloads',
      columns: ['resource_id'],
      where: 'resource_type = ?',
      whereArgs: [type.name],
    );
    return results.map((r) => r['resource_id'] as int).toList();
  }

  /// Return all track IDs that have a cached audio file on disk.
  Future<List<int>> getCachedAudioTrackIds() async {
    final db = await _db.database;
    final results = await db.query(
      'cache_files',
      columns: ['resource_id'],
      where: 'file_type = ? AND resource_id IS NOT NULL',
      whereArgs: [FileType.audio.name],
    );
    return results
        .map((r) => r['resource_id'] as int?)
        .whereType<int>()
        .toList();
  }

  /// Return the set of all track IDs that are available offline:
  /// either a cached audio file exists on disk, or they are marked as
  /// manually downloaded.
  Future<Set<int>> getOfflineTrackIds() async {
    final audioIds = await getCachedAudioTrackIds();
    final manualIds = await getManualDownloadedTrackIds();
    return {...audioIds, ...manualIds};
  }

  /// Return all album IDs that have at least one offline track.
  /// This is derived by checking which albums have cached audio files
  /// linked via resource_parent_id.
  Future<Set<int>> getOfflineAlbumIds() async {
    final db = await _db.database;
    await _ensureCacheFilesColumns();
    try {
      final results = await db.rawQuery(
        '''
        SELECT DISTINCT resource_parent_id
        FROM cache_files
        WHERE file_type = ?
          AND resource_parent_type = ?
          AND resource_parent_id IS NOT NULL
        ''',
        [FileType.audio.name, CacheType.album.name],
      );
      final fromFiles =
          results
              .map((r) => r['resource_parent_id'] as int?)
              .whereType<int>()
              .toSet();

      // Also include albums that are manually downloaded.
      final manualAlbums = await db.query(
        'cache_manual_downloads',
        columns: ['resource_id'],
        where: 'resource_type = ?',
        whereArgs: [CacheType.album.name],
      );
      final fromManual =
          manualAlbums.map((r) => r['resource_id'] as int).toSet();

      return fromFiles.union(fromManual);
    } catch (e) {
      debugPrint('getOfflineAlbumIds error: $e');
      return {};
    }
  }

  /// Return cached album metadata assembled from individual album entries and
  /// cached paginated album-list responses.
  Future<List<Album>> getCachedAlbums() async {
    final db = await _db.database;
    try {
      final rows = await db.query(
        'cache_metadata',
        columns: ['cache_key', 'data'],
        where: 'cache_type IN (?, ?)',
        whereArgs: [CacheType.album.name, CacheType.recentAlbums.name],
        orderBy: 'last_accessed DESC',
      );

      final albumsById = <int, Album>{};

      for (final row in rows) {
        final key = row['cache_key'] as String?;
        final data = row['data'] as String?;
        if (key == null || data == null) continue;

        try {
          final parsed = await _decodeMetadataJson(data);
          if (parsed == null) continue;

          if (key.startsWith('album_')) {
            final album = Album.fromJson(parsed);
            final existing = albumsById[album.id];
            if (existing == null || existing.tracks.isEmpty) {
              albumsById[album.id] = album;
            }
            continue;
          }

          if (key.startsWith('albums_p')) {
            final response = PaginatedResponse.fromJson(parsed, Album.fromJson);
            for (final album in response.results) {
              albumsById.putIfAbsent(album.id, () => album);
            }
          }
        } catch (_) {
          // Ignore malformed cache rows.
        }
      }

      final albums =
          albumsById.values.toList()..sort(
            (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
          );
      return albums;
    } catch (e) {
      debugPrint('getCachedAlbums error: $e');
      return const [];
    }
  }

  /// Return all cached albums that are available offline.
  ///
  /// Prefers the denormalized [offline_album_index] table (O(offline set)).
  /// Falls back to metadata parsing only for IDs missing from the index.
  Future<List<Album>> getOfflineAlbums() async {
    final offlineIds = await getOfflineAlbumIds();
    if (offlineIds.isEmpty) return const [];

    final db = await _db.database;
    final albumsById = <int, Album>{};

    try {
      // 1) Denormalized index — cheap and complete for newly cached audio.
      final indexRows = await db.query(
        'offline_album_index',
        orderBy: 'title COLLATE NOCASE ASC',
      );
      for (final row in indexRows) {
        final id = row['album_id'] as int?;
        if (id == null || !offlineIds.contains(id)) continue;
        final title = row['title'] as String? ?? 'Album $id';
        final artistName = row['artist_name'] as String?;
        final coverUrl = row['cover_url'] as String?;
        albumsById[id] = Album(
          id: id,
          title: title,
          artist: artistName != null ? Artist(id: 0, name: artistName) : null,
          cover:
              coverUrl != null
                  ? Cover(
                    uuid: '',
                    urls: CoverUrls(
                      original: coverUrl,
                      mediumSquareCrop: coverUrl,
                    ),
                  )
                  : null,
          isPlayable: true,
        );
      }

      // 2) Fill gaps from album detail metadata.
      final missing = offlineIds.difference(albumsById.keys.toSet());
      for (final id in [...missing]) {
        final rows = await db.query(
          'cache_metadata',
          columns: ['data'],
          where: 'cache_key = ?',
          whereArgs: ['album_$id'],
          limit: 1,
        );
        if (rows.isEmpty) continue;
        final data = rows.first['data'] as String?;
        if (data == null) continue;
        try {
          final parsed = await _decodeMetadataJson(data);
          if (parsed != null) {
            final album = Album.fromJson(parsed);
            albumsById[id] = album;
            missing.remove(id);
            // Backfill index for next time.
            unawaited(
              upsertOfflineAlbumIndex(
                albumId: album.id,
                title: album.title,
                artistName: album.artist?.name,
                coverUrl: album.coverUrl,
              ),
            );
          }
        } catch (_) {}
      }

      // 3) Last resort stubs.
      for (final id in offlineIds) {
        albumsById.putIfAbsent(
          id,
          () => Album(
            id: id,
            title: 'Album $id',
            tracksCount: 0,
            isPlayable: true,
          ),
        );
      }

      final albums =
          albumsById.values.toList()..sort(
            (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
          );
      return albums;
    } catch (e) {
      debugPrint('getOfflineAlbums error: $e');
      return const [];
    }
  }

  /// Return all artist IDs available offline:
  ///  - manually downloaded artists
  ///  - artists of offline albums (from cached album/track metadata)
  ///  - artists of offline tracks (from cached track metadata)
  Future<Set<int>> getOfflineArtistIds() async {
    final artists = await getOfflineArtists();
    return artists.map((a) => a.id).toSet();
  }

  /// Return [Artist] entries available offline, assembled from manual
  /// downloads plus artist data embedded in offline album/track metadata.
  Future<List<Artist>> getOfflineArtists() async {
    final db = await _db.database;
    final byId = <int, Artist>{};

    void consider(Artist? artist) {
      if (artist == null) return;
      final existing = byId[artist.id];
      if (existing == null) {
        byId[artist.id] = artist;
        return;
      }
      // Prefer the richer record (has cover / albums / track counts).
      final preferNew =
          (existing.cover == null && artist.cover != null) ||
          (existing.albums.isEmpty && artist.albums.isNotEmpty) ||
          (existing.tracksCount == 0 && artist.tracksCount > 0);
      if (preferNew) byId[artist.id] = artist;
    }

    // 1) Explicit manual artist downloads + full artist_* metadata rows.
    try {
      final manualArtists = await db.query(
        'cache_manual_downloads',
        columns: ['resource_id'],
        where: 'resource_type = ?',
        whereArgs: [CacheType.artist.name],
      );
      for (final row in manualArtists) {
        final id = row['resource_id'] as int?;
        if (id == null) continue;
        final meta = await getMetadataStale('artist_$id');
        if (meta != null) {
          try {
            consider(Artist.fromJson(meta));
          } catch (_) {
            byId.putIfAbsent(id, () => Artist(id: id, name: 'Artist $id'));
          }
        } else {
          byId.putIfAbsent(id, () => Artist(id: id, name: 'Artist $id'));
        }
      }
    } catch (e) {
      debugPrint('getOfflineArtists manual lookup failed: $e');
    }

    // 2) Artists embedded on offline albums.
    try {
      final offlineAlbums = await getOfflineAlbums();
      for (final album in offlineAlbums) {
        consider(album.artist);
        // Also try full album metadata which may carry a richer artist object.
        final meta = await getMetadataStale('album_${album.id}');
        if (meta != null) {
          try {
            consider(Album.fromJson(meta).artist);
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('getOfflineArtists album derivation failed: $e');
    }

    // 3) Artists embedded on offline tracks (cached audio or manual).
    try {
      final trackIds = await getOfflineTrackIds();
      for (final trackId in trackIds) {
        final meta = await getMetadataStale('track_$trackId');
        if (meta == null) continue;
        try {
          consider(Track.fromJson(meta).artist);
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('getOfflineArtists track derivation failed: $e');
    }

    // 4) Full artist_* cache rows whose id we already discovered, to upgrade
    // stubs with cover art / counts when available.
    for (final id in byId.keys.toList()) {
      if (byId[id]?.cover != null && (byId[id]?.tracksCount ?? 0) > 0) {
        continue;
      }
      final meta = await getMetadataStale('artist_$id');
      if (meta == null) continue;
      try {
        consider(Artist.fromJson(meta));
      } catch (_) {}
    }

    final artists =
        byId.values.toList()..sort(
          (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        );
    return artists;
  }

  // ── Favorites cache operations ─────────────────────────────────────────

  /// Get all favorite track IDs
  Future<Set<int>> getFavorites() async {
    final db = await _db.database;
    final results = await db.query('cache_favorites');
    return results.map((row) => row['track_id'] as int).toSet();
  }

  /// Add track to favorites
  Future<void> addFavorite(int trackId) async {
    final db = await _db.database;
    await db.insert('cache_favorites', {
      'track_id': trackId,
      'added_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Remove track from favorites
  Future<void> removeFavorite(int trackId) async {
    final db = await _db.database;
    await db.delete(
      'cache_favorites',
      where: 'track_id = ?',
      whereArgs: [trackId],
    );
  }

  /// Atomically replace the entire favorites set with [ids].
  ///
  /// Runs inside a single transaction so concurrent reads never observe a
  /// partially-cleared state (unlike removing all then re-inserting).
  Future<void> setFavorites(Set<int> ids) async {
    final db = await _db.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.transaction((txn) async {
      await txn.delete('cache_favorites');
      for (final id in ids) {
        await txn.insert('cache_favorites', {
          'track_id': id,
          'added_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  // ── Cache statistics and management ────────────────────────────────────

  /// Get current cache size statistics
  Future<CacheStats> getStats() async {
    final db = await _db.database;

    // Get metadata size
    final metadataResult = await db.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) as total FROM cache_metadata',
    );
    final metadataSize = (metadataResult.first['total'] as num).toInt();

    // Get file sizes by type
    final audioResult = await db.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) as total FROM cache_files WHERE file_type = ?',
      [FileType.audio.name],
    );
    final audioSize = (audioResult.first['total'] as num).toInt();

    final imageResult = await db.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) as total FROM cache_files WHERE file_type = ?',
      [FileType.coverArt.name],
    );
    final imageSize = (imageResult.first['total'] as num).toInt();

    // Get counts
    final metadataCount =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM cache_metadata'),
        ) ??
        0;

    final audioCount =
        Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM cache_files WHERE file_type = ?',
            [FileType.audio.name],
          ),
        ) ??
        0;

    final imageCount =
        Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM cache_files WHERE file_type = ?',
            [FileType.coverArt.name],
          ),
        ) ??
        0;

    // Read preference directly to ensure the UI shows the value the user
    // selected in the settings slider (stored as MB). Handle legacy stored
    // values that might be in bytes.
    final prefs = await SharedPreferences.getInstance();
    final rawValue = prefs.getInt('cache_max_size_mb');
    int maxSizeMB;
    if (rawValue == null) {
      maxSizeMB = _config.maxTotalSizeBytes ~/ 1000000;
    } else if (rawValue > 1000000) {
      // If prefs contains bytes, try to detect binary vs decimal storage.
      final mbFromBinary = rawValue / (1024 * 1024);
      final roundedBinary = mbFromBinary.roundToDouble();
      if ((mbFromBinary - roundedBinary).abs() < 0.01) {
        maxSizeMB = roundedBinary.toInt();
      } else {
        maxSizeMB = (rawValue / 1000000).round();
      }
    } else {
      maxSizeMB = rawValue;
    }

    final maxTotalBytes = maxSizeMB * 1000000;

    return CacheStats(
      metadataSize: metadataSize,
      audioSize: audioSize,
      imageSize: imageSize,
      totalSize: metadataSize + audioSize + imageSize,
      metadataCount: metadataCount,
      audioCount: audioCount,
      imageCount: imageCount,
      maxTotalSize: maxTotalBytes,
      maxTotalSizeMB: maxSizeMB,
      maxAudioSize: _config.maxAudioSizeBytes,
      maxMetadataSize: _config.maxMetadataSizeBytes,
    );
  }

  /// Clear all cache files and metadata.
  ///
  /// By default keeps [cache_favorites] so a user-initiated "clear cache"
  /// does not wipe heart state. Pass [clearUserData] on logout / account
  /// switch so favorites, download queue, and offline album index are wiped
  /// and cannot leak to the next account.
  Future<void> clearAll({bool clearUserData = false}) async {
    // Offline cache is native-only; web has nothing to wipe on disk/SQLite.
    if (kIsWeb) return;

    final db = await _db.database;

    // Delete all files tracked in the DB
    final fileResults = await db.query('cache_files');
    for (final row in fileResults) {
      final filePath = row['file_path'] as String;
      final file = File(filePath);
      if (await file.exists()) {
        await file.delete();
      }
    }

    // Also wipe any orphaned/staging files remaining in the coverArt directory.
    try {
      final coverDir = await _getCacheDir(FileType.coverArt);
      if (await coverDir.exists()) {
        for (final entity in coverDir.listSync()) {
          if (entity is File) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}

    // Clear cache tables
    await db.delete('cache_metadata');
    await db.delete('cache_files');
    await db.delete('cache_manual_downloads');

    if (clearUserData) {
      await db.delete('cache_favorites');
      await db.delete('download_queue');
      await db.delete('offline_album_index');
      // Resume positions and played marks are per account too. Left behind,
      // the next sign-in would show them and sync them up as its own.
      await db.delete('podcast_episode_progress');
    }

    _clearGeneration++;
  }

  /// Clear only audio files
  Future<void> clearAudio() async {
    if (kIsWeb) return;

    final db = await _db.database;
    final results = await db.query(
      'cache_files',
      where: 'file_type = ?',
      whereArgs: [FileType.audio.name],
    );

    for (final row in results) {
      final filePath = row['file_path'] as String;
      final file = File(filePath);
      if (await file.exists()) {
        await file.delete();
      }
    }

    await db.delete(
      'cache_files',
      where: 'file_type = ?',
      whereArgs: [FileType.audio.name],
    );
  }

  /// Delete all on-disk audio files for [trackId], regardless of whether a
  /// DB entry exists. Complements [deleteFile] which only removes files that
  /// have a corresponding `cache_files` row.
  Future<void> deleteAudioFilesOnDisk(int trackId) async {
    try {
      final db = await _db.database;
      // Capture album parent before deleting rows so the offline index stays
      // accurate when the last track for an album is purged.
      final parentRows = await db.query(
        'cache_files',
        columns: ['resource_parent_id'],
        where:
            "cache_key LIKE ? AND file_type = ? AND resource_parent_type = ?",
        whereArgs: [
          'audio_$trackId%',
          FileType.audio.name,
          CacheType.album.name,
        ],
        limit: 1,
      );
      final parentAlbumId =
          parentRows.isNotEmpty
              ? parentRows.first['resource_parent_id'] as int?
              : null;

      final audioDir = await _getCacheDir(FileType.audio);
      // Match legacy `audio_{id}.*` and quality-namespaced `audio_{id}_q_*`.
      final legacyPrefix = 'audio_$trackId.';
      final qualityPrefix = 'audio_${trackId}_q_';
      final entities = audioDir.listSync();
      for (final entity in entities) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (name.startsWith(legacyPrefix) || name.startsWith(qualityPrefix)) {
          try {
            await entity.delete();
          } catch (e) {
            debugPrint(
              'deleteAudioFilesOnDisk: failed to delete ${entity.path}: $e',
            );
          }
        }
      }
      // Also remove any lingering DB rows for this track's audio keys.
      await db.delete(
        'cache_files',
        where:
            "file_type = ? AND (cache_key = ? OR cache_key LIKE ? OR cache_key LIKE ?)",
        whereArgs: [
          FileType.audio.name,
          'audio_$trackId',
          'audio_${trackId}_q_%',
          // Defensive: older LIKE patterns may have stored odd keys.
          'audio_$trackId.%',
        ],
      );
      if (parentAlbumId != null) {
        await maybeRemoveOfflineAlbumIndex(parentAlbumId);
      }
    } catch (e) {
      debugPrint('deleteAudioFilesOnDisk failed: $e');
    }
  }

  /// Check if an audio file for [trackId] exists on disk.
  ///
  /// Prefers an O(1) DB path lookup + [File.exists], then probes common
  /// extensions. Avoids [Directory.listSync] so hot paths (e.g. list tiles)
  /// never walk the entire cache directory on the UI isolate.
  Future<bool> audioFileExistsOnDisk(int trackId) async {
    try {
      final db = await _db.database;
      // Any quality-namespaced or legacy key for this resource counts.
      final results = await db.query(
        'cache_files',
        columns: ['file_path'],
        where:
            "file_type = ? AND resource_id = ? AND (cache_key = ? OR cache_key LIKE ?)",
        whereArgs: [
          FileType.audio.name,
          trackId,
          'audio_$trackId',
          'audio_${trackId}_q_%',
        ],
        limit: 1,
      );
      if (results.isNotEmpty) {
        final filePath = results.first['file_path'] as String;
        if (await File(filePath).exists()) return true;
      }

      // Orphan-file fallback: probe known extensions without listing the dir.
      final audioDir = await _getCacheDir(FileType.audio);
      const extensions = <String>[
        '.mp3',
        '.ogg',
        '.opus',
        '.m4a',
        '.flac',
        '.aac',
        '.wav',
        '.wma',
        '.webm',
      ];
      const qualities = <String>['original', 'high', 'medium', 'low'];
      for (final ext in extensions) {
        if (await File(p.join(audioDir.path, 'audio_$trackId$ext')).exists()) {
          return true;
        }
        for (final q in qualities) {
          if (await File(
            p.join(audioDir.path, 'audio_${trackId}_q_$q$ext'),
          ).exists()) {
            return true;
          }
        }
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Mark all cached audio files for [trackId] as protected / unprotected.
  Future<void> setAudioFilesProtected(int trackId, bool protected) async {
    if (kIsWeb) return;
    final db = await _db.database;
    await _ensureCacheFilesColumns();
    await db.update(
      'cache_files',
      {'is_protected': protected ? 1 : 0},
      where:
          "file_type = ? AND (cache_key = ? OR cache_key LIKE ? OR resource_id = ?)",
      whereArgs: [
        FileType.audio.name,
        'audio_$trackId',
        'audio_${trackId}_q_%',
        trackId,
      ],
    );
  }

  // ── Private helper methods ─────────────────────────────────────────────

  /// Get cache directory for a specific file type
  Future<Directory> _getCacheDir(FileType type) async {
    final appDir = debugCacheRootDir ?? await getApplicationCacheDirectory();
    final dir = Directory(p.join(appDir.path, type.name));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Ensure optional columns exist on the `cache_files` table. Uses
  /// `PRAGMA table_info` to detect existing columns and performs `ALTER TABLE`
  /// to add any missing columns. This avoids relying on exceptions from
  /// executing statements against older DB schemas.
  Future<void> _ensureCacheFilesColumns() async {
    final db = await _db.database;
    try {
      final info = await db.rawQuery("PRAGMA table_info('cache_files')");
      final existing = <String>{};
      for (final row in info) {
        final name = row['name'];
        if (name is String) existing.add(name);
      }

      if (!existing.contains('resource_parent_type')) {
        try {
          await db.execute(
            "ALTER TABLE cache_files ADD COLUMN resource_parent_type TEXT",
          );
        } catch (_) {}
      }
      if (!existing.contains('resource_parent_id')) {
        try {
          await db.execute(
            "ALTER TABLE cache_files ADD COLUMN resource_parent_id INTEGER",
          );
        } catch (_) {}
      }
      if (!existing.contains('is_protected')) {
        try {
          await db.execute(
            "ALTER TABLE cache_files ADD COLUMN is_protected INTEGER DEFAULT 0",
          );
        } catch (_) {}
      }
    } catch (e) {
      // Best-effort: if anything goes wrong querying PRAGMA, attempt
      // to add the columns defensively (older DBs on some platforms may
      // behave differently). Ignore all errors — this is purely a
      // defensive migration helper.
      try {
        await db.execute(
          "ALTER TABLE cache_files ADD COLUMN resource_parent_type TEXT",
        );
      } catch (_) {}
      try {
        await db.execute(
          "ALTER TABLE cache_files ADD COLUMN resource_parent_id INTEGER",
        );
      } catch (_) {}
      try {
        await db.execute(
          "ALTER TABLE cache_files ADD COLUMN is_protected INTEGER DEFAULT 0",
        );
      } catch (_) {}
    }
  }

  /// Reconcile audio files on disk with the database. This repairs cases
  /// where a file exists in the cache directory but the corresponding DB
  /// row is missing (e.g. leftover from earlier failures). It will insert
  /// a minimal DB row so providers like `isAudioCachedProvider` return
  /// true when the file is present.
  Future<void> reconcileAudioFiles() async {
    final db = await _db.database;
    final audioDir = await _getCacheDir(FileType.audio);
    final files = audioDir.listSync().whereType<File>();

    // Load all known audio cache keys in one query to avoid N DB round-trips.
    final existingRows = await db.query(
      'cache_files',
      columns: ['cache_key'],
      where: 'file_type = ?',
      whereArgs: [FileType.audio.name],
    );
    final existingKeys =
        existingRows.map((r) => r['cache_key'] as String).toSet();

    for (final file in files) {
      final name = p.basename(file.path);
      // Clean up stale atomic-write staging files left behind by a crash.
      if (name.endsWith('.tmp')) {
        try {
          await file.delete();
        } catch (_) {}
        continue;
      }
      // Expect filenames like 'audio_<id>.<ext>'
      if (!name.startsWith('audio_')) continue;
      final key = p.basenameWithoutExtension(name); // audio_<id>
      if (existingKeys.contains(key)) continue;

      // Try to extract an integer resource_id from the key
      int? resourceId;
      try {
        final parts = key.split('_');
        if (parts.length >= 2) resourceId = int.tryParse(parts[1]);
      } catch (_) {
        resourceId = null;
      }

      final sizeBytes = await file.length();
      final now = DateTime.now().millisecondsSinceEpoch;
      try {
        await db.insert('cache_files', {
          'cache_key': key,
          'file_type': FileType.audio.name,
          'file_path': file.path,
          'size_bytes': sizeBytes,
          'created_at': now,
          'last_accessed': now,
          'resource_id': resourceId,
          'resource_parent_type': null,
          'resource_parent_id': null,
          'is_protected': 0,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      } catch (e) {
        debugPrint(
          'reconcileAudioFiles: failed to insert row for ${file.path}: $e',
        );
      }
    }
  }

  /// `cover_v2_` keys and 40-hex SHA-1 `cover_` keys are stable content hashes.
  /// Older `cover_<hashCode>` keys are not: [String.hashCode] is 30 bits and
  /// can change across Dart versions.
  static bool _isStableCoverCacheKey(String key) {
    if (key.startsWith('cover_v2_')) return true;
    const prefix = 'cover_';
    if (key.length != prefix.length + 40 || !key.startsWith(prefix)) {
      return false;
    }
    for (var i = prefix.length; i < key.length; i++) {
      final c = key.codeUnitAt(i);
      final isHex = (c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66);
      if (!isHex) return false;
    }
    return true;
  }

  /// Validate cached cover art files on disk and purge:
  /// 1. Unstable pre-hash keys (anything that is not `cover_v2_` or a 40-hex
  ///    SHA-1 `cover_` key), even when the bytes look like a valid image.
  ///    Those keys came from [String.hashCode] and can alias two URLs onto
  ///    one file.
  /// 2. `cover_v2_` and SHA-1 cover files that are missing or fail structural
  ///    image validation (truncated/corrupted JPEG/PNG/WebP/GIF).
  /// 3. Any orphaned or leftover `.tmp` files in the `coverArt/` directory.
  Future<int> reconcileAndValidateCoverArt() async {
    if (kIsWeb) return 0;
    final db = await _db.database;
    final coverDir = await _getCacheDir(FileType.coverArt);
    var removedCount = 0;

    final rows = await db.query(
      'cache_files',
      columns: ['cache_key', 'file_path'],
      where: 'file_type = ?',
      whereArgs: [FileType.coverArt.name],
    );

    final validPaths = <String>{};
    for (final row in rows) {
      final key = row['cache_key'] as String;
      final filePath = row['file_path'] as String;
      final file = File(filePath);

      final valid = _isStableCoverCacheKey(key) && await isValidImageFile(file);
      if (!valid) {
        await deleteFile(key);
        removedCount++;
      } else {
        validPaths.add(filePath);
      }
    }

    // Delete orphaned files and stale `.tmp` staging files in coverArt/.
    if (await coverDir.exists()) {
      for (final entity in coverDir.listSync()) {
        if (entity is! File) continue;
        if (!validPaths.contains(entity.path)) {
          try {
            await entity.delete();
            removedCount++;
          } catch (_) {}
        }
      }
    }

    if (removedCount > 0) {
      debugPrint(
        'CacheManager: purged $removedCount invalid/legacy cover art files',
      );
    }
    return removedCount;
  }

  /// Enforce cache size limits using LRU eviction
  ///
  /// Wrapper that serializes eviction runs. It chains executions onto
  /// [_enforceQueue] so concurrent callers are executed sequentially.
  Future<void> _enforceLimit() {
    final run = _enforceQueue.then((_) async {
      try {
        await _enforceLimitInternal();
      } catch (e, st) {
        debugPrint('Cache: _enforceLimitInternal failed: $e $st');
      }
    });
    // Ensure any errors do not break the queue chain.
    _enforceQueue = run.catchError((_) {});
    return run;
  }

  // ── Listen-history-aware eviction scoring ───────────────────────────
  //
  // Instead of pure LRU, audio eviction uses a composite score that
  // factors in how often the user listens to each track. The score is:
  //
  //   eviction_score = last_accessed
  //                    + (all_time_plays × _kPlayBonusMs)
  //                    + (recent_plays   × _kRecentPlayBonusMs)
  //
  // Lower score → evicted first. Each all-time play adds 1 day of
  // "freshness"; each play in the last 90 days adds an extra 7 days.
  // Protected (manually downloaded) files are always skipped.

  /// Bonus added per all-time play (1 day in milliseconds).
  static const _kPlayBonusMs = 86400000;

  /// Extra bonus per play in the last 90 days (7 days in milliseconds).
  static const _kRecentPlayBonusMs = 7 * 86400000;

  /// Cutoff for "recent" plays — 90 days in milliseconds.
  static const _kRecentWindowMs = 90 * 86400000;

  // Actual eviction implementation. Kept separate so the wrapper can
  // serialize calls and handle errors without exposing the internal
  // implementation to callers.
  Future<void> _enforceLimitInternal() async {
    final db = await _db.database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final recentCutoff = now - _kRecentWindowMs;

    // Check audio file size
    final audioResult = await db.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) as total FROM cache_files WHERE file_type = ?',
      [FileType.audio.name],
    );
    var audioSize = (audioResult.first['total'] as num).toInt();

    // Evict audio files scored by listen history + recency.
    while (audioSize > _config.maxAudioSizeBytes) {
      final candidates = await db.rawQuery(
        '''
        SELECT
          cf.cache_key,
          cf.size_bytes,
          cf.last_accessed
            + COALESCE(lh.all_time_plays, 0) * $_kPlayBonusMs
            + COALESCE(lh.recent_plays, 0)   * $_kRecentPlayBonusMs
            AS eviction_score
        FROM cache_files cf
        LEFT JOIN (
          SELECT
            track_id,
            COUNT(*) AS all_time_plays,
            SUM(CASE WHEN listened_at >= ? THEN 1 ELSE 0 END) AS recent_plays
          FROM listen_history
          GROUP BY track_id
        ) lh ON lh.track_id = cf.resource_id
        WHERE cf.file_type = ?
          AND (cf.is_protected IS NULL OR cf.is_protected = 0)
        ORDER BY eviction_score ASC
        LIMIT 1
      ''',
        [recentCutoff, FileType.audio.name],
      );

      if (candidates.isEmpty) break;

      final key = candidates.first['cache_key'] as String;
      final size = candidates.first['size_bytes'] as int;
      try {
        await deleteFile(key);
      } catch (e) {
        debugPrint('Cache: failed to evict audio file $key: $e');
        break;
      }
      audioSize -= size;
    }

    // Check metadata + image size
    final metadataResult = await db.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) as total FROM cache_metadata',
    );
    var metadataSize = (metadataResult.first['total'] as num).toInt();

    final imageResult = await db.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) as total FROM cache_files WHERE file_type = ?',
      [FileType.coverArt.name],
    );
    var imageSize = (imageResult.first['total'] as num).toInt();
    var metadataAndImageSize = metadataSize + imageSize;

    // Evict oldest images first (prefer keeping metadata for offline browsing)
    while (metadataAndImageSize > _config.maxMetadataSizeBytes) {
      final oldestImage = await db.query(
        'cache_files',
        where: 'file_type = ?',
        whereArgs: [FileType.coverArt.name],
        orderBy: 'last_accessed ASC',
        limit: 1,
      );

      if (oldestImage.isNotEmpty) {
        final key = oldestImage.first['cache_key'] as String;
        final size = oldestImage.first['size_bytes'] as int;
        try {
          await deleteFile(key);
        } catch (e) {
          debugPrint('Cache: failed to evict cover art $key: $e');
          break;
        }
        metadataAndImageSize -= size;
        continue;
      }

      // If no more images, evict oldest metadata
      final oldestMetadata = await db.query(
        'cache_metadata',
        orderBy: 'last_accessed ASC',
        limit: 1,
      );

      if (oldestMetadata.isEmpty) break;

      final key = oldestMetadata.first['cache_key'] as String;
      final size = oldestMetadata.first['size_bytes'] as int;
      await deleteMetadata(key);
      metadataAndImageSize -= size;
    }

    // Finally, enforce the overall total cache size limit.
    //
    // Eviction priority (tracks dropped first, album data preserved):
    //   1. Non-protected audio files (scored by listen history)
    //   2. Cover art images (LRU)
    //   3. Metadata (LRU)
    var totalResult = await db.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) as total FROM cache_files',
    );
    final filesTotal = (totalResult.first['total'] as num).toInt();
    final metaResult = await db.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) as total FROM cache_metadata',
    );
    var totalSize = filesTotal + (metaResult.first['total'] as num).toInt();

    while (totalSize > _config.maxTotalSizeBytes) {
      // Phase 1: try to evict non-protected audio (scored by listen history)
      final audioCandidate = await db.rawQuery(
        '''
        SELECT
          cf.cache_key,
          cf.size_bytes,
          cf.last_accessed
            + COALESCE(lh.all_time_plays, 0) * $_kPlayBonusMs
            + COALESCE(lh.recent_plays, 0)   * $_kRecentPlayBonusMs
            AS eviction_score
        FROM cache_files cf
        LEFT JOIN (
          SELECT
            track_id,
            COUNT(*) AS all_time_plays,
            SUM(CASE WHEN listened_at >= ? THEN 1 ELSE 0 END) AS recent_plays
          FROM listen_history
          GROUP BY track_id
        ) lh ON lh.track_id = cf.resource_id
        WHERE cf.file_type = ?
          AND (cf.is_protected IS NULL OR cf.is_protected = 0)
        ORDER BY eviction_score ASC
        LIMIT 1
      ''',
        [recentCutoff, FileType.audio.name],
      );

      if (audioCandidate.isNotEmpty) {
        final key = audioCandidate.first['cache_key'] as String;
        final size = audioCandidate.first['size_bytes'] as int;
        try {
          await deleteFile(key);
        } catch (e) {
          debugPrint('Cache: failed to evict audio $key: $e');
          break;
        }
        totalSize -= size;
        continue;
      }

      // Phase 2: no more audio — evict cover art (LRU)
      final imageCandidate = await db.rawQuery(
        '''
        SELECT cache_key, size_bytes FROM cache_files
        WHERE file_type = ?
          AND (is_protected IS NULL OR is_protected = 0)
        ORDER BY last_accessed ASC
        LIMIT 1
      ''',
        [FileType.coverArt.name],
      );

      if (imageCandidate.isNotEmpty) {
        final key = imageCandidate.first['cache_key'] as String;
        final size = imageCandidate.first['size_bytes'] as int;
        try {
          await deleteFile(key);
        } catch (e) {
          debugPrint('Cache: failed to evict cover art $key: $e');
          break;
        }
        totalSize -= size;
        continue;
      }

      // Phase 3: no more files — evict metadata (LRU)
      final metaCandidate = await db.query(
        'cache_metadata',
        orderBy: 'last_accessed ASC',
        limit: 1,
      );

      if (metaCandidate.isEmpty) break;

      final key = metaCandidate.first['cache_key'] as String;
      final size = metaCandidate.first['size_bytes'] as int;
      try {
        await deleteMetadata(key);
      } catch (e) {
        debugPrint('Cache: failed to evict metadata $key: $e');
        break;
      }
      totalSize -= size;
    }
  }
}

/// Cache statistics
class CacheStats {
  final int metadataSize;
  final int audioSize;
  final int imageSize;
  final int totalSize;
  final int metadataCount;
  final int audioCount;
  final int imageCount;
  final int maxTotalSize;
  final int maxTotalSizeMB;
  final int maxAudioSize;
  final int maxMetadataSize;

  const CacheStats({
    required this.metadataSize,
    required this.audioSize,
    required this.imageSize,
    required this.totalSize,
    required this.metadataCount,
    required this.audioCount,
    required this.imageCount,
    required this.maxTotalSize,
    required this.maxTotalSizeMB,
    required this.maxAudioSize,
    required this.maxMetadataSize,
  });

  double get usedPercentage =>
      maxTotalSize > 0 ? (totalSize / maxTotalSize) * 100 : 0;

  // Legacy getters (keep for API compatibility) but use decimal MB
  String get totalSizeMB => (totalSize / 1000000.0).toStringAsFixed(1);
  // legacy string getter removed; prefer using `maxTotalSizeMB` (int) and
  // `maxTotalSizeDisplay` for human-readable text.
  String get audioSizeMB => (audioSize / 1000000.0).toStringAsFixed(1);
  String get metadataSizeMB => (metadataSize / 1000000.0).toStringAsFixed(1);
  String get imageSizeMB => (imageSize / 1000000.0).toStringAsFixed(1);

  // Human-friendly display values. Show GB when size is 1 GB or larger.
  // Use base-10 (SI) units so displayed MB/GB align with the settings slider
  // which works in decimal MB (e.g. 5000 MB = 5 GB). 1 MB = 1,000,000 bytes.
  String _formatBytesReadable(int bytes) {
    final mb = bytes / 1000000.0; // decimal MB
    if (mb >= 1000.0) {
      final gb = mb / 1000.0;
      return '${gb.toStringAsFixed(1)} GB';
    }
    return '${mb.toStringAsFixed(1)} MB';
  }

  String get totalSizeDisplay => _formatBytesReadable(totalSize);
  // Prefer to display the configured MB value so it matches the slider.
  String get maxTotalSizeDisplay => formatDecimalMegabytes(maxTotalSizeMB);

  String get audioSizeDisplay => _formatBytesReadable(audioSize);
  String get metadataSizeDisplay => _formatBytesReadable(metadataSize);
  String get imageSizeDisplay => _formatBytesReadable(imageSize);
}
