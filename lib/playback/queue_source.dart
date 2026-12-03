import 'package:playback_core/playback_core.dart';

import '../data/models/aggregated_item.dart';
import 'playlist_queue_origin.dart';

/// One launch value drives visibility and optional rich context.
/// Unavailable identity metadata does not erase a known playlist launch.
QueueSource? queueSourceFor(AggregatedItem? parent) {
  if (parent == null || parent.type != 'Playlist' || parent.id.isEmpty) {
    return null;
  }
  return playlistQueueOriginFor(parent) ?? const QueueSource.playlist();
}
