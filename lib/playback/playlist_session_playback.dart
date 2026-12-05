import 'package:dio/dio.dart';
import 'package:playback_core/playback_core.dart';

import '../data/models/aggregated_item.dart';
import '../data/offline/connectivity_aware_media_server_client.dart';
import '../data/offline/offline_catalog.dart';
import '../data/services/media_server_client_factory.dart';
import '../util/episode_playability.dart';
import 'playlist_session_checkpoint.dart';
import 'playlist_session_model.dart';
import 'playlist_session_restore.dart';
import 'offline_stream_resolver.dart';

/// Application adapter for the shared playback owner. It neither starts a
/// second player nor uses item watched state to recover the playlist cursor.
class PlaylistSessionPlayback {
  PlaylistSessionPlayback(
    this.manager,
    this.factory,
    this.checkpoints,
    this.catalog,
    this.offlineResolver,
  );

  final PlaybackManager manager;
  final MediaServerClientFactory factory;
  final PlaylistSessionCheckpoint checkpoints;
  final OfflineCatalog catalog;
  final OfflineStreamResolver offlineResolver;
  Object? _owner;
  PlaylistCheckpointIntent? _intent;

  bool canAccess(PlaylistSessionKey key) =>
      factory.getClientIfExists(key.server)?.userId == key.user;

  bool Function() guard(PlaylistSessionKey key) {
    final client = factory.getClientIfExists(key.server);
    return () =>
        identical(client, factory.getClientIfExists(key.server)) &&
        client?.userId == key.user;
  }

  static bool _notFound(DioException error) =>
      error.response?.statusCode == 404 || error.response?.statusCode == 410;

  /// The playlist's current server order for fresh Play or Shuffle.
  Future<List<AggregatedItem>> freshItems(
    PlaylistQueueOrigin origin, {
    required bool Function() wanted,
  }) async {
    final client = factory.getClientIfExists(origin.serverId);
    bool inScope() => wanted() && client != null &&
        identical(client, factory.getClientIfExists(origin.serverId)) &&
        client.userId == origin.userId;
    if (client == null || !inScope()) throw StateError('Playlist scope changed');
    const pageSize = 200;
    final items = <AggregatedItem>[];
    var offset = 0;
    while (true) {
      final data = await onlineClientOf(client).itemsApi.getPlaylistItems(
        origin.playlistId, startIndex: offset, limit: pageSize,
      );
      if (!inScope()) throw StateError('Playlist scope changed');
      final page = data['Items'] as List;
      if (page.isEmpty) return items;
      for (final raw in page.whereType<Map>()) {
        if (raw['Id'] == null) continue;
        items.add(AggregatedItem(
          id: raw['Id'].toString(),
          serverId: origin.serverId,
          rawData: raw.cast<String, dynamic>(),
        ));
      }
      offset += page.length;
      final total = (data['TotalRecordCount'] as num?)?.toInt();
      if (total != null && offset >= total) return items;
    }
  }

  Future<
    ({Map<String, AggregatedItem> media, bool sourceUnavailable, bool offline})
  >
  resolve(PlaylistSession saved, bool Function() wanted) async {
    final client = factory.getClientIfExists(saved.serverId);
    if (client == null || !wanted()) throw StateError('Playlist scope changed');
    final media = <String, AggregatedItem>{};
    final ids = saved.itemIds.toSet().toList(growable: false);
    final offline = shouldUseOfflineCatalog();
    if (offline) {
      final downloads = {
        for (final entry in catalog.entries)
          if (identical(factory.getClientIfExists(entry.row.serverId), client))
            entry.id: entry,
      };
      for (final id in ids) {
        if (!wanted()) throw StateError('Playlist scope changed');
        final entry = downloads[id];
        if (entry == null) continue;
        try {
          final stream = await offlineResolver.resolve(
            id,
            matchesServer: (server) =>
                identical(factory.getClientIfExists(server), client),
          );
          if (stream == null) continue;
        } on FormatException {
          // A bad download is missing from this attempt, not the saved queue.
          continue;
        } on TypeError {
          // Valid JSON can still have a malformed media-stream shape.
          continue;
        }
        if (!wanted()) throw StateError('Playlist scope changed');
        media[id] = AggregatedItem(
          id: id,
          serverId: saved.serverId,
          rawData: entry.metadata,
        );
      }
      return (media: media, sourceUnavailable: true, offline: true);
    }
    final api = onlineClientOf(client).itemsApi;
    var sourceUnavailable = false;
    try {
      // Touch the playlist endpoint, not its returned order or membership.
      await api.getPlaylistItems(saved.playlistId, startIndex: 0, limit: 1);
    } on DioException catch (error) {
      if (!_notFound(error)) rethrow;
      sourceUnavailable = true;
    }
    void add(Map raw, Set<String> requested) {
      final id = raw['Id']?.toString();
      if (id == null || !requested.contains(id)) return;
      final item = AggregatedItem(
        id: id,
        serverId: saved.serverId,
        rawData: raw.cast<String, dynamic>(),
      );
      if (isEligibleNextEpisodeCandidate(item)) media[id] = item;
    }

    const batchSize = 50;
    for (var offset = 0; offset < ids.length; offset += batchSize) {
      if (!wanted()) throw StateError('Playlist scope changed');
      final batch = ids.skip(offset).take(batchSize).toList();
      final requested = batch.toSet();
      try {
        final data = await api.getItems(
          ids: batch,
          limit: batch.length,
          fields: 'MediaSources,MediaStreams',
        );
        for (final raw in (data['Items'] as List).whereType<Map>()) {
          add(raw, requested);
        }
      } on DioException catch (error) {
        if (!_notFound(error)) rethrow;
        // Some servers reject a whole batch when one ID has disappeared.
        for (final id in batch) {
          if (!wanted()) throw StateError('Playlist scope changed');
          try {
            add(
              await api.getItem(id, fields: 'MediaSources,MediaStreams'),
              requested,
            );
          } on DioException catch (error) {
            if (!_notFound(error)) rethrow;
          }
        }
      }
    }
    return (media: media, sourceUnavailable: sourceUnavailable, offline: false);
  }

  /// The playback owner for one launch of [plan]; pass a fresh one to each
  /// [PlaybackManager.playItems] call. Occurrences [plan] could not restore
  /// stay in every checkpoint that launch saves.
  Object launchOwner(PlaylistSessionRestore plan) => _RestoreLaunch(plan);

  PlaylistSessionGaps? _gaps;

  /// Must read the live queue before its first await (see
  /// [PlaybackManager.onPlaylistPlayback]).
  Future<void> capture(
    PlaylistPlaybackEvent event,
    Object owner,
    Duration elapsed,
  ) async {
    final origin = manager.queueService.origin;
    if (origin == null) return;
    final key = (
      server: origin.serverId,
      user: origin.userId,
      playlist: origin.playlistId,
    );
    if (!canAccess(key)) {
      if (identical(_owner, owner)) checkpoints.invalidate();
      return;
    }
    final client = factory.getClientIfExists(key.server);
    final isScopeActive = guard(key);
    bool inScope(dynamic item) =>
        item is AggregatedItem &&
        identical(factory.getClientIfExists(item.serverId), client);
    final snapshot = manager.queueService.sessionSnapshot();
    // An occurrence added from another server cannot be resumed in this
    // playlist's scope, so it is left out. While one plays, periodic saves
    // wait; leaving or finishing on it saves against the playlist's own
    // neighbours instead.
    var current = snapshot.current;
    var position = elapsed;
    final at = snapshot.active.indexWhere(
      (e) => identical(e.identity, current),
    );
    if (at >= 0 && !inScope(snapshot.active[at].item)) {
      final before = snapshot.active.take(at).where((e) => inScope(e.item));
      final after = snapshot.active.skip(at + 1).where((e) => inScope(e.item));
      final substitute = switch (event) {
        // Stop resumes at the next playlist entry, from its start.
        PlaylistPlaybackEvent.departing => after.firstOrNull,
        // The playlist ended after its last own entry.
        PlaylistPlaybackEvent.completed => before.lastOrNull,
        _ => null,
      };
      if (substitute == null) {
        if (event == PlaylistPlaybackEvent.departing ||
            event == PlaylistPlaybackEvent.completed) {
          // Nothing of this playlist is left to resume from here; the last
          // save stands.
          if (identical(_owner, owner)) checkpoints.invalidate();
        }
        return;
      }
      current = substitute.identity;
      position = Duration.zero;
    }
    final PlaylistLiveQueue live = (
      active: [
        for (final e in snapshot.active)
          if (inScope(e.item)) e,
      ],
      original: [
        for (final e in snapshot.original)
          if (inScope(e.item)) e,
      ],
      current: current,
      source: snapshot.source,
      repeat: snapshot.repeat,
      shuffled: snapshot.shuffled,
    );
    final positionMs = position.isNegative ? 0 : position.inMilliseconds;
    String itemId(dynamic item) => (item as AggregatedItem).id;

    final starting =
        event == PlaylistPlaybackEvent.ready && !identical(_owner, owner);
    if (starting) {
      _owner = owner;
      _intent = null;
      _gaps = null;
      if (owner is _RestoreLaunch && owner.plan.missing > 0) {
        final gaps = PlaylistSessionGaps.bind(owner.plan, live, itemId: itemId);
        if (gaps == null) {
          // Never persist a reduced queue over the saved occurrences.
          checkpoints.invalidate();
          return;
        }
        _gaps = gaps;
      }
    }
    if (!identical(_owner, owner)) return;
    final gaps = _gaps;
    PlaylistSession captureLive({bool completed = false}) {
      final session = gaps == null
          ? PlaylistSession.capture(
              live,
              positionMs: positionMs,
              itemId: itemId,
            )
          : gaps.merge(
              live,
              positionMs: positionMs,
              itemId: itemId,
              completed: completed,
            );
      // Runtimes the queue already holds; missing media has none and counts
      // as unknown. Nothing is fetched for them.
      final runtimes = <String, int>{
        for (final entry in live.original)
          if ((entry.item as AggregatedItem).runtime case final runtime?)
            (entry.item as AggregatedItem).id: runtime.inMilliseconds,
      };
      return session.measured((id) => runtimes[id]);
    }
    if (starting) {
      final value = captureLive();
      final intent = _intent = checkpoints.beginIntent(
        key,
        isScopeActive: isScopeActive,
      );
      await checkpoints.started(intent, value);
      return;
    }
    final intent = _intent;
    if (intent == null) return;
    switch (event) {
      case PlaylistPlaybackEvent.ready:
      case PlaylistPlaybackEvent.checkpoint:
        await checkpoints.checkpoint(intent, captureLive());
      case PlaylistPlaybackEvent.departing:
        await checkpoints.finish(intent, captureLive());
      case PlaylistPlaybackEvent.completed:
        if (gaps != null && !gaps.isEmpty) {
          // Unavailable occurrences remain; keep the session to resume them.
          await checkpoints.finish(intent, captureLive(completed: true));
        } else {
          await checkpoints.complete(intent, captureLive());
        }
    }
  }
}

class _RestoreLaunch {
  _RestoreLaunch(this.plan);
  final PlaylistSessionRestore plan;
}
