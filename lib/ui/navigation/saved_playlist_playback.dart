import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

import '../../data/models/aggregated_item.dart';
import '../../l10n/app_localizations.dart';
import '../../playback/playlist_session_model.dart';
import '../../playback/playlist_session_playback.dart';
import '../../playback/playlist_session_restore.dart';
import '../../playback/playlist_session_store.dart';
import '../widgets/focus/menu_action_row.dart';
import '../widgets/overlay_sheet.dart';
import 'destinations.dart';
import 'playback_launcher.dart';

/// Replaces the player launch in tests; returns whether playback started.
@visibleForTesting
Future<bool> Function(
  BuildContext context,
  PlaylistSessionRestore plan,
  PlaylistQueueOrigin source,
)?
debugSavedPlaylistStart;

enum _SavedAction { restart, dismiss }

/// The signed-in account a saved-session action belongs to. Every await is
/// followed by [wanted], so a switched account or a closed page stops it.
class _Scope {
  _Scope._(this.sessions, this.server, this.user, this._active, this._inScope);

  static _Scope? of(PlaylistQueueOrigin? origin) {
    final di = GetIt.instance;
    if (!di.isRegistered<PlaylistSessionPlayback>() ||
        !di.isRegistered<MediaServerClient>()) {
      return null;
    }
    final sessions = di<PlaylistSessionPlayback>();
    final active = di<MediaServerClient>();
    final server = origin?.serverId ?? sessions.factory.serverIdOf(active);
    final user = origin?.userId ?? active.userId;
    if (user == null) return null;
    final inScope = sessions.guard((
      server: server,
      user: user,
      playlist: origin?.playlistId ?? '',
    ));
    return _Scope._(sessions, server, user, active, inScope);
  }

  final PlaylistSessionPlayback sessions;
  final String server;
  final String user;
  final MediaServerClient _active;
  final bool Function() _inScope;

  PlaylistSessionStore get store => sessions.checkpoints.store;

  bool scoped() {
    final di = GetIt.instance;
    return _inScope() &&
        di.isRegistered<MediaServerClient>() &&
        identical(_active, di<MediaServerClient>());
  }

  PlaylistSessionKey key(String playlist) =>
      (server: server, user: user, playlist: playlist);
}

/// Sessions being resolved, so a repeated press does not start a second one.
final _starting = <PlaylistSessionKey>{};

void _tell(BuildContext context, String message) {
  if (context.mounted) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }
}

/// Resumes [origin]'s saved session straight away, or restarts its saved
/// order with [restart]. Asks first only when some of it is unavailable.
Future<void> resumeSavedPlaylist(
  BuildContext context,
  PlaylistQueueOrigin origin, {
  bool restart = false,
}) async {
  final scope = _Scope.of(origin);
  if (scope == null || !scope.scoped()) return;
  final l10n = AppLocalizations.of(context);
  final PlaylistSession? saved;
  try {
    saved = await scope.store.load(
      origin.serverId,
      origin.userId,
      origin.playlistId,
    );
  } on FormatException {
    // Cannot be restored, so the one useful choice is removing it.
    if (context.mounted && scope.scoped()) {
      await showSavedPlaylistActions(context, origin);
    }
    return;
  } catch (_) {
    if (context.mounted && scope.scoped()) _tell(context, l10n.unavailable);
    return;
  }
  if (!context.mounted || !scope.scoped()) return;
  if (saved == null) {
    _tell(context, l10n.noItemsFound);
    return;
  }
  await _restore(context, scope, saved, restart: restart);
}

/// Restart and Dismiss for [origin]'s saved session, opened from Resume the
/// way Play opens its advanced options: long press, right click or the menu
/// key.
Future<void> showSavedPlaylistActions(
  BuildContext context,
  PlaylistQueueOrigin origin,
) async {
  final scope = _Scope.of(origin);
  if (scope == null || !scope.scoped()) return;
  bool readable;
  try {
    readable =
        await scope.store.load(
          origin.serverId,
          origin.userId,
          origin.playlistId,
        ) !=
        null;
  } on FormatException {
    readable = false;
  } catch (_) {
    readable = true;
  }
  if (!context.mounted || !scope.scoped()) return;
  final action = await _pickAction(
    context,
    title: origin.name ?? AppLocalizations.of(context).resume,
    canRestart: readable,
  );
  if (action == null || !context.mounted || !scope.scoped()) return;
  switch (action) {
    case _SavedAction.restart:
      await resumeSavedPlaylist(context, origin, restart: true);
    case _SavedAction.dismiss:
      await _dismiss(context, scope, scope.key(origin.playlistId));
  }
}

Future<_SavedAction?> _pickAction(
  BuildContext context, {
  required String title,
  required bool canRestart,
}) {
  final l10n = AppLocalizations.of(context);
  final options = [
    if (canRestart) (_SavedAction.restart, Icons.restart_alt, l10n.restart),
    (_SavedAction.dismiss, Icons.close, l10n.dismiss),
  ];
  return showFocusRestoringDialog<_SavedAction>(
    context: context,
    useRootNavigator: false,
    builder: (dialog) => SimpleDialog(
      title: Text(title),
      contentPadding: const EdgeInsets.fromLTRB(4, 12, 4, 16),
      children: [
        for (final (index, (action, icon, label)) in options.indexed)
          MenuActionRow(
            icon: icon,
            label: label,
            autofocus: index == 0,
            onPressed: () => Navigator.of(dialog).pop(action),
          ),
      ],
    ),
  );
}

Future<void> _dismiss(
  BuildContext context,
  _Scope scope,
  PlaylistSessionKey key,
) async {
  final l10n = AppLocalizations.of(context);
  try {
    await scope.sessions.checkpoints.dismiss(key, isScopeActive: scope.scoped);
  } catch (_) {
    if (context.mounted && scope.scoped()) _tell(context, l10n.unavailable);
  }
}

/// Every saved session of this account, for when there is no playlist page
/// to resume from, including sessions whose playlist is gone. Choosing one
/// resumes it; its long press or menu offers Restart and Dismiss. It does not
/// add a Home row or change library visibility.
Future<void> showSavedPlaylistPlayback(BuildContext context) async {
  final scope = _Scope.of(null);
  if (scope == null) return;
  final l10n = AppLocalizations.of(context);
  Future<List<({PlaylistSessionKey key, PlaylistSession? saved})>>
  read() async {
    if (!scope.scoped()) return [];
    final keys = await scope.store.keysFor(scope.server, scope.user);
    final entries = <({PlaylistSessionKey key, PlaylistSession? saved})>[];
    for (final key in keys) {
      if (!scope.scoped()) return [];
      try {
        final saved = await scope.store.load(
          key.server,
          key.user,
          key.playlist,
        );
        if (saved != null) entries.add((key: key, saved: saved));
      } on FormatException {
        entries.add((key: key, saved: null));
      }
    }
    return entries;
  }

  final list = read();
  final selected =
      await showFocusRestoringDialog<
        ({
          ({PlaylistSessionKey key, PlaylistSession? saved}) entry,
          _SavedAction? action,
        })
      >(
        context: context,
        builder: (dialog) {
          Future<void> more(
            ({PlaylistSessionKey key, PlaylistSession? saved}) entry,
          ) async {
            final action = await _pickAction(
              dialog,
              title: entry.saved?.playlistName ?? entry.key.playlist,
              canRestart: entry.saved != null,
            );
            if (action != null && dialog.mounted) {
              Navigator.of(dialog).pop((entry: entry, action: action));
            }
          }

          return AlertDialog(
            title: Text('${l10n.playlists} · ${l10n.resume}'),
            content: SizedBox(
              width: 440,
              child: FutureBuilder(
                future: list,
                builder: (_, state) {
                  if (state.hasError) return Text(l10n.unavailable);
                  final entries = state.data;
                  if (entries == null) return const LinearProgressIndicator();
                  if (entries.isEmpty || !scope.scoped()) {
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
                        onTap: entry.saved == null
                            ? () => more(entry)
                            : () =>
                                  Navigator.of(dialog)
                                      .pop((entry: entry, action: null)),
                        onLongPress: () => more(entry),
                        trailing: IconButton(
                          icon: const Icon(Icons.more_vert),
                          tooltip: l10n.more,
                          onPressed: () => more(entry),
                        ),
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
          );
        },
      );
  if (selected == null || !context.mounted || !scope.scoped()) return;
  final (:entry, :action) = selected;
  final saved = entry.saved;
  if (action == _SavedAction.dismiss) {
    await _dismiss(context, scope, entry.key);
  } else if (saved != null) {
    await _restore(
      context,
      scope,
      saved,
      restart: action == _SavedAction.restart,
    );
  }
}

Future<void> _restore(
  BuildContext context,
  _Scope scope,
  PlaylistSession saved, {
  required bool restart,
}) async {
  final key = scope.key(saved.playlistId);
  if (!_starting.add(key)) return;
  try {
    await _restoreOnce(context, scope, saved, restart: restart);
  } finally {
    _starting.remove(key);
  }
}

Future<void> _restoreOnce(
  BuildContext context,
  _Scope scope,
  PlaylistSession saved, {
  required bool restart,
}) async {
  final l10n = AppLocalizations.of(context);
  final sessions = scope.sessions;
  // Other playback advancing in the background does not cancel the resume;
  // starting this session replaces it as any explicit launch does.
  bool wanted() => context.mounted && scope.scoped();
  // Until the player opens, leaving the page (into another player, say) or
  // Cancel on the progress note abandons the resume.
  final route = ModalRoute.of(context);
  var cancelled = false;
  bool preparing() => !cancelled && wanted() && (route?.isCurrent ?? true);
  final ({
    Map<String, AggregatedItem> media,
    bool sourceUnavailable,
    bool offline,
  })
  resolved;
  final messenger = ScaffoldMessenger.maybeOf(context);
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? progress;
  // Closing a snackbar that is not the one showing would hide another.
  var showing = false;
  // Only a slow server shows it, so a quick resume stays one press.
  final slow = Timer(const Duration(milliseconds: 400), () {
    if (!preparing()) return;
    if (messenger == null) return;
    // Alone in the queue, so closing it later closes this one.
    messenger
      ..clearSnackBars()
      ..removeCurrentSnackBar();
    showing = true;
    progress = messenger.showSnackBar(
      SnackBar(
        duration: _resolveTimeout,
        content: Row(
          children: [
            const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
            Expanded(child: Text(saved.playlistName ?? l10n.resume)),
          ],
        ),
        action: SnackBarAction(
          label: l10n.cancel,
          onPressed: () => cancelled = true,
        ),
      ),
    );
    // Cancel, a swipe or a timeout already took it away.
    progress!.closed.whenComplete(() => showing = false);
  });
  try {
    resolved = await sessions
        .resolve(saved, preparing)
        .timeout(_resolveTimeout);
  } catch (_) {
    if (context.mounted && preparing()) _tell(context, l10n.unavailable);
    return;
  } finally {
    slow.cancel();
    if (showing) progress?.close();
  }
  if (!context.mounted || !preparing()) return;
  final plan = PlaylistSessionRestore.prepare(
    saved,
    resolved.media,
    restart: restart,
  );
  if (plan == null) {
    _tell(
      context,
      resolved.offline ? l10n.offlineFileNotAvailable : l10n.unavailable,
    );
    return;
  }
  // Offline, downloads are what is expected to play; the note matters only
  // when something is left out.
  final note = resolved.offline
      ? (plan.missing > 0 ? l10n.offlineServerUnavailable : null)
      : resolved.sourceUnavailable
      ? '${l10n.playlist}: ${l10n.unavailable}'
      : null;
  if (plan.missing > 0) {
    // The one real decision: continue without what cannot be played now.
    final skip = await showFocusRestoringDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(saved.playlistName ?? l10n.playlists),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ?(note == null ? null : Text(note)),
            Text('${l10n.unavailable}: ${l10n.itemsCount(plan.missing)}'),
          ],
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(dialog).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialog).pop(true),
            child: Text(l10n.resumeAndSkip),
          ),
        ],
      ),
    );
    if (skip != true || !context.mounted || !preparing()) return;
  } else if (note != null) {
    _tell(context, note);
  }
  final source = PlaylistQueueOrigin(
    serverId: saved.serverId,
    userId: saved.userId,
    playlistId: saved.playlistId,
    name: saved.playlistName,
  );
  try {
    final start = debugSavedPlaylistStart;
    final opened = start != null
        ? await start(context, plan, source)
        : await _launch(context, sessions, plan, source, wanted, scope.scoped);
    if (!opened && context.mounted && wanted()) {
      _tell(context, l10n.unavailable);
    }
  } catch (_) {
    if (context.mounted && wanted()) _tell(context, l10n.unavailable);
  }
}

/// Long enough for a very large playlist; Cancel covers giving up sooner.
const _resolveTimeout = Duration(minutes: 2);

Future<bool> _launch(
  BuildContext context,
  PlaylistSessionPlayback sessions,
  PlaylistSessionRestore plan,
  PlaylistQueueOrigin source,
  bool Function() wanted,
  bool Function() scoped,
) {
  final manager = sessions.manager;
  final selectedItem = plan.items[plan.order.occurrence];
  return launchPlayerWhilePreparing(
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
}

/// Whether [origin] has a saved session, kept current as sessions are saved
/// for the first time, completed or dismissed.
class SavedPlaylistSessionStatus extends ChangeNotifier {
  SavedPlaylistSessionStatus(this.origin) {
    final di = GetIt.instance;
    if (!di.isRegistered<PlaylistSessionPlayback>()) return;
    _store = di<PlaylistSessionPlayback>().checkpoints.store
      ..changes.addListener(_refresh);
    _refresh();
  }

  final PlaylistQueueOrigin origin;
  PlaylistSessionStore? _store;
  bool _saved = false;
  bool _disposed = false;
  int _reads = 0;

  bool get saved => _saved;

  Future<void> _refresh() async {
    final store = _store;
    if (store == null) return;
    final read = ++_reads;
    bool value;
    try {
      value =
          await store.load(origin.serverId, origin.userId, origin.playlistId) !=
          null;
    } on FormatException {
      // Still listed, so it can be dismissed.
      value = true;
    } catch (_) {
      // A passing read failure keeps what was last known.
      return;
    }
    if (_disposed || read != _reads || value == _saved) return;
    _saved = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _store?.changes.removeListener(_refresh);
    super.dispose();
  }
}
