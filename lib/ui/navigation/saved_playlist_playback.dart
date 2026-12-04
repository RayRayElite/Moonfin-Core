import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

import '../../l10n/app_localizations.dart';
import '../../playback/playlist_session_model.dart';
import '../../playback/playlist_session_playback.dart';
import '../../playback/playlist_session_restore.dart';
import 'destinations.dart';
import 'playback_launcher.dart';

enum _SavedAction { resume, restart, remove }

/// Small local recovery surface, including sessions whose source is absent
/// from browsing. It does not add a Home row or change library visibility.
Future<void> showSavedPlaylistPlayback(
  BuildContext context, {
  PlaylistQueueOrigin? origin,
}) async {
  final di = GetIt.instance;
  if (!di.isRegistered<PlaylistSessionPlayback>() ||
      !di.isRegistered<MediaServerClient>()) {
    return;
  }
  final sessions = di<PlaylistSessionPlayback>();
  final active = di<MediaServerClient>();
  final server = origin?.serverId ?? sessions.factory.serverIdOf(active);
  final user = origin?.userId ?? active.userId;
  if (user == null) return;
  final scope = (
    server: server,
    user: user,
    playlist: origin?.playlistId ?? '',
  );
  final inScope = sessions.guard(scope);
  bool scoped() =>
      inScope() &&
      di.isRegistered<MediaServerClient>() &&
      identical(active, di<MediaServerClient>());
  final manager = sessions.manager;
  // Other playback advancing in the background does not cancel the choice;
  // starting this session replaces it as any explicit launch does.
  bool wanted() => context.mounted && scoped();
  final l10n = AppLocalizations.of(context);
  final store = sessions.checkpoints.store;
  Future<List<({PlaylistSessionKey key, PlaylistSession? saved})>>
  read() async {
    if (!scoped()) return [];
    final keys = origin == null ? await store.keysFor(server, user) : [scope];
    final entries = <({PlaylistSessionKey key, PlaylistSession? saved})>[];
    for (final key in keys) {
      if (!scoped()) return [];
      try {
        final saved = await store.load(key.server, key.user, key.playlist);
        if (saved != null) entries.add((key: key, saved: saved));
      } on FormatException {
        entries.add((key: key, saved: null));
      }
    }
    return entries;
  }

  final list = read();
  final selected =
      await showDialog<({PlaylistSessionKey key, PlaylistSession? saved})>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text('${l10n.playlists} · ${l10n.resume}'),
          content: SizedBox(
            width: 440,
            child: FutureBuilder(
              future: list,
              builder: (_, state) {
                if (state.hasError) return Text(l10n.unavailable);
                final entries = state.data;
                if (entries == null) return const LinearProgressIndicator();
                if (entries.isEmpty || !scoped()) {
                  return Text(l10n.noItemsFound);
                }
                return ListView.builder(
                  shrinkWrap: true,
                  itemCount: entries.length,
                  itemBuilder: (_, index) {
                    final entry = entries[index];
                    return ListTile(
                      autofocus: index == 0,
                      title: Text(
                        entry.saved?.playlistName ?? entry.key.playlist,
                      ),
                      subtitle: entry.saved == null
                          ? Text(l10n.unavailable)
                          : null,
                      onTap: () => Navigator.of(dialog).pop(entry),
                    );
                  },
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialog).pop(),
              child: Text(l10n.close),
            ),
          ],
        ),
      );
  if (selected == null || !context.mounted || !wanted()) return;
  final action = await showDialog<_SavedAction>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(selected.saved?.playlistName ?? selected.key.playlist),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialog).pop(),
          child: Text(l10n.cancel),
        ),
        TextButton(
          onPressed: () => Navigator.of(dialog).pop(_SavedAction.remove),
          child: Text(l10n.dismiss),
        ),
        if (selected.saved != null) ...[
          TextButton(
            onPressed: () => Navigator.of(dialog).pop(_SavedAction.restart),
            child: Text(l10n.restart),
          ),
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.of(dialog).pop(_SavedAction.resume),
            child: Text(l10n.resume),
          ),
        ],
      ],
    ),
  );
  if (action == null || !context.mounted || !wanted()) return;
  void unavailable() {
    if (context.mounted && scoped()) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(l10n.unavailable)));
    }
  }

  if (action == _SavedAction.remove) {
    try {
      await sessions.checkpoints.dismiss(selected.key, isScopeActive: scoped);
    } catch (_) {
      unavailable();
    }
    return;
  }
  final saved = selected.saved!;
  Future<
    ({PlaylistSessionRestore? plan, bool sourceUnavailable, bool offline})
  >?
  request;
  final plan = await showDialog<PlaylistSessionRestore>(
    context: context,
    builder: (dialog) {
      request ??= () async {
        final resolved = await sessions.resolve(
          saved,
          () => dialog.mounted && wanted(),
        );
        return (
          plan: PlaylistSessionRestore.prepare(
            saved,
            resolved.media,
            restart: action == _SavedAction.restart,
          ),
          sourceUnavailable: resolved.sourceUnavailable,
          offline: resolved.offline,
        );
      }();
      return FutureBuilder(
        future: request,
        builder: (_, state) {
          final data = state.data;
          final plan = data?.plan;
          final missing = plan?.missing ?? 0;
          return AlertDialog(
            title: Text(saved.playlistName ?? l10n.playlists),
            content: state.hasError || (data != null && plan == null)
                ? Text(
                    data?.offline == true
                        ? l10n.offlineFileNotAvailable
                        : l10n.unavailable,
                  )
                : data == null
                ? const LinearProgressIndicator()
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (data.offline)
                        Text(l10n.offlineServerUnavailable)
                      else if (data.sourceUnavailable)
                        Text('${l10n.playlist}: ${l10n.unavailable}'),
                      if (missing > 0)
                        Text(
                          '${l10n.unavailable}: ${l10n.itemsCount(missing)}',
                        ),
                    ],
                  ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialog).pop(),
                child: Text(l10n.cancel),
              ),
              if (plan != null && wanted())
                FilledButton(
                  autofocus: missing == 0,
                  onPressed: () => Navigator.of(dialog).pop(plan),
                  child: Text(
                    missing > 0
                        ? l10n.resumeAndSkip
                        : action == _SavedAction.restart
                        ? l10n.restart
                        : l10n.resume,
                  ),
                ),
            ],
          );
        },
      );
    },
  );
  if (plan == null || !context.mounted || !wanted()) return;
  final selectedItem = plan.items[plan.order.occurrence];
  final source = PlaylistQueueOrigin(
    serverId: saved.serverId,
    userId: saved.userId,
    playlistId: saved.playlistId,
    name: saved.playlistName,
  );
  try {
    final opened = await launchPlayerWhilePreparing(
      context,
      manager: manager,
      destination: selectedItem.isAudioLike
          ? Destinations.audioPlayer
          : Destinations.videoPlayer,
      startPlayback: (launch) async {
        if (!wanted()) return false;
        await runPlaybackStart(
          launch,
          () => manager.playItems(
            plan.items,
            source: source,
            playlistOrder: plan.order,
            startPosition: plan.position,
            playlistSessionOwner: sessions.launchOwner(plan),
            isRequestActive: () =>
                scoped() && (launch?.isActive ?? context.mounted),
          ),
        );
        // Still this launch's queue: a later launch installs its own source.
        return identical(manager.queueService.origin, source) &&
            (manager.bringupState.phase == PlaybackBringupPhase.ready ||
                manager.playbackDeferredToExternalPlayer);
      },
    );
    if (!opened && wanted()) unavailable();
  } catch (_) {
    unavailable();
  }
}
