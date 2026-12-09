import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tayra/core/cache/audio_cache_service.dart';
import 'package:tayra/core/cache/cache_database.dart';
import 'package:tayra/core/cache/cache_manager.dart';
import 'package:tayra/core/cache/image_integrity.dart';

/// Build a valid JPEG whose unique payload is embedded in a COM marker so each
/// test URL produces distinct, verifiable bytes.
Uint8List _makeDistinctJpeg(int id, {int paddingBytes = 256}) {
  final comment = List<int>.generate(paddingBytes, (i) => (id * 31 + i) & 0x7F);
  final comLen = comment.length + 2;
  final out = BytesBuilder();
  out.add([0xFF, 0xD8]); // SOI
  out.add([0xFF, 0xFE, (comLen >> 8) & 0xFF, comLen & 0xFF]); // COM
  out.add(comment);
  // SOF0 100x100
  out.add([
    0xFF,
    0xC0,
    0x00,
    0x0B,
    0x08,
    0x00,
    0x64,
    0x00,
    0x64,
    0x01,
    0x01,
    0x11,
    0x00,
  ]);
  // SOS + scan
  out.add([0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00]);
  out.add([0x12, 0x34, id & 0xFF, 0x56, 0x78]);
  out.add([0xFF, 0xD9]); // EOI
  return out.toBytes();
}

Future<Database> _openInMemoryCacheDb() async {
  sqfliteFfiInit();
  return databaseFactoryFfi.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE cache_metadata (
            cache_key TEXT PRIMARY KEY,
            cache_type TEXT NOT NULL,
            data TEXT NOT NULL,
            size_bytes INTEGER NOT NULL,
            created_at INTEGER NOT NULL,
            last_accessed INTEGER NOT NULL,
            expires_at INTEGER
          )
        ''');
        await db.execute('''
          CREATE TABLE cache_files (
            cache_key TEXT PRIMARY KEY,
            file_type TEXT NOT NULL,
            file_path TEXT NOT NULL,
            size_bytes INTEGER NOT NULL,
            created_at INTEGER NOT NULL,
            last_accessed INTEGER NOT NULL,
            resource_id INTEGER,
            resource_parent_type TEXT,
            resource_parent_id INTEGER,
            is_protected INTEGER DEFAULT 0
          )
        ''');
        await db.execute('''
          CREATE TABLE cache_favorites (
            track_id INTEGER PRIMARY KEY,
            added_at INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE cache_manual_downloads (
            resource_type TEXT NOT NULL,
            resource_id INTEGER NOT NULL,
            added_at INTEGER NOT NULL,
            PRIMARY KEY (resource_type, resource_id)
          )
        ''');
        await db.execute('''
          CREATE TABLE download_queue (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            track_id INTEGER NOT NULL,
            status TEXT NOT NULL DEFAULT 'queued',
            added_at INTEGER NOT NULL,
            error TEXT
          )
        ''');
        await db.execute('''
          CREATE TABLE offline_album_index (
            album_id INTEGER PRIMARY KEY,
            title TEXT NOT NULL,
            artist_name TEXT,
            cover_url TEXT,
            updated_at INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE listen_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            track_id INTEGER NOT NULL,
            listened_at INTEGER NOT NULL
          )
        ''');
      },
    ),
  );
}

void main() {
  late Directory tempRoot;
  late Directory cacheRoot;
  late Directory downloadTempDir;
  late Database db;
  late AudioCacheService audioCache;
  late HttpServer server;

  final servedPayloads = <String, Uint8List>{};
  var activeRequests = 0;
  var peakConcurrentRequests = 0;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('tayra_cover_test_');
    cacheRoot = await Directory(p.join(tempRoot.path, 'cache')).create();
    downloadTempDir = await Directory(p.join(tempRoot.path, 'tmp')).create();

    db = await _openInMemoryCacheDb();
    CacheDatabase.instance.debugSetDatabase(db);
    CacheManager.instance.debugCacheRootDir = cacheRoot;

    servedPayloads.clear();
    activeRequests = 0;
    peakConcurrentRequests = 0;

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      activeRequests++;
      if (activeRequests > peakConcurrentRequests) {
        peakConcurrentRequests = activeRequests;
      }
      try {
        final key =
            req.uri.path + (req.uri.hasQuery ? '?${req.uri.query}' : '');
        final bytes = servedPayloads[key];
        if (bytes == null) {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType('image', 'jpeg');
        req.response.headers.contentLength = bytes.length;
        // Stream in two chunks with a tiny delay to maximize concurrency overlap
        // (the exact condition that triggered the old temp-file race).
        final split = bytes.length ~/ 2;
        req.response.add(bytes.sublist(0, split));
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 15));
        req.response.add(bytes.sublist(split));
        await req.response.close();
      } finally {
        activeRequests--;
      }
    });

    audioCache = AudioCacheService(
      CacheManager.instance,
      dio: Dio(),
      tempDirProvider: () async => downloadTempDir,
    );
  });

  tearDown(() async {
    audioCache.dispose();
    await server.close(force: true);
    CacheManager.instance.debugCacheRootDir = null;
    CacheDatabase.instance.debugSetDatabase(null);
    await db.close();
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  String urlFor(String pathAndQuery) =>
      'http://${server.address.address}:${server.port}$pathAndQuery';

  test(
    'concurrent multi-scale cover downloads never collide or corrupt files',
    () async {
      // Simulate getAlbum scheduling medium + large + artist + many covers in
      // the exact same synchronous tick (same millisecond).
      final paths = <String>[
        '/media/__sized__/attachments/a/cover-crop-200x200-95.jpg',
        '/media/__sized__/attachments/a/cover-crop-600x600-95.jpg',
        '/media/__sized__/attachments/b/artist-crop-200x200-95.jpg',
        for (var i = 0; i < 7; i++)
          '/api/v1/attachments/uuid-$i/proxy/?next=medium_square_crop',
      ];

      for (var i = 0; i < paths.length; i++) {
        // Give large covers much bigger payloads so smaller & larger downloads
        // finish at different times while overlapping.
        servedPayloads[paths[i]] = _makeDistinctJpeg(
          i + 1,
          paddingBytes: i.isOdd ? 12000 : 1024,
        );
      }

      // Fire all downloads simultaneously with zero delay between calls.
      final results = await Future.wait(
        paths.map((path) => audioCache.cacheCoverArt(urlFor(path))),
      );

      for (var i = 0; i < paths.length; i++) {
        final file = results[i];
        expect(file, isNotNull, reason: 'Failed to cache ${paths[i]}');
        final cachedBytes = await file!.readAsBytes();
        expect(
          cachedBytes,
          equals(servedPayloads[paths[i]]),
          reason: 'Cached bytes corrupted or mismatched for ${paths[i]}',
        );
        expect(isValidImageBytes(cachedBytes), isTrue);
      }

      // Semaphore cap must be respected (at most 3 concurrent downloads).
      expect(peakConcurrentRequests, lessThanOrEqualTo(3));

      // All temporary download files must have been cleaned up.
      expect(downloadTempDir.listSync(), isEmpty);
    },
  );

  test('rejects truncated JPEG and HTML responses without caching', () async {
    final fullJpeg = _makeDistinctJpeg(99, paddingBytes: 2048);
    final truncatedJpeg = Uint8List.sublistView(
      fullJpeg,
      0,
      fullJpeg.length ~/ 3,
    );
    const truncatedPath = '/media/truncated.jpg';
    const htmlPath = '/media/error.jpg';

    servedPayloads[truncatedPath] = truncatedJpeg;
    servedPayloads[htmlPath] = Uint8List.fromList(
      '<html><body>502 Bad Gateway</body></html>'.codeUnits,
    );

    expect(await audioCache.cacheCoverArt(urlFor(truncatedPath)), isNull);
    expect(await audioCache.cacheCoverArt(urlFor(htmlPath)), isNull);

    // Neither should be stored in cache_files or on disk.
    final rows = await db.query('cache_files');
    expect(rows, isEmpty);
  });

  test('getCachedCoverArt detects and evicts corrupted file on disk', () async {
    const path = '/media/album-1-600x600.jpg';
    final url = urlFor(path);
    servedPayloads[path] = _makeDistinctJpeg(42, paddingBytes: 2048);

    final cached = await audioCache.cacheCoverArt(url);
    expect(cached, isNotNull);

    // Simulate a previously-corrupted file on disk (truncated to top 20%).
    final fullBytes = await cached!.readAsBytes();
    await cached.writeAsBytes(fullBytes.sublist(0, fullBytes.length ~/ 5));

    // Fresh service instance (cold _coverPathMemory, like next app launch).
    final freshService = AudioCacheService(
      CacheManager.instance,
      dio: Dio(),
      tempDirProvider: () async => downloadTempDir,
    );
    addTearDown(freshService.dispose);

    final result = await freshService.getCachedCoverArt(url);
    expect(result, isNull);
    expect(await cached.exists(), isFalse);
    final rows = await db.query('cache_files');
    expect(rows, isEmpty);
  });

  test(
    'reconcileAndValidateCoverArt purges legacy, corrupt, orphan, and tmp files',
    () async {
      final coverDir = await Directory(
        p.join(cacheRoot.path, FileType.coverArt.name),
      ).create(recursive: true);

      // 1. Valid cover_v2_ entry (must be kept).
      const validUrl = 'https://example.com/media/good-600x600.jpg';
      final validKey = audioCache.coverCacheKey(validUrl);
      final validSrc = File(p.join(downloadTempDir.path, 'good.jpg'));
      await validSrc.writeAsBytes(_makeDistinctJpeg(7));
      await CacheManager.instance.putFile(
        validKey,
        FileType.coverArt,
        validSrc,
      );

      // 1b. Valid SHA-1 key from before cover_v2_ (must be kept).
      final sha1Key = 'cover_${'ab' * 20}';
      final sha1File = File(p.join(coverDir.path, '$sha1Key.jpg'));
      await sha1File.writeAsBytes(_makeDistinctJpeg(11));
      await db.insert('cache_files', {
        'cache_key': sha1Key,
        'file_type': FileType.coverArt.name,
        'file_path': sha1File.path,
        'size_bytes': await sha1File.length(),
        'created_at': 1,
        'last_accessed': 1,
      });

      // 2. Legacy cover_<hash> entry (must be purged even if bytes look valid).
      final legacyFile = File(p.join(coverDir.path, 'cover_deadbeef.jpg'));
      await legacyFile.writeAsBytes(_makeDistinctJpeg(8));
      await db.insert('cache_files', {
        'cache_key': 'cover_deadbeef',
        'file_type': FileType.coverArt.name,
        'file_path': legacyFile.path,
        'size_bytes': await legacyFile.length(),
        'created_at': 1,
        'last_accessed': 1,
      });

      // 3. Corrupt cover_v2_ entry (truncated JPEG, must be purged).
      final corruptKey = 'cover_v2_00000000000000000000000000000001';
      final corruptFile = File(p.join(coverDir.path, '$corruptKey.jpg'));
      final full = _makeDistinctJpeg(9, paddingBytes: 1024);
      await corruptFile.writeAsBytes(full.sublist(0, full.length ~/ 3));
      await db.insert('cache_files', {
        'cache_key': corruptKey,
        'file_type': FileType.coverArt.name,
        'file_path': corruptFile.path,
        'size_bytes': await corruptFile.length(),
        'created_at': 1,
        'last_accessed': 1,
      });

      // 4. Orphan file & stale .tmp file on disk (must be deleted).
      final orphanFile = File(p.join(coverDir.path, 'orphan.jpg'));
      await orphanFile.writeAsBytes(_makeDistinctJpeg(10));
      final staleTmp = File(p.join(coverDir.path, '.cover_v2_abc.1.tmp'));
      await staleTmp.writeAsBytes([0xFF, 0xD8]);

      final removed =
          await CacheManager.instance.reconcileAndValidateCoverArt();
      expect(removed, equals(4));

      // Valid cover_v2_ and SHA-1 files survive intact.
      expect(await CacheManager.instance.getFile(validKey), isNotNull);
      expect(await CacheManager.instance.getFile(sha1Key), isNotNull);
      expect(await sha1File.exists(), isTrue);
      expect(await legacyFile.exists(), isFalse);
      expect(await corruptFile.exists(), isFalse);
      expect(await orphanFile.exists(), isFalse);
      expect(await staleTmp.exists(), isFalse);
    },
  );

  test('coverCacheKey produces distinct SHA-256 keys per size and query', () {
    final medium = audioCache.coverCacheKey(
      'https://fw.example/media/__sized__/attachments/cover-200x200.jpg',
    );
    final large = audioCache.coverCacheKey(
      'https://fw.example/media/__sized__/attachments/cover-600x600.jpg',
    );
    final proxyMed = audioCache.coverCacheKey(
      'https://fw.example/api/v1/attachments/abc/proxy/?next=medium_square_crop',
    );
    final proxyLarge = audioCache.coverCacheKey(
      'https://fw.example/api/v1/attachments/abc/proxy/?next=large_square_crop',
    );

    expect({medium, large, proxyMed, proxyLarge}, hasLength(4));
    expect(medium, startsWith(AudioCacheService.coverKeyPrefix));
  });
}
