import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:tayra/core/api/api_errors.dart';
import 'package:tayra/core/api/api_utils.dart';
import 'package:tayra/core/api/cached_api_repository.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:tayra/core/cache/cache_manager.dart';
import 'package:tayra/core/cache/cache_provider.dart';
import 'package:tayra/core/cache/manual_download_actions.dart';
import 'package:tayra/core/router/navigation_utils.dart';
import 'package:tayra/core/theme/app_theme.dart';
import 'package:tayra/core/theme/palette_provider.dart';
import 'package:tayra/core/widgets/cover_art.dart';
import 'package:tayra/core/widgets/dot_separator.dart';
import 'package:tayra/core/widgets/error_state.dart';
import 'package:tayra/core/widgets/pill_action_button.dart';
import 'package:tayra/core/widgets/popup_menu_row.dart';
import 'package:tayra/core/widgets/shimmer_loading.dart';
import 'package:tayra/core/widgets/tag_chip_list.dart';
import 'package:tayra/core/widgets/track_list_tile.dart';
import 'package:tayra/features/player/player_provider.dart';
import 'package:tayra/features/player/queue_actions.dart';
import 'package:tayra/features/playlists/add_to_playlist_sheet.dart';
import 'package:tayra/features/settings/settings_provider.dart';
import 'package:tayra/features/share/share_link_sheet.dart';

// ── Providers ───────────────────────────────────────────────────────────

final _albumDetailProvider = FutureProvider.family<Album, int>((ref, albumId) {
  ref.keepAlive();
  watchMetadataRevalidation(ref, (key) => key == 'album_$albumId');
  final api = ref.watch(cachedFunkwhaleApiProvider);
  return api.getAlbum(albumId);
});

// Tracks are loaded page-by-page and emitted incrementally so the UI can
// render the first batch immediately without waiting for all pages.
class _AlbumTracksNotifier extends AsyncNotifier<List<Track>> {
  final int albumId;
  int _generation = 0;

  _AlbumTracksNotifier(this.albumId);

  @override
  Future<List<Track>> build() async {
    ref.keepAlive();
    // Track list pages for this album (ordering=position).
    watchMetadataRevalidation(
      ref,
      (key) => key.startsWith('tracks_p') && key.contains('_al$albumId'),
    );
    return _fetchIncremental();
  }

  Future<void> reload() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(_fetchIncremental);
  }

  Future<List<Track>> getAllTracks() async {
    final api = ref.read(cachedFunkwhaleApiProvider);
    final allTracks = await fetchAllPages(
      (page) => api.getTracks(
        album: albumId,
        ordering: 'position',
        pageSize: 100,
        page: page,
      ),
    );
    sortTracksByDiscAndPosition(allTracks);
    return allTracks;
  }

  Future<List<Track>> _fetchIncremental() async {
    final gen = ++_generation;
    final api = ref.read(cachedFunkwhaleApiProvider);
    final first = await api.getTracks(
      album: albumId,
      ordering: 'position',
      pageSize: 100,
      page: 1,
    );
    final allTracks = List<Track>.from(first.results);
    sortTracksByDiscAndPosition(allTracks);
    final firstPage = List<Track>.unmodifiable(allTracks);

    // Background-append remaining pages without blocking first paint.
    if (first.next != null) {
      unawaited(_fetchRemainingPages(api, gen, allTracks, startPage: 2));
    }
    return firstPage;
  }

  Future<void> _fetchRemainingPages(
    CachedFunkwhaleApi api,
    int gen,
    List<Track> allTracks, {
    required int startPage,
  }) async {
    try {
      var page = startPage;
      while (true) {
        if (gen != _generation) return;
        final response = await api.getTracks(
          album: albumId,
          ordering: 'position',
          pageSize: 100,
          page: page,
        );
        if (gen != _generation) return;
        allTracks.addAll(response.results);
        sortTracksByDiscAndPosition(allTracks);
        state = AsyncData(List<Track>.unmodifiable(allTracks));
        // An empty page that still advertises a next one would loop forever.
        if (response.next == null || response.results.isEmpty) break;
        page++;
      }
    } catch (e, st) {
      // Keep whatever pages we already showed.
      debugPrint('Album tracks remaining pages failed: $e\n$st');
    }
  }
}

final _albumTracksProvider =
    AsyncNotifierProvider.family<_AlbumTracksNotifier, List<Track>, int>(
      (int albumId) => _AlbumTracksNotifier(albumId),
    );

// ── Multi-disc list entry types ──────────────────────────────────────────

sealed class _TrackListEntry {}

class _TrackEntry extends _TrackListEntry {
  final Track track;
  final int trackIndex;
  final int? displayPosition;
  _TrackEntry(this.track, this.trackIndex, {this.displayPosition});
}

class _DiscHeaderEntry extends _TrackListEntry {
  final int discNumber;
  final int? totalDurationSeconds;
  _DiscHeaderEntry(this.discNumber, {this.totalDurationSeconds});
}

List<_TrackListEntry> _buildDisplayEntries(
  List<Track> tracks,
  MultiDiscDisplayMode mode,
) {
  final hasMultipleDiscs = tracks.any((t) => (t.discNumber ?? 1) > 1);

  if (!hasMultipleDiscs) {
    return [for (int i = 0; i < tracks.length; i++) _TrackEntry(tracks[i], i)];
  }

  if (mode == MultiDiscDisplayMode.continuousNumbers) {
    return [
      for (int i = 0; i < tracks.length; i++)
        _TrackEntry(tracks[i], i, displayPosition: i + 1),
    ];
  }

  // Disc sections mode: insert a header row before each new disc.
  final items = <_TrackListEntry>[];

  final discDurations = <int, int>{};
  for (final t in tracks) {
    final d = t.discNumber ?? 1;
    final dur = t.duration;
    if (dur != null) {
      discDurations[d] = (discDurations[d] ?? 0) + dur;
    }
  }

  int? currentDisc;
  for (int i = 0; i < tracks.length; i++) {
    final disc = tracks[i].discNumber ?? 1;
    if (disc != currentDisc) {
      items.add(
        _DiscHeaderEntry(disc, totalDurationSeconds: discDurations[disc]),
      );
      currentDisc = disc;
    }
    items.add(_TrackEntry(tracks[i], i));
  }
  return items;
}

// ── Screen ──────────────────────────────────────────────────────────────

class AlbumDetailScreen extends ConsumerWidget {
  final int albumId;

  const AlbumDetailScreen({super.key, required this.albumId});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albumAsync = ref.watch(_albumDetailProvider(albumId));
    final tracksAsync = ref.watch(_albumTracksProvider(albumId));

    return Scaffold(
      backgroundColor: AppTheme.background,
      body: albumAsync.when(
        loading: () => const _AlbumDetailShimmer(),
        error:
            (error, stack) => DetailPageErrorBody(
              title: 'Failed to load album',
              message: describeLoadError(error),
              onRetry: () {
                ref.invalidate(_albumDetailProvider(albumId));
                ref.read(_albumTracksProvider(albumId).notifier).reload();
              },
            ),
        data: (album) {
          final dpr = MediaQuery.devicePixelRatioOf(context);
          // Same 240px the header paints, so the accent is sampled from the
          // rendition on screen rather than from a 200px thumbnail.
          final imageUrl = album.coverUrlFor(240, dpr) ?? album.coverUrl;
          final paletteAsync = ref.watch(
            paletteColorsProvider(encodePaletteKey(imageUrl, null)),
          );
          final dominantColor = paletteAsync.maybeWhen(
            data: (color) => color,
            orElse: () => AppTheme.primary,
          );
          // Text-safe variant: same hue/saturation but lightened enough to
          // meet WCAG AA (4.5:1) against the AMOLED black background. Used
          // for text, small icons, and outlined-button foregrounds where the
          // accent color itself may be too dark to read.
          final textColor = lightenForText(dominantColor);

          return RefreshIndicator(
            color: dominantColor,
            backgroundColor: AppTheme.surfaceContainer,
            onRefresh: () async {
              final api = ref.read(cachedFunkwhaleApiProvider);
              try {
                await Future.wait([
                  api.getAlbum(albumId, forceRefresh: true),
                  api.getTracks(
                    album: albumId,
                    ordering: 'position',
                    pageSize: 100,
                    forceRefresh: true,
                  ),
                ]);
              } catch (_) {
                // Network failure — proceed with invalidation so stale
                // cached data is served rather than leaving the UI stale.
              }
              ref.invalidate(_albumDetailProvider(albumId));
              ref.read(_albumTracksProvider(albumId).notifier).reload();
              await ref.read(_albumDetailProvider(albumId).future);
            },
            child: _AlbumDetailBody(
              album: album,
              tracksAsync: tracksAsync,
              dominantColor: dominantColor,
              textColor: textColor,
            ),
          );
        },
      ),
    );
  }
}

// ── Detail body ─────────────────────────────────────────────────────────

class _AlbumDetailBody extends ConsumerWidget {
  final Album album;
  final AsyncValue<List<Track>> tracksAsync;
  final Color dominantColor;
  final Color textColor;

  const _AlbumDetailBody({
    required this.album,
    required this.tracksAsync,
    required this.dominantColor,
    required this.textColor,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final multiDiscMode = ref.watch(
      settingsProvider.select((s) => s.multiDiscDisplayMode),
    );

    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        // ── Album header with glow ──
        SliverToBoxAdapter(
          child: _AlbumHeader(
            album: album,
            glowColor: dominantColor,
            tracksAsync: tracksAsync,
          ),
        ),

        // ── Album info ──
        SliverToBoxAdapter(
          child: tracksAsync.when(
            data:
                (tracks) => _AlbumInfo(
                  album: album,
                  dominantColor: dominantColor,
                  textColor: textColor,
                  totalDuration: tracks.fold<int>(
                    0,
                    (sum, track) => sum + (track.duration ?? 0),
                  ),
                ),
            // Always pass the computed accent/text colors so the UI (for
            // example the artist name) can tint immediately while tracks are
            // still loading or if track loading failed.
            loading:
                () => _AlbumInfo(
                  album: album,
                  dominantColor: dominantColor,
                  textColor: textColor,
                ),
            error:
                (_, _) => _AlbumInfo(
                  album: album,
                  dominantColor: dominantColor,
                  textColor: textColor,
                ),
          ),
        ),

        // ── Action buttons ──
        SliverToBoxAdapter(
          child: _ActionButtons(
            album: album,
            tracksAsync: tracksAsync,
            dominantColor: dominantColor,
            textColor: textColor,
          ),
        ),

        // ── Track list ──
        tracksAsync.when(
          loading:
              () => SliverToBoxAdapter(
                child: SizedBox(
                  height: (56 + 12) * 6,
                  child: const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: ShimmerList(itemCount: 6, itemHeight: 56),
                  ),
                ),
              ),
          error:
              (error, _) => SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Center(
                    child: Text(
                      'Failed to load tracks. ${describeLoadError(error)}',
                      style: const TextStyle(
                        color: AppTheme.onBackgroundMuted,
                        fontSize: 13,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
              ),
          data: (tracks) {
            if (tracks.isEmpty) {
              return const SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.all(32),
                  child: Center(
                    child: Text(
                      'No tracks available',
                      style: TextStyle(
                        color: AppTheme.onBackgroundMuted,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ),
              );
            }

            final entries = _buildDisplayEntries(tracks, multiDiscMode);
            final hasDiscHeaders = entries.any((e) => e is _DiscHeaderEntry);

            Widget trackTile(_TrackEntry trackEntry) {
              return TrackListTile(
                track: trackEntry.track,
                overridePosition: trackEntry.displayPosition,
                showTrackNumber: true,
                showAlbumArt: false,
                dominantColor: dominantColor,
                textColor: textColor,
                onTap: () async {
                  final allTracks =
                      tracks.length >= album.tracksCount
                          ? tracks
                          : await ref
                              .read(_albumTracksProvider(album.id).notifier)
                              .getAllTracks();
                  if (!context.mounted) return;
                  final targetId = trackEntry.track.id;
                  final startIndex = allTracks.indexWhere(
                    (t) => t.id == targetId,
                  );
                  if (startIndex == -1) return;
                  ref
                      .read(playerProvider.notifier)
                      .playTracks(
                        allTracks,
                        startIndex: startIndex,
                        source: 'album_detail_from_track',
                      );
                },
              );
            }

            // Fixed extent when every row is a uniform track tile (no disc
            // headers). Multi-disc layouts keep a variable-height list.
            if (!hasDiscHeaders) {
              return SliverFixedExtentList(
                itemExtent: kTrackListTileExtentCompact,
                delegate: SliverChildBuilderDelegate((context, index) {
                  return trackTile(entries[index] as _TrackEntry);
                }, childCount: entries.length),
              );
            }

            return SliverList(
              delegate: SliverChildBuilderDelegate((context, index) {
                final entry = entries[index];
                if (entry is _DiscHeaderEntry) {
                  return _DiscHeader(
                    discNumber: entry.discNumber,
                    totalDurationSeconds: entry.totalDurationSeconds,
                  );
                }
                return trackTile(entry as _TrackEntry);
              }, childCount: entries.length),
            );
          },
        ),

        // ── Bottom spacing ──
        const SliverToBoxAdapter(child: SizedBox(height: 100)),
      ],
    );
  }
}

// ── Album header with cover art and glow ────────────────────────────────

class _AlbumHeader extends ConsumerWidget {
  final Album album;
  final Color glowColor;
  final AsyncValue<List<Track>> tracksAsync;

  const _AlbumHeader({
    required this.album,
    required this.glowColor,
    required this.tracksAsync,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final topPadding = MediaQuery.of(context).viewPadding.top;
    const artSize = 240.0;

    final isManual = ref.watch(isManualAlbumProvider(album.id));
    final showPurge = ref.watch(
      settingsProvider.select((s) => s.effectiveShowPurgeCacheOption),
    );

    Future<void> toggleDownload() async {
      // Ensure we have the full list of tracks (wait for paging to finish
      // if necessary) so downloads are queued for every track.
      final tracks =
          await ref
              .read(_albumTracksProvider(album.id).notifier)
              .getAllTracks();
      try {
        final current = ref.read(isManualAlbumProvider(album.id));
        final enabled = await toggleCollectionManualDownload(
          ref: ref,
          parentType: CacheType.album,
          parentId: album.id,
          trackIds: tracks.map((t) => t.id).toList(),
          enqueueTrackIds:
              tracks
                  .where((t) => t.listenUrl != null)
                  .map((t) => t.id)
                  .toList(),
          currentlyManual: current,
        );
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                enabled
                    ? 'Download queued for "${album.title}"'
                    : 'Download removed for "${album.title}"',
              ),
            ),
          );
        }
      } catch (e, st) {
        debugPrint('Album toggle manual failed: $e');
        debugPrintStack(stackTrace: st);
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Failed to update download flag')),
          );
        }
      }
    }

    Future<void> addAlbumToPlaylist() async {
      try {
        // Ensure full track list is available before opening the sheet
        final tracks = await ref.read(_albumTracksProvider(album.id).future);
        final trackIds = tracks.map((t) => t.id).toList();
        if (trackIds.isEmpty) {
          if (context.mounted) {
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(const SnackBar(content: Text('No tracks to add')));
          }
          return;
        }
        if (!context.mounted) return;
        showAddToPlaylistSheet(context, ref, trackIds: trackIds);
      } catch (e) {
        debugPrint('Failed to open add-to-playlist sheet: $e');
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Failed to add album to playlist')),
          );
        }
      }
    }

    Future<void> addAlbumToQueue() async {
      try {
        final tracks =
            await ref
                .read(_albumTracksProvider(album.id).notifier)
                .getAllTracks();
        final message = addTracksToQueue(ref, tracks);
        if (context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(message)));
        }
      } catch (e) {
        debugPrint('Failed to add album to queue: $e');
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Failed to add album to queue')),
          );
        }
      }
    }

    Future<void> playAlbumNext() async {
      try {
        final tracks =
            await ref
                .read(_albumTracksProvider(album.id).notifier)
                .getAllTracks();
        final message = insertTracksToPlayNext(ref, tracks);
        if (context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(message)));
        }
      } catch (e) {
        debugPrint('Failed to insert album to play next: $e');
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Failed to add album to play next')),
          );
        }
      }
    }

    return Stack(
      children: [
        // ── Gradient glow background ──
        Container(
          height: topPadding + artSize + 100,
          decoration: BoxDecoration(
            gradient: AppTheme.nowPlayingTint(glowColor),
          ),
        ),

        // ── Back button ──
        Positioned(
          top: topPadding + 8,
          left: 8,
          child: IconButton(
            icon: const Icon(Icons.arrow_back, color: Colors.white),
            onPressed: () => popPage(context),
          ),
        ),

        // ── Three-dot menu (top-right) ──
        Positioned(
          top: topPadding + 8,
          right: 8,
          child: PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, color: Colors.white),
            color: AppTheme.surfaceContainer,
            onSelected: (value) async {
              if (value == 'edit') {
                context.push('${GoRouterState.of(context).uri}/edit');
              }
              if (value == 'share') {
                await showShareLinkSheet(
                  context,
                  objectType: 'album',
                  objectId: album.id,
                  title: album.title,
                );
              }
              if (value == 'download') toggleDownload();
              if (value == 'play_next') playAlbumNext();
              if (value == 'add_queue') addAlbumToQueue();
              if (value == 'add_playlist') addAlbumToPlaylist();
              if (value == 'purge_cache') {
                try {
                  final mgr = CacheManager.instance;
                  final audioCache = ref.read(audioCacheServiceProvider);

                  // Collect all cover URLs before deleting metadata
                  final coverUrls = album.allCoverUrls.toSet();
                  final tracksData = tracksAsync.maybeWhen(
                    data: (t) => t,
                    orElse: () => null,
                  );
                  if (tracksData != null) {
                    for (final t in tracksData) {
                      if (t.cover != null) coverUrls.addAll(t.cover!.allUrls);
                      if (t.album?.cover != null) {
                        coverUrls.addAll(t.album!.cover!.allUrls);
                      }
                    }
                  }

                  // Clear app-managed cover files and in-memory state
                  for (final url in coverUrls) {
                    await audioCache.deleteCachedCoverArt(url);
                  }

                  // Evict from cached_network_image's built-in disk cache
                  for (final url in coverUrls) {
                    await CachedNetworkImage.evictFromCache(url);
                  }
                  // Drop decoded local/network cover frames from RAM too
                  PaintingBinding.instance.imageCache.clear();

                  // Delete album metadata
                  await mgr.deleteMetadata('album_${album.id}');
                  // Delete all paginated track-list pages for this album
                  await mgr.deleteMetadataLike('tracks_p%_al${album.id}_%');
                  ref.invalidate(_albumDetailProvider(album.id));
                  ref.read(_albumTracksProvider(album.id).notifier).reload();
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          'Cache purged for "${album.title}" — refetching',
                        ),
                      ),
                    );
                  }
                } catch (e) {
                  debugPrint('Purge cache failed: $e');
                }
              }
            },
            itemBuilder:
                (_) => [
                  const PopupMenuItem(
                    value: 'edit',
                    child: PopupMenuRow(
                      icon: Icons.edit_rounded,
                      label: 'Edit album',
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'share',
                    child: PopupMenuRow(
                      icon: Icons.ios_share_rounded,
                      label: 'Share link',
                    ),
                  ),
                  PopupMenuItem(
                    value: 'download',
                    child: PopupMenuRow(
                      icon:
                          isManual
                              ? Icons.download_done_rounded
                              : Icons.download_rounded,
                      label: isManual ? 'Remove download' : 'Download',
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'add_playlist',
                    child: PopupMenuRow(
                      icon: Icons.playlist_add_rounded,
                      label: 'Add to playlist',
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'play_next',
                    child: PopupMenuRow(
                      icon: Icons.queue_play_next,
                      label: 'Play next',
                    ),
                  ),
                  const PopupMenuItem(
                    value: 'add_queue',
                    child: PopupMenuRow(
                      icon: Icons.queue_music_rounded,
                      label: 'Add to queue',
                    ),
                  ),
                  if (showPurge)
                    const PopupMenuItem(
                      value: 'purge_cache',
                      child: PopupMenuRow(
                        icon: Icons.delete_forever_rounded,
                        label: 'Purge and refetch',
                        destructive: true,
                      ),
                    ),
                ],
          ),
        ),

        // ── Centered album art ──
        Positioned(
          top: topPadding + 48,
          left: 0,
          right: 0,
          child: Center(
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(12),
                boxShadow: [
                  BoxShadow(
                    color: glowColor.withValues(alpha: 0.35),
                    blurRadius: 40,
                    spreadRadius: 8,
                  ),
                ],
              ),
              child: CoverArtWidget(
                imageUrl:
                    album.coverUrlFor(
                      artSize,
                      MediaQuery.devicePixelRatioOf(context),
                    ) ??
                    album.coverUrl,
                size: artSize,
                borderRadius: 12,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// ── Album metadata ──────────────────────────────────────────────────────

class _AlbumInfo extends StatelessWidget {
  final Album album;
  final int? totalDuration;
  final Color? dominantColor;
  final Color? textColor;

  const _AlbumInfo({
    required this.album,
    this.totalDuration,
    this.dominantColor,
    this.textColor,
  });

  @override
  Widget build(BuildContext context) {
    final displayDuration =
        (album.duration != null && album.duration! > 0)
            ? album.formattedDuration
            : (totalDuration != null && totalDuration! > 0)
            ? formatTotalDuration(totalDuration!)
            : null;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // ── Title ──
          Text(
            album.title,
            style: const TextStyle(
              color: AppTheme.onBackground,
              fontSize: 22,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.3,
            ),
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 6),

          // ── Artist name (tappable) ──
          if (album.artist != null)
            GestureDetector(
              onTap: () => context.push('/browse/artist/${album.artist!.id}'),
              child: Text(
                album.artist!.name,
                style: TextStyle(
                  color: textColor ?? dominantColor ?? AppTheme.primary,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          const SizedBox(height: 10),

          // ── Metadata row ──
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (album.releaseYear.isNotEmpty) ...[
                Text(
                  album.releaseYear,
                  style: const TextStyle(
                    color: AppTheme.onBackgroundMuted,
                    fontSize: 13,
                  ),
                ),
                const DotSeparator(),
              ],
              Text(
                pluralizeTrack(album.tracksCount),
                style: const TextStyle(
                  color: AppTheme.onBackgroundMuted,
                  fontSize: 13,
                ),
              ),
              if (displayDuration != null) ...[
                const DotSeparator(),
                Text(
                  displayDuration,
                  style: const TextStyle(
                    color: AppTheme.onBackgroundMuted,
                    fontSize: 13,
                  ),
                ),
              ],
            ],
          ),

          // ── Tags ──
          if (album.tags.isNotEmpty) ...[
            const SizedBox(height: 12),
            TagChipList(tags: album.tags),
          ],
        ],
      ),
    );
  }
}

// ── Play All / Shuffle buttons ──────────────────────────────────────────

class _ActionButtons extends ConsumerStatefulWidget {
  final Album album;
  final AsyncValue<List<Track>> tracksAsync;
  final Color dominantColor;
  final Color textColor;

  const _ActionButtons({
    required this.album,
    required this.tracksAsync,
    required this.dominantColor,
    required this.textColor,
  });

  @override
  ConsumerState<_ActionButtons> createState() => _ActionButtonsState();
}

class _ActionButtonsState extends ConsumerState<_ActionButtons> {
  bool _isLoadingAll = false;

  bool get _hasTracks => (widget.tracksAsync.asData?.value ?? []).isNotEmpty;

  Future<List<Track>> _ensureAllTracks() async {
    final current = widget.tracksAsync.asData?.value ?? [];
    if (current.length >= widget.album.tracksCount) return current;
    final notifier = ref.read(_albumTracksProvider(widget.album.id).notifier);
    return notifier.getAllTracks();
  }

  Future<void> _playAll() async {
    if (_isLoadingAll) return;
    setState(() => _isLoadingAll = true);
    try {
      final allTracks = await _ensureAllTracks();
      if (!mounted) return;
      ref
          .read(playerProvider.notifier)
          .playTracks(allTracks, source: 'album_detail_play_all');
    } finally {
      if (mounted) setState(() => _isLoadingAll = false);
    }
  }

  Future<void> _shuffleAll() async {
    if (_isLoadingAll) return;
    setState(() => _isLoadingAll = true);
    try {
      final allTracks = await _ensureAllTracks();
      if (!mounted) return;
      ref
          .read(playerProvider.notifier)
          .playTracks(allTracks, source: 'album_detail_shuffle', shuffle: true);
    } finally {
      if (mounted) setState(() => _isLoadingAll = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final playIcon =
        _isLoadingAll
            ? SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation(
                  widget.dominantColor.computeLuminance() > 0.5
                      ? Colors.black87
                      : Colors.white,
                ),
              ),
            )
            : null;

    final shuffleIcon =
        _isLoadingAll
            ? SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation(widget.textColor),
              ),
            )
            : null;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      child: Row(
        children: [
          Expanded(
            child: PillActionButton(
              icon:
                  _isLoadingAll
                      ? Icons.play_arrow_rounded
                      : Icons.play_arrow_rounded,
              label: _isLoadingAll ? 'Loading...' : 'Play All',
              onPressed: (_hasTracks && !_isLoadingAll) ? _playAll : null,
              color: widget.dominantColor,
              iconWidget: playIcon,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: PillActionButton(
              icon: Icons.shuffle_rounded,
              label: _isLoadingAll ? 'Loading...' : 'Shuffle',
              onPressed: (_hasTracks && !_isLoadingAll) ? _shuffleAll : null,
              isPrimary: false,
              outlineColor: _hasTracks ? widget.textColor : null,
              iconWidget: shuffleIcon,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Disc section header ──────────────────────────────────────────────────

class _DiscHeader extends StatelessWidget {
  final int discNumber;
  final int? totalDurationSeconds;

  const _DiscHeader({required this.discNumber, this.totalDurationSeconds});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 16, right: 16, top: 20, bottom: 4),
      child: Row(
        children: [
          const Icon(
            Icons.album_outlined,
            size: 14,
            color: AppTheme.onBackgroundSubtle,
          ),
          const SizedBox(width: 6),
          Text(
            'Disc $discNumber',
            style: const TextStyle(
              color: AppTheme.onBackgroundSubtle,
              fontSize: 12,
              fontWeight: FontWeight.w500,
              letterSpacing: 0.5,
            ),
          ),
          if (totalDurationSeconds != null) ...[
            const DotSeparator(),
            Text(
              formatTotalDuration(totalDurationSeconds!),
              style: const TextStyle(
                color: AppTheme.onBackgroundSubtle,
                fontSize: 11,
                fontWeight: FontWeight.w400,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ── Shimmer loading state ───────────────────────────────────────────────

class _AlbumDetailShimmer extends StatelessWidget {
  const _AlbumDetailShimmer();

  @override
  Widget build(BuildContext context) {
    final topPadding = MediaQuery.of(context).viewPadding.top;

    return SafeArea(
      top: false,
      child: Column(
        children: [
          SizedBox(height: topPadding + 48),
          // Album art placeholder
          Center(
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                color: AppTheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
          const SizedBox(height: 20),
          // Title placeholder
          Container(
            height: 22,
            width: 220,
            margin: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: AppTheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          const SizedBox(height: 10),
          // Artist placeholder
          Container(
            height: 16,
            width: 140,
            margin: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: AppTheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          const SizedBox(height: 24),
          // Buttons placeholder
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                Expanded(
                  child: Container(
                    height: 44,
                    decoration: BoxDecoration(
                      color: AppTheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(22),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Container(
                    height: 44,
                    decoration: BoxDecoration(
                      color: AppTheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(22),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          // Tracks shimmer
          const Expanded(child: ShimmerList(itemCount: 8, itemHeight: 56)),
        ],
      ),
    );
  }
}
