import 'package:get_it/get_it.dart';
import 'package:playback_core/playback_core.dart';

import '../data/models/aggregated_item.dart';
import '../data/services/media_server_client_factory.dart';

/// Captures the explicitly selected playlist, never inferring it from tracks.
PlaylistQueueOrigin? playlistQueueOriginFor(AggregatedItem? item) {
  if (item == null ||
      item.type != 'Playlist' ||
      item.id.trim().isEmpty ||
      item.serverId.trim().isEmpty ||
      !GetIt.instance.isRegistered<MediaServerClientFactory>()) {
    return null;
  }
  final factory = GetIt.instance<MediaServerClientFactory>();
  // Never borrow the active user's identity when this server is unavailable.
  final client = factory.getClientIfExists(item.serverId);
  if (client == null || client.userId?.trim().isNotEmpty != true) {
    return null;
  }
  final serverId = factory.serverIdOf(client);
  if (serverId.trim().isEmpty || serverId.contains('://')) {
    return null;
  }
  return PlaylistQueueOrigin(
    playlistId: item.id,
    serverId: serverId,
    userId: client.userId!,
    name: item.name,
  );
}
