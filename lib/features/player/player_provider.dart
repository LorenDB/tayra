import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:tayra/core/router/app_router.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:tayra/core/analytics/analytics.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dio/dio.dart';
import 'package:tayra/core/api/api_utils.dart';
import 'package:tayra/core/api/cached_api_repository.dart';
import 'package:tayra/core/api/client_data_service.dart';
import 'package:tayra/core/audio/audio_quality.dart';
import 'package:tayra/core/cache/audio_cache_service.dart';
import 'package:tayra/core/cache/cache_provider.dart';
import 'package:tayra/core/connectivity/connectivity_provider.dart';
import 'package:tayra/core/platform/app_platform.dart';
import 'package:tayra/features/favorites/favorites_provider.dart';
import 'package:tayra/features/player/playback_errors.dart';
import 'package:tayra/features/player/playback_listen_tracker.dart';
import 'package:tayra/features/player/playback_recovery.dart';
import 'package:tayra/features/player/queue_persistence_service.dart';
import 'package:tayra/features/podcasts/podcast_progress_service.dart';
import 'package:tayra/core/cache/cache_database.dart';
import 'package:tayra/features/settings/settings_provider.dart';
import 'package:tayra/features/share/share_session_provider.dart';
import 'package:tayra/core/auth/auth_provider.dart';

// ── Android Auto browse tree constants ──────────────────────────────────

/// Media ID prefixes for the Android Auto browse tree. Each browsable
/// or playable node in the tree uses a structured ID so that [getChildren]
/// and [playFromMediaId] can parse the type and numeric identifier.
class _BrowseIds {
  static const root = 'root';
  static const recentRoot = 'recent';

  // Top-level category IDs
  static const recentAlbums = 'recent_albums';
  static const artists = 'artists';
  static const playlists = 'playlists';
  static const favorites = 'favorites';

  // Prefixed IDs for child items
  static const albumPrefix = 'album_';
  static const artistPrefix = 'artist_';
  static const playlistPrefix = 'playlist_';
  static const trackPrefix = 'track_';

  // Composite IDs for tracks within a context
  static const albumTrackPrefix = 'album_track_';

  /// Playlist tracks encode both playlist and track: `playlist_track_{pid}_{tid}`.
  static const playlistTrackPrefix = 'playlist_track_';
  static const favoriteTrackPrefix = 'fav_track_';
}

// ── Player state ────────────────────────────────────────────────────────

class PlayerState {
  final List<Track> queue;
  final List<Track> unshuffledQueue;
  final int currentIndex;
  final bool isPlaying;
  final Duration position;
  final Duration duration;
  final bool isShuffled;
  final LoopMode loopMode;
  final bool isLoading;
  final int? loadingRadioId;
  final double playbackSpeed;
  final bool queueCompleted;

  const PlayerState({
    this.queue = const [],
    this.unshuffledQueue = const [],
    this.currentIndex = -1,
    this.isPlaying = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.isShuffled = false,
    this.loopMode = LoopMode.off,
    this.isLoading = false,
    this.loadingRadioId,
    this.playbackSpeed = 1.0,
    this.queueCompleted = false,
  });

  Track? get currentTrack =>
      currentIndex >= 0 && currentIndex < queue.length
          ? queue[currentIndex]
          : null;

  /// True when skip-next can advance (or wrap under [LoopMode.all]).
  bool get hasNext {
    if (queue.isEmpty || currentIndex < 0) return false;
    if (currentIndex < queue.length - 1) return true;
    return loopMode == LoopMode.all;
  }

  /// True when skip-previous can go back (or wrap under [LoopMode.all]).
  bool get hasPrevious {
    if (queue.isEmpty || currentIndex < 0) return false;
    if (currentIndex > 0) return true;
    return loopMode == LoopMode.all;
  }

  double get progress =>
      duration.inMilliseconds > 0
          ? position.inMilliseconds / duration.inMilliseconds
          : 0.0;

  PlayerState copyWith({
    List<Track>? queue,
    List<Track>? unshuffledQueue,
    int? currentIndex,
    bool? isPlaying,
    Duration? position,
    Duration? duration,
    bool? isShuffled,
    LoopMode? loopMode,
    bool? isLoading,
    int? loadingRadioId,
    bool clearLoadingRadioId = false,
    double? playbackSpeed,
    bool? queueCompleted,
  }) {
    return PlayerState(
      queue: queue ?? this.queue,
      unshuffledQueue: unshuffledQueue ?? this.unshuffledQueue,
      currentIndex: currentIndex ?? this.currentIndex,
      isPlaying: isPlaying ?? this.isPlaying,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      isShuffled: isShuffled ?? this.isShuffled,
      loopMode: loopMode ?? this.loopMode,
      isLoading: isLoading ?? this.isLoading,
      loadingRadioId:
          clearLoadingRadioId ? null : (loadingRadioId ?? this.loadingRadioId),
      playbackSpeed: playbackSpeed ?? this.playbackSpeed,
      queueCompleted: queueCompleted ?? this.queueCompleted,
    );
  }
}

/// Current track id only. List rows should watch this instead of selecting on
/// [playerProvider] so position/duration ticks do not re-run selectors for
/// every visible [TrackListTile].
final currentPlayingTrackIdProvider = Provider<int?>((ref) {
  return ref.watch(playerProvider.select((s) => s.currentTrack?.id));
});

// ── Audio handler (runs as foreground service) ──────────────────────────

/// A singleton audio handler that bridges just_audio with the OS media
/// session via audio_service. It manages the actual AudioPlayer and
/// exposes standard media controls (play, pause, skip, seek) to the OS
/// notification / lock screen.
///
/// Also serves as the Android Auto media browse tree provider via the
/// [getChildren], [getMediaItem], [playFromMediaId], and [search]
/// overrides. The browse tree is populated lazily from the Funkwhale
/// API once [api] is injected by the [PlayerNotifier].
class FunkwhaleAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  final AudioPlayer _player = AudioPlayer();

  /// The Funkwhale API client, injected after Riverpod initialisation.
  /// Android Auto browse methods return empty results until this is set.
  CachedFunkwhaleApi? api;

  /// The browse mode setting (albums or artists), injected after init.
  /// Determines what the second category in Android Auto displays.
  BrowseMode browseMode = BrowseMode.albums;

  /// Queue boundary flags — updated by PlayerNotifier so the OS media
  /// session doesn't advertise skip buttons that would be no-ops.
  bool hasNext = false;
  bool hasPrevious = false;

  /// Callback invoked when a track completes. The PlayerNotifier sets this
  /// to wire up its queue-advance / loop logic.
  void Function()? onTrackCompleted;

  FunkwhaleAudioHandler() {
    // Forward playback state to the OS media session.
    // handleError prevents a mid-stream PlayerException (e.g. network drop
    // while buffering) from closing the pipe and killing the OS notification.
    _player.playbackEventStream
        .map(_transformPlaybackEvent)
        .handleError((Object e) {
          debugPrint('FunkwhaleAudioHandler: playbackEventStream error: $e');
        })
        .pipe(playbackState);

    // Forward duration changes.
    _player.durationStream.listen((d) {
      final item = mediaItem.value;
      if (item != null && d != null) {
        mediaItem.add(item.copyWith(duration: d));
      }
    });

    // Listen for track completion.
    _player.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) {
        onTrackCompleted?.call();
      }
    });
  }

  AudioPlayer get audioPlayer => _player;

  PlaybackState _transformPlaybackEvent(PlaybackEvent event) {
    final controls = [
      if (hasPrevious) MediaControl.skipToPrevious,
      if (_player.playing) MediaControl.pause else MediaControl.play,
      if (hasNext) MediaControl.skipToNext,
    ];
    return PlaybackState(
      controls: controls,
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: List.generate(controls.length, (i) => i),
      processingState: _mapProcessingState(_player.processingState),
      playing: _player.playing,
      updatePosition: _player.position,
      bufferedPosition: _player.bufferedPosition,
      speed: _player.speed,
      queueIndex: event.currentIndex,
    );
  }

  AudioProcessingState _mapProcessingState(ProcessingState state) {
    switch (state) {
      case ProcessingState.idle:
        return AudioProcessingState.idle;
      case ProcessingState.loading:
        return AudioProcessingState.loading;
      case ProcessingState.buffering:
        return AudioProcessingState.buffering;
      case ProcessingState.ready:
        return AudioProcessingState.ready;
      case ProcessingState.completed:
        return AudioProcessingState.completed;
    }
  }

  /// Load and play a URL with auth headers, updating the media item metadata.
  Future<void> playUrl({
    required String url,
    required Map<String, String> headers,
    required MediaItem item,
  }) async {
    mediaItem.add(item);
    await _player.setAudioSource(
      AudioSource.uri(Uri.parse(url), headers: headers, tag: item.title),
    );
    await _player.play();
  }

  // ── Standard media controls (called from OS) ──────────────────────────

  /// Callback invoked when the user explicitly pauses via external media
  /// controls (e.g. earbud button, notification). The PlayerNotifier sets
  /// this to prevent spurious interruption events from auto-resuming.
  void Function()? onUserPaused;

  /// Callback invoked when playback is requested from outside the app UI
  /// (notification, lock screen, headset button, MPRIS). The PlayerNotifier
  /// sets this so those requests get the same recovery as the in-app button:
  /// a restored or finished queue is loaded first, and a stale or failed
  /// source is reloaded instead of resumed.
  Future<void> Function()? onPlayRequested;

  @override
  Future<void> play() {
    final requestPlay = onPlayRequested;
    if (requestPlay != null) return requestPlay();
    return _player.play();
  }

  @override
  Future<void> pause() {
    onUserPaused?.call();
    return _player.pause();
  }

  @override
  Future<void> stop() async {
    // An explicit stop counts as a pause for auto-resume decisions.
    onUserPaused?.call();
    await _player.stop();
    // Not super.stop(): it adds an idle state to [playbackState] directly,
    // and a subject that has a stream piped into it (see the constructor)
    // rejects that with a StateError. Stopping the player already sends an
    // idle event down the pipe, which is what turns the notification off;
    // wait for it to arrive.
    await playbackState
        .firstWhere((s) => s.processingState == AudioProcessingState.idle)
        .timeout(
          const Duration(seconds: 2),
          onTimeout: () => playbackState.value,
        );
  }

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> skipToNext() async {
    // Handled by PlayerNotifier which calls our handler indirectly.
    // We just need this override so the OS skip-next button works.
    // The PlayerNotifier hooks into customAction for this.
    await customAction('skipNext', {});
  }

  @override
  Future<void> skipToPrevious() async {
    await customAction('skipPrevious', {});
  }

  // Custom actions are dispatched to the PlayerNotifier.
  void Function(String, Map<String, dynamic>)? onCustomAction;

  @override
  Future<dynamic> customAction(
    String name, [
    Map<String, dynamic>? extras,
  ]) async {
    onCustomAction?.call(name, extras ?? {});
  }

  // ── Android Auto browse tree ──────────────────────────────────────────

  /// Callback that starts playback of a list of tracks from index 0.
  /// Set by [PlayerNotifier] so the handler can trigger queue playback
  /// without a direct Riverpod dependency.
  Future<void> Function(List<Track> tracks, {int startIndex})? onPlayTracks;

  /// Build the browse tree children for [parentMediaId].
  ///
  /// Called by the Android media session (via audio_service) when Android
  /// Auto or another media browser requests the contents of a node.
  @override
  Future<List<MediaItem>> getChildren(
    String parentMediaId, [
    Map<String, dynamic>? options,
  ]) async {
    final apiClient = api;
    if (apiClient == null) return [];

    try {
      // ── Root categories ───────────────────────────────────────────

      if (parentMediaId == _BrowseIds.root ||
          parentMediaId == _BrowseIds.recentRoot) {
        // Build category list based on browse mode setting.
        final categories = <MediaItem>[];

        // Add the primary browse category based on user preference
        if (browseMode == BrowseMode.albums) {
          categories.add(
            MediaItem(
              id: _BrowseIds.recentAlbums,
              title: 'Albums',
              playable: false,
              extras: {
                AndroidContentStyle.playableHintKey:
                    AndroidContentStyle.gridItemHintValue,
                AndroidContentStyle.browsableHintKey:
                    AndroidContentStyle.gridItemHintValue,
              },
            ),
          );
        } else {
          categories.add(
            MediaItem(
              id: _BrowseIds.artists,
              title: 'Artists',
              playable: false,
              extras: {
                AndroidContentStyle.playableHintKey:
                    AndroidContentStyle.gridItemHintValue,
                AndroidContentStyle.browsableHintKey:
                    AndroidContentStyle.gridItemHintValue,
              },
            ),
          );
        }

        // Add remaining categories (always in same order)
        categories.add(
          MediaItem(
            id: _BrowseIds.playlists,
            title: 'Playlists',
            playable: false,
            extras: {
              AndroidContentStyle.playableHintKey:
                  AndroidContentStyle.listItemHintValue,
              AndroidContentStyle.browsableHintKey:
                  AndroidContentStyle.listItemHintValue,
            },
          ),
        );
        categories.add(
          MediaItem(
            id: _BrowseIds.favorites,
            title: 'Favorites',
            playable: false,
            extras: {
              AndroidContentStyle.playableHintKey:
                  AndroidContentStyle.listItemHintValue,
              AndroidContentStyle.browsableHintKey:
                  AndroidContentStyle.listItemHintValue,
            },
          ),
        );

        return categories;
      }

      // ── Recent Albums (grid of albums) ────────────────────────────
      if (parentMediaId == _BrowseIds.recentAlbums) {
        final response = await apiClient.getAlbums(
          ordering: '-creation_date',
          pageSize: 25,
        );
        return response.results
            .map((album) => _albumToMediaItem(album))
            .toList();
      }

      // ── Artists (grid of artists) ─────────────────────────────────
      if (parentMediaId == _BrowseIds.artists) {
        final response = await apiClient.getArtists(
          ordering: 'name',
          pageSize: 50,
          hasAlbums: true,
        );
        return response.results
            .map((artist) => _artistToMediaItem(artist))
            .toList();
      }

      // ── Playlists (list of playlists) ─────────────────────────────
      if (parentMediaId == _BrowseIds.playlists) {
        final response = await apiClient.getPlaylists(
          scope: 'me',
          pageSize: 50,
        );
        return response.results
            .map((playlist) => _playlistToMediaItem(playlist))
            .toList();
      }

      // ── Favorites (list of tracks) ────────────────────────────────
      if (parentMediaId == _BrowseIds.favorites) {
        final allFavorites = await fetchAllPages(
          (page) => apiClient.getFavorites(page: page, pageSize: 50),
        );
        return allFavorites
            .map(
              (fav) => _trackToMediaItem(
                fav.track,
                idPrefix: _BrowseIds.favoriteTrackPrefix,
              ),
            )
            .toList();
      }

      // ── Album detail → tracks ─────────────────────────────────────
      if (parentMediaId.startsWith(_BrowseIds.albumPrefix)) {
        final albumId = int.tryParse(
          parentMediaId.substring(_BrowseIds.albumPrefix.length),
        );
        if (albumId == null) return [];
        final allTracks = await fetchAllPages(
          (page) => apiClient.getTracks(
            album: albumId,
            ordering: 'position',
            pageSize: 100,
            page: page,
          ),
        );
        sortTracksByDiscAndPosition(allTracks);
        return allTracks
            .map(
              (track) => _trackToMediaItem(
                track,
                idPrefix: _BrowseIds.albumTrackPrefix,
              ),
            )
            .toList();
      }

      // ── Artist detail → albums ────────────────────────────────────
      if (parentMediaId.startsWith(_BrowseIds.artistPrefix)) {
        final artistId = int.tryParse(
          parentMediaId.substring(_BrowseIds.artistPrefix.length),
        );
        if (artistId == null) return [];
        final response = await apiClient.getAlbums(
          artist: artistId,
          ordering: '-creation_date',
          pageSize: 50,
        );
        return response.results
            .map((album) => _albumToMediaItem(album))
            .toList();
      }

      // ── Playlist detail → tracks ──────────────────────────────────
      if (parentMediaId.startsWith(_BrowseIds.playlistPrefix)) {
        final playlistId = int.tryParse(
          parentMediaId.substring(_BrowseIds.playlistPrefix.length),
        );
        if (playlistId == null) return [];
        final allPlaylistTracks = await fetchAllPages(
          (page) => apiClient.getPlaylistTracks(
            playlistId,
            page: page,
            pageSize: 100,
          ),
        );
        allPlaylistTracks.sort(
          (a, b) => (a.index ?? 0).compareTo(b.index ?? 0),
        );
        return allPlaylistTracks
            .map((pt) => _playlistTrackToMediaItem(playlistId, pt.track))
            .toList();
      }
    } catch (_) {
      // Return empty on any API error – Android Auto will show
      // "Something went wrong" which is acceptable.
    }

    return [];
  }

  /// Return metadata for a single media item by ID. Android Auto
  /// may call this to display details for an item in the browse tree.
  @override
  Future<MediaItem> getMediaItem(String mediaId) async {
    final apiClient = api;
    if (apiClient == null) {
      return MediaItem(id: mediaId, title: 'Loading...');
    }

    try {
      // Album
      if (mediaId.startsWith(_BrowseIds.albumPrefix) &&
          !mediaId.startsWith(_BrowseIds.albumTrackPrefix)) {
        final id = int.tryParse(
          mediaId.substring(_BrowseIds.albumPrefix.length),
        );
        if (id != null) {
          final album = await apiClient.getAlbum(id);
          return _albumToMediaItem(album);
        }
      }

      // Track (any prefix)
      final trackId = _extractTrackId(mediaId);
      if (trackId != null) {
        final track = await apiClient.getTrack(trackId);
        return _trackToMediaItem(track, idPrefix: _BrowseIds.trackPrefix);
      }
    } catch (_) {
      // Fall through to default
    }

    return MediaItem(id: mediaId, title: 'Unknown');
  }

  /// Start playback when a user taps a playable item in Android Auto.
  @override
  Future<void> playFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) async {
    final apiClient = api;
    if (apiClient == null) return;

    try {
      // ── Single track tap from favorites ───────────────────────────
      if (mediaId.startsWith(_BrowseIds.favoriteTrackPrefix)) {
        final trackId = int.tryParse(
          mediaId.substring(_BrowseIds.favoriteTrackPrefix.length),
        );
        if (trackId == null) return;
        // Load entire favorites list and find the tapped track's position.
        final allFavorites = await fetchAllPages(
          (page) => apiClient.getFavorites(page: page, pageSize: 50),
        );
        final tracks = allFavorites.map((f) => f.track).toList();
        final index = tracks.indexWhere((t) => t.id == trackId);
        await onPlayTracks?.call(tracks, startIndex: index >= 0 ? index : 0);
        return;
      }

      // ── Single track tap from an album ────────────────────────────
      if (mediaId.startsWith(_BrowseIds.albumTrackPrefix)) {
        final trackId = int.tryParse(
          mediaId.substring(_BrowseIds.albumTrackPrefix.length),
        );
        if (trackId == null) return;
        // Determine which album this track belongs to and load all tracks.
        final track = await apiClient.getTrack(trackId);
        if (track.album != null) {
          final allTracks = await fetchAllPages(
            (page) => apiClient.getTracks(
              album: track.album!.id,
              ordering: 'position',
              pageSize: 100,
              page: page,
            ),
          );
          sortTracksByDiscAndPosition(allTracks);
          final index = allTracks.indexWhere((t) => t.id == trackId);
          await onPlayTracks?.call(
            allTracks,
            startIndex: index >= 0 ? index : 0,
          );
        } else {
          await onPlayTracks?.call([track]);
        }
        return;
      }

      // ── Single track tap from a playlist ──────────────────────────
      // Media IDs are `playlist_track_{playlistId}_{trackId}`.
      if (mediaId.startsWith(_BrowseIds.playlistTrackPrefix)) {
        final parsed = _parsePlaylistTrackId(mediaId);
        if (parsed == null) return;
        final (playlistId, trackId) = parsed;
        final allPlaylistTracks = await fetchAllPages(
          (page) => apiClient.getPlaylistTracks(
            playlistId,
            page: page,
            pageSize: 100,
          ),
        );
        allPlaylistTracks.sort(
          (a, b) => (a.index ?? 0).compareTo(b.index ?? 0),
        );
        final tracks = allPlaylistTracks.map((pt) => pt.track).toList();
        final index = tracks.indexWhere((t) => t.id == trackId);
        await onPlayTracks?.call(tracks, startIndex: index >= 0 ? index : 0);
        return;
      }

      // ── Generic track prefix ──────────────────────────────────────
      if (mediaId.startsWith(_BrowseIds.trackPrefix)) {
        final trackId = int.tryParse(
          mediaId.substring(_BrowseIds.trackPrefix.length),
        );
        if (trackId == null) return;
        final track = await apiClient.getTrack(trackId);
        await onPlayTracks?.call([track]);
        return;
      }
    } catch (_) {
      // Silently fail – Android Auto will show a playback error toast.
    }
  }

  /// Search the Funkwhale library from Android Auto's search interface.
  @override
  Future<List<MediaItem>> search(
    String query, [
    Map<String, dynamic>? extras,
  ]) async {
    final apiClient = api;
    if (apiClient == null || query.trim().isEmpty) return [];

    try {
      final result = await apiClient.search(query);
      final items = <MediaItem>[];

      // Albums first (browsable)
      for (final album in result.albums.take(5)) {
        items.add(_albumToMediaItem(album));
      }

      // Artists (browsable)
      for (final artist in result.artists.take(5)) {
        items.add(_artistToMediaItem(artist));
      }

      // Tracks (playable)
      for (final track in result.tracks.take(10)) {
        items.add(_trackToMediaItem(track, idPrefix: _BrowseIds.trackPrefix));
      }

      return items;
    } catch (_) {
      return [];
    }
  }

  // ── Helpers: model → MediaItem ────────────────────────────────────────

  MediaItem _albumToMediaItem(Album album) {
    return MediaItem(
      id: '${_BrowseIds.albumPrefix}${album.id}',
      title: album.title,
      artist: album.artist?.name,
      artUri:
          album.mediaArtUrl != null ? Uri.tryParse(album.mediaArtUrl!) : null,
      playable: false,
      extras: {
        AndroidContentStyle.playableHintKey:
            AndroidContentStyle.listItemHintValue,
      },
    );
  }

  MediaItem _artistToMediaItem(Artist artist) {
    return MediaItem(
      id: '${_BrowseIds.artistPrefix}${artist.id}',
      title: artist.name,
      artUri:
          artist.mediaArtUrl != null ? Uri.tryParse(artist.mediaArtUrl!) : null,
      playable: false,
      extras: {
        AndroidContentStyle.browsableHintKey:
            AndroidContentStyle.gridItemHintValue,
      },
    );
  }

  MediaItem _playlistToMediaItem(Playlist playlist) {
    return MediaItem(
      id: '${_BrowseIds.playlistPrefix}${playlist.id}',
      title: playlist.name,
      displaySubtitle: '${playlist.tracksCount} tracks',
      playable: false,
      extras: {
        AndroidContentStyle.playableHintKey:
            AndroidContentStyle.listItemHintValue,
      },
    );
  }

  MediaItem _trackToMediaItem(Track track, {required String idPrefix}) {
    return MediaItem(
      id: '$idPrefix${track.id}',
      title: track.title,
      artist: track.artistName,
      album: track.albumTitle,
      artUri:
          track.mediaArtUrl != null ? Uri.tryParse(track.mediaArtUrl!) : null,
      duration:
          track.duration != null ? Duration(seconds: track.duration!) : null,
      playable: true,
    );
  }

  /// Playlist track media ID that embeds playlist id so Auto can resume
  /// the full playlist when a single track is tapped.
  MediaItem _playlistTrackToMediaItem(int playlistId, Track track) {
    return MediaItem(
      id: '${_BrowseIds.playlistTrackPrefix}${playlistId}_${track.id}',
      title: track.title,
      artist: track.artistName,
      album: track.albumTitle,
      artUri:
          track.mediaArtUrl != null ? Uri.tryParse(track.mediaArtUrl!) : null,
      duration:
          track.duration != null ? Duration(seconds: track.duration!) : null,
      playable: true,
    );
  }

  /// Parse `playlist_track_{playlistId}_{trackId}` → (playlistId, trackId).
  (int, int)? _parsePlaylistTrackId(String mediaId) {
    if (!mediaId.startsWith(_BrowseIds.playlistTrackPrefix)) return null;
    final rest = mediaId.substring(_BrowseIds.playlistTrackPrefix.length);
    final sep = rest.indexOf('_');
    if (sep <= 0 || sep >= rest.length - 1) return null;
    final playlistId = int.tryParse(rest.substring(0, sep));
    final trackId = int.tryParse(rest.substring(sep + 1));
    if (playlistId == null || trackId == null) return null;
    return (playlistId, trackId);
  }

  /// Extract the numeric track ID from any track-prefixed media ID.
  int? _extractTrackId(String mediaId) {
    final playlistParsed = _parsePlaylistTrackId(mediaId);
    if (playlistParsed != null) return playlistParsed.$2;

    for (final prefix in [
      _BrowseIds.albumTrackPrefix,
      _BrowseIds.favoriteTrackPrefix,
      _BrowseIds.trackPrefix,
    ]) {
      if (mediaId.startsWith(prefix)) {
        return int.tryParse(mediaId.substring(prefix.length));
      }
    }
    return null;
  }
}

// ── Provider for the singleton audio handler ────────────────────────────

final audioHandlerProvider = Provider<FunkwhaleAudioHandler>((ref) {
  // This will be overridden at app startup with the real initialized handler.
  throw UnimplementedError(
    'audioHandlerProvider must be overridden with the initialized handler',
  );
});

/// Android resource used as the playback notification's small icon.
///
/// Android draws it from the alpha channel only, so this has to be the
/// single-colour glyph rather than the launcher icon. audio_service resolves it
/// by name at runtime: it must also be listed in `res/raw/keep.xml`, or the
/// resource shrinker strips it from release builds.
const androidNotificationIconResource = 'drawable/ic_stat_tayra';

/// Initialize the audio handler. Call once at app startup before runApp.
Future<FunkwhaleAudioHandler> initAudioHandler() async {
  final handler = await AudioService.init(
    builder: () => FunkwhaleAudioHandler(),
    config: AudioServiceConfig(
      androidNotificationChannelId: 'dev.lorendb.tayra.player',
      androidNotificationChannelName: 'Tayra Playback',
      androidNotificationOngoing: false,
      androidStopForegroundOnPause: false,
      androidNotificationIcon: androidNotificationIconResource,
      androidBrowsableRootExtras: {
        AndroidContentStyle.supportedKey: true,
        AndroidContentStyle.browsableHintKey:
            AndroidContentStyle.gridItemHintValue,
        AndroidContentStyle.playableHintKey:
            AndroidContentStyle.listItemHintValue,
      },
    ),
  );
  return handler;
}

// ── Player notifier ─────────────────────────────────────────────────────

final playerProvider = NotifierProvider<PlayerNotifier, PlayerState>(
  PlayerNotifier.new,
);

/// Async provider that exposes the persisted list of stashed queues.
/// Invalidated whenever a stash is added, restored, or deleted.
final stashedQueuesProvider = FutureProvider<List<StashedQueue>>((ref) async {
  return QueuePersistenceService.loadStashes();
});

class PlayerNotifier extends Notifier<PlayerState> {
  late final FunkwhaleAudioHandler _handler;
  late final AudioCacheService _audioCache;
  late final PlaybackListenTracker _listenTracker;
  final List<StreamSubscription> _subscriptions = [];

  /// Position to seek to the first time play() is called after a queue
  /// restore.  Set by [_restoreQueue] and cleared once the seek is done.
  Duration? _pendingRestorePosition;

  /// Listen session to resume after a queue restore. Consumed by the first
  /// [_activateListenForTrack] call that matches the session's track ID.
  PersistedListenSession? _pendingRestoreListenSession;

  /// If the active queue was restored from a stash, keep that stash's name
  /// here so re-stashing the same active queue preserves the name.
  String? _activeStashName;

  /// Whether the player currently has a multi-source gapless playlist
  /// loaded via [AudioPlayer.setAudioSources].
  bool _gaplessActive = false;

  /// Fires once when the current attempt's deadline is reached.
  /// Rescheduled from the attempt's original start, never extended by
  /// another buffering signal for the same epoch.
  Timer? _attemptDeadlineTimer;

  /// Foreground idle check. Desktop playback can go stale without a
  /// lifecycle pause, so this does not wait for [onAppResumed].
  Timer? _idleCheckTimer;

  /// Shorter timer used for quality step-down on sustained buffering.
  Timer? _qualityFallbackWatchdog;

  /// Effective streaming quality for the currently loaded track (after
  /// auto-resolution and any stall fallback steps).
  AudioQuality _activeStreamQuality = AudioQuality.original;

  /// Track id we last applied a quality fallback for (cooldown).
  int? _qualityFallbackTrackId;

  /// How many quality steps we've already taken on the current track.
  int _qualityFallbackSteps = 0;

  /// Whether the current track has reached [ProcessingState.ready] at least
  /// once (used to distinguish initial buffer from mid-track rebuffers).
  bool _trackHasBeenReady = false;

  /// Wall-clock when the latest mid-track rebuffer began.
  DateTime? _rebufferStartedAt;

  /// Throttle podcast progress writes (aligned with 2s queue progress).
  int _lastPodcastProgressSeconds = -1;

  /// Channel UUID for the current podcast queue (set by [playTracks]).
  String? _podcastChannelUuid;

  late final PodcastProgressService _podcastProgress;

  /// Whether playback was active when an audio interruption (e.g. phone call)
  /// began. Used to decide whether to auto-resume when the interruption ends.
  bool _wasPlayingBeforeInterruption = false;

  /// Whether an audio interruption is currently in progress.
  bool _interrupted = false;

  /// When true, ignore [AudioPlayer.currentIndexStream] updates. Set around
  /// queue reorders so a transient player index doesn't get treated as a
  /// track change (which would desync UI / re-record listens mid-song).
  bool _ignorePlayerIndexUpdates = false;

  /// Whether the user explicitly paused playback (via UI or external media
  /// controls). Prevents spurious interruption events and radio-timer
  /// recovery from auto-resuming after the user's intentional pause.
  bool _userPaused = false;

  /// Whether the loaded audio source is in a broken state (e.g. a mid-stream
  /// network drop or a failed load). The next call to [play] will reload the
  /// current track from its position instead of trying to resume the stale
  /// source, which would be a no-op and leave the user unable to recover
  /// without restarting the app.
  bool _needsReload = false;

  /// Deadline for the load that is allowed to raise the spinner.
  PlaybackAttempt? _attempt;

  /// Load epoch whose audio source has been installed. Ready/error events
  /// from an older source must not end the attempt that is still resolving.
  int? _sourceCommittedEpoch;

  /// After an attempt is abandoned, late buffering from that source must
  /// not raise the spinner again. Cleared by the next [_beginLoad].
  bool _suppressLoadingSignals = false;

  /// True once [_handler] has been assigned. The state setter runs for
  /// test doubles that never construct a platform player.
  bool _handlerBound = false;

  /// Last time playback made progress, or the time playback was paused.
  DateTime? _lastProgressAt;

  /// Last time the reported position moved forward.
  DateTime? _lastAdvanceAt;

  /// Previous position sample used to detect forward progress.
  Duration? _lastObservedPosition;

  /// Current source is a local file, so recovery must not push it onto
  /// the network.
  bool _playingFromLocalCache = false;

  /// The user asked for audio (play, skip, or a queue start) and a later
  /// connectivity return may retry once unless they paused.
  bool _userIntendedPlay = false;

  /// The single automatic connectivity retry for the current user play
  /// has been consumed.
  bool _connectivityRetryConsumed = false;

  /// Previous normalized network snapshot. Identical follow-ups are no-ops.
  PlaybackNetworkSnapshot? _lastNetwork;

  /// Last position (in whole seconds) at which the queue was saved.
  /// Prevents multiple saves within the same 2-second window.
  int _lastSavedPositionSeconds = -1;

  /// Last time we published a position update into [PlayerState] for UI.
  DateTime? _lastPositionUiPublish;
  static const Duration _positionUiMinInterval = Duration(milliseconds: 200);

  /// Bumped on every play/skip/load so in-flight [setAudioSource] work from a
  /// superseded request cannot apply state or start the wrong track.
  int _loadEpoch = 0;

  /// Serializes gapless playlist edits (tail append, add, insert, remove,
  /// move) so the player's playlist replays the same changes, in the same
  /// order, as [PlayerState.queue].
  Future<void> _gaplessMutationChain = Future<void>.value();

  /// Identifies the multi-source playlist the player currently holds (or is
  /// building). Bumped whenever that playlist is replaced or dropped, so an
  /// edit queued for an older playlist is discarded instead of being applied
  /// to its replacement. Unlike [_loadEpoch] this does not change on a skip
  /// within the same playlist.
  int _gaplessGeneration = 0;

  /// Generation whose initial sources are still being installed. Queue edits
  /// made meanwhile are queued behind that install rather than lost.
  int? _gaplessBuildGeneration;

  /// Guards against re-entrant [ProcessingState.completed] handling.
  bool _handlingCompletion = false;

  int _beginLoad({PlaybackAttemptKind kind = PlaybackAttemptKind.play}) {
    final epoch = ++_loadEpoch;
    _suppressLoadingSignals = false;
    _sourceCommittedEpoch = null;
    if (kind == PlaybackAttemptKind.play) {
      _userIntendedPlay = true;
      _connectivityRetryConsumed = false;
    }
    // A new attempt restarts the idle clock so a reload cannot chain
    // another idle reload on the next timer tick.
    _lastProgressAt = DateTime.now();
    _lastAdvanceAt = null;
    _attempt = anchorAttemptDeadline(
      current: null,
      epoch: epoch,
      now: _lastProgressAt!,
      kind: kind,
    );
    _scheduleAttemptDeadline();
    return epoch;
  }

  bool _isCurrentLoad(int epoch) =>
      mayApplyLoadResult(completionEpoch: epoch, currentEpoch: _loadEpoch);

  /// Another loading/buffering signal for the current epoch. The deadline
  /// stays where [anchorAttemptDeadline] put it unless [loadingSignalStartsNewAttempt]
  /// says this signal is a new attempt.
  void _noteLoadingSignal() {
    if (_suppressLoadingSignals) return;
    final now = DateTime.now();
    final startNew = loadingSignalStartsNewAttempt(
      current: _attempt,
      epoch: _loadEpoch,
      now: now,
      isLoading: state.isLoading,
    );
    final anchored = anchorAttemptDeadline(
      current: startNew ? null : _attempt,
      epoch: _loadEpoch,
      now: now,
      kind:
          startNew
              ? PlaybackAttemptKind.play
              : (_attempt?.kind ?? PlaybackAttemptKind.play),
    );
    final startedNewAttempt = !identical(anchored, _attempt);
    _attempt = anchored;
    if (startedNewAttempt || _attemptDeadlineTimer == null) {
      _scheduleAttemptDeadline();
    }
  }

  void _scheduleAttemptDeadline() {
    _attemptDeadlineTimer?.cancel();
    final attempt = _attempt;
    if (attempt == null || _suppressLoadingSignals) {
      _attemptDeadlineTimer = null;
      return;
    }
    final now = DateTime.now();
    final remaining = attempt.deadlineAt.difference(now);
    if (remaining <= Duration.zero) {
      _attemptDeadlineTimer = null;
      _onAttemptDeadline();
      return;
    }
    _attemptDeadlineTimer = Timer(remaining, _onAttemptDeadline);
  }

  void _onAttemptDeadline() {
    final now = DateTime.now();
    // A load that has already been idle past the stale threshold (the
    // deadline timer was frozen while the process was suspended) is reloaded
    // rather than left paused on the dead pipeline.
    if (!_autoResumeBlocked &&
        decideStaleIdle(_progressSnapshot(now)) ==
            PlaybackIdleAction.reloadNow) {
      unawaited(_reloadFromLastPosition(kind: PlaybackAttemptKind.play));
      return;
    }
    final outcome = stallOutcomeIfExpired(
      attempt: _attempt,
      isLoading: state.isLoading,
      now: now,
    );
    if (outcome == null) {
      // Timer fired slightly early. Arm whatever budget is left.
      if (_attempt != null && state.isLoading) {
        final retryIn = _attempt!.deadlineAt.difference(DateTime.now());
        if (retryIn > Duration.zero) {
          _attemptDeadlineTimer = Timer(retryIn, _onAttemptDeadline);
        }
      }
      return;
    }
    _applyStallOutcome(outcome, notifyUser: true);
  }

  void _applyStallOutcome(
    PlaybackStallOutcome outcome, {
    required bool notifyUser,
    String? message,
  }) {
    if (!shouldApplyStallOutcome(outcome: outcome, currentEpoch: _loadEpoch)) {
      return;
    }
    _loadEpoch++;
    _suppressLoadingSignals = true;
    _attempt = null;
    _attemptDeadlineTimer?.cancel();
    _attemptDeadlineTimer = null;
    _qualityFallbackWatchdog?.cancel();
    _qualityFallbackWatchdog = null;
    if (outcome.markStaleForReload) _needsReload = true;
    _retireGaplessPlaylist();
    if (outcome.pause) {
      _handler.audioPlayer.pause().catchError((_) {});
    }
    if (outcome.clearSpinner || outcome.pause) {
      state = state.copyWith(
        isLoading: outcome.clearSpinner ? false : state.isLoading,
        isPlaying: outcome.pause ? false : state.isPlaying,
      );
    }
    if (notifyUser) {
      final title = state.currentTrack?.title ?? 'track';
      _showPlayerSnack(
        message ?? 'Unable to load "$title". Tap play to retry.',
      );
    }
  }

  /// Drop the spinner and leave the source so the next play reloads it.
  ///
  /// The user gave up on this attempt, so it is treated like a pause: a
  /// later connectivity change must not start it again on its own.
  void cancelOrRetryLoad() {
    if (!state.isLoading && _attempt == null) return;
    _userPaused = true;
    _markPausedProgress(DateTime.now());
    _applyStallOutcome(
      abandonPlaybackAttempt(epoch: _loadEpoch),
      notifyUser: false,
    );
  }

  void _finishAttemptSuccessfully() {
    _attempt = null;
    _attemptDeadlineTimer?.cancel();
    _attemptDeadlineTimer = null;
    _qualityFallbackWatchdog?.cancel();
    _qualityFallbackWatchdog = null;
  }

  /// The source for [epoch] is now the one the platform player will report on.
  /// If that source is already ready, the attempt's deadline ends here.
  void _markSourceCommitted(int epoch) {
    if (!_isCurrentLoad(epoch)) return;
    _sourceCommittedEpoch = epoch;
    final ps = _handler.audioPlayer.processingState;
    if (ps == ProcessingState.ready || ps == ProcessingState.completed) {
      _finishAttemptSuccessfully();
      if (state.isLoading) {
        state = state.copyWith(isLoading: false);
      }
    }
  }

  /// Close an attempt that kept the playlist already loaded (gapless seek) or
  /// gave up without installing a replacement.
  ///
  /// [ignoreFurtherSignals] drops late platform events until the next attempt.
  /// Used when the load failed and the next play must reload.
  void _settleRetainedSource({
    required int epoch,
    required bool seekSucceeded,
    bool ignoreFurtherSignals = false,
  }) {
    if (!_isCurrentLoad(epoch)) return;
    final ps = _handler.audioPlayer.processingState;
    final settlement = settleRetainedSourceAttempt(
      seekSucceeded: seekSucceeded,
      sourceReady:
          ps == ProcessingState.ready || ps == ProcessingState.completed,
    );
    if (settlement.acceptPlatformEvents) {
      _sourceCommittedEpoch = epoch;
    }
    if (settlement.finishAttempt) {
      _finishAttemptSuccessfully();
    }
    if (ignoreFurtherSignals) {
      _suppressLoadingSignals = true;
    }
    if (settlement.clearSpinner && state.isLoading) {
      state = state.copyWith(isLoading: false);
    }
  }

  bool get _currentSourceCommitted => _sourceCommittedEpoch == _loadEpoch;

  /// Audio must not be started on the app's own initiative: the user paused
  /// or stopped, or something else (a call, another app) holds audio focus.
  bool get _autoResumeBlocked => _userPaused || _interrupted;

  bool _positionIsAdvancing(DateTime now) {
    final advancedAt = _lastAdvanceAt;
    if (advancedAt == null) return false;
    return now.difference(advancedAt) <= const Duration(seconds: 5);
  }

  void _observePlaybackProgress(Duration position, DateTime now) {
    final previous = _lastObservedPosition;
    _lastObservedPosition = position;
    if (previous != null &&
        position > previous + const Duration(milliseconds: 400)) {
      _lastProgressAt = now;
      _lastAdvanceAt = now;
      return;
    }
    _lastProgressAt ??= now;
  }

  void _markPausedProgress(DateTime now) {
    _lastAdvanceAt = null;
    _lastProgressAt = now;
  }

  PlaybackProgressSnapshot _progressSnapshot(DateTime now) {
    return PlaybackProgressSnapshot(
      now: now,
      lastProgressAt: _lastProgressAt,
      positionAdvancing: _positionIsAdvancing(now),
      playingFromLocalCache: _playingFromLocalCache,
      networkBacked: !_playingFromLocalCache && state.currentTrack != null,
      attemptStuckLoading: state.isLoading,
      lifecycleWasPaused: false,
    );
  }

  Future<void> _applyIdleDecision(DateTime now) async {
    final action = decideStaleIdle(_progressSnapshot(now));
    if (action == PlaybackIdleAction.none) return;
    if (action == PlaybackIdleAction.reloadNow && !_autoResumeBlocked) {
      await _reloadFromLastPosition(kind: PlaybackAttemptKind.play);
      return;
    }
    _needsReload = true;
    if (action == PlaybackIdleAction.reloadNow && state.isLoading) {
      _applyStallOutcome(
        abandonPlaybackAttempt(epoch: _loadEpoch),
        notifyUser: false,
      );
    }
  }

  Duration _resumePosition() {
    final reported = _handler.audioPlayer.position;
    if (reported > state.position) return reported;
    return state.position;
  }

  Future<void> _reloadFromLastPosition({
    required PlaybackAttemptKind kind,
  }) async {
    final track = state.currentTrack;
    if (track == null) {
      _needsReload = true;
      return;
    }
    // A restored queue has no source yet: the player reports zero, and the
    // resume point is the pending one.
    final pending = _pendingRestorePosition;
    final position = pending ?? _resumePosition();
    final epoch = _beginLoad(kind: kind);
    state = state.copyWith(isLoading: true);
    final loaded = await _loadAndPlay(
      track,
      initialPosition: position,
      epoch: epoch,
    );
    if (pending == null || !loaded || !_isCurrentLoad(epoch)) return;
    // Same hand-over as play(): only stop ignoring position events once the
    // player reports the resume point, so a stale zero cannot replace it.
    await _handler.audioPlayer.positionStream
        .firstWhere((p) => p >= position)
        .timeout(const Duration(seconds: 5), onTimeout: () => position);
    if (!_isCurrentLoad(epoch)) return;
    if (_pendingRestorePosition == pending) _pendingRestorePosition = null;
  }

  bool _isLocalAudioSource(AudioSource source) {
    if (source is UriAudioSource) {
      final scheme = source.uri.scheme;
      return scheme == 'file' || scheme == 'content';
    }
    return false;
  }

  /// Items of a gapless playlist can mix cached files and streams, so the
  /// "playing from a local file" fact has to follow the current item.
  void _syncLocalSourceFlag(int index) {
    final sources = _handler.audioPlayer.audioSources;
    if (index < 0 || index >= sources.length) return;
    _playingFromLocalCache = _isLocalAudioSource(sources[index]);
  }

  PlaybackTransportPhase _transportPhase(DateTime now) {
    if (state.isLoading || (_attempt != null && !_suppressLoadingSignals)) {
      return PlaybackTransportPhase.attempting;
    }
    if (state.isPlaying && _positionIsAdvancing(now)) {
      return PlaybackTransportPhase.playing;
    }
    return PlaybackTransportPhase.idle;
  }

  void _handleConnectivity(List<ConnectivityResult> results) {
    final now = DateTime.now();
    final current = PlaybackNetworkSnapshot.fromResults(results);
    final action = decidePlaybackConnectivity(
      PlaybackConnectivityContext(
        previous: _lastNetwork,
        current: current,
        phase: _transportPhase(now),
        userIntendedPlay: _userIntendedPlay,
        userPaused: _autoResumeBlocked,
        positionAdvancing: _positionIsAdvancing(now),
        playingFromLocalCache: _playingFromLocalCache,
        connectivityRetryConsumed: _connectivityRetryConsumed,
      ),
    );
    _lastNetwork = current;
    switch (action) {
      case PlaybackConnectivityAction.none:
        return;
      case PlaybackConnectivityAction.abandonAttempt:
        _applyStallOutcome(
          abandonPlaybackAttempt(epoch: _loadEpoch),
          notifyUser: false,
        );
        return;
      case PlaybackConnectivityAction.retryOnce:
        _connectivityRetryConsumed = true;
        unawaited(
          _reloadFromLastPosition(kind: PlaybackAttemptKind.connectivityRetry),
        );
        return;
    }
  }

  /// Whether queue edits must be mirrored into the player's playlist: one is
  /// loaded, or one is being installed and will pick the edits up afterwards.
  bool get _mirrorsGaplessPlaylist =>
      _gaplessActive || _gaplessBuildGeneration == _gaplessGeneration;

  /// The player is leaving multi-source mode. Edits still queued for the old
  /// playlist, and a build still in flight, must not touch what replaces it.
  void _retireGaplessPlaylist() {
    _gaplessActive = false;
    _gaplessGeneration++;
  }

  void _chainGaplessWork(Future<void> Function() work) {
    _gaplessMutationChain = _gaplessMutationChain
        .then((_) => work())
        .catchError((Object e, StackTrace st) {
          debugPrint('PlayerNotifier: gapless mutation failed: $e\n$st');
        });
  }

  /// Queue an edit of the player's gapless playlist. Edits run one at a time
  /// in the order the queue changed. [op] receives a check that turns false
  /// once the playlist it was queued for has been replaced or dropped; a
  /// replacement is always built from the live queue, so the edit is already
  /// part of it.
  void _enqueueGaplessMutation(
    Future<void> Function(bool Function() isCurrent) op,
  ) {
    final generation = _gaplessGeneration;
    bool isCurrent() => generation == _gaplessGeneration && _gaplessActive;
    _chainGaplessWork(() async {
      if (!isCurrent()) return;
      await op(isCurrent);
    });
  }

  /// Seek the loaded gapless playlist to [index]. Throws when the player's
  /// playlist does not hold that item, so callers can rebuild it from the
  /// queue. [AudioPlayer.seekToNext] is not used for skips: under
  /// [LoopMode.one] it resolves to the current item.
  Future<void> _seekGaplessTo(int index) async {
    final loaded = _handler.audioPlayer.audioSources.length;
    if (index < 0 || index >= loaded) {
      throw RangeError.range(index, 0, loaded - 1, 'index');
    }
    await _handler.audioPlayer.seek(Duration.zero, index: index);
  }

  void _showPlayerSnack(String message) {
    final ctx = shellNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  PlayerState build() {
    _handler = ref.read(audioHandlerProvider);
    _handlerBound = true;
    _audioCache = ref.read(audioCacheServiceProvider);
    _podcastProgress = PodcastProgressService(CacheDatabase.instance);
    _listenTracker = PlaybackListenTracker(
      onSessionPersisted: (
        trackId,
        recordId,
        persistedSeconds,
        listenedAt, {
        force = false,
      }) {
        QueuePersistenceService.saveListenSession(
          trackId: trackId,
          recordId: recordId,
          persistedSeconds: persistedSeconds,
          listenedAt: listenedAt,
        );
        final clientData = ref.read(clientDataServiceProvider);
        // Mark local row synced once the rich server session exists so
        // retention purge can free older history after upload.
        unawaited(
          clientData
              .linkLocalListenToServer(recordId: recordId, trackId: trackId)
              .catchError((_) {}),
        );
        // Rich server duration PATCH (≥15s / pause / end). No-op when
        // thin-only or no active rich session.
        unawaited(
          clientData
              .syncDuration(trackId, persistedSeconds, force: force)
              .catchError((_) {}),
        );
      },
    );
    _init();
    Future.microtask(() => _restoreQueue());
    Future.microtask(() => _loadPlaybackSpeed());
    _idleCheckTimer?.cancel();
    _idleCheckTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      unawaited(_applyIdleDecision(DateTime.now()));
    });
    ref.read(connectivityResultProvider).whenData((results) {
      _lastNetwork = PlaybackNetworkSnapshot.fromResults(results);
    });
    ref.listen(connectivityResultProvider, (previous, next) {
      next.whenData(_handleConnectivity);
    });
    ref.listen(authStateProvider.select((s) => s.isAuthenticated), (
      previous,
      next,
    ) {
      if (previous == true && !next) {
        unawaited(_handleSignedOut());
      } else if (previous == false && next) {
        _handleSignedIn();
      }
    });
    ref.onDispose(() {
      unawaited(
        _listenTracker
            .dispose(position: _handler.audioPlayer.position)
            .catchError((_) {}),
      );
      for (final sub in _subscriptions) {
        sub.cancel();
      }
      _attemptDeadlineTimer?.cancel();
      _attemptDeadlineTimer = null;
      _idleCheckTimer?.cancel();
      _idleCheckTimer = null;
      _qualityFallbackWatchdog?.cancel();
      _qualityFallbackWatchdog = null;
      _radioFetchTimer?.cancel();
      _radioFetchTimer = null;
    });
    return const PlayerState();
  }

  AudioPlayer get audioPlayer => _handler.audioPlayer;

  @override
  set state(PlayerState value) {
    super.state = value;
    if (!_handlerBound) return;
    _handler.hasNext = value.hasNext;
    _handler.hasPrevious = value.hasPrevious;
  }

  void _init() {
    // Note: API and browse mode are injected in main.dart before runApp,
    // so the handler works even when launched directly from Android Auto.

    // Wire up Android Auto playback to our queue logic.
    _handler.onPlayTracks = (tracks, {int startIndex = 0}) async {
      await playTracks(tracks, startIndex: startIndex);
    };

    // Wire up OS skip buttons and Wear OS commands to our queue logic.
    _handler.onCustomAction = (name, extras) {
      switch (name) {
        case 'skipNext':
          skipNext();
          break;
        case 'skipPrevious':
          skipPrevious();
          break;
        case 'startPlaylist':
          _handleWearStartPlaylist(extras);
          break;
        case 'startPlaylistShuffled':
          _handleWearStartPlaylistShuffled(extras);
          break;
        case 'startRadio':
          _handleWearStartRadio(extras);
          break;
        case 'startRadioShuffled':
          _handleWearStartRadioShuffled(extras);
          break;
        case 'startInstanceRadio':
          _handleWearStartInstanceRadio(extras);
          break;
        case 'startInstanceRadioShuffled':
          _handleWearStartInstanceRadioShuffled(extras);
          break;
        case 'requestBrowseData':
          _handleWearRequestBrowseData();
          break;
        case 'toggleFavorite':
          _handleWearToggleFavorite();
          break;
      }
    };

    // Wire up track completion.
    _handler.onTrackCompleted = _onTrackCompleted;

    // Notification / headset / MPRIS play uses the same path as the in-app
    // button so a restored queue or a broken source is (re)loaded first.
    _handler.onPlayRequested = play;

    // Prevent spurious interruption events from auto-resuming after the user
    // explicitly pauses via external media controls (earbuds, notification).
    _handler.onUserPaused = () {
      _userPaused = true;
      _markPausedProgress(DateTime.now());
    };

    // Listen to playback state.
    _subscriptions.add(
      _handler.audioPlayer.playingStream.listen((isPlaying) async {
        // In gapless mode the player's playing flag stays true after the
        // queue completes (it's an intent flag on ConcatenatingAudioSource).
        // Guard against the playingStream overwriting isPlaying back to true
        // after _onTrackCompleted has set it to false.
        if (isPlaying && state.queueCompleted) {
          return;
        }
        // An abandoned attempt's late play() must not show the spinner's
        // successor as playing, or start audio the user already gave up on.
        if (_suppressLoadingSignals && isPlaying) {
          return;
        }
        state = state.copyWith(isPlaying: isPlaying);
        if (!isPlaying) {
          // Save position when paused
          _saveQueue();
          try {
            await _listenTracker.setPlaying(
              false,
              position: _handler.audioPlayer.position,
            );
          } catch (_) {}
        } else {
          try {
            await _listenTracker.setPlaying(
              true,
              position: _handler.audioPlayer.position,
            );
          } catch (_) {}
        }
      }),
    );

    // Listen to position. Throttle Riverpod UI updates (~5 Hz) so list
    // scrolling elsewhere isn't contending with 20–60 Hz state copies.
    // Persistence + listen tracking still use the true position cadence.
    _subscriptions.add(
      _handler.audioPlayer.positionStream.listen((position) {
        // When no audio source has been loaded yet (e.g. after a queue restore
        // on startup) the idle player emits zero positions. Ignore them so
        // they don't overwrite the restored position in the UI.
        if (_pendingRestorePosition != null) {
          return;
        }
        // A finished source keeps reporting its end position. While playback
        // is parked on one with the position already reset (radio waiting for
        // its next track), keep the reset instead of jumping back to the end.
        // Checking the processing state keeps this from swallowing a seek
        // made while paused at the very start of a track.
        if (!state.isPlaying &&
            state.position == Duration.zero &&
            position > Duration.zero &&
            _handler.audioPlayer.processingState == ProcessingState.completed) {
          return;
        }

        final now = DateTime.now();
        _observePlaybackProgress(position, now);
        final shouldPublishUi =
            _lastPositionUiPublish == null ||
            now.difference(_lastPositionUiPublish!) >= _positionUiMinInterval ||
            // Always publish near zero so "reset" states feel instant.
            position.inMilliseconds < 50 ||
            (position - state.position).inMilliseconds.abs() > 1500;
        if (shouldPublishUi) {
          _lastPositionUiPublish = now;
          state = state.copyWith(position: position);
        }

        // Save position/index only (not the full track list) every 2 seconds.
        // Full queue serialization is reserved for structural changes.
        final secs = position.inSeconds;
        if (secs % 2 == 0 && secs > 0 && secs != _lastSavedPositionSeconds) {
          _lastSavedPositionSeconds = secs;
          unawaited(_saveQueueProgress(position: position));
        }
        // Podcast resume progress (same 2s cadence).
        final track = state.currentTrack;
        if (track != null &&
            track.isPodcast &&
            secs > 0 &&
            secs != _lastPodcastProgressSeconds &&
            secs % 2 == 0) {
          _lastPodcastProgressSeconds = secs;
          unawaited(
            _persistPodcastProgress(
              track,
              position: position,
              forceServer: false,
            ),
          );
        }
        // Do not await — keep the position stream non-blocking for scroll/UI.
        unawaited(_listenTracker.updatePosition(position).catchError((_) {}));
      }),
    );

    // Listen to duration.
    _subscriptions.add(
      _handler.audioPlayer.durationStream.listen((duration) {
        if (duration != null) {
          state = state.copyWith(duration: duration);
        }
      }),
    );

    // Listen to player state for loading.
    _subscriptions.add(
      _handler.audioPlayer.playerStateStream.listen(
        (playerState) {
          final ps = playerState.processingState;
          debugPrint(
            'PlayerNotifier: processingState=$ps, playing=${playerState.playing}',
          );

          if (_suppressLoadingSignals) {
            _qualityFallbackWatchdog?.cancel();
            _qualityFallbackWatchdog = null;
            if (state.isLoading) {
              state = state.copyWith(isLoading: false);
            }
            return;
          }

          final playerLoading =
              ps == ProcessingState.loading || ps == ProcessingState.buffering;
          if (playerLoading) {
            // Mid-track rebuffer (after first ready), not initial load.
            if (_trackHasBeenReady && _rebufferStartedAt == null) {
              _rebufferStartedAt = DateTime.now();
            }
            // Same attempt: this does not move the deadline. A rebuffer
            // after ready starts a new one because the previous attempt
            // was cleared on the way to ready.
            _noteLoadingSignal();
            if (!state.isLoading) {
              state = state.copyWith(isLoading: true);
            }

            // Quality step-down keeps its own shorter timer. Starting a
            // step-down bumps the load epoch, which anchors a new deadline
            // instead of extending this one.
            _qualityFallbackWatchdog?.cancel();
            _qualityFallbackWatchdog = Timer(const Duration(seconds: 8), () {
              if (state.isLoading && !_suppressLoadingSignals) {
                unawaited(_tryQualityFallback());
              }
            });
            return;
          }

          if (_rebufferStartedAt != null) {
            final ms =
                DateTime.now().difference(_rebufferStartedAt!).inMilliseconds;
            Analytics.track('playback_rebuffer', {
              'ms_bucket': ttfaMsBucket(ms),
              'quality': _activeStreamQuality.apiValue,
              'platform': AppPlatform.isWeb ? 'web' : 'native',
            });
            _rebufferStartedAt = null;
          }
          if (ps == ProcessingState.ready || ps == ProcessingState.completed) {
            _trackHasBeenReady = true;
            // Ready from the previous source must not cancel the deadline
            // of an attempt that has not installed its source yet.
            if (_currentSourceCommitted) {
              _finishAttemptSuccessfully();
              if (state.isLoading) {
                state = state.copyWith(isLoading: false);
              }
            }
            return;
          }

          // Idle while we are still resolving a token or probing cache:
          // keep the spinner and the attempt deadline.
          if (_attempt != null && state.isLoading) return;
          if (state.isLoading) {
            state = state.copyWith(isLoading: false);
          }
        },
        onError: (Object e) {
          debugPrint('PlayerNotifier: playerStateStream error: $e');
          if (_suppressLoadingSignals) {
            if (state.isLoading) {
              state = state.copyWith(isLoading: false);
            }
            return;
          }
          if (_attempt != null && !_currentSourceCommitted) return;
          _finishAttemptSuccessfully();
          state = state.copyWith(isLoading: false);
        },
      ),
    );

    // Listen for PlayerException errors from just_audio (e.g. HTTP errors,
    // mid-stream network drops). These are separate from processingState
    // changes so the buffering watchdog never sees them.
    _subscriptions.add(
      _handler.audioPlayer.errorStream.listen((error) {
        debugPrint('PlayerNotifier: audioPlayer error: $error');
        // Abandoned and failed loads suppress late errors until the next
        // attempt. An uncommitted attempt is still resolving its source, so
        // an error from the previous source is not this attempt.
        if (_suppressLoadingSignals) return;
        if (_attempt != null && !_currentSourceCommitted) return;
        // Try one quality step-down before giving up to the user.
        // The step-down is its own attempt and does not extend this deadline.
        if (ref.read(settingsProvider).autoQualityFallback &&
            _activeStreamQuality.lowerTier != null &&
            !_suppressLoadingSignals) {
          unawaited(_tryQualityFallback());
          return;
        }
        final title = state.currentTrack?.title ?? 'track';
        _applyStallOutcome(
          abandonPlaybackAttempt(epoch: _loadEpoch),
          notifyUser: true,
          message: 'Unable to play "$title". Tap play to retry.',
        );
      }),
    );

    _subscriptions.add(
      _handler.audioPlayer.currentIndexStream.listen((index) {
        // Skip while reordering — moveAudioSource can emit intermediate
        // indices that would otherwise look like a track change.
        if (_ignorePlayerIndexUpdates) return;

        // When gapless playback is active and the player auto-advances to a
        // new track (index changed without a manual skip), update our state.
        if (_gaplessActive &&
            index != null &&
            index != state.currentIndex &&
            index >= 0 &&
            index < state.queue.length) {
          state = state.copyWith(currentIndex: index);
          _syncLocalSourceFlag(index);

          final newTrack = state.currentTrack;
          if (newTrack != null) {
            _updateMediaItemForTrack(newTrack);
            // Record server-side listen for new track (rich or thin).
            unawaited(_recordServerListen(newTrack));
          }

          _saveQueue();
        }

        // Proactively prefetch radio tracks when near end of current track
        _maybePrefetchRadioTrack();
      }),
    );

    _subscriptions.add(
      _handler.audioPlayer.positionDiscontinuityStream.listen((event) async {
        final previousIndex = event.previousEvent.currentIndex;
        final nextIndex = event.event.currentIndex;

        if (event.reason == PositionDiscontinuityReason.seek) {
          final isTrackChange =
              previousIndex != null &&
              nextIndex != null &&
              previousIndex != nextIndex;
          if (isTrackChange) {
            return;
          }

          try {
            await _listenTracker.handleSeek(
              previousPosition: event.previousEvent.updatePosition,
              newPosition: event.event.updatePosition,
            );
          } catch (_) {}
          return;
        }

        if (event.reason == PositionDiscontinuityReason.autoAdvance) {
          // Ends local + rich server session so the next activate/record
          // opens a fresh listening row.
          await _finalizeListenAt(event.previousEvent.updatePosition);

          _pendingRestoreListenSession = null;

          if (nextIndex != null &&
              nextIndex >= 0 &&
              nextIndex < state.queue.length) {
            try {
              await _listenTracker.activate(
                state.queue[nextIndex],
                position: event.event.updatePosition,
                isPlaying: _handler.audioPlayer.playing,
              );
            } catch (_) {}
          }
        }
      }),
    );

    // ── Audio session & interruption handling ─────────────────────────
    // just_audio manages AudioSession.configure/setActive internally.
    // We only listen for interruption / becomingNoisy events here.
    Future.microtask(() async {
      try {
        final session = await AudioSession.instance;

        _subscriptions.add(
          session.interruptionEventStream.listen((event) {
            if (event.begin) {
              _wasPlayingBeforeInterruption = state.isPlaying && !_userPaused;
              _interrupted = true;
              _userPaused = false;
              _handler.audioPlayer.pause();
            } else {
              // Only auto-resume if _interrupted is still true, meaning the
              // user hasn't manually resumed playback during the interruption
              // (play() clears _interrupted when the user explicitly acts).
              final shouldAutoResume = _interrupted && !_userPaused;
              _interrupted = false;
              _userPaused = false;
              switch (event.type) {
                case AudioInterruptionType.pause:
                case AudioInterruptionType.duck:
                  if (shouldAutoResume && _wasPlayingBeforeInterruption) {
                    play();
                  }
                  break;
                case AudioInterruptionType.unknown:
                  break;
              }
              _wasPlayingBeforeInterruption = false;
            }
          }),
        );

        _subscriptions.add(
          session.becomingNoisyEventStream.listen((_) {
            pause();
          }),
        );
      } catch (e) {
        debugPrint('PlayerNotifier: AudioSession init error: $e');
      }
    });

    // Sync initial playback state to avoid missing the first play event
    // due to a race between stream subscription and playback starting.
    Future.microtask(() {
      state = state.copyWith(isPlaying: _handler.audioPlayer.playing);
    });
  }

  /// Whether a queue restore is currently reading from storage.
  bool _restoringQueue = false;

  /// Restore the queue state from persistent storage (on app launch, and
  /// after signing back in with nothing queued).
  Future<void> _restoreQueue() async {
    if (_restoringQueue) return;
    _restoringQueue = true;
    final epochAtStart = _loadEpoch;
    try {
      final savedState = await QueuePersistenceService.restoreQueue();
      if (savedState == null || savedState.queue.isEmpty) return;

      // Playback may already have been requested (Android Auto, a media
      // button, a share link) while the saved queue was being read. Never
      // replace a live queue with the stored one.
      if (state.queue.isNotEmpty || _loadEpoch != epochAtStart) return;

      // Validate current index is within bounds
      final validIndex = savedState.currentIndex.clamp(
        0,
        savedState.queue.length - 1,
      );

      // Derive duration from the saved state or from the track metadata.
      final currentTrack =
          validIndex >= 0 && validIndex < savedState.queue.length
              ? savedState.queue[validIndex]
              : null;
      final metadataDuration =
          currentTrack?.duration != null
              ? Duration(seconds: currentTrack!.duration!)
              : null;
      // A completed queue points back at its first track, while the saved
      // duration can still be the last track's. Prefer the track's own.
      final trackDuration =
          savedState.isCompleted
              ? (metadataDuration ?? savedState.duration)
              : (savedState.duration ?? metadataDuration);

      // When the queue completed at save time, the persisted position is the
      // end of the last track — not a valid resume point. Reset to zero so
      // playback starts from the beginning of track 0 on restore.
      final restorePosition =
          savedState.isCompleted ? Duration.zero : savedState.position;

      // Restore queue and playback state
      state = state.copyWith(
        queue: savedState.queue,
        unshuffledQueue: savedState.unshuffledQueue,
        currentIndex: validIndex,
        isShuffled: savedState.isShuffled,
        loopMode: _parseLoopMode(savedState.loopMode),
        position: restorePosition,
        duration: trackDuration ?? Duration.zero,
        queueCompleted: savedState.isCompleted,
      );

      // Restore the saved playback position so it can be seeked to once the
      // user taps play.  We intentionally do NOT call setAudioSource here
      // because just_audio will buffer a network stream indefinitely when
      // no play() follows, causing the UI to spin forever.
      //
      // _pendingRestorePosition being non-null is the signal that the audio
      // source has not been loaded yet.  We always set it (even to zero) so
      // that play() knows it must call _loadAndPlay first.
      _pendingRestorePosition = restorePosition;
      _pendingRestoreListenSession = savedState.listenSession;
    } catch (e) {
      // Failed to restore - clear corrupted state
      await QueuePersistenceService.clearQueue();
      if (state.queue.isEmpty) {
        _retireGaplessPlaylist();
        state = PlayerState(playbackSpeed: state.playbackSpeed);
      }
    } finally {
      _restoringQueue = false;
    }
  }

  /// Save the current queue state to persistent storage.
  ///
  /// Call on structural changes (play new list, reorder, shuffle, etc.).
  /// For periodic position updates use [_saveQueueProgress] instead.
  Future<void> _saveQueue() async {
    if (state.queue.isEmpty) return;

    await QueuePersistenceService.saveQueue(
      queue: state.queue,
      unshuffledQueue: state.unshuffledQueue,
      currentIndex: state.currentIndex,
      position: state.position,
      duration: state.duration,
      isShuffled: state.isShuffled,
      loopMode: _loopModeToString(state.loopMode),
      isCompleted: state.queueCompleted,
    );
  }

  /// Persist only playback cursor fields — avoids re-encoding the full queue
  /// on every 2s position tick (major main-isolate hitch with long queues).
  ///
  /// Pass [position] from the live position stream; UI state may lag due to
  /// publish throttling and would under-report progress on kill/resume.
  Future<void> _saveQueueProgress({Duration? position}) async {
    if (state.queue.isEmpty) return;

    await QueuePersistenceService.savePlaybackProgress(
      currentIndex: state.currentIndex,
      position: position ?? state.position,
      duration: state.duration,
      isCompleted: state.queueCompleted,
    );
  }

  Future<void> _finalizeListenAt(Duration position) async {
    try {
      await _listenTracker.finalizeAt(position: position);
    } catch (_) {}
    // Clear rich server session so same-track replay opens a new row.
    try {
      await _clientData.endSession();
    } catch (_) {}
  }

  Future<void> _finalizeListenAtTrackEnd(Duration position) async {
    try {
      await _listenTracker.finalizeAt(
        position: position,
        forceAccumulate: true,
      );
    } catch (_) {}
    try {
      await _clientData.endSession();
    } catch (_) {}
  }

  Future<void> _finalizeCurrentListen() =>
      _finalizeListenAt(_handler.audioPlayer.position);

  Future<void> _activateListenForTrack(
    Track track, {
    Duration position = Duration.zero,
    bool? isPlaying,
  }) async {
    try {
      final resume =
          _pendingRestoreListenSession?.trackId == track.id
              ? _pendingRestoreListenSession
              : null;
      _pendingRestoreListenSession = null;
      await _listenTracker.activate(
        track,
        position: position,
        isPlaying: isPlaying ?? _handler.audioPlayer.playing,
        resume: resume,
      );
    } catch (_) {}
  }

  String _loopModeToString(LoopMode mode) {
    switch (mode) {
      case LoopMode.off:
        return 'off';
      case LoopMode.all:
        return 'all';
      case LoopMode.one:
        return 'one';
    }
  }

  LoopMode _parseLoopMode(String mode) {
    switch (mode) {
      case 'all':
        return LoopMode.all;
      case 'one':
        return LoopMode.one;
      default:
        return LoopMode.off;
    }
  }

  CachedFunkwhaleApi get _api => ref.read(cachedFunkwhaleApiProvider);

  ClientDataService get _clientData => ref.read(clientDataServiceProvider);

  /// Gapless (concatenated multi-source) playlists. Disabled on web:
  /// just_audio does not support gapless there, and using [setAudioSources]
  /// on HTML5 audio leaves the UI able to advance while the same decoded
  /// audio keeps playing after a few track changes.
  bool get _isGaplessEnabled =>
      !AppPlatform.isWeb && ref.read(settingsProvider).gaplessPlayback;

  /// Pause the current HTML audio without disposing the just_audio
  /// platform player.
  ///
  /// Used to mute immediately while the next stream URL is resolved.
  /// The actual source swap happens in [_replaceSingleAudioSource], which
  /// must [AudioPlayer.stop] on web — pause alone is not enough (see there).
  Future<void> _silenceWebAudio() async {
    if (!AppPlatform.isWeb) return;
    try {
      await _handler.audioPlayer.pause();
    } catch (_) {}
  }

  /// Start playback without waiting for the track to finish.
  ///
  /// just_audio's [AudioPlayer.play] future completes on pause / stop /
  /// completion. On web that means "the whole track", so `await play()`
  /// inside a load path treats the next skip's `pause()` as a failed
  /// load. We only wait until `playing` is true (or a quick abort we
  /// can retry), then detach the leftover future.
  Future<void> _startPlayback() async {
    final player = _handler.audioPlayer;
    Object? lastError;

    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        final playFuture = player.play();
        unawaited(
          playFuture.catchError((Object e, StackTrace st) {
            if (!isPlayInterruptedError(e)) {
              debugPrint('PlayerNotifier: play() failed: $e\n$st');
            }
          }),
        );
        // play() broadcasts playing=true before its first await.
        if (player.playing) return;
        await playFuture.timeout(const Duration(seconds: 5));
        return;
      } on TimeoutException {
        // Still waiting on the web play-until-done future — audio has
        // started (or will shortly). Do not treat this as a load failure.
        return;
      } catch (e) {
        lastError = e;
        if (!isPlayInterruptedError(e) || attempt == 3) break;
        debugPrint(
          'PlayerNotifier: play() aborted (attempt $attempt), retrying: $e',
        );
        try {
          await player.pause();
        } catch (_) {}
        await Future<void>.delayed(Duration(milliseconds: 40 * attempt));
      }
    }

    if (lastError != null && !isPlayInterruptedError(lastError)) {
      throw lastError;
    }
  }

  /// Replace the player's single audio source.
  ///
  /// On web this **stops** (not just pauses) first. just_audio_web caches
  /// [ConcatenatingAudioSource] players by the [AudioPlayer]'s stable
  /// playlist id. [AudioPlayer.setAudioSource] reuses that id with new
  /// children, but the web plugin keeps the first child's URI and skips
  /// the `<audio>` reload — so the UI advances while the first track
  /// keeps playing. [AudioPlayer.stop] disposes the platform player and
  /// that cache; the next [setAudioSource] binds a fresh element.
  ///
  /// Do not `await play()` across this teardown — on web that future
  /// lasts the whole track and races the disposed element. Use
  /// [_startPlayback] instead.
  Future<void> _replaceSingleAudioSource(
    AudioSource source, {
    Duration? initialPosition,
  }) async {
    final player = _handler.audioPlayer;
    // Always clear multi-source / gapless state for single-track loads.
    _retireGaplessPlaylist();
    if (AppPlatform.isWeb) {
      try {
        await player.stop();
      } catch (_) {}
      // Let Chrome finish dropping the previous <audio> before we create
      // a new one. Otherwise play() can race the teardown and reject
      // with AbortError ("media was removed from the document").
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await player.setAudioSource(source, initialPosition: initialPosition);
  }

  /// Server listen: rich POST when client-data supported, else thin scrobble.
  Future<void> _recordServerListen(Track track) async {
    try {
      await _clientData.recordTrackStarted(track);
    } catch (_) {
      // Non-critical telemetry
    }
  }

  /// True when the app should not rely on network streaming.
  bool get _isOffline => ref.read(offlineStateProvider).isOffline;

  /// Share-link stream credential for logged-out visitors only.
  String? get _activeShareToken {
    if (ref.read(authStateProvider).isAuthenticated) return null;
    final token = ref.read(shareSessionTokenProvider);
    if (token == null || token.isEmpty) return null;
    return token;
  }

  /// Whether [track] can be started without the network (local audio file).
  bool _isTrackCached(Track track) {
    return ref.read(offlineTrackIdsProvider).contains(track.id);
  }

  /// Find the next (or previous) playable index in [queue].
  ///
  /// Online: any index is considered playable (may stream).
  /// Offline: only tracks with local audio. Returns null if none found
  /// in the given direction before leaving the list bounds.
  int? _findPlayableIndex(List<Track> queue, int from, {int step = 1}) {
    if (queue.isEmpty) return null;
    if (!_isOffline) {
      return (from >= 0 && from < queue.length) ? from : null;
    }
    final offlineIds = ref.read(offlineTrackIdsProvider);
    if (offlineIds.isEmpty) return null;
    for (var i = from; i >= 0 && i < queue.length; i += step) {
      if (offlineIds.contains(queue[i].id)) return i;
    }
    return null;
  }

  /// Offline skip-next target: the next track with local audio, wrapping to
  /// the start under [LoopMode.all]. Null when there is no other such track.
  int? _nextOfflineIndex({required bool canWrap}) {
    var index = _findPlayableIndex(state.queue, state.currentIndex + 1);
    if (index == null && canWrap) {
      index = _findPlayableIndex(state.queue, 0);
      // Avoid restarting the same track if it's the only offline one.
      if (index == state.currentIndex) index = null;
    }
    return index;
  }

  /// Offline skip-previous target, mirroring [_nextOfflineIndex].
  int? _previousOfflineIndex({required bool canWrap}) {
    var index = _findPlayableIndex(
      state.queue,
      state.currentIndex - 1,
      step: -1,
    );
    if (index == null && canWrap) {
      index = _findPlayableIndex(state.queue, state.queue.length - 1, step: -1);
      if (index == state.currentIndex) index = null;
    }
    return index;
  }

  void _showOfflineUnavailableSnack(String? title) {
    final ctx = shellNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final label = (title != null && title.isNotEmpty) ? '"$title"' : 'track';
    ScaffoldMessenger.of(
      ctx,
    ).showSnackBar(SnackBar(content: Text('$label is not available offline')));
  }

  /// Resolved streaming quality from user settings + network.
  AudioQuality get _preferredStreamQuality {
    final preferred = ref.read(settingsProvider).streamingQuality;
    final metered = ref.read(isMeteredNetworkProvider);
    return resolveStreamingQuality(preferred, onMeteredNetwork: metered);
  }

  /// Quality used for offline / background full-file downloads.
  AudioQuality get _preferredDownloadQuality {
    final preferred = ref.read(settingsProvider).downloadQuality;
    final concrete =
        preferred == AudioQuality.auto ? AudioQuality.high : preferred;
    return resolveStreamingQuality(concrete);
  }

  /// Build a single [AudioSource] for a track, preferring cached local files.
  Future<AudioSource> _audioSourceForTrack(
    Track track, {
    bool probeCache = true,
    AudioQuality? qualityOverride,
  }) async {
    final listenUrl = track.listenUrl;
    if (listenUrl == null) {
      throw Exception('Track ${track.id} has no listen URL');
    }

    final quality = qualityOverride ?? _preferredStreamQuality;

    if (probeCache && AppPlatform.supportsOfflineCache) {
      final cachedFile = await _audioCache.getCachedAudio(
        track,
        quality: quality,
      );
      if (cachedFile != null) {
        return AudioSource.uri(cachedFile.uri);
      }
    }

    if (_isOffline) {
      throw Exception('Track ${track.id} not available offline');
    }

    final shareToken = _activeShareToken;
    if (shareToken == null) {
      await _api.ensureStreamAuth();
    }
    final streamUrl = _api.getStreamUrl(
      listenUrl,
      quality: quality,
      shareToken: shareToken,
    );
    // Web media cannot send custom headers; token is in the query string.
    // Share streams use ?share=; skip Bearer to avoid mixing auth modes.
    final headers =
        (AppPlatform.isWeb || shareToken != null)
            ? <String, String>{}
            : _api.authHeaders;
    return AudioSource.uri(Uri.parse(streamUrl), headers: headers);
  }

  /// Load queue tracks into the player as a multi-source playlist for gapless
  /// playback. Builds the start window first so first audio is not blocked by
  /// probing every later track, then appends the remainder.
  ///
  /// Returns true on success, false on failure (caller falls back to
  /// single-track loading).
  Future<bool> _loadGaplessSource(
    int startIndex, {
    Duration? initialPosition,
  }) async {
    _needsReload = false;

    // Web: single HTMLAudioElement cannot do reliable multi-source/gapless
    // playlists (just_audio marks gapless unsupported on web). Always fall
    // back so each skip reloads via [setAudioSource].
    if (AppPlatform.isWeb) {
      _retireGaplessPlaylist();
      return false;
    }

    // Offline: gapless would mix stream URLs for uncached tracks and stall.
    // Force the single-track path which skips uncached items.
    if (_isOffline) {
      _retireGaplessPlaylist();
      return false;
    }

    final queue = state.queue;
    if (queue.isEmpty || startIndex < 0 || startIndex >= queue.length) {
      _retireGaplessPlaylist();
      return false;
    }

    final sourceEpoch = _loadEpoch;
    // This build replaces whatever playlist the player holds. Edits queued
    // for the old one are dropped; [queue] already contains them.
    final generation = ++_gaplessGeneration;
    _gaplessBuildGeneration = generation;
    bool isCurrentPlaylist() => generation == _gaplessGeneration;

    // Window: current track + next two. Probe cache for these; others use
    // stream URLs without serial disk checks so start is faster.
    const windowAhead = 2;
    final windowEnd = (startIndex + 1 + windowAhead).clamp(0, queue.length);

    // Hold queue edits made from here on until the playlist is installed and
    // its tail appended, so they land on top of it in the order they happened.
    final installed = Completer<bool>();
    _chainGaplessWork(() async {
      // Bounded: a load the platform never answers must not hold every later
      // playlist edit hostage. If it does land after this, the playlist just
      // keeps its start window and is rebuilt when the player runs out.
      final ok = await installed.future.timeout(
        _gaplessInstallWait,
        onTimeout: () => false,
      );
      if (!ok) return;
      await _appendGaplessTail(
        queue,
        fromIndex: windowEnd,
        isCurrent: () => isCurrentPlaylist() && _gaplessActive,
      );
    });

    try {
      Future<AudioSource> buildAt(int i) {
        final inWindow = i >= startIndex && i < windowEnd;
        return _audioSourceForTrack(queue[i], probeCache: inWindow);
      }

      // Parallel build for the prefix that setAudioSources needs immediately.
      final initialSources = await Future.wait(
        List.generate(windowEnd, buildAt),
      );
      // Only a newer playlist (or a single-track load) cancels the install.
      // A skip that raced this build acted on the old playlist, which no
      // longer matches the queue; installing this one puts them back in step.
      if (!isCurrentPlaylist()) return false;

      // Update notification metadata for the starting track.
      _updateMediaItemForTrack(queue[startIndex]);
      _activeStreamQuality = _preferredStreamQuality;
      _qualityFallbackSteps = 0;
      _qualityFallbackTrackId = null;

      await _handler.audioPlayer.setAudioSources(
        initialSources,
        initialIndex: startIndex,
        initialPosition: initialPosition,
      );
      if (!isCurrentPlaylist()) return false;

      // The player now holds this playlist, even when the request that built
      // it has been superseded: keep mirroring the queue into it.
      _gaplessActive = true;
      installed.complete(true);
      if (!_isCurrentLoad(sourceEpoch)) return false;
      _playingFromLocalCache = _isLocalAudioSource(initialSources[startIndex]);
      _markSourceCommitted(sourceEpoch);

      // Explicitly seek so the positionStream reliably reports the correct
      // position before play() is called (see comment in _loadTrack).
      if (initialPosition != null) {
        await _handler.audioPlayer.seek(initialPosition);
      }

      // Sync the player's loop mode so it can handle looping natively.
      _handler.audioPlayer.setLoopMode(state.loopMode);

      return true;
    } catch (e) {
      debugPrint('Failed to build gapless source: $e');
      // A newer playlist build or a single-track load already took over.
      if (!isCurrentPlaylist()) return false;
      _retireGaplessPlaylist();
      if (!_isCurrentLoad(sourceEpoch)) return false;
      _playingFromLocalCache = false;
      // Source failed to load; reload on next play() attempt.
      _needsReload = true;
      return false;
    } finally {
      if (_gaplessBuildGeneration == generation) {
        _gaplessBuildGeneration = null;
      }
      if (!installed.isCompleted) installed.complete(false);
    }
  }

  /// How long queued playlist edits wait for a playlist to be installed.
  /// Comfortably past [playbackAttemptDeadline], after which the attempt has
  /// been abandoned anyway.
  static const Duration _gaplessInstallWait = Duration(seconds: 45);

  /// Sources appended per platform call while filling in the rest of a
  /// gapless playlist. Batching keeps a several-thousand-track queue from
  /// needing one round trip per track.
  static const int _gaplessTailChunk = 32;

  /// Append the rest of [queue] once the initial window is installed. Runs on
  /// the playlist edit chain, so queue edits made meanwhile apply after it.
  Future<void> _appendGaplessTail(
    List<Track> queue, {
    required int fromIndex,
    required bool Function() isCurrent,
  }) async {
    for (
      var start = fromIndex;
      start < queue.length;
      start += _gaplessTailChunk
    ) {
      if (!isCurrent()) return;
      final end = (start + _gaplessTailChunk).clamp(0, queue.length);
      try {
        final sources = await Future.wait([
          for (var i = start; i < end; i++)
            _audioSourceForTrack(queue[i], probeCache: false),
        ]);
        if (!isCurrent()) return;
        await _handler.audioPlayer.addAudioSources(sources);
      } catch (e) {
        // Leaving a gap would shift every later index against the queue, so
        // stop here. Playback rebuilds from the queue when the player runs
        // out of sources (see [_handleTrackCompleted]).
        debugPrint(
          'PlayerNotifier: stopped appending gapless sources at '
          'track ${queue[start].id}: $e',
        );
        return;
      }
    }
  }

  /// Update the OS media notification for the given track.
  void _updateMediaItemForTrack(Track track) {
    _handler.mediaItem.add(
      MediaItem(
        id: track.id.toString(),
        title: track.title,
        artist: track.artistName,
        album: track.albumTitle,
        artUri:
            track.mediaArtUrl != null ? Uri.tryParse(track.mediaArtUrl!) : null,
        duration:
            track.duration != null ? Duration(seconds: track.duration!) : null,
      ),
    );
  }

  // Radio session state (when playing a radio stream)
  int? _radioSessionId;
  int? _radioId;
  Timer? _radioFetchTimer;

  /// Identity of the radio "next track" request in flight, if any.
  Object? _radioFetchInFlight;

  Future<Track?> _parseTrackFromRaw(dynamic raw) async {
    try {
      // Direct track map
      if (raw is Map<String, dynamic>) {
        // Common full track payload with listen_url
        if (raw.containsKey('id') && raw.containsKey('listen_url')) {
          return Track.fromJson(raw);
        }

        // Wrapped track: { "track": {...} } or { "track": 123 }
        if (raw.containsKey('track')) {
          final trackVal = raw['track'];
          if (trackVal is Map<String, dynamic>) {
            return Track.fromJson(trackVal);
          }
          if (trackVal is int) {
            try {
              return await _api.getTrack(trackVal);
            } catch (_) {
              return null;
            }
          }
          if (trackVal is String && int.tryParse(trackVal) != null) {
            try {
              return await _api.getTrack(int.parse(trackVal));
            } catch (_) {
              return null;
            }
          }
        }

        // Sometimes APIs return { "results": [...] } or similar
        if (raw.containsKey('results') &&
            raw['results'] is List &&
            (raw['results'] as List).isNotEmpty) {
          final first = (raw['results'] as List).first;
          // Recurse to parse the first element
          return await _parseTrackFromRaw(first);
        }

        // Occasionally the server returns just an id inside a map, e.g. {"id": 123}
        if (raw.containsKey('id') && raw.keys.length == 1) {
          final idVal = raw['id'];
          if (idVal is int) {
            try {
              return await _api.getTrack(idVal);
            } catch (_) {
              return null;
            }
          }
          if (idVal is String && int.tryParse(idVal) != null) {
            try {
              return await _api.getTrack(int.parse(idVal));
            } catch (_) {
              return null;
            }
          }
        }
      }

      // List responses
      if (raw is List && raw.isNotEmpty) {
        final first = raw.first;
        // If the first element is a map, try to parse it as a track
        if (first is Map<String, dynamic>) {
          return Track.fromJson(first);
        }
        // If list of ids
        if (first is int) {
          try {
            return await _api.getTrack(first);
          } catch (_) {
            return null;
          }
        }
        if (first is String && int.tryParse(first) != null) {
          try {
            return await _api.getTrack(int.parse(first));
          } catch (_) {
            return null;
          }
        }
      }

      // Raw is a plain int -> treat as track id
      if (raw is int) {
        try {
          return await _api.getTrack(raw);
        } catch (_) {
          return null;
        }
      }

      // Raw is a numeric string -> treat as id
      if (raw is String && int.tryParse(raw) != null) {
        try {
          return await _api.getTrack(int.parse(raw));
        } catch (_) {
          return null;
        }
      }
    } catch (_) {
      // Swallow parse errors silently in production; defensive parsing
      // paths above will fallback to other strategies.
    }
    return null;
  }

  /// Start radio playback for a given radio id. This creates a radio session
  /// on the server, fetches the initial track, prefetches a small buffer of
  /// upcoming tracks and then starts a background fetcher to keep the queue
  /// populated.
  Future<void> startRadio(int radioId) async {
    state = state.copyWith(loadingRadioId: radioId);
    try {
      // Radio / playlist / track ids are left out of analytics on purpose:
      // events count feature use, not what is being listened to.
      Analytics.track('radio_start_requested');
      // related_object_id must be sent as an integer. Sending it as a
      // string caused a server 500 on some Funkwhale instances.
      RadioSession session;
      try {
        // Follow the official Funkwhale Android client: for radios from the
        // radios list we should create a session with radio_type='custom'
        // and include `custom_radio` with the radio id.
        session = await _api.createRadioSession({
          'radio_type': 'custom',
          'custom_radio': radioId,
        });
      } on DioException catch (e) {
        // Log detailed diagnostics and retry with the schema-expected
        // string form. Some servers are inconsistent; this will surface
        // the server response body for debugging.
        debugPrint(
          'createRadioSession DioException: '
          'status=${e.response?.statusCode}, '
          'data=${e.response?.data}, '
          'request=${e.requestOptions.data}',
        );

        try {
          session = await _api.createRadioSession({
            'radio_type': 'radio',
            'related_object_id': radioId.toString(),
          });
        } on DioException catch (e2) {
          debugPrint(
            'createRadioSession retry failed: '
            'status=${e2.response?.statusCode}, '
            'data=${e2.response?.data}, '
            'request=${e2.requestOptions.data}',
          );
          rethrow;
        }
      }

      _radioSessionId = session.id;
      _radioId = radioId;
      Analytics.track('radio_session_created', {'used_session': true});

      // Fetch the first track (raw) and try to parse it.
      final rawFirst = await _api.postNextRadioTrackRaw(_radioSessionId!);
      Track? first = await _parseTrackFromRaw(rawFirst);
      if (first == null) {
        // Fallback to the radio sample endpoint
        try {
          first = await _api.getRadioTrack(radioId);
        } catch (_) {}
      }
      if (first == null) throw Exception('No track returned for radio');

      // Play the initial track (this replaces the current queue).
      await playTracks([first], source: 'radio');
      state = state.copyWith(clearLoadingRadioId: true);
      _startRadioFetchTimer();
      Analytics.track('radio_started', {'source': 'session'});
    } catch (e) {
      // If session creation fails (500 on some servers) fall back to a
      // session-less strategy: repeatedly call the radio sample endpoint
      // GET /api/v1/radios/radios/{id}/tracks/ which many servers support.
      debugPrint('startRadio encountered error creating session: $e');

      try {
        // First attempt to get one track via the sample endpoint.
        final first = await _api.getRadioTrack(radioId);
        _radioSessionId = null;
        _radioId = radioId;

        await playTracks([first], source: 'radio-fallback');
        state = state.copyWith(clearLoadingRadioId: true);
        Analytics.track('radio_started', {'source': 'fallback'});

        // Start the periodic radio fetch timer (also prefetches one track).
        _startRadioFetchTimer();
        return;
      } catch (fallbackErr) {
        state = state.copyWith(clearLoadingRadioId: true);
        debugPrint('startRadio fallback also failed: $fallbackErr');
        _showPlayerSnack('Unable to start radio. Please try again.');
      }
    }
  }

  /// Start an "instance" (built-in) radio such as 'random', 'favorites',
  /// or 'actor-content'. These radios are client-side presets that ask the
  /// server to create a session for the given radio_type string. [loadingId]
  /// is used only for UI loading state (can be a sentinel negative id).
  Future<void> startInstanceRadio(
    String radioType,
    int loadingId, {
    String? relatedObjectId,
  }) async {
    state = state.copyWith(loadingRadioId: loadingId);
    try {
      RadioSession session;
      try {
        final body = <String, dynamic>{'radio_type': radioType};
        if (relatedObjectId != null) {
          body['related_object_id'] = relatedObjectId;
        }
        session = await _api.createRadioSession(body);
      } on DioException catch (_) {
        // Retry with related_object_id as string if present (some servers
        // are picky about typing).
        try {
          final body = <String, dynamic>{'radio_type': radioType};
          if (relatedObjectId != null) {
            body['related_object_id'] = relatedObjectId.toString();
          }
          session = await _api.createRadioSession(body);
        } on DioException catch (e2) {
          debugPrint(
            'createInstanceRadioSession failed: ${e2.response?.statusCode} ${e2.response?.data}',
          );
          rethrow;
        }
      }

      _radioSessionId = session.id;
      _radioId = null;

      // Fetch the first track from the session and start playback.
      final rawFirst = await _api.postNextRadioTrackRaw(_radioSessionId!);
      final first = await _parseTrackFromRaw(rawFirst);
      if (first == null) {
        throw Exception('No track returned for instance radio');
      }

      await playTracks([first], source: 'instance-radio');
      state = state.copyWith(clearLoadingRadioId: true);
      _startRadioFetchTimer();
    } catch (e) {
      debugPrint('startInstanceRadio failed: $e');
      // Clear loading state on failure
      state = state.copyWith(clearLoadingRadioId: true);
      _showPlayerSnack('Unable to start radio. Please try again.');
    }
  }

  /// Stop radio background fetcher and clear radio session state. Does not
  /// modify the current queue so the user can keep listening if desired.
  Future<void> stopRadio() async {
    _radioFetchTimer?.cancel();
    _radioFetchTimer = null;
    _radioSessionId = null;
    _radioId = null;
    _radioFetchInFlight = null;
    Analytics.track('radio_stopped');
  }

  /// Ask the server for the next radio track and append it to the queue.
  /// One request at a time; a track that arrives after the radio was stopped
  /// or replaced is discarded rather than added to whatever is playing now.
  Future<void> _fetchNextRadioTrack() async {
    if (_radioFetchInFlight != null) return;
    final sessionId = _radioSessionId;
    final radioId = _radioId;
    if (sessionId == null && radioId == null) return;

    final request = Object();
    _radioFetchInFlight = request;
    try {
      Track? track;
      if (sessionId != null) {
        final raw = await _api.postNextRadioTrackRaw(sessionId);
        track = await _parseTrackFromRaw(raw);
      } else if (radioId != null) {
        track = await _api.getRadioTrack(radioId);
      }
      if (_radioSessionId != sessionId || _radioId != radioId) return;
      if (track != null) addToQueue([track]);
    } finally {
      if (identical(_radioFetchInFlight, request)) _radioFetchInFlight = null;
    }
  }

  Future<void> _maybePrefetchRadioTrack() async {
    if (_radioSessionId == null && _radioId == null) return;
    if (state.currentIndex < state.queue.length - 1) return;
    try {
      await _fetchNextRadioTrack();
    } catch (_) {}
  }

  /// Radio: the player finished its last source before the next track had
  /// been fetched. Continue with the track that has since been queued.
  Future<void> _continueRadioAt(int nextIndex) async {
    if (nextIndex < 0 || nextIndex >= state.queue.length) return;
    final epoch = _beginLoad();
    final track = state.queue[nextIndex];
    state = state.copyWith(currentIndex: nextIndex, isLoading: true);

    if (_isGaplessEnabled && !_isOffline) {
      final loaded = await _loadGaplessSource(nextIndex);
      if (!_isCurrentLoad(epoch)) return;
      if (loaded) {
        await _startPlayback();
        if (!_isCurrentLoad(epoch)) return;
        state = state.copyWith(
          isLoading: false,
          isPlaying: _handler.audioPlayer.playing,
        );
        await _activateListenForTrack(track);
        await _recordServerListen(track);
        _saveQueue();
        return;
      }
    }

    await _loadAndPlay(track, epoch: epoch);
    if (!_isCurrentLoad(epoch)) return;
    _saveQueue();
  }

  /// How often a running radio tops up its queue and checks whether playback
  /// ran dry. Adjustable so tests need not wait on real seconds.
  @visibleForTesting
  static Duration radioFetchInterval = const Duration(seconds: 4);

  /// Periodic timer that keeps the radio queue populated and resumes
  /// playback when the player ran out of audio before a fetch completed.
  void _startRadioFetchTimer() {
    _radioFetchTimer?.cancel();
    _radioFetchTimer = Timer.periodic(radioFetchInterval, (_) async {
      if (_radioFetchInFlight != null) return;
      try {
        // Keep at least one track ahead of the currently playing track.
        final ahead = state.queue.length - state.currentIndex - 1;
        if (ahead < 1) {
          await _fetchNextRadioTrack();
        }

        // If playback ran dry (the last source finished before the next
        // track could be appended), continue with the queue as it is now.
        // Don't auto-resume when the user paused or audio focus is held
        // elsewhere.
        //
        // We gate on processingState == completed rather than just
        // !state.isPlaying so that a pause, an audio interruption, or a
        // brief playingStream flicker from a playback-device change on
        // Android (which can transiently report isPlaying=false while the
        // source stays in the ready state) doesn't spuriously resume the
        // radio.  Only a genuinely-exhausted source ends up in the completed
        // state. A load already in flight (the normal advance when the next
        // track was ready) is left alone.
        if (_handler.audioPlayer.processingState == ProcessingState.completed &&
            state.currentIndex < state.queue.length - 1 &&
            !state.isPlaying &&
            !state.isLoading &&
            !_autoResumeBlocked) {
          await _continueRadioAt(state.currentIndex + 1);
        }
      } catch (_) {}
    });
  }

  /// Forget the active queue and silence the player. [epoch] is the load
  /// that owns the reset. [forgetPersisted] also removes the stored copy, so
  /// the queue does not come back on the next launch.
  Future<void> _dropActiveQueue({
    required int epoch,
    required bool forgetPersisted,
  }) async {
    _settleRetainedSource(epoch: epoch, seekSucceeded: false);
    _playingFromLocalCache = false;
    _needsReload = false;
    // Nothing is left to play, so nothing may be auto-resumed either.
    _userIntendedPlay = false;
    _pendingRestorePosition = null;
    _pendingRestoreListenSession = null;
    _retireGaplessPlaylist();
    _podcastChannelUuid = null;
    // Clearing the active queue means it's no longer the restored stash.
    _activeStashName = null;
    // The speed is a player setting, not part of the queue being cleared.
    state = PlayerState(playbackSpeed: state.playbackSpeed);
    await _handler.audioPlayer.stop();
    if (forgetPersisted) {
      await QueuePersistenceService.clearQueue();
    }
  }

  /// The session ended (manual logout or an expired one). Stop audio and
  /// drop the queue from memory: it belongs to the account that was signed
  /// in, and its streams can no longer be authorized.
  ///
  /// The stored copy is the auth layer's call: a manual logout has already
  /// wiped it, while an expired session keeps it so signing back in to the
  /// same server picks the queue up again (see [_handleSignedIn]).
  Future<void> _handleSignedOut() async {
    final epoch = _beginLoad();
    final position = _handler.audioPlayer.position;
    await stopRadio();
    await _dropActiveQueue(epoch: epoch, forgetPersisted: false);
    await _finalizeListenAt(position);
  }

  /// Signed in with nothing queued: bring back the queue stored for this
  /// account, if there is one.
  void _handleSignedIn() {
    if (state.queue.isEmpty) unawaited(_restoreQueue());
  }

  /// Play a list of tracks starting at the given index.
  ///
  /// When [shuffle] is true, [tracks] is treated as the canonical
  /// (unshuffled) order: it is stored as the base queue
  /// ([PlayerState.unshuffledQueue]) and a shuffled view is derived for
  /// active playback. This keeps a single source of truth (the unshuffled
  /// list) so that toggling shuffle off later restores the original order
  /// rather than some stale previous queue.
  Future<void> playTracks(
    List<Track> tracks, {
    int startIndex = 0,
    String? source,
    Duration? initialPosition,
    bool shuffle = false,
    String? podcastChannelUuid,
  }) async {
    // Invalidate any in-flight load from a previous play/skip request.
    final epoch = _beginLoad();
    _userPaused = false;
    await _finalizeCurrentListen();
    if (!_isCurrentLoad(epoch)) return;

    const radioSources = {'radio', 'radio-fallback', 'instance-radio'};
    if (source == null || !radioSources.contains(source)) {
      await stopRadio();
    }
    if (!_isCurrentLoad(epoch)) return;

    // Bind channel UUID for podcast progress dual-write / channel filters.
    if (source == 'podcast') {
      _podcastChannelUuid = podcastChannelUuid;
    } else if (source != 'stash_restore') {
      _podcastChannelUuid = null;
    }

    if (tracks.isEmpty) {
      await _dropActiveQueue(epoch: epoch, forgetPersisted: true);
      return;
    }

    final safeStartIndex = startIndex.clamp(0, tracks.length - 1);

    if (state.queueCompleted) {
      state = state.copyWith(queueCompleted: false);
    }

    _pendingRestorePosition = null;
    _pendingRestoreListenSession = null;
    // If this play request is not a stash restore, the active stash name
    // should not be preserved (we only keep it when restoring a stash).
    if (source != 'stash_restore') {
      _activeStashName = null;
    }

    // Build the active queue and shuffle state. When shuffle is requested,
    // [tracks] is the base (unshuffled) order; we derive a shuffled view for
    // playback while keeping the base as the source of truth. When not
    // shuffling, reset the shuffle state entirely so stale state from a
    // previous session never leaks into a fresh queue.
    final Track startTrack;
    final int newCurrentIndex;
    final List<Track> newQueue;
    final List<Track> newUnshuffledQueue;
    final bool newIsShuffled;
    if (shuffle) {
      final base = List<Track>.from(tracks);
      newUnshuffledQueue = base;
      newIsShuffled = true;
      if (safeStartIndex > 0 && safeStartIndex < tracks.length) {
        // Keep the requested start track at the front of the shuffled view
        // so playback begins from it, then shuffle the remainder.
        startTrack = tracks[safeStartIndex];
        final rest = List<Track>.from(tracks)..removeAt(safeStartIndex);
        rest.shuffle();
        newQueue = [startTrack, ...rest];
      } else {
        // Fully random order (matches the previous "Shuffle All" behaviour
        // where the first track was also randomised).
        newQueue = List<Track>.from(tracks)..shuffle();
        startTrack = newQueue.first;
      }
      newCurrentIndex = 0;
    } else {
      newQueue = List<Track>.from(tracks);
      newUnshuffledQueue = const [];
      newIsShuffled = false;
      newCurrentIndex = safeStartIndex;
      startTrack = tracks[safeStartIndex];
    }

    // Offline: start on the first track that has local audio at or after
    // the requested index (then wrap-search from 0). Keep the full queue so
    // the UI still shows everything the user selected.
    var effectiveIndex = newCurrentIndex;
    var effectiveStart = startTrack;
    if (_isOffline) {
      final playable =
          _findPlayableIndex(newQueue, newCurrentIndex) ??
          _findPlayableIndex(newQueue, 0);
      if (playable == null) {
        state = state.copyWith(
          queue: newQueue,
          unshuffledQueue: newUnshuffledQueue,
          isShuffled: newIsShuffled,
          currentIndex: newCurrentIndex,
          isLoading: false,
          isPlaying: false,
        );
        _retireGaplessPlaylist();
        _showOfflineUnavailableSnack(startTrack.title);
        _settleRetainedSource(
          epoch: epoch,
          seekSucceeded: false,
          ignoreFurtherSignals: true,
        );
        _saveQueue();
        return;
      }
      if (playable != newCurrentIndex) {
        effectiveIndex = playable;
        effectiveStart = newQueue[playable];
        if (!_isTrackCached(startTrack)) {
          _showOfflineUnavailableSnack(startTrack.title);
        }
      }
    }

    state = state.copyWith(
      queue: newQueue,
      unshuffledQueue: newUnshuffledQueue,
      isShuffled: newIsShuffled,
      currentIndex: effectiveIndex,
      isLoading: true,
    );

    // Web never uses multi-source playlists; mute immediately while the
    // next source is resolved. The real swap (stop + new <audio>) is in
    // [_replaceSingleAudioSource] — pause alone leaves the first stream.
    if (AppPlatform.isWeb || !_isGaplessEnabled) {
      _retireGaplessPlaylist();
      await _silenceWebAudio();
    }

    if (_isGaplessEnabled && !_isOffline) {
      final loaded = await _loadGaplessSource(
        effectiveIndex,
        initialPosition: initialPosition,
      );
      if (!_isCurrentLoad(epoch)) return;
      if (loaded) {
        await _startPlayback();
        if (!_isCurrentLoad(epoch)) return;
        // Sync isPlaying immediately from the player rather than waiting for
        // playingStream to fire asynchronously — avoids a race where the button
        // briefly shows the wrong icon between play() returning and the stream
        // event arriving.
        state = state.copyWith(
          isLoading: false,
          isPlaying: _handler.audioPlayer.playing,
        );
        await _activateListenForTrack(effectiveStart);
        await _recordServerListen(effectiveStart);
      } else {
        // Fall back to single-track loading.
        await _loadAndPlay(
          effectiveStart,
          initialPosition: initialPosition,
          epoch: epoch,
        );
      }
    } else {
      _retireGaplessPlaylist();
      await _loadAndPlay(
        effectiveStart,
        initialPosition: initialPosition,
        epoch: epoch,
      );
    }

    if (!_isCurrentLoad(epoch)) return;

    _saveQueue();

    // Pre-cache cover art and audio for queued tracks in the background.
    _preCacheCoverArt(newQueue);
    _preCacheAudio(newQueue, newCurrentIndex);
    Analytics.track('play_tracks', {
      'count': newQueue.length,
      'start_index': newCurrentIndex,
      'source': source ?? 'unknown',
      'shuffled': shuffle,
    });
  }

  /// Add tracks to the end of the queue.
  ///
  /// With nothing queued there is no current track to append after, so this
  /// starts playback like [playNext] and [insertTracksNext] do.
  void addToQueue(List<Track> tracks) {
    if (tracks.isEmpty) return;
    if (state.queue.isEmpty || state.currentIndex < 0) {
      playTracks(tracks, source: 'add_to_queue');
      return;
    }

    state = state.copyWith(queue: [...state.queue, ...tracks]);
    // When shuffled, keep the base (unshuffled) queue in sync by appending
    // the same tracks so the source of truth contains every active track.
    if (state.isShuffled) {
      state = state.copyWith(
        unshuffledQueue: [...state.unshuffledQueue, ...tracks],
      );
    }
    // Sync gapless source in order (serialized).
    if (_mirrorsGaplessPlaylist) {
      final toAdd = List<Track>.from(tracks);
      _enqueueGaplessMutation((isCurrent) async {
        final sources = [
          for (final track in toAdd) await _audioSourceForTrack(track),
        ];
        if (!isCurrent()) return;
        await _handler.audioPlayer.addAudioSources(sources);
      });
    }
    _saveQueue();
    Analytics.track('add_to_queue', {'count': tracks.length});
  }

  /// Insert tracks immediately after the current track so they play next.
  /// If the queue is empty, this replaces the queue and starts playback.
  void insertTracksNext(List<Track> tracks) {
    if (tracks.isEmpty) return;

    // If nothing is playing, replace the queue and start playback.
    if (state.queue.isEmpty || state.currentIndex < 0) {
      // Play the given tracks immediately (start at 0).
      playTracks(tracks, source: 'insert_next');
      return;
    }

    final insertIndex = state.currentIndex + 1;
    final newQueue = List<Track>.from(state.queue);
    newQueue.insertAll(insertIndex, tracks);
    state = state.copyWith(queue: newQueue);

    // Sync gapless source: one insert so the order matches [state.queue]
    // even though building the sources is async.
    if (_mirrorsGaplessPlaylist) {
      final toInsert = List<Track>.from(tracks);
      _enqueueGaplessMutation((isCurrent) async {
        final sources = [
          for (final track in toInsert) await _audioSourceForTrack(track),
        ];
        if (!isCurrent()) return;
        await _handler.audioPlayer.insertAudioSources(insertIndex, sources);
      });
    }

    // When shuffled, also reflect the insertion in the base (unshuffled)
    // queue so the source of truth stays consistent. Insert after the
    // current track's position in the base order.
    if (state.isShuffled) {
      final base = List<Track>.from(state.unshuffledQueue);
      final currentId = state.queue[state.currentIndex].id;
      final basePos = base.indexWhere((t) => t.id == currentId);
      base.insertAll(basePos >= 0 ? basePos + 1 : base.length, tracks);
      state = state.copyWith(unshuffledQueue: base);
    }

    _saveQueue();
    Analytics.track('insert_next', {'count': tracks.length});
  }

  /// Insert a track to play next.
  void playNext(Track track) {
    if (state.queue.isEmpty || state.currentIndex < 0) {
      playTracks([track], source: 'play_next');
      return;
    }
    final insertIndex = state.currentIndex + 1;
    final newQueue = List<Track>.from(state.queue);
    newQueue.insert(insertIndex, track);
    state = state.copyWith(queue: newQueue);
    // Sync gapless source (serialized with other mutations).
    if (_mirrorsGaplessPlaylist) {
      _enqueueGaplessMutation((isCurrent) async {
        final source = await _audioSourceForTrack(track);
        if (!isCurrent()) return;
        await _handler.audioPlayer.insertAudioSource(insertIndex, source);
      });
    }
    // When shuffled, keep the base queue in sync by inserting after the
    // current track's position in the base order.
    if (state.isShuffled) {
      final base = List<Track>.from(state.unshuffledQueue);
      final currentId = state.queue[state.currentIndex].id;
      final basePos = base.indexWhere((t) => t.id == currentId);
      base.insert(basePos >= 0 ? basePos + 1 : base.length, track);
      state = state.copyWith(unshuffledQueue: base);
    }
    _saveQueue();
    Analytics.track('play_next');
  }

  /// Remove track at index from the queue.
  ///
  /// Removing the current track moves on to the track that takes its place
  /// (the next one, or the previous one at the end of the queue). Audio keeps
  /// going only if the user had it going: a paused queue stays paused.
  void removeFromQueue(int index) {
    if (index < 0 || index >= state.queue.length) return;

    // Removing the only track empties the queue. That is the same as
    // clearing it: stop playback and forget the persisted queue as well.
    if (state.queue.length == 1) {
      unawaited(playTracks(const [], source: 'queue_emptied'));
      Analytics.track('remove_from_queue');
      return;
    }

    final wasCurrentTrack = index == state.currentIndex;
    final oldLength = state.queue.length;
    final removedTrack = state.queue[index];
    final newQueue = List<Track>.from(state.queue);
    newQueue.removeAt(index);

    var newIndex = state.currentIndex;
    if (index < state.currentIndex) {
      newIndex--;
    } else if (wasCurrentTrack) {
      if (newIndex >= newQueue.length) newIndex = newQueue.length - 1;
    }

    // When shuffled, remove one matching entry from the base queue so the
    // source of truth stays consistent. Prefer identity, then first id match
    // — never strip every duplicate of the same id.
    List<Track> newUnshuffled = state.unshuffledQueue;
    if (state.isShuffled && newUnshuffled.isNotEmpty) {
      newUnshuffled = List<Track>.from(newUnshuffled);
      final byIdentity = newUnshuffled.indexWhere(
        (t) => identical(t, removedTrack),
      );
      if (byIdentity >= 0) {
        newUnshuffled.removeAt(byIdentity);
      } else {
        final byId = newUnshuffled.indexWhere((t) => t.id == removedTrack.id);
        if (byId >= 0) newUnshuffled.removeAt(byId);
      }
    }

    if (!wasCurrentTrack) {
      state = state.copyWith(
        queue: newQueue,
        unshuffledQueue: newUnshuffled,
        currentIndex: newIndex,
      );
      // Sync gapless source.
      if (_mirrorsGaplessPlaylist) {
        _enqueueGaplessMutation(
          (_) => _handler.audioPlayer.removeAudioSourceAt(index),
        );
      }
      _saveQueue();
      Analytics.track('remove_from_queue');
      return;
    }

    // The current track is going away. Whether audio continues depends on
    // what the user wanted before the removal, not on the instant state: a
    // track that failed to load is paused by the app, and removing it should
    // carry on with the next one.
    final resume =
        !_autoResumeBlocked &&
        (state.isPlaying || state.isLoading || _userIntendedPlay);
    final nothingLoaded = _pendingRestorePosition != null;
    final mirrored = _mirrorsGaplessPlaylist;
    final replacement = newQueue[newIndex];

    state = state.copyWith(
      queue: newQueue,
      unshuffledQueue: newUnshuffled,
      currentIndex: newIndex,
      position: Duration.zero,
      duration:
          replacement.duration != null
              ? Duration(seconds: replacement.duration!)
              : Duration.zero,
    );

    if (nothingLoaded || (!mirrored && !resume)) {
      // No source is loaded (restored or finished queue), or audio is paused
      // on a single source. Leave the player alone and load the replacement
      // on the next play, from its start.
      if (!nothingLoaded) {
        unawaited(_finalizeCurrentListen());
        if (_handler.mediaItem.value != null) {
          _updateMediaItemForTrack(replacement);
        }
      }
      _pendingRestorePosition = Duration.zero;
      _pendingRestoreListenSession = null;
      if (state.isLoading) state = state.copyWith(isLoading: false);
    } else {
      final epoch = _beginLoad();
      if (mirrored) {
        _enqueueGaplessMutation(
          (isCurrent) => _dropCurrentGaplessItem(
            removedIndex: index,
            oldLength: oldLength,
            resume: resume,
            epoch: epoch,
            isCurrent: isCurrent,
          ),
        );
      } else {
        state = state.copyWith(isLoading: true);
        unawaited(() async {
          await _finalizeCurrentListen();
          if (!_isCurrentLoad(epoch)) return;
          await _loadAndPlay(replacement, epoch: epoch);
          if (_isCurrentLoad(epoch)) _saveQueue();
        }());
      }
    }
    _saveQueue();
    Analytics.track('remove_from_queue');
  }

  /// Gapless: the queue's current track was removed and [state] already
  /// points at its replacement. Steps the player onto the replacement before
  /// dropping the removed item, so the playlist never loses its current item
  /// (when that item is the last one, losing it ends playback and looks like
  /// the queue finished). Indices are those of the playlist before removal.
  Future<void> _dropCurrentGaplessItem({
    required int removedIndex,
    required int oldLength,
    required bool resume,
    required int epoch,
    required bool Function() isCurrent,
  }) async {
    final player = _handler.audioPlayer;
    final target =
        removedIndex < oldLength - 1 ? removedIndex + 1 : removedIndex - 1;
    // If the user navigated elsewhere since the removal, only the playlist
    // edit is still wanted; playback already belongs to that navigation.
    final ownsPlayback = _isCurrentLoad(epoch);
    if (ownsPlayback) {
      await _finalizeCurrentListen();
      if (!isCurrent()) return;
    }

    var edited = false;
    _ignorePlayerIndexUpdates = true;
    try {
      if (ownsPlayback && _isCurrentLoad(epoch)) await _seekGaplessTo(target);
      await player.removeAudioSourceAt(removedIndex);
      edited = true;
    } catch (e) {
      debugPrint('removeFromQueue: could not edit gapless playlist: $e');
    } finally {
      _ignorePlayerIndexUpdates = false;
    }
    if (!isCurrent()) return;

    if (!edited) {
      // The playlist no longer matches the queue; rebuild it from the queue.
      if (!_isCurrentLoad(epoch)) {
        await _reloadGaplessPreservingPlayback();
        return;
      }
      state = state.copyWith(isLoading: true);
      final loaded = await _loadGaplessSource(state.currentIndex);
      if (!_isCurrentLoad(epoch)) return;
      if (!loaded) {
        _settleRetainedSource(
          epoch: epoch,
          seekSucceeded: false,
          ignoreFurtherSignals: true,
        );
        state = state.copyWith(isLoading: false, isPlaying: false);
        return;
      }
      if (resume) await _startPlayback();
      if (!_isCurrentLoad(epoch)) return;
      state = state.copyWith(isLoading: false, isPlaying: player.playing);
    } else {
      if (!_isCurrentLoad(epoch)) return;
      _settleRetainedSource(epoch: epoch, seekSucceeded: true);
      _syncLocalSourceFlag(state.currentIndex);
      if (resume && !player.playing) {
        await _startPlayback();
        if (!_isCurrentLoad(epoch)) return;
        state = state.copyWith(isPlaying: player.playing);
      }
    }

    final track = state.currentTrack;
    if (track == null) return;
    _updateMediaItemForTrack(track);
    await _activateListenForTrack(track);
    if (player.playing) await _recordServerListen(track);
    if (_isCurrentLoad(epoch)) _saveQueue();
  }

  /// After the playlist was reshuffled, adopt the player's index if it
  /// settled on a different slot for the same playing track.
  void _reconcileIndexWithPlayer() {
    final playerIndex = _handler.audioPlayer.currentIndex;
    final current = state.currentTrack;
    if (playerIndex != null &&
        playerIndex != state.currentIndex &&
        playerIndex >= 0 &&
        playerIndex < state.queue.length &&
        current != null &&
        state.queue[playerIndex].id == current.id) {
      state = state.copyWith(currentIndex: playerIndex);
    }
  }

  /// Reorder tracks in the queue.
  ///
  /// [newIndex] uses insert-before semantics on the list *before* removal
  /// (same as [ReorderableListView]): `0` = front, `queue.length` = end.
  /// Moving the currently playing track only reshuffles the playlist; playback
  /// continues without a seek/restart.
  void reorderQueue(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= state.queue.length) return;
    if (newIndex < 0 || newIndex > state.queue.length) return;

    // Convert insert-before index to the post-removal insert index used by
    // both Dart list.insert and just_audio's moveAudioSource (which does
    // `children.insert(newIndex, children.removeAt(oldIndex))`).
    // Passing queue.length (end drop) without this adjustment throws / desyncs
    // the native playlist because the valid range after removal is 0..length-1.
    var insertIndex = newIndex;
    if (oldIndex < newIndex) {
      insertIndex -= 1;
    }
    if (insertIndex == oldIndex) return; // no-op (e.g. last item → end)

    final newQueue = List<Track>.from(state.queue);
    final track = newQueue.removeAt(oldIndex);
    newQueue.insert(insertIndex, track);

    var newCurrentIndex = state.currentIndex;
    if (oldIndex == state.currentIndex) {
      // Currently-playing track moved — follow it so playback identity is kept.
      newCurrentIndex = insertIndex;
    } else if (oldIndex < state.currentIndex &&
        insertIndex >= state.currentIndex) {
      newCurrentIndex--;
    } else if (oldIndex > state.currentIndex &&
        insertIndex <= state.currentIndex) {
      newCurrentIndex++;
    }

    state = state.copyWith(queue: newQueue, currentIndex: newCurrentIndex);

    if (_mirrorsGaplessPlaylist) {
      _enqueueGaplessMutation((isCurrent) async {
        // Suppress player index stream while the playlist reshuffles so a
        // transient native index can't be misread as "skipped to next track".
        _ignorePlayerIndexUpdates = true;
        var moved = false;
        try {
          // Reshuffles the playlist only — does not seek or restart the
          // currently playing item when that item is the one being moved.
          await _handler.audioPlayer.moveAudioSource(oldIndex, insertIndex);
          moved = true;
        } catch (e, st) {
          debugPrint('reorderQueue moveAudioSource failed: $e');
          debugPrintStack(stackTrace: st);
        } finally {
          _ignorePlayerIndexUpdates = false;
        }
        if (!isCurrent()) return;
        if (moved) {
          _reconcileIndexWithPlayer();
        } else {
          // The playlist no longer matches the queue; rebuild it.
          await _reloadGaplessPreservingPlayback();
        }
      });
    }
    _saveQueue();
    Analytics.track('reorder_queue');
  }

  // ── Queue stash ─────────────────────────────────────────────────────────

  /// Snapshot the current queue + playback position, persist it as a stash,
  /// then clear the active queue so the user can play something else.
  Future<void> stashQueue() async {
    if (state.queue.isEmpty) return;

    // After a cold restore the audio source is not loaded yet, so the player
    // position is typically zero while UI / pending restore hold the real
    // resume point. Prefer those over a stale player position.
    final Duration stashPosition;
    if (_pendingRestorePosition != null) {
      stashPosition = state.position;
    } else {
      final playerPos = _handler.audioPlayer.position;
      stashPosition = playerPos > Duration.zero ? playerPos : state.position;
    }

    final stash = StashedQueue(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      // Preserve the active stash name (if any) so re-stashing keeps it.
      queue: List<Track>.from(state.queue),
      name: _activeStashName,
      unshuffledQueue: List<Track>.from(state.unshuffledQueue),
      currentIndex: state.currentIndex,
      position: stashPosition,
      isShuffled: state.isShuffled,
      loopMode: _loopModeToString(state.loopMode),
      savedAt: DateTime.now(),
    );

    await QueuePersistenceService.addStash(stash);
    ref.invalidate(stashedQueuesProvider);
    Analytics.track('queue_stashed', {'track_count': state.queue.length});

    // Clear the active queue.
    await playTracks([], source: 'stash');
  }

  /// Restore a previously stashed queue by [id], replacing the active queue.
  Future<void> restoreStash(String id) async {
    final stashes = await QueuePersistenceService.loadStashes();
    // Already restored or deleted (e.g. a double tap): nothing to do.
    final stash = stashes.where((s) => s.id == id).firstOrNull;
    if (stash == null || stash.queue.isEmpty) return;

    // Remember the stash name on the active queue so re-stashing preserves it.
    _activeStashName = stash.name;

    await QueuePersistenceService.removeStash(id);
    ref.invalidate(stashedQueuesProvider);
    Analytics.track('stash_restored');

    final safeIndex = stash.currentIndex.clamp(0, stash.queue.length - 1);

    // Load the stashed tracks without re-shuffling — stash.queue is already
    // the playback order that was saved.
    await playTracks(
      stash.queue,
      startIndex: safeIndex,
      source: 'stash_restore',
      initialPosition:
          stash.position.inMilliseconds > 0 ? stash.position : null,
    );

    // playTracks resets shuffle/loop; re-apply the stashed metadata so
    // unshuffle and loop controls behave correctly.
    final restoredLoop = _parseLoopMode(stash.loopMode);
    if (stash.isShuffled && stash.unshuffledQueue.isNotEmpty) {
      state = state.copyWith(
        isShuffled: true,
        unshuffledQueue: List<Track>.from(stash.unshuffledQueue),
        loopMode: restoredLoop,
      );
    } else {
      state = state.copyWith(loopMode: restoredLoop);
    }
    _handler.audioPlayer.setLoopMode(
      _gaplessActive ? state.loopMode : LoopMode.off,
    );
    _saveQueue();
  }

  /// Delete a stash by [id] without restoring it.
  Future<void> deleteStash(String id) async {
    await QueuePersistenceService.removeStash(id);
    ref.invalidate(stashedQueuesProvider);
  }

  Future<bool> _loadAndPlay(
    Track track, {
    Duration? initialPosition,
    int? epoch,
  }) async {
    return _loadTrack(
      track,
      autoPlay: true,
      initialPosition: initialPosition,
      epoch: epoch,
    );
  }

  /// Load [track] into the player. Returns `false` if a newer load superseded
  /// this one mid-flight, or if loading failed.
  Future<bool> _loadTrack(
    Track track, {
    required bool autoPlay,
    Duration? initialPosition,
    int? epoch,
  }) async {
    final loadEpoch = epoch ?? _loadEpoch;
    _needsReload = false;
    _playingFromLocalCache = false;
    // Single-source load always replaces any multi-source playlist.
    // On web, pause immediately so a previous track cannot stay audible
    // while we resolve the next stream URL. stop() happens later in
    // [_replaceSingleAudioSource] once the new URL is ready.
    _retireGaplessPlaylist();
    await _silenceWebAudio();
    try {
      final listenUrl = track.listenUrl;
      if (listenUrl == null) {
        debugPrint(
          'PlayerNotifier._loadTrack: track ${track.id} "${track.title}" has no listen URL '
          '(uploads: ${track.uploads.length})',
        );
        throw Exception('Track has no listen URL');
      }

      final shareToken = _activeShareToken;
      if (shareToken == null) {
        await _api.ensureStreamAuth();
      }
      _activeStreamQuality = _preferredStreamQuality;
      _qualityFallbackSteps = 0;
      _trackHasBeenReady = false;
      _rebufferStartedAt = null;
      if (_qualityFallbackTrackId != track.id) {
        _qualityFallbackTrackId = null;
      }
      final ttfaStartedAt = DateTime.now();
      final preferredSetting =
          ref.read(settingsProvider).streamingQuality.apiValue;
      final metered = ref.read(isMeteredNetworkProvider);
      Analytics.track('playback_quality_selected', {
        'quality': _activeStreamQuality.apiValue,
        'preference': preferredSetting,
        'metered': metered,
        'platform': AppPlatform.isWeb ? 'web' : 'native',
      });
      final streamUrl = _api.getStreamUrl(
        listenUrl,
        quality: _activeStreamQuality,
        shareToken: shareToken,
      );
      // Web media cannot send custom headers; token is in the query string.
      // Share streams use ?share= only (no Bearer).
      final headers =
          (AppPlatform.isWeb || shareToken != null)
              ? <String, String>{}
              : _api.authHeaders;

      // Build the MediaItem for the notification.
      final mediaItem = MediaItem(
        id: track.id.toString(),
        title: track.title,
        artist: track.artistName,
        album: track.albumTitle,
        artUri:
            track.mediaArtUrl != null ? Uri.tryParse(track.mediaArtUrl!) : null,
        duration:
            track.duration != null ? Duration(seconds: track.duration!) : null,
      );

      if (!_isCurrentLoad(loadEpoch)) return false;
      _handler.mediaItem.add(mediaItem);

      // Check audio cache first — play from local file if available (native only).
      final cachedFile =
          AppPlatform.supportsOfflineCache
              ? await _audioCache.getCachedAudio(
                track,
                quality: _activeStreamQuality,
              )
              : null;
      if (!_isCurrentLoad(loadEpoch)) return false;
      // Whether we ultimately streamed from server (so we know to kick off
      // background caching after playback starts).
      bool streamedFromServer = false;

      if (cachedFile != null) {
        // Try both URI forms for the cached file; fall back to streaming on
        // failure.  This handles edge cases where the URI scheme doesn't match
        // what the platform audio player accepts.
        bool loadedFromCache = false;
        try {
          debugPrint(
            'PlayerNotifier._loadTrack: track ${track.id} — trying cached URI ${cachedFile.uri}',
          );
          await _replaceSingleAudioSource(
            AudioSource.uri(cachedFile.uri),
            initialPosition: initialPosition,
          );
          loadedFromCache = true;
        } catch (e1) {
          debugPrint(
            'PlayerNotifier._loadTrack: cached URI failed ($e1), trying file path ${cachedFile.path}',
          );
          try {
            await _replaceSingleAudioSource(
              AudioSource.uri(Uri.file(cachedFile.path)),
              initialPosition: initialPosition,
            );
            loadedFromCache = true;
          } catch (e2) {
            debugPrint(
              'PlayerNotifier._loadTrack: cached file path also failed ($e2), '
              'falling back to server stream for track ${track.id}',
            );
          }
        }

        if (!_isCurrentLoad(loadEpoch)) return false;

        if (!loadedFromCache) {
          if (_isOffline) {
            throw Exception('Cached audio unreadable offline for ${track.id}');
          }
          // Both cached attempts failed — stream from server.
          debugPrint(
            'PlayerNotifier._loadTrack: streaming track ${track.id} from server: $streamUrl',
          );
          await _replaceSingleAudioSource(
            AudioSource.uri(
              Uri.parse(streamUrl),
              headers: headers,
              tag: mediaItem.title,
            ),
            initialPosition: initialPosition,
          );
          streamedFromServer = true;
        } else {
          debugPrint(
            'PlayerNotifier._loadTrack: loaded track ${track.id} from cache',
          );
        }
      } else if (_isOffline) {
        // Not cached and offline — do not attempt a network stream.
        throw Exception('Track ${track.id} not available offline');
      } else {
        // Not cached — stream from server.
        debugPrint(
          'PlayerNotifier._loadTrack: streaming track ${track.id} from server: $streamUrl',
        );
        await _replaceSingleAudioSource(
          AudioSource.uri(
            Uri.parse(streamUrl),
            headers: headers,
            tag: mediaItem.title,
          ),
          initialPosition: initialPosition,
        );
        streamedFromServer = true;
      }

      if (!_isCurrentLoad(loadEpoch)) return false;
      _playingFromLocalCache = !streamedFromServer;
      _markSourceCommitted(loadEpoch);

      if (autoPlay) {
        // Explicitly seek after the source is loaded so the positionStream
        // reliably reports the correct position.  setAudioSource's
        // initialPosition does not always synchronously update the reported
        // position before play() is called, which causes a brief jump to zero.
        if (initialPosition != null) {
          await _handler.audioPlayer.seek(initialPosition);
        }
        if (!_isCurrentLoad(loadEpoch)) return false;
        await _startPlayback();
      }

      if (!_isCurrentLoad(loadEpoch)) return false;

      final ttfaMs = DateTime.now().difference(ttfaStartedAt).inMilliseconds;
      Analytics.track('playback_ttfa', {
        'ms_bucket': ttfaMsBucket(ttfaMs),
        'quality': _activeStreamQuality.apiValue,
        'from_cache': !streamedFromServer,
        'auto_play': autoPlay,
        'platform': AppPlatform.isWeb ? 'web' : 'native',
      });

      // Do not full-file download the track that is currently streaming —
      // that competes with just_audio for bandwidth and hurts TTFA.
      // Upcoming tracks are pre-cached separately via [_preCacheAudio].
      if (streamedFromServer) {
        debugPrint(
          'PlayerNotifier._loadTrack: skipping same-track full-file cache '
          'while streaming track ${track.id}',
        );
      }

      // Cache the list thumbnail and the larger media-session rendition.
      // Fire-and-forget; failures are logged inside the cache service.
      final coverUrls = <String>{
        if (track.thumbCoverUrl != null) track.thumbCoverUrl!,
        if (track.mediaArtUrl != null) track.mediaArtUrl!,
      };
      for (final url in coverUrls) {
        _audioCache.cacheCoverArt(url);
      }

      // Record listening history only if auto-playing.
      if (autoPlay) {
        await _recordServerListen(track);
      }

      try {
        await _activateListenForTrack(
          track,
          position: initialPosition ?? Duration.zero,
        );
      } catch (_) {}

      // Single-source path: app handles loop modes; clear any stuck native
      // loop left over from a previous gapless session.
      if (!_gaplessActive) {
        unawaited(_handler.audioPlayer.setLoopMode(LoopMode.off));
      }

      // Successfully loaded. A newer attempt may have started during the
      // listen-history write; do not clear its spinner.
      if (!_isCurrentLoad(loadEpoch)) return false;
      // Take isPlaying from the player rather than waiting for playingStream:
      // when the play intent was already set (the previous source simply
      // finished) play() is a no-op and the stream never emits.
      state = state.copyWith(
        isLoading: false,
        isPlaying: autoPlay ? _handler.audioPlayer.playing : null,
      );
      return true;
    } catch (e, st) {
      if (!_isCurrentLoad(loadEpoch)) return false;
      // Chrome/just_audio abort the play() promise when the element is
      // paused, reloaded, or briefly detached. If the player is already
      // running this is not a failed load — treating it as one pauses a
      // track that actually started (and "recovers" only after a retry).
      if (isPlayInterruptedError(e)) {
        final ps = _handler.audioPlayer.processingState;
        if (_handler.audioPlayer.playing ||
            ps == ProcessingState.ready ||
            ps == ProcessingState.buffering ||
            ps == ProcessingState.loading) {
          debugPrint(
            'PlayerNotifier._loadTrack: ignoring play interrupt for '
            'track ${track.id}: $e',
          );
          _settleRetainedSource(epoch: loadEpoch, seekSucceeded: true);
          final stillOpening =
              ps == ProcessingState.buffering || ps == ProcessingState.loading;
          if (!stillOpening && state.isLoading) {
            state = state.copyWith(isLoading: false);
          }
          return true;
        }
      }
      debugPrint(
        'PlayerNotifier._loadTrack: failed to load track ${track.id}: $e\n$st',
      );
      state = state.copyWith(isLoading: false);

      // Offline: skip forward to the next locally available track instead of
      // stalling the queue on a stream-only item.
      if (_isOffline && autoPlay && state.queue.isNotEmpty) {
        final next = _findPlayableIndex(state.queue, state.currentIndex + 1);
        if (next != null) {
          _showOfflineUnavailableSnack(track.title);
          state = state.copyWith(currentIndex: next, isLoading: true);
          return _loadAndPlay(state.queue[next], epoch: loadEpoch);
        }
      }

      // Do NOT auto-skip online. Show a SnackBar and pause playback so the
      // user can manually intervene (remove track, retry, etc.).
      _showPlayerSnack(
        _isOffline
            ? '"${track.title}" is not available offline'
            : 'Unable to load "${track.title}". Playback paused.',
      );

      // Stop playback and ensure UI reflects the paused state.
      try {
        await _handler.audioPlayer.stop();
      } catch (_) {}
      _retireGaplessPlaylist();
      // Source failed to load (e.g. no network); reload on next play().
      _needsReload = true;
      state = state.copyWith(isPlaying: false);
      _settleRetainedSource(
        epoch: loadEpoch,
        seekSucceeded: false,
        ignoreFurtherSignals: true,
      );
      return false;
    }
  }

  /// Pre-cache cover art for all tracks in the queue (background, fire-and-forget).
  void _preCacheCoverArt(List<Track> tracks) {
    for (final track in tracks) {
      final coverUrl = track.coverUrl;
      if (coverUrl != null) {
        _audioCache.cacheCoverArt(coverUrl);
      }
    }
  }

  /// Pre-cache audio files for upcoming tracks in the queue so that
  /// subsequent tracks play from local storage without buffering.
  /// Downloads are sequential and capped so we do not saturate the pipe
  /// while the current track is still streaming.
  void _preCacheAudio(List<Track> tracks, int startIndex) {
    if (_isOffline) return;
    unawaited(_preCacheAudioSequential(tracks, startIndex));
  }

  /// Max number of upcoming tracks to full-file pre-cache.
  static const int _preCacheAheadLimit = 3;

  Future<void> _preCacheAudioSequential(
    List<Track> tracks,
    int startIndex,
  ) async {
    // Skip background full-file cache for share visitors (no durable storage).
    if (_activeShareToken != null) return;
    final epoch = _loadEpoch;
    await _api.ensureStreamAuth();
    if (!_isCurrentLoad(epoch)) return;
    final headers = _api.authHeaders;
    final downloadQuality = _preferredDownloadQuality;
    // Cache only a few tracks after startIndex (current track is streaming).
    final upcoming = tracks.skip(startIndex + 1).take(_preCacheAheadLimit);
    for (final track in upcoming) {
      // Abort if the user started a different queue.
      if (!_isCurrentLoad(epoch)) return;
      final listenUrl = track.listenUrl;
      if (listenUrl == null) continue;
      final streamUrl = _api.getStreamUrl(
        listenUrl,
        quality: downloadQuality,
        forDownload: true,
      );
      await _cacheAudioAndNotify(
        track,
        streamUrl,
        headers,
        quality: downloadQuality,
      );
    }
  }

  /// Cache audio and update the bulk cached-ID set so list indicators refresh
  /// without a per-row disk scan.
  Future<void> _cacheAudioAndNotify(
    Track track,
    String streamUrl,
    Map<String, String> headers, {
    AudioQuality quality = AudioQuality.high,
  }) async {
    final file = await _audioCache.cacheAudio(
      track,
      streamUrl,
      headers,
      quality: quality,
    );
    if (file != null) {
      ref.read(cachedAudioTrackIdsProvider.notifier).add(track.id);
    }
  }

  /// Step down streaming quality after sustained buffering (user-configurable).
  Future<void> _tryQualityFallback() async {
    final settings = ref.read(settingsProvider);
    if (!settings.autoQualityFallback) return;
    if (_isOffline) return;

    final track = state.currentTrack;
    if (track == null || track.listenUrl == null) return;

    // At most two step-downs per track per session to avoid thrashing.
    if (_qualityFallbackTrackId == track.id && _qualityFallbackSteps >= 2) {
      return;
    }

    final next = _activeStreamQuality.lowerTier;
    if (next == null) return;

    final position = state.position;
    final wasPlaying = state.isPlaying || state.isLoading;
    debugPrint(
      'PlayerNotifier: quality fallback ${_activeStreamQuality.apiValue} '
      '→ ${next.apiValue} at ${position.inSeconds}s for track ${track.id}',
    );

    _activeStreamQuality = next;
    _qualityFallbackTrackId = track.id;
    _qualityFallbackSteps += 1;
    _qualityFallbackWatchdog?.cancel();
    _qualityFallbackWatchdog = null;

    // Disable gapless for this reload so we can re-set a single source.
    _retireGaplessPlaylist();
    final epoch = _beginLoad(kind: PlaybackAttemptKind.qualityStepDown);

    try {
      final shareToken = _activeShareToken;
      if (shareToken == null) {
        await _api.ensureStreamAuth();
      }
      final streamUrl = _api.getStreamUrl(
        track.listenUrl!,
        quality: next,
        shareToken: shareToken,
      );
      final headers =
          (AppPlatform.isWeb || shareToken != null)
              ? <String, String>{}
              : _api.authHeaders;

      if (!_isCurrentLoad(epoch)) return;

      await _replaceSingleAudioSource(
        AudioSource.uri(
          Uri.parse(streamUrl),
          headers: headers,
          tag: track.title,
        ),
        initialPosition: position,
      );

      if (!_isCurrentLoad(epoch)) return;
      // The step-down always streams, even if the failing source was a file.
      _playingFromLocalCache = false;
      _markSourceCommitted(epoch);
      if (position > Duration.zero) {
        await _handler.audioPlayer.seek(position);
      }
      if (!_isCurrentLoad(epoch)) return;
      if (wasPlaying) {
        await _startPlayback();
      }

      Analytics.track('audio_quality_fallback', {
        'to_quality': next.apiValue,
        'steps': _qualityFallbackSteps,
      });
    } catch (e) {
      debugPrint('PlayerNotifier: quality fallback failed: $e');
      if (_isCurrentLoad(epoch)) {
        _needsReload = true;
        _settleRetainedSource(
          epoch: epoch,
          seekSucceeded: false,
          ignoreFurtherSignals: true,
        );
      }
    }
  }

  void _onTrackCompleted() {
    // Ignore duplicate completed events after the queue has already ended,
    // and coalesce re-entrant emissions while we are still handling one.
    if (state.queueCompleted || _handlingCompletion) return;
    _handlingCompletion = true;
    try {
      _handleTrackCompleted();
    } finally {
      // Clear after the current event-loop turn so a second completed
      // emission in the same frame is still ignored.
      scheduleMicrotask(() => _handlingCompletion = false);
    }
  }

  void _handleTrackCompleted() {
    final completedTrack = state.currentTrack;
    if (completedTrack != null && completedTrack.isPodcast) {
      final durationMs =
          completedTrack.duration != null
              ? completedTrack.duration! * 1000
              : state.duration.inMilliseconds;
      unawaited(
        _clientData
            .markEpisodePlayed(
              trackId: completedTrack.id,
              channelUuid: _podcastChannelUuid,
              durationMs: durationMs > 0 ? durationMs : null,
            )
            .catchError((_) {}),
      );
    }

    if (_gaplessActive) {
      if (completedTrack != null) {
        final endPosition =
            state.duration.inSeconds > 0
                ? state.duration
                : Duration(seconds: completedTrack.duration ?? 0);
        unawaited(_finalizeListenAtTrackEnd(endPosition));
      }

      // With gapless, the player's native loop mode handles LoopMode.one
      // and LoopMode.all.  ProcessingState.completed only fires for
      // LoopMode.off when the last track in the queue finishes.
      // just_audio's `playing` flag is an intent flag and stays true when
      // audio ends naturally on a ConcatenatingAudioSource, so playingStream
      // does not emit false automatically — we must set isPlaying ourselves.

      // In radio mode the gapless source may have run dry before the next
      // track was fetched and appended.  If the queue has already grown,
      // rebuild the source and resume; otherwise pause and let the periodic
      // radio timer fetch the next track.
      if (_radioSessionId != null || _radioId != null) {
        // Use index check (not hasNext) — hasNext wraps under LoopMode.all
        // which is wrong for radio prefetch continuation.
        if (state.currentIndex < state.queue.length - 1) {
          unawaited(_continueRadioAt(state.currentIndex + 1));
          return;
        }
        state = state.copyWith(isPlaying: false);
        return;
      }

      // A complete playlist only finishes on its last item. If the player
      // stopped earlier, its playlist fell behind the queue (an append
      // failed or was cut short). Carry on with the next track; the skip
      // rebuilds the playlist from the queue when the player lacks it.
      //
      // The player's own index is the reference: ours can lag while index
      // updates are held back during a reorder.
      final finishedAt =
          _handler.audioPlayer.currentIndex ?? state.currentIndex;
      if (finishedAt >= 0 && finishedAt < state.queue.length - 1) {
        if (finishedAt != state.currentIndex) {
          state = state.copyWith(currentIndex: finishedAt);
        }
        unawaited(skipNext());
        return;
      }

      _parkCompletedQueue();
      return;
    }

    final endPosition =
        completedTrack != null
            ? (state.duration.inSeconds > 0
                ? state.duration
                : Duration(seconds: completedTrack.duration ?? 0))
            : null;

    switch (state.loopMode) {
      case LoopMode.one:
        // Await finalize/endSession before re-activate so the next rich
        // POST is a new server row (not a same-session no-op).
        unawaited(() async {
          if (endPosition != null) {
            await _finalizeListenAtTrackEnd(endPosition);
          }
          _handler.audioPlayer.seek(Duration.zero);
          _handler.audioPlayer.play();
          if (completedTrack != null) {
            await _activateListenForTrack(completedTrack, isPlaying: true);
            await _recordServerListen(completedTrack);
          }
        }());
        break;
      case LoopMode.all:
        if (endPosition != null) {
          unawaited(_finalizeListenAtTrackEnd(endPosition));
        }
        if (state.currentIndex < state.queue.length - 1) {
          skipNext();
        } else if (state.queue.isNotEmpty) {
          state = state.copyWith(currentIndex: 0);
          unawaited(_loadAndPlay(state.queue[0], epoch: _beginLoad()));
          _saveQueue(); // Save state after looping back to start
        }
        break;
      case LoopMode.off:
        if (endPosition != null) {
          unawaited(_finalizeListenAtTrackEnd(endPosition));
        }
        if (state.currentIndex < state.queue.length - 1) {
          skipNext();
        } else if (_radioSessionId != null || _radioId != null) {
          // Radio mode with no next track yet — pause and let the timer
          // fetch more.  Don't reset currentIndex so the timer can resume
          // from the right position.
          state = state.copyWith(isPlaying: false, position: Duration.zero);
        } else {
          // Wrap back to track 0 so the play button resumes from the beginning.
          _parkCompletedQueue();
        }
        break;
    }
  }

  /// The queue ran out with looping off. Point the UI back at the first
  /// track (or [index], offline: the first one with local audio), paused, and
  /// put the player in the same "nothing loaded yet" state as a queue
  /// restored from storage.
  ///
  /// just_audio keeps `playing` true on a finished source and stays parked on
  /// the last item. Left like that, anything acting on the player directly
  /// would hit the wrong track: a seek scrubs (and restarts) the last track
  /// while the UI shows the first, and a later load starts audio without
  /// [PlayerState.isPlaying] ever turning true because play() is a no-op when
  /// the intent is already set. Pausing and reloading on demand keeps play,
  /// seek, skip and jump on their ordinary paths.
  void _parkCompletedQueue({int index = 0}) {
    final first =
        index >= 0 && index < state.queue.length ? state.queue[index] : null;
    // A finished queue is not an interrupted play: nothing may restart it
    // without the user asking.
    _userIntendedPlay = false;
    _retireGaplessPlaylist();
    _pendingRestorePosition = Duration.zero;
    _pendingRestoreListenSession = null;
    // Reset position to zero so it isn't persisted as the end-of-track
    // position, which would cause a seek to an arbitrary offset when the
    // queue is later restored from storage.
    state = state.copyWith(
      isPlaying: false,
      isLoading: false,
      currentIndex: first != null ? index : state.currentIndex,
      position: Duration.zero,
      duration:
          first?.duration != null
              ? Duration(seconds: first!.duration!)
              : Duration.zero,
      queueCompleted: true,
    );
    unawaited(_handler.audioPlayer.pause().catchError((_) {}));
    _saveQueue(); // Save final state when queue ends
  }

  Future<void> play() async {
    // Nothing queued (an external play request can arrive at any time).
    if (state.currentTrack == null) return;
    // User-initiated play always clears interruption / paused state.
    _interrupted = false;
    _userPaused = false;
    _userIntendedPlay = true;
    _connectivityRetryConsumed = false;
    if (state.queueCompleted) {
      state = state.copyWith(queueCompleted: false);
    }

    // If the queue was just restored from storage, no audio source has been
    // loaded yet.  Load the current track, seek to where the user left off,
    // then play.
    if (_pendingRestorePosition != null) {
      final seekTo = _pendingRestorePosition!;
      final track = state.currentTrack;
      if (track != null) {
        final epoch = _beginLoad();
        state = state.copyWith(isLoading: true);
        if (_isGaplessEnabled) {
          final loaded = await _loadGaplessSource(
            state.currentIndex,
            initialPosition: seekTo,
          );
          if (!_isCurrentLoad(epoch)) return;
          if (loaded) {
            // Explicitly seek so the positionStream reports the right value.
            await _handler.audioPlayer.seek(seekTo);
            // Wait for the positionStream to confirm the seeked position
            // before dropping the guard, so no stale zero can overwrite it.
            await _handler.audioPlayer.positionStream
                .firstWhere((p) => p >= seekTo)
                .timeout(const Duration(seconds: 5), onTimeout: () => seekTo);
            if (!_isCurrentLoad(epoch)) return;
            // Only clear pending after a successful load so the user can retry.
            _pendingRestorePosition = null;
            await _startPlayback();
            // Sync isPlaying immediately — same race fix as in playTracks().
            state = state.copyWith(
              isLoading: false,
              isPlaying: _handler.audioPlayer.playing,
              position: seekTo,
            );
            await _activateListenForTrack(track, position: seekTo);
            await _recordServerListen(track);
            return;
          }
        }
        // Load without autoPlay so we can seek explicitly first.
        final ok = await _loadTrack(
          track,
          autoPlay: false,
          initialPosition: seekTo,
          epoch: epoch,
        );
        if (!ok || !_isCurrentLoad(epoch)) {
          // Keep _pendingRestorePosition so the next play() can retry.
          state = state.copyWith(isLoading: false);
          return;
        }
        // Source is loaded — explicitly seek to the restore position.
        await _handler.audioPlayer.seek(seekTo);
        // Wait for the positionStream to confirm the seeked position.
        await _handler.audioPlayer.positionStream
            .firstWhere((p) => p >= seekTo)
            .timeout(const Duration(seconds: 5), onTimeout: () => seekTo);
        if (!_isCurrentLoad(epoch)) return;
        // Guard is no longer needed — the positionStream just confirmed
        // the correct position.
        _pendingRestorePosition = null;
        // Start playback.
        await _startPlayback();
        state = state.copyWith(
          isLoading: false,
          isPlaying: _handler.audioPlayer.playing,
          position: seekTo,
        );
        unawaited(_activateListenForTrack(track, position: seekTo));
        await _recordServerListen(track);
        return;
      }
    }
    // If the audio source is in ProcessingState.completed (queue ended with
    // LoopMode.off), _handler.play() is a no-op. Resume from track 0 instead.
    if (_handler.audioPlayer.processingState == ProcessingState.completed) {
      final track = state.currentTrack;
      if (track != null) {
        if (_gaplessActive) {
          // For gapless, seeking on the ConcatenatingAudioSource to index 0
          // resets the completed state; since just_audio's playing intent is
          // still true the seek will resume playback automatically.
          await _handler.audioPlayer.seek(
            Duration.zero,
            index: state.currentIndex,
          );
          state = state.copyWith(isPlaying: _handler.audioPlayer.playing);
          _updateMediaItemForTrack(track);
          unawaited(_activateListenForTrack(track));
        } else {
          final epoch = _beginLoad();
          state = state.copyWith(isLoading: true);
          await _loadAndPlay(track, epoch: epoch);
        }
        return;
      }
    }

    // Long idle (including foreground idle) reloads a network source from
    // the last position instead of resuming a dead pipeline. A local file
    // or playback that is still advancing leaves the source alone.
    final idleAction = decideStaleIdle(_progressSnapshot(DateTime.now()));
    if (idleAction == PlaybackIdleAction.reloadNow ||
        idleAction == PlaybackIdleAction.reloadOnNextPlay) {
      _needsReload = true;
    }

    // If the previously loaded source broke (e.g. a mid-stream network drop
    // or a failed load), resuming via _handler.play() would be a no-op on the
    // stale source. Reload the current track from its position so the user
    // can recover without restarting the app.
    if (_needsReload) {
      final track = state.currentTrack;
      if (track != null) {
        _needsReload = false;
        await _reloadFromLastPosition(kind: PlaybackAttemptKind.play);
        return;
      }
      _needsReload = false;
    }

    await _startPlayback();
  }

  Future<void> pause() async {
    _userPaused = true;
    _markPausedProgress(DateTime.now());
    await _handler.pause();
    // Force podcast progress upload on pause (mirror listening duration force).
    final track = state.currentTrack;
    if (track != null && track.isPodcast) {
      unawaited(
        _persistPodcastProgress(
          track,
          position: _handler.audioPlayer.position,
          forceServer: true,
        ),
      );
    }
  }

  /// Called when the app enters the background (paused/inactive lifecycle).
  ///
  /// Stops the "position is advancing" window so a suspended stream is not
  /// treated as healthy playback. A source that is already paused keeps its
  /// existing idle clock.
  void onAppPaused() {
    final now = DateTime.now();
    if (_positionIsAdvancing(now)) {
      _markPausedProgress(now);
    }
  }

  /// Called when the app returns to the foreground (resumed lifecycle).
  ///
  /// Stale-source recovery uses time since playback last made progress.
  /// The same decision runs from the foreground idle timer when the process
  /// never leaves the resumed lifecycle.
  Future<void> onAppResumed() async {
    // Clear any lingering interruption flag. Android's audio-focus system can
    // fire an interruptionEvent.begin while the app is backgrounded (treating
    // it as an audio interruption), which sets _interrupted = true. If that
    // "interruption" never resolves with an end event (e.g. the app sat in the
    // background long enough for the event to be missed), play() would silently
    // refuse every tap.  The user returning to the app is a reliable signal
    // that any previous interruption is over.
    _interrupted = false;
    final now = DateTime.now();
    _observePlaybackProgress(_handler.audioPlayer.position, now);
    await _applyIdleDecision(now);
  }

  Future<void> togglePlayPause() async {
    // Capture intent before the await so the analytics event reflects what the
    // user actually tapped rather than the (potentially stale) post-await state.
    final wasPlaying = state.isPlaying;
    if (wasPlaying) {
      await pause();
    } else {
      await play();
    }
    Analytics.track('toggle_play_pause', {
      'action': wasPlaying ? 'pause' : 'play',
    });
  }

  Future<void> skipNext() async {
    if (state.queue.isEmpty) return;
    final canWrap = state.loopMode == LoopMode.all;
    final hasLinearNext = state.currentIndex < state.queue.length - 1;
    if (!hasLinearNext && !canWrap && !(_isOffline && state.queue.isNotEmpty)) {
      return;
    }
    // Offline with no other locally available track: there is nowhere to go.
    // Decided before anything is torn down so a track that is still playing
    // (and its listen session) is left untouched.
    if (_isOffline && _nextOfflineIndex(canWrap: canWrap) == null) {
      if (_handler.audioPlayer.processingState == ProcessingState.completed) {
        // The last available track just finished.
        _parkCompletedQueue(
          index: _findPlayableIndex(state.queue, 0) ?? state.currentIndex,
        );
      } else {
        _showPlayerSnack('No other tracks are available offline');
      }
      return;
    }
    final epoch = _beginLoad();
    _userPaused = false;
    _pendingRestorePosition = null;
    if (state.queueCompleted) {
      state = state.copyWith(queueCompleted: false);
    }
    await _finalizeCurrentListen();
    if (!_isCurrentLoad(epoch)) return;

    // Offline: jump to the next track that has local audio.
    if (_isOffline) {
      final newIndex = _nextOfflineIndex(canWrap: canWrap);
      if (newIndex == null) {
        _settleRetainedSource(epoch: epoch, seekSucceeded: false);
        return;
      }
      _retireGaplessPlaylist();
      state = state.copyWith(currentIndex: newIndex, isLoading: true);
      await _loadAndPlay(state.queue[newIndex], epoch: epoch);
      _saveQueue();
      Analytics.track('skip_next');
      return;
    }

    var newIndex = state.currentIndex + 1;
    if (newIndex >= state.queue.length) {
      if (!canWrap) {
        _settleRetainedSource(epoch: epoch, seekSucceeded: false);
        return;
      }
      newIndex = 0;
    }
    final track = state.queue[newIndex];

    if (_gaplessActive) {
      state = state.copyWith(currentIndex: newIndex);
      _updateMediaItemForTrack(track);
      if (!await _playGaplessIndex(newIndex, epoch)) return;
      await _activateListenForTrack(track);
      await _recordServerListen(track);
    } else if (_isGaplessEnabled) {
      // Gapless was just turned on — build the full playlist from this track.
      state = state.copyWith(currentIndex: newIndex, isLoading: true);
      final loaded = await _loadGaplessSource(newIndex);
      if (!_isCurrentLoad(epoch)) return;
      if (loaded) {
        await _startPlayback();
        if (!_isCurrentLoad(epoch)) return;
        // Sync isPlaying immediately — same race fix as in playTracks().
        state = state.copyWith(
          isLoading: false,
          isPlaying: _handler.audioPlayer.playing,
        );
        await _activateListenForTrack(track);
        await _recordServerListen(track);
      } else {
        await _loadAndPlay(track, epoch: epoch);
      }
    } else {
      state = state.copyWith(currentIndex: newIndex, isLoading: true);
      await _loadAndPlay(track, epoch: epoch);
    }

    if (!_isCurrentLoad(epoch)) return;
    _saveQueue();
    Analytics.track('skip_next');
  }

  /// Move the loaded gapless playlist to [index] and play it, as a
  /// single-source skip would. When the player does not hold that item (radio
  /// tracks are appended asynchronously, and an append can be cut short) the
  /// playlist is rebuilt from the queue instead.
  ///
  /// Returns false when the move failed or a newer request superseded it.
  Future<bool> _playGaplessIndex(int index, int epoch) async {
    var rebuilt = false;
    try {
      await _seekGaplessTo(index);
      if (!_isCurrentLoad(epoch)) return false;
      // The playlist did not change. Commit it so a buffering seek can
      // end on ready, and finish immediately when it is already ready.
      _settleRetainedSource(epoch: epoch, seekSucceeded: true);
      _syncLocalSourceFlag(index);
    } catch (_) {
      if (!_isCurrentLoad(epoch)) return false;
      state = state.copyWith(isLoading: true);
      final loaded = await _loadGaplessSource(index);
      if (!_isCurrentLoad(epoch)) return false;
      if (!loaded) {
        _settleRetainedSource(
          epoch: epoch,
          seekSucceeded: false,
          ignoreFurtherSignals: true,
        );
        state = state.copyWith(isLoading: false);
        return false;
      }
      rebuilt = true;
    }

    await _startPlayback();
    if (!_isCurrentLoad(epoch)) return false;
    state = state.copyWith(
      isLoading: rebuilt ? false : null,
      isPlaying: _handler.audioPlayer.playing,
    );
    return true;
  }

  /// Seek back to the start of the current track. With no source loaded yet
  /// (restored or finished queue) this moves the pending resume point.
  Future<void> _restartCurrentTrack() async {
    if (_pendingRestorePosition != null) {
      _pendingRestorePosition = Duration.zero;
      state = state.copyWith(position: Duration.zero);
      unawaited(_saveQueueProgress(position: Duration.zero));
      return;
    }
    await _handler.audioPlayer.seek(Duration.zero);
  }

  Future<void> skipPrevious() async {
    if (state.position.inSeconds > 3) {
      await _restartCurrentTrack();
      return;
    }
    final canWrap = state.loopMode == LoopMode.all && state.queue.isNotEmpty;
    if (!state.hasPrevious &&
        !canWrap &&
        !(_isOffline && state.queue.isNotEmpty)) {
      await _restartCurrentTrack();
      return;
    }
    // Offline with no earlier locally available track: restart this one.
    if (_isOffline && _previousOfflineIndex(canWrap: canWrap) == null) {
      await _restartCurrentTrack();
      return;
    }

    final epoch = _beginLoad();
    _userPaused = false;
    _pendingRestorePosition = null;
    if (state.queueCompleted) {
      state = state.copyWith(queueCompleted: false);
    }
    await _finalizeCurrentListen();
    if (!_isCurrentLoad(epoch)) return;

    // Offline: jump to the previous track that has local audio.
    if (_isOffline) {
      final newIndex = _previousOfflineIndex(canWrap: canWrap);
      if (newIndex == null) {
        await _handler.audioPlayer.seek(Duration.zero);
        if (!_isCurrentLoad(epoch)) return;
        _settleRetainedSource(epoch: epoch, seekSucceeded: true);
        return;
      }
      _retireGaplessPlaylist();
      state = state.copyWith(currentIndex: newIndex, isLoading: true);
      await _loadAndPlay(state.queue[newIndex], epoch: epoch);
      _saveQueue();
      Analytics.track('skip_previous');
      return;
    }

    var newIndex = state.currentIndex - 1;
    if (newIndex < 0) {
      if (!canWrap) {
        await _handler.audioPlayer.seek(Duration.zero);
        if (!_isCurrentLoad(epoch)) return;
        _settleRetainedSource(epoch: epoch, seekSucceeded: true);
        return;
      }
      newIndex = state.queue.length - 1;
    }
    final track = state.queue[newIndex];

    if (_gaplessActive) {
      state = state.copyWith(currentIndex: newIndex);
      _updateMediaItemForTrack(track);
      if (!await _playGaplessIndex(newIndex, epoch)) return;
      await _activateListenForTrack(track);
      await _recordServerListen(track);
    } else {
      state = state.copyWith(currentIndex: newIndex, isLoading: true);
      await _loadAndPlay(track, epoch: epoch);
    }

    if (!_isCurrentLoad(epoch)) return;
    _saveQueue();
    Analytics.track('skip_previous');
  }

  Future<void> seekTo(Duration position) async {
    if (_pendingRestorePosition != null) {
      // No source is loaded yet (restored or finished queue), so there is
      // nothing to seek. Move the resume point instead; play() starts there.
      _pendingRestorePosition = position;
      state = state.copyWith(position: position, queueCompleted: false);
    } else {
      await _handler.seek(position);
    }
    _saveQueue(); // Save position
    // Force podcast progress after seek so multi-device resume sees the jump.
    final track = state.currentTrack;
    if (track != null && track.isPodcast) {
      unawaited(
        _persistPodcastProgress(track, position: position, forceServer: true),
      );
    }
    Analytics.track('seek', {'position_seconds': position.inSeconds});
  }

  /// Relative seek (used for podcast −10s / +30s controls).
  Future<void> seekBy(Duration delta) async {
    // Before the first play after a restore the player still reports zero.
    final current = _pendingRestorePosition ?? _handler.audioPlayer.position;
    final total = state.duration;
    var target = current + delta;
    if (target.isNegative) target = Duration.zero;
    if (total > Duration.zero && target > total) target = total;
    await seekTo(target);
  }

  /// Local upsert + optional throttled/forced server dual-write for podcasts.
  Future<void> _persistPodcastProgress(
    Track track, {
    required Duration position,
    required bool forceServer,
  }) async {
    final positionMs = position.inMilliseconds;
    if (positionMs < 0) return;
    final durationMs =
        state.duration.inMilliseconds > 0
            ? state.duration.inMilliseconds
            : (track.duration != null ? track.duration! * 1000 : null);
    try {
      await _podcastProgress.upsertPosition(
        trackId: track.id,
        channelUuid: _podcastChannelUuid,
        positionMs: positionMs,
        durationMs: durationMs,
      );
    } catch (_) {}
    try {
      await _clientData.pushPlaybackProgress(
        trackId: track.id,
        positionMs: positionMs,
        durationMs: durationMs,
        channelUuid: _podcastChannelUuid,
        force: forceServer,
      );
    } catch (_) {}
  }

  void toggleShuffle() {
    if (state.queue.isEmpty) return;

    final oldQueue = List<Track>.from(state.queue);

    if (!state.isShuffled) {
      // Turning shuffle ON: save the original order, then shuffle
      final current = state.currentTrack;
      final newQueue = List<Track>.from(state.queue);
      if (current != null) newQueue.remove(current);
      newQueue.shuffle();
      if (current != null) newQueue.insert(0, current);
      state = state.copyWith(
        isShuffled: true,
        unshuffledQueue: List<Track>.from(oldQueue),
        queue: newQueue,
        currentIndex: 0,
      );
    } else {
      // Turning shuffle OFF: restore the original order, keeping current track.
      // Match by track id — after persistence restore, queue and unshuffled
      // lists are different instances so identity indexOf would fail.
      final current = state.currentTrack;
      final restored =
          state.unshuffledQueue.isNotEmpty
              ? List<Track>.from(state.unshuffledQueue)
              : List<Track>.from(state.queue);
      final newIndex =
          current != null
              ? restored.indexWhere((t) => t.id == current.id)
              : state.currentIndex;
      state = state.copyWith(
        isShuffled: false,
        unshuffledQueue: [],
        queue: restored,
        currentIndex: newIndex >= 0 ? newIndex : 0,
      );
    }

    // Reorder the gapless playlist in place via moveAudioSource so the
    // currently playing item is not reloaded (avoids stutter / seek-back).
    // Full setAudioSources rebuild was the previous approach and interrupted
    // playback even when initialPosition was preserved.
    if (_mirrorsGaplessPlaylist) {
      final newQueue = state.queue;
      _enqueueGaplessMutation(
        (isCurrent) => _reorderGaplessPlaylist(oldQueue, newQueue, isCurrent),
      );
    }

    _saveQueue();
    Analytics.track('toggle_shuffle', {'enabled': state.isShuffled});
  }

  /// Reorder the player's gapless sources from [oldQueue] order to
  /// [newQueue] order without reloading the currently playing item.
  ///
  /// Uses successive [AudioPlayer.moveAudioSource] calls (same primitive as
  /// [reorderQueue]). Falls back to a full [_loadGaplessSource] rebuild only
  /// if the queues cannot be matched (length mismatch or missing track).
  Future<void> _reorderGaplessPlaylist(
    List<Track> oldQueue,
    List<Track> newQueue,
    bool Function() isCurrent,
  ) async {
    if (oldQueue.length != newQueue.length || oldQueue.isEmpty) {
      await _reloadGaplessPreservingPlayback();
      return;
    }

    // Map each new-queue slot to the index it currently occupies in the
    // player (oldQueue order). Prefer identity so duplicate track IDs keep
    // the correct source instance.
    final used = List<bool>.filled(oldQueue.length, false);
    final desiredOldIndices = <int>[];
    for (final track in newQueue) {
      var found = -1;
      for (var i = 0; i < oldQueue.length; i++) {
        if (!used[i] && identical(oldQueue[i], track)) {
          found = i;
          break;
        }
      }
      if (found < 0) {
        for (var i = 0; i < oldQueue.length; i++) {
          if (!used[i] && oldQueue[i].id == track.id) {
            found = i;
            break;
          }
        }
      }
      if (found < 0) {
        await _reloadGaplessPreservingPlayback();
        return;
      }
      used[found] = true;
      desiredOldIndices.add(found);
    }

    // Suppress index stream while the playlist reshuffles so intermediate
    // native indices are not treated as track changes.
    _ignorePlayerIndexUpdates = true;
    try {
      // arrangement[i] = original (oldQueue) index currently at player slot i
      final arrangement = List<int>.generate(oldQueue.length, (i) => i);
      for (var target = 0; target < desiredOldIndices.length; target++) {
        // The playlist was replaced (built from the already-reordered queue).
        if (!isCurrent()) return;
        final want = desiredOldIndices[target];
        if (arrangement[target] == want) continue;
        final from = arrangement.indexOf(want);
        await _handler.audioPlayer.moveAudioSource(from, target);
        final item = arrangement.removeAt(from);
        arrangement.insert(target, item);
      }

      // Reconcile app currentIndex with the player if needed (should match
      // the playing track's new slot after the moves).
      _reconcileIndexWithPlayer();
    } catch (e, st) {
      debugPrint('reorderGaplessPlaylist failed: $e');
      debugPrintStack(stackTrace: st);
      // Last resort: full rebuild so queue and player stay consistent.
      await _reloadGaplessPreservingPlayback();
    } finally {
      _ignorePlayerIndexUpdates = false;
    }
  }

  /// Full gapless reload that preserves position and play/pause state.
  /// Used only as a fallback when in-place reordering is not possible.
  Future<void> _reloadGaplessPreservingPlayback() async {
    final wasPlaying = state.isPlaying;
    final pos = _handler.audioPlayer.position;
    final ok = await _loadGaplessSource(
      state.currentIndex,
      initialPosition: pos,
    );
    if (!ok) return;
    if (wasPlaying) {
      await _startPlayback();
    }
    state = state.copyWith(isPlaying: _handler.audioPlayer.playing);
  }

  void toggleLoopMode() {
    switch (state.loopMode) {
      case LoopMode.off:
        state = state.copyWith(loopMode: LoopMode.all);
        break;
      case LoopMode.all:
        state = state.copyWith(loopMode: LoopMode.one);
        break;
      case LoopMode.one:
        state = state.copyWith(loopMode: LoopMode.off);
        break;
    }
    // Gapless: just_audio handles looping natively in the concatenation.
    // Single-source: app handles loop in _onTrackCompleted — keep the native
    // player on LoopMode.off so a previous gapless mode cannot stick.
    _handler.audioPlayer.setLoopMode(
      _gaplessActive ? state.loopMode : LoopMode.off,
    );
    _saveQueue();
    Analytics.track('toggle_loop_mode', {'mode': state.loopMode.name});
  }

  static const _keyPlaybackSpeed = 'playback_speed';

  static const List<double> speedPresets = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];

  Future<void> setPlaybackSpeed(double speed) async {
    await _handler.audioPlayer.setSpeed(speed);
    state = state.copyWith(playbackSpeed: speed);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_keyPlaybackSpeed, speed);
    Analytics.track('set_playback_speed', {'speed': speed});
  }

  Future<void> _loadPlaybackSpeed() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getDouble(_keyPlaybackSpeed) ?? 1.0;
    if (saved != 1.0) {
      await _handler.audioPlayer.setSpeed(saved);
      state = state.copyWith(playbackSpeed: saved);
    }
  }

  /// Jump to a specific index in the queue and play it.
  Future<void> jumpTo(int index) async {
    if (index < 0 || index >= state.queue.length) return;
    final epoch = _beginLoad();
    _pendingRestorePosition = null;
    _userPaused = false;
    if (state.queueCompleted) {
      state = state.copyWith(queueCompleted: false);
    }
    await _finalizeCurrentListen();
    if (!_isCurrentLoad(epoch)) return;
    if (index >= state.queue.length) {
      // The queue shrank while the previous listen was being closed.
      _settleRetainedSource(epoch: epoch, seekSucceeded: false);
      return;
    }
    final track = state.queue[index];

    if (_gaplessActive && !_isOffline) {
      state = state.copyWith(currentIndex: index);
      _updateMediaItemForTrack(track);
      if (!await _playGaplessIndex(index, epoch)) return;
      await _activateListenForTrack(track);
      await _recordServerListen(track);
    } else if (_isGaplessEnabled && !_isOffline) {
      // No playlist is loaded (restored queue, or gapless was just turned
      // on): build it from this track, as a skip does.
      state = state.copyWith(currentIndex: index, isLoading: true);
      final loaded = await _loadGaplessSource(index);
      if (!_isCurrentLoad(epoch)) return;
      if (loaded) {
        await _startPlayback();
        if (!_isCurrentLoad(epoch)) return;
        state = state.copyWith(
          isLoading: false,
          isPlaying: _handler.audioPlayer.playing,
        );
        await _activateListenForTrack(track);
        await _recordServerListen(track);
      } else {
        await _loadAndPlay(track, epoch: epoch);
      }
    } else {
      state = state.copyWith(currentIndex: index, isLoading: true);
      await _loadAndPlay(track, epoch: epoch);
    }

    if (!_isCurrentLoad(epoch)) return;
    _saveQueue();
    Analytics.track('jump_to_queue', {'index': index});
  }

  // ── Wear OS custom action handlers ──────────────────────────────────

  /// MethodChannel for pushing browse data to the native Android side,
  /// which forwards it to the watch via the Wearable Data Layer.
  static const _wearBrowseChannel = MethodChannel(
    'dev.lorendb.tayra/wear_browse',
  );

  /// Handle "startPlaylist" custom action from the watch.
  void _handleWearStartPlaylist(Map<String, dynamic> extras) {
    final playlistId = extras['playlistId'] as int?;
    if (playlistId == null) return;
    _wearStartPlaylist(playlistId);
  }

  /// Handle "startPlaylistShuffled" custom action from the watch.
  void _handleWearStartPlaylistShuffled(Map<String, dynamic> extras) {
    final playlistId = extras['playlistId'] as int?;
    if (playlistId == null) return;
    _wearStartPlaylist(playlistId, shuffled: true);
  }

  Future<void> _wearStartPlaylist(
    int playlistId, {
    bool shuffled = false,
  }) async {
    try {
      // Fetch all tracks for the playlist, paginating through all pages.
      final playlistTracks = await fetchAllPages(
        (page) => _api.getPlaylistTracks(playlistId, page: page, pageSize: 50),
      );
      final allTracks = playlistTracks.map((pt) => pt.track).toList();
      if (allTracks.isEmpty) return;
      await playTracks(allTracks, source: 'wear-playlist', shuffle: shuffled);
      Analytics.track('wear_start_playlist', {'shuffled': shuffled});
    } catch (e) {
      debugPrint('Wear startPlaylist failed: $e');
    }
  }

  /// Handle "startRadio" custom action from the watch.
  void _handleWearStartRadio(Map<String, dynamic> extras) {
    final radioId = extras['radioId'] as int?;
    if (radioId == null) return;
    startRadio(radioId);
    Analytics.track('wear_start_radio');
  }

  /// Handle "startRadioShuffled" custom action from the watch.
  /// Radios are session-based and server-side, so shuffle has no additional
  /// effect; we simply start the radio normally.
  void _handleWearStartRadioShuffled(Map<String, dynamic> extras) {
    final radioId = extras['radioId'] as int?;
    if (radioId == null) return;
    startRadio(radioId);
    Analytics.track('wear_start_radio', {'shuffled': true});
  }

  /// Handle "startInstanceRadio" custom action from the watch.
  void _handleWearStartInstanceRadio(Map<String, dynamic> extras) {
    final radioType = extras['radioType'] as String?;
    if (radioType == null) return;
    // Map radio type string back to the sentinel loading IDs used by
    // startInstanceRadio for UI loading state.
    const typeToLoadingId = {
      'actor-content': -100,
      'random': -101,
      'favorites': -102,
      'less-listened': -103,
    };
    final loadingId = typeToLoadingId[radioType] ?? -100;
    startInstanceRadio(radioType, loadingId);
    Analytics.track('wear_start_instance_radio', {'radio_type': radioType});
  }

  /// Handle "startInstanceRadioShuffled" custom action from the watch.
  /// Instance radios are server-generated streams; shuffle has no additional
  /// effect, so we start the radio normally.
  void _handleWearStartInstanceRadioShuffled(Map<String, dynamic> extras) {
    final radioType = extras['radioType'] as String?;
    if (radioType == null) return;
    const typeToLoadingId = {
      'actor-content': -100,
      'random': -101,
      'favorites': -102,
      'less-listened': -103,
    };
    final loadingId = typeToLoadingId[radioType] ?? -100;
    startInstanceRadio(radioType, loadingId);
    Analytics.track('wear_start_instance_radio', {
      'radio_type': radioType,
      'shuffled': true,
    });
  }

  /// Handle "requestBrowseData" custom action from the watch.
  /// Fetches playlists and radios from the API, serialises them to JSON,
  /// and pushes them to the native side via MethodChannel so the bridge
  /// can forward them to the watch over the Wearable Data Layer.
  void _handleWearRequestBrowseData() {
    if (!AppPlatform.isAndroid) return;
    _pushBrowseDataToWatch();
  }

  Future<void> _pushBrowseDataToWatch() async {
    try {
      // Fetch user playlists
      final playlistResponse = await _api.getPlaylists(scope: 'me');
      final playlistsJson = jsonEncode(
        playlistResponse.results
            .map(
              (p) => {'id': p.id, 'name': p.name, 'tracksCount': p.tracksCount},
            )
            .toList(),
      );

      // Fetch user radios
      final radiosResponse = await _api.getRadios(scope: 'me');
      final radiosJson = jsonEncode(
        radiosResponse.results
            .map(
              (r) => {
                'id': r.id,
                'name': r.name,
                'description': r.description ?? '',
              },
            )
            .toList(),
      );

      await _wearBrowseChannel.invokeMethod('pushBrowseData', {
        'playlists': playlistsJson,
        'radios': radiosJson,
      });
    } catch (e) {
      debugPrint('Wear requestBrowseData failed: $e');
    }
  }

  /// Handle "toggleFavorite" custom action from the watch.
  /// Toggles the favorite state of the currently playing track.
  void _handleWearToggleFavorite() {
    final track = state.currentTrack;
    if (track == null) return;
    try {
      ref.read(favoriteTrackIdsProvider.notifier).toggle(track.id);
      Analytics.track('wear_toggle_favorite');
    } catch (e) {
      debugPrint('Wear toggleFavorite failed: $e');
    }
  }
}
