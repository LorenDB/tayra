import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:tayra/core/api/http_client_factory.dart';
import 'package:tayra/core/api/models.dart';
import 'package:tayra/core/audio/audio_quality.dart';
import 'package:tayra/core/cache/cache_manager.dart';
import 'package:tayra/core/cache/image_integrity.dart';

/// Service for caching audio files and cover art
class AudioCacheService {
  final CacheManager _cache;

  /// Dedicated Dio instance for file downloads — no receive timeout so that
  /// large audio files (which can take several minutes on slow connections)
  /// are not incorrectly aborted.
  final Dio _dio;

  /// Temp directory provider (injectable for unit tests).
  final Future<Directory> Function() _getTempDir;

  /// Monotonic counter ensuring concurrent downloads never collide on temp
  /// filenames, even when multiple requests start in the same millisecond.
  int _tempFileSeq = 0;

  /// Tracks [CacheManager.clearGeneration] so [_coverPathMemory] is cleared
  /// whenever the underlying cache is wiped.
  int _seenClearGeneration = 0;

  /// In-flight audio downloads by cache key. Concurrent callers share the same
  /// future instead of returning null and treating a race as failure.
  final Map<String, Future<File?>> _audioFutures = {};

  /// Cap concurrent cover downloads so list/page fetches cannot flood the
  /// network and disk while the user is scrolling.
  static const int _maxConcurrentCoverDownloads = 3;
  int _activeCoverDownloads = 0;
  final List<Completer<void>> _coverWaiters = [];

  /// In-flight cover downloads by URL so concurrent list cells await the same
  /// download rather than missing art until a later rebuild.
  final Map<String, Future<File?>> _coverFutures = {};

  /// Prefix for SHA-256 cover art cache keys.
  static const String coverKeyPrefix = 'cover_v2_';

  AudioCacheService(
    this._cache, {
    @visibleForTesting Dio? dio,
    @visibleForTesting Future<Directory> Function()? tempDirProvider,
  }) : _dio =
           dio ??
           createDio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 30),
               // No receiveTimeout: audio files can be very large and take a
               // long time to download. Cover art downloads override this with
               // a per-request receiveTimeout.
             ),
           ),
       _getTempDir = tempDirProvider ?? getTemporaryDirectory,
       _seenClearGeneration = _cache.clearGeneration;

  Future<void> _acquireCoverSlot() async {
    if (_activeCoverDownloads < _maxConcurrentCoverDownloads) {
      _activeCoverDownloads++;
      return;
    }
    final waiter = Completer<void>();
    _coverWaiters.add(waiter);
    await waiter.future;
    // Slot ownership was transferred directly by _releaseCoverSlot().
  }

  void _releaseCoverSlot() {
    while (_coverWaiters.isNotEmpty) {
      final next = _coverWaiters.removeAt(0);
      if (!next.isCompleted) {
        // Hand off the active slot directly to the queued waiter so another
        // caller cannot slip in between decrement and microtask resume.
        next.complete();
        return;
      }
    }
    _activeCoverDownloads = (_activeCoverDownloads - 1).clamp(
      0,
      _maxConcurrentCoverDownloads,
    );
  }

  /// Release resources. Call when the service is no longer needed.
  void dispose() {
    _dio.close(force: true);
  }

  /// Get a cached audio file for [track].
  ///
  /// When [quality] is set, prefers that tier's key, then any other quality
  /// for the same track, then the legacy un-namespaced key.
  Future<File?> getCachedAudio(Track track, {AudioQuality? quality}) async {
    if (quality != null && quality != AudioQuality.auto) {
      final preferred = await _cache.getFile(audioCacheKey(track.id, quality));
      if (preferred != null) return preferred;
    }

    // Any quality-namespaced file is fine for offline / local play.
    for (final key in allQualityAudioCacheKeys(track.id)) {
      final file = await _cache.getFile(key);
      if (file != null) return file;
    }

    // Legacy pre-ladder key.
    return await _cache.getFile(legacyAudioCacheKey(track.id));
  }

  /// Download and cache an audio file for a track at [quality].
  ///
  /// Concurrent callers for the same track+quality share one in-flight future.
  Future<File?> cacheAudio(
    Track track,
    String streamUrl,
    Map<String, String> authHeaders, {
    AudioQuality quality = AudioQuality.high,
    void Function(int, int)? onProgress,
  }) {
    final resolved = quality == AudioQuality.auto ? AudioQuality.high : quality;
    final key = audioCacheKey(track.id, resolved);
    final existingFuture = _audioFutures[key];
    if (existingFuture != null) return existingFuture;

    final future = _cacheAudioImpl(
      track,
      streamUrl,
      authHeaders,
      quality: resolved,
      onProgress: onProgress,
    );
    _audioFutures[key] = future;
    future.whenComplete(() {
      if (identical(_audioFutures[key], future)) {
        _audioFutures.remove(key);
      }
    });
    return future;
  }

  Future<File?> _cacheAudioImpl(
    Track track,
    String streamUrl,
    Map<String, String> authHeaders, {
    required AudioQuality quality,
    void Function(int, int)? onProgress,
  }) async {
    File? tempFile;
    final key = audioCacheKey(track.id, quality);
    try {
      // Check if already cached at this quality
      final existing = await _cache.getFile(key);
      if (existing != null) return existing;

      // Create a strictly unique temp file to download to
      final tempDir = await _getTempDir();
      final ext = _audioExtension(track, quality: quality);
      final seq = ++_tempFileSeq;
      final tempPath = p.join(
        tempDir.path,
        'download_audio_${track.id}_${quality.cacheKeySegment}_'
        '${seq}_${DateTime.now().microsecondsSinceEpoch}$ext',
      );
      tempFile = File(tempPath);

      // Download the file
      await _dio.download(
        streamUrl,
        tempPath,
        options: Options(headers: authHeaders),
        onReceiveProgress: onProgress,
      );

      // Cache the file. If the track or its album is manually marked as
      // downloaded, persist the file as protected immediately so the LRU
      // eviction skips it.
      final isTrackManual = await _cache.isManualDownloaded(
        CacheType.track,
        track.id,
      );
      final isAlbumManual =
          track.album != null
              ? await _cache.isManualDownloaded(
                CacheType.album,
                track.album!.id,
              )
              : false;
      final isProtected = isTrackManual || isAlbumManual;
      await _cache.putFile(
        key,
        FileType.audio,
        tempFile,
        resourceId: track.id,
        resourceParentType: track.album != null ? CacheType.album : null,
        resourceParentId: track.album?.id,
        isProtected: isProtected,
        albumTitle: track.album?.title,
        albumArtistName: track.album?.artist?.name ?? track.artistName,
        albumCoverUrl: track.album?.coverUrl ?? track.coverUrl,
      );

      // Return the cached file
      return await _cache.getFile(key);
    } catch (e) {
      debugPrint(
        'AudioCacheService: failed to cache audio for track ${track.id} '
        '(${quality.apiValue}): $e',
      );
      return null;
    } finally {
      // Always remove the temp download (success path copies into the cache).
      try {
        if (tempFile != null && await tempFile.exists()) {
          await tempFile.delete();
        }
      } catch (_) {}
    }
  }

  /// Check if any quality (or legacy) audio file is cached for [trackId].
  Future<bool> isAudioCached(int trackId) async {
    if (await _cache.audioFileExistsOnDisk(trackId)) return true;
    for (final key in allQualityAudioCacheKeys(trackId)) {
      if (await _cache.getFile(key) != null) return true;
    }
    return await _cache.getFile(legacyAudioCacheKey(trackId)) != null;
  }

  /// Delete all cached audio qualities for a track (including legacy key).
  Future<void> deleteCachedAudio(int trackId) async {
    await _cache.deleteAudioFilesOnDisk(trackId);
  }

  /// In-memory path cache so list tiles do not re-hit SQLite for the same URL
  /// during a scroll session. Values are absolute paths, or `null` for a known
  /// miss (so we do not keep probing).
  final Map<String, String?> _coverPathMemory = {};

  void _syncClearGeneration() {
    final gen = _cache.clearGeneration;
    if (gen != _seenClearGeneration) {
      _seenClearGeneration = gen;
      _coverPathMemory.clear();
    }
  }

  /// Get cached cover art file, or null if not cached or corrupted.
  ///
  /// Results are memoized in-process for the lifetime of this service so
  /// dense grids (e.g. offline albums) do not re-query SQLite per rebuild.
  /// On the first disk read per URL in this session, validates image integrity
  /// and automatically evicts truncated/corrupted files.
  Future<File?> getCachedCoverArt(String coverUrl) async {
    if (coverUrl.isEmpty) return null;
    _syncClearGeneration();
    if (_coverPathMemory.containsKey(coverUrl)) {
      final path = _coverPathMemory[coverUrl];
      if (path == null) return null;
      final file = File(path);
      if (await file.exists()) return file;
      _coverPathMemory.remove(coverUrl);
    }
    for (final key in _coverLookupKeys(coverUrl)) {
      final candidate = await _cache.getFile(key);
      if (candidate == null) continue;
      if (!await isValidImageFile(candidate)) {
        debugPrint(
          'AudioCacheService: evicting corrupted cached cover art for $coverUrl',
        );
        await _cache.deleteFile(key);
        continue;
      }
      _coverPathMemory[coverUrl] = candidate.path;
      return candidate;
    }
    _coverPathMemory[coverUrl] = null;
    return null;
  }

  /// Download and cache cover art.
  ///
  /// Concurrent callers for the same URL share one in-flight future.
  Future<File?> cacheCoverArt(String coverUrl) {
    if (coverUrl.isEmpty) return Future.value(null);
    final existingFuture = _coverFutures[coverUrl];
    if (existingFuture != null) return existingFuture;

    final future = _cacheCoverArtImpl(coverUrl);
    _coverFutures[coverUrl] = future;
    future.whenComplete(() {
      if (identical(_coverFutures[coverUrl], future)) {
        _coverFutures.remove(coverUrl);
      }
    });
    return future;
  }

  Future<File?> _cacheCoverArtImpl(String coverUrl) async {
    File? tempFile;
    try {
      // Check if already cached (cheap) before taking a concurrency slot.
      final existing = await getCachedCoverArt(coverUrl);
      if (existing != null) return existing;

      await _acquireCoverSlot();
      try {
        // Re-check after waiting for a slot — another download may have won.
        final existingAfterWait = await getCachedCoverArt(coverUrl);
        if (existingAfterWait != null) return existingAfterWait;

        // Create a strictly unique temp file so concurrent cover downloads
        // (e.g. medium_square_crop + large_square_crop scheduled together)
        // never write to the same path.
        final tempDir = await _getTempDir();
        final extension = _safeImageExtension(coverUrl);
        final seq = ++_tempFileSeq;
        final tempPath = p.join(
          tempDir.path,
          'download_cover_${seq}_${DateTime.now().microsecondsSinceEpoch}$extension',
        );
        tempFile = File(tempPath);

        // Download the file with a bounded receive timeout so a stalled
        // connection cannot hold a cover slot indefinitely.
        final response = await _dio.download(
          coverUrl,
          tempPath,
          options: Options(receiveTimeout: const Duration(seconds: 30)),
        );

        // Verify downloaded byte length matches Content-Length when uncompressed.
        final contentEncoding =
            response.headers.value(Headers.contentEncodingHeader)?.trim() ?? '';
        final declaredLength = int.tryParse(
          response.headers.value(Headers.contentLengthHeader) ?? '',
        );
        final actualLength = await tempFile.length();
        if (actualLength <= 0) {
          debugPrint(
            'AudioCacheService: rejecting empty cover download for $coverUrl',
          );
          return null;
        }
        if (contentEncoding.isEmpty &&
            declaredLength != null &&
            declaredLength > 0 &&
            actualLength != declaredLength) {
          debugPrint(
            'AudioCacheService: rejecting truncated cover download for '
            '$coverUrl (got $actualLength of $declaredLength bytes)',
          );
          return null;
        }

        // Verify structural image integrity (catches truncated/corrupted JPEGs
        // that native decoders silently render with gray blocks).
        if (!await isValidImageFile(tempFile)) {
          debugPrint(
            'AudioCacheService: rejecting corrupt/invalid image for $coverUrl '
            '($actualLength bytes)',
          );
          return null;
        }

        // Cache the file atomically.
        final key = coverCacheKey(coverUrl);
        await _cache.putFile(key, FileType.coverArt, tempFile);

        // Return the cached file
        final cached = await _cache.getFile(key);
        rememberCoverPath(coverUrl, cached?.path);
        return cached;
      } finally {
        _releaseCoverSlot();
      }
    } catch (e) {
      debugPrint(
        'AudioCacheService: failed to cache cover art for $coverUrl: $e',
      );
      return null;
    } finally {
      try {
        if (tempFile != null && await tempFile.exists()) {
          await tempFile.delete();
        }
      } catch (_) {}
    }
  }

  /// Extract a safe, known image file extension from the URL's path component.
  static String _safeImageExtension(String coverUrl) {
    final path = Uri.tryParse(coverUrl)?.path ?? coverUrl.split('?').first;
    final ext = p.extension(path).toLowerCase();
    const allowed = {'.jpg', '.jpeg', '.png', '.webp', '.gif'};
    return allowed.contains(ext) ? ext : '';
  }

  /// Check if cover art is cached
  Future<bool> isCoverArtCached(String coverUrl) async {
    final file = await getCachedCoverArt(coverUrl);
    return file != null;
  }

  /// Invalidate the in-memory cover path entry after a successful download
  /// so subsequent [getCachedCoverArt] calls see the new file.
  void rememberCoverPath(String coverUrl, String? path) {
    _syncClearGeneration();
    _coverPathMemory[coverUrl] = path;
  }

  /// Delete cached cover art for a given URL, including in-memory state
  /// so that subsequent [getCachedCoverArt] calls re-query from disk.
  Future<void> deleteCachedCoverArt(String coverUrl) async {
    if (coverUrl.isEmpty) return;
    _coverPathMemory.remove(coverUrl);
    _coverFutures.remove(coverUrl);
    for (final key in _coverLookupKeys(coverUrl)) {
      await _cache.deleteFile(key);
    }
  }

  /// Derive a file extension for an audio track's temp download file.
  ///
  /// Lossy ladder qualities are always MP3. For original, uses the MIME type
  /// from the track's first upload when available.
  String _audioExtension(Track track, {AudioQuality? quality}) {
    if (quality != null &&
        quality != AudioQuality.original &&
        quality != AudioQuality.auto) {
      return '.mp3';
    }
    final mime = track.uploads.isNotEmpty ? track.uploads.first.mimetype : null;
    if (mime == null) return '.mp3';
    const mimeToExt = {
      'audio/mpeg': '.mp3',
      'audio/mp3': '.mp3',
      'audio/flac': '.flac',
      'audio/x-flac': '.flac',
      'audio/ogg': '.ogg',
      'audio/opus': '.opus',
      'audio/aac': '.aac',
      'audio/mp4': '.m4a',
      'audio/x-m4a': '.m4a',
      'audio/wav': '.wav',
      'audio/x-wav': '.wav',
      'audio/webm': '.webm',
    };
    // Strip codec parameter (e.g. "audio/ogg; codecs=opus" → "audio/ogg")
    final baseType = mime.split(';').first.trim().toLowerCase();
    return mimeToExt[baseType] ?? '.mp3';
  }

  /// Cache key for a cover URL.
  ///
  /// Funkwhale cover URLs often use a generic filename like `cover.jpg` and
  /// may include query parameters to request resized variants. The key is a
  /// 128-bit SHA-256 prefix of path + query so different thumbnail sizes
  /// never collide and the key stays stable across Dart versions.
  String coverCacheKey(String url) {
    final digest = sha256.convert(utf8.encode(_coverKeySource(url))).toString();
    return '$coverKeyPrefix${digest.substring(0, 32)}';
  }

  /// Keys checked on read, newest format first.
  ///
  /// [coverCacheKey] is what new downloads write. The SHA-1 `cover_` key is
  /// the previous stable format and is kept when the file is a valid image.
  /// [legacyCoverCacheKey] is the old [String.hashCode] format: still read
  /// until startup reconciliation removes it, and always deleted with the
  /// newer keys.
  List<String> _coverLookupKeys(String url) => [
    coverCacheKey(url),
    _sha1CoverCacheKey(url),
    legacyCoverCacheKey(url),
  ];

  /// SHA-1 `cover_` keys written before [coverCacheKey] moved to `cover_v2_`.
  String _sha1CoverCacheKey(String url) {
    final digest = sha1.convert(utf8.encode(_coverKeySource(url)));
    return 'cover_$digest';
  }

  /// `String.hashCode` key format from before cover keys became a content
  /// hash. Only read and deleted, never written.
  @visibleForTesting
  String legacyCoverCacheKey(String url) {
    return 'cover_${_coverKeySource(url).hashCode.toRadixString(16)}';
  }

  String _coverKeySource(String url) {
    final uri = Uri.parse(url);
    return uri.path + (uri.hasQuery ? '?${uri.query}' : '');
  }

  /// Pre-cache tracks from an album (background operation)
  Future<void> preCacheAlbum(
    List<Track> tracks,
    String Function(String) getStreamUrl,
    Map<String, String> authHeaders,
  ) async {
    // Cache up to 10 tracks from the album in the background
    final tracksToCache = tracks.take(10);

    for (final track in tracksToCache) {
      if (track.listenUrl != null) {
        final streamUrl = getStreamUrl(track.listenUrl!);
        // Fire and forget — don't await (default high quality ladder).
        unawaited(
          cacheAudio(track, streamUrl, authHeaders, quality: AudioQuality.high),
        );
      }
    }
  }
}
