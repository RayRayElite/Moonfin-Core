import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';

import '../data/models/aggregated_item.dart';
import '../data/services/media_server_client_factory.dart';
import '../preference/preference_constants.dart';
import '../preference/user_preferences.dart';

/// The playlist a shape choice belongs to: the app's id for its server, the
/// user's id there and the playlist's id, so another server or account never
/// shares it.
typedef PlaylistArtworkTarget = ({String server, String user, String playlist});

/// Replaces the server lookup in tests.
@visibleForTesting
PlaylistArtworkTarget? Function(AggregatedItem playlist)?
debugPlaylistArtworkTarget;

/// Moves on whenever a playlist's shape or the library-wide default changes,
/// so screens that draw playlist artwork redraw.
final ValueNotifier<int> playlistArtworkRevision = ValueNotifier<int>(0);

void notePlaylistArtworkChanged() => playlistArtworkRevision.value++;

/// Who [playlist]'s shape choice is stored for, or null when its server is
/// not signed in, which leaves it on the library-wide default.
PlaylistArtworkTarget? playlistArtworkTargetOf(AggregatedItem playlist) {
  final debug = debugPlaylistArtworkTarget;
  if (debug != null) return debug(playlist);
  if (playlist.type != 'Playlist' ||
      playlist.id.trim().isEmpty ||
      playlist.serverId.trim().isEmpty ||
      !GetIt.instance.isRegistered<MediaServerClientFactory>()) {
    return null;
  }
  final factory = GetIt.instance<MediaServerClientFactory>();
  final client = factory.getClientIfExists(playlist.serverId);
  final user = client?.userId?.trim() ?? '';
  if (client == null || user.isEmpty) return null;
  final server = factory.serverIdOf(client);
  if (server.trim().isEmpty) return null;
  return (server: server, user: user, playlist: playlist.id);
}

/// [target]'s own choice, or inherit when it has none.
PlaylistArtworkChoice playlistArtworkChoiceFor(
  UserPreferences prefs,
  PlaylistArtworkTarget? target,
) {
  if (target == null) return PlaylistArtworkChoice.inherit;
  return prefs.get(
    UserPreferences.playlistArtworkChoice(
      target.server,
      target.user,
      target.playlist,
    ),
  );
}

/// The shape [target]'s artwork takes: its own choice, else the default.
PlaylistArtworkFormat playlistArtworkFormatFor(
  UserPreferences prefs,
  PlaylistArtworkTarget? target,
) => switch (playlistArtworkChoiceFor(prefs, target)) {
  PlaylistArtworkChoice.inherit => prefs.get(
    UserPreferences.playlistArtworkFormat,
  ),
  PlaylistArtworkChoice.square => PlaylistArtworkFormat.square,
  PlaylistArtworkChoice.portrait => PlaylistArtworkFormat.portrait,
};

/// The width over height [item]'s artwork is drawn at when it is a playlist;
/// null for anything else.
double? playlistArtworkAspectOf(UserPreferences prefs, AggregatedItem item) {
  if (item.type != 'Playlist') return null;
  return playlistArtworkFormatFor(
    prefs,
    playlistArtworkTargetOf(item),
  ).aspectRatio;
}

/// Saves [choice] for [target]. Inherit drops the stored value.
Future<void> setPlaylistArtworkChoice(
  UserPreferences prefs,
  PlaylistArtworkTarget target,
  PlaylistArtworkChoice choice,
) async {
  final pref = UserPreferences.playlistArtworkChoice(
    target.server,
    target.user,
    target.playlist,
  );
  if (choice == PlaylistArtworkChoice.inherit) {
    await prefs.removePreference(pref);
  } else {
    await prefs.set(pref, choice);
  }
  notePlaylistArtworkChanged();
}
