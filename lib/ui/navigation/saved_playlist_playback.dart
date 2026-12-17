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
import '../../playback/playlist_session_sync.dart';
import '../widgets/focus/menu_action_row.dart';
import '../widgets/overlay_sheet.dart';
import 'destinations.dart';
import 'playback_launcher.dart';
import 'playlist_resume_loading.dart';
import 'playlist_sync_ui.dart';

/// Replaces the player launch in tests; returns whether playback started.
@visibleForTesting
Future<bool> Function(
  BuildContext context,
  PlaylistSessionRestore plan,
  PlaylistQueueOrigin source,
)?
debugSavedPlaylistStart;

enum _SavedAction {
  resume,
  restart,
  view,
  artworkFormat,
  changeArtwork,
  dismiss,
}

/// Whether this build can sync playlist sessions for the account signed in
/// now (the setting itself says whether its Moonbase can).
bool playlistSyncOffered() {
  final scope = _Scope.of(null);
  return scope != null && playlistSyncOf(scope.sessions) != null;
}

/// Opens playlist session sync settings for the account signed in now.
Future<void> openPlaylistSyncSettings(BuildContext context) async {
  final scope = _Scope.of(null);
  final sync = playlistSyncOf(scope?.sessions);
  if (scope == null || sync == null) return;
  await showPlaylistSyncSettings(
    context,
    sync: sync,
    server: scope.server,
    user: scope.user,
    scoped: scope.scoped,
  );
}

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

  /// Null when the app has no sync engine; sync may still be off.
  PlaylistSessionSync? get sync => playlistSyncOf(sessions);

  bool scoped() {
    final di = GetIt.instance;
    return _inScope() &&
        di.isRegistered<MediaServerClient>() &&
        identical(_active, di<MediaServerClient>());
  }

  PlaylistSessionKey key(String playlist) =>
      (server: server, user: user, playlist: playlist);
}

/// Whether a saved session is being prepared to play.
bool _preparing = false;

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
  // One resume is prepared at a time: a second press, on this card or
  // another, starts nothing. Held only until the player is launched, since
  // the player's own launch slot guards that, and a player closed by a jump
  // elsewhere may never finish launching.
  if (_preparing) return;
  _preparing = true;
  var held = true;
  void release() {
    if (!held) return;
    held = false;
    _preparing = false;
  }

  try {
    final l10n = AppLocalizations.of(context);
    final PlaylistSession? saved;
    try {
      saved = await scope.store.load(
        origin.serverId,
        origin.userId,
        origin.playlistId,
      );
    } on FormatException {
      release();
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
    final chosen = await _chooseSynced(
      context,
      scope,
      scope.key(origin.playlistId),
      saved,
    );
    if (!context.mounted || !scope.scoped()) return;
    if (chosen == null) return;
    await _restoreOnce(
      context,
      scope,
      chosen,
      restart: restart,
      onLaunching: release,
    );
  } finally {
    release();
  }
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
  if (!context.mounted) return;
  await _act(context, scope, origin, action);
}

/// A Continue Playlists card's options: Resume, Restart, View Playlist,
/// Artwork Format, Change Artwork and Dismiss. [readable] false leaves out
/// Resume and Restart; a null callback leaves out its action.
Future<void> showContinuePlaylistActions(
  BuildContext context,
  PlaylistQueueOrigin origin, {
  required bool readable,
  VoidCallback? onView,
  Future<void> Function()? onArtworkFormat,
  Future<void> Function()? onChangeArtwork,
}) async {
  final scope = _Scope.of(origin);
  if (scope == null || !scope.scoped()) return;
  final action = await _pickAction(
    context,
    title: origin.name ?? AppLocalizations.of(context).resume,
    canResume: readable,
    canRestart: readable,
    canView: onView != null,
    canFormat: onArtworkFormat != null,
    canChangeArtwork: onChangeArtwork != null,
  );
  if (action == _SavedAction.view) {
    if (context.mounted && scope.scoped()) onView?.call();
    return;
  }
  if (action == _SavedAction.artworkFormat ||
      action == _SavedAction.changeArtwork) {
    if (!context.mounted || !scope.scoped()) return;
    await (action == _SavedAction.artworkFormat
        ? onArtworkFormat
        : onChangeArtwork)?.call();
    return;
  }
  if (!context.mounted) return;
  await _act(context, scope, origin, action);
}

Future<void> _act(
  BuildContext context,
  _Scope scope,
  PlaylistQueueOrigin origin,
  _SavedAction? action,
) async {
  if (action == null || !context.mounted || !scope.scoped()) return;
  switch (action) {
    case _SavedAction.resume:
      await resumeSavedPlaylist(context, origin);
    case _SavedAction.restart:
      await resumeSavedPlaylist(context, origin, restart: true);
    case _SavedAction.dismiss:
      await _dismiss(context, scope, scope.key(origin.playlistId));
    case _SavedAction.view:
    case _SavedAction.artworkFormat:
    case _SavedAction.changeArtwork:
      break;
  }
}

Future<_SavedAction?> _pickAction(
  BuildContext context, {
  required String title,
  required bool canRestart,
  bool canResume = false,
  bool canView = false,
  bool canFormat = false,
  bool canChangeArtwork = false,
}) {
  final l10n = AppLocalizations.of(context);
  final options = [
    if (canResume) (_SavedAction.resume, Icons.play_arrow, l10n.resume),
    if (canRestart) (_SavedAction.restart, Icons.restart_alt, l10n.restart),
    if (canView) (_SavedAction.view, Icons.playlist_play, l10n.openPlaylist),
    if (canFormat)
      (_SavedAction.artworkFormat, Icons.aspect_ratio, l10n.playlistArtworkAction),
    if (canChangeArtwork)
      (_SavedAction.changeArtwork, Icons.image_outlined, l10n.changeArtwork),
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
  final sync = scope.sync;
  var takeover = false;
  if (sync?.statusOf(key) == PlaylistSyncStatus.playingElsewhere) {
    final device = playlistSyncDevice(sync, key) ?? '?';
    final sure = await _confirm(
      context,
      body: l10n.playlistSyncDismissElsewhere(device),
      action: l10n.dismiss,
    );
    if (sure != true || !context.mounted || !scope.scoped()) return;
    takeover = true;
  }
  try {
    await scope.sessions.checkpoints.dismiss(
      key,
      isScopeActive: scope.scoped,
      takeover: takeover,
    );
  } catch (_) {
    if (context.mounted && scope.scoped()) _tell(context, l10n.unavailable);
  }
}

/// Every saved session of this account, most recently played first: the
/// View All of Continue Playlists, and the way to sessions whose playlist is
/// gone or offline (Downloads reaches it too). Choosing one resumes it; its
/// long press or menu offers Restart and Dismiss. It reads each session's
/// stored summary, never its queue.
Future<void> showSavedPlaylistPlayback(BuildContext context) async {
  final scope = _Scope.of(null);
  if (scope == null) return;
  final l10n = AppLocalizations.of(context);
  final sync = scope.sync;
  Future<List<PlaylistSessionListing>> read() async {
    if (!scope.scoped()) return [];
    await sync?.refresh(scope.server, scope.user);
    if (!scope.scoped()) return [];
    final listed = await scope.store.summariesFor(scope.server, scope.user);
    return mergeSyncedListings(sync, scope.server, scope.user, listed);
  }

  String nameOf(PlaylistSessionListing entry) =>
      entry.summary?.playlistName ?? entry.key.playlist;

  final list = read();
  final selected =
      await showFocusRestoringDialog<
        ({PlaylistSessionListing entry, _SavedAction? action})
      >(
        context: context,
        builder: (dialog) {
          Future<void> more(PlaylistSessionListing entry) async {
            final action = await _pickAction(
              dialog,
              title: nameOf(entry),
              canRestart: entry.summary != null,
            );
            if (action != null && dialog.mounted) {
              Navigator.of(dialog).pop((entry: entry, action: action));
            }
          }

          return AlertDialog(
            title: Text(l10n.continuePlaylists),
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
                      final summary = entry.summary;
                      final badge = playlistSyncBadge(
                        l10n,
                        sync?.statusOf(entry.key),
                        playlistSyncDevice(sync, entry.key),
                      );
                      return ListTile(
                        autofocus: index == 0,
                        title: Text(nameOf(entry)),
                        subtitle: Text(
                          [
                            summary == null
                                ? l10n.unavailable
                                : l10n.playlistSessionPosition(
                                    summary.position,
                                    summary.total,
                                  ),
                            ?badge?.label,
                          ].join(' · '),
                        ),
                        onTap: summary == null
                            ? () => more(entry)
                            : () => Navigator.of(
                                dialog,
                              ).pop((entry: entry, action: null)),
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
              if (sync != null)
                TextButton(
                  onPressed: () => showPlaylistSyncSettings(
                    dialog,
                    sync: sync,
                    server: scope.server,
                    user: scope.user,
                    scoped: scope.scoped,
                  ),
                  child: Text(l10n.playlistSyncTitle),
                ),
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
  final origin = PlaylistQueueOrigin(
    serverId: entry.key.server,
    userId: entry.key.user,
    playlistId: entry.key.playlist,
    name: entry.summary?.playlistName,
  );
  await _act(context, scope, origin, action ?? _SavedAction.resume);
}

/// The session Resume should play: this device's [local] one, or the synced
/// one when Moonbase has newer progress. Asks before taking over a session
/// another device is playing, and when both moved on or it ended elsewhere.
/// Null to resume nothing, having said why. Sync off or unreachable always
/// gives [local].
Future<PlaylistSession?> _chooseSynced(
  BuildContext context,
  _Scope scope,
  PlaylistSessionKey key,
  PlaylistSession? local,
) async {
  final l10n = AppLocalizations.of(context);
  PlaylistSession? mineOrNothing() {
    if (local == null) _tell(context, l10n.noItemsFound);
    return local;
  }

  final sync = scope.sync;
  if (sync == null) return mineOrNothing();
  var plan = await sync.prepareResume(key, local: local, wanted: scope.scoped);
  if (!context.mounted || !scope.scoped()) return null;
  if (plan case ResumePlayingElsewhere(:final view)) {
    final sure = await _confirm(
      context,
      title: l10n.playlistSyncTakeOverTitle(view.ownerName),
      body: l10n.playlistSyncTakeOverBody(view.ownerName),
      action: l10n.playlistSyncTakeOver,
    );
    if (sure != true || !context.mounted || !scope.scoped()) return null;
    plan = await sync.prepareResume(
      key,
      local: local,
      wanted: scope.scoped,
      takeover: true,
    );
    if (!context.mounted || !scope.scoped()) return null;
  }
  switch (plan) {
    case ResumeLocal():
      return mineOrNothing();
    case ResumeRemote(:final session):
      return session;
    case ResumePlayingElsewhere():
      // Changed hands again while asking; nothing starts.
      sync.cancelResume(key);
      return null;
    case ResumeConflict(:final remote, :final view, local: final mine):
      final keepMine = await _choose(
        context,
        title: l10n.playlistSyncConflictTitle,
        options: [
          (false, Icons.devices, l10n.playlistSyncUseRemote(view.ownerName)),
          (true, Icons.smartphone, l10n.playlistSyncUseLocal),
        ],
      );
      if (keepMine == null || !context.mounted || !scope.scoped()) {
        sync.cancelResume(key);
        return null;
      }
      if (!keepMine) return remote;
      sync.keepLocalOnResume(key, view);
      return mine;
    case ResumeEnded(:final view, local: final mine):
      if (mine == null) {
        _tell(context, l10n.playlistSyncStatusEnded(view.ownerName));
        return null;
      }
      final resumeMine = await _choose(
        context,
        title: l10n.playlistSyncEndedTitle(view.ownerName),
        body: l10n.playlistSyncEndedBody,
        options: [
          (true, Icons.play_arrow, l10n.playlistSyncUseLocal),
          (false, Icons.close, l10n.playlistSyncRemoveHere),
        ],
      );
      if (resumeMine == null || !context.mounted || !scope.scoped()) {
        sync.cancelResume(key);
        return null;
      }
      if (resumeMine) {
        sync.keepLocalOnResume(key, view);
        return mine;
      }
      sync.cancelResume(key);
      await _dismiss(context, scope, key);
      return null;
  }
}

Future<bool?> _confirm(
  BuildContext context, {
  String? title,
  required String body,
  required String action,
}) {
  final l10n = AppLocalizations.of(context);
  return showFocusRestoringDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: title == null ? null : Text(title),
      content: Text(body),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(dialog).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialog).pop(true),
          child: Text(action),
        ),
      ],
    ),
  );
}

Future<T?> _choose<T>(
  BuildContext context, {
  required String title,
  String? body,
  required List<(T, IconData, String)> options,
}) => showFocusRestoringDialog<T>(
  context: context,
  useRootNavigator: false,
  builder: (dialog) => SimpleDialog(
    title: Text(title),
    contentPadding: const EdgeInsets.fromLTRB(4, 12, 4, 16),
    children: [
      if (body != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Text(body),
        ),
      for (final (index, (value, icon, label)) in options.indexed)
        MenuActionRow(
          icon: icon,
          label: label,
          autofocus: index == 0,
          onPressed: () => Navigator.of(dialog).pop(value),
        ),
    ],
  ),
);

Future<void> _restoreOnce(
  BuildContext context,
  _Scope scope,
  PlaylistSession saved, {
  required bool restart,
  required VoidCallback onLaunching,
}) async {
  final l10n = AppLocalizations.of(context);
  final sessions = scope.sessions;
  // Other playback advancing in the background does not cancel the resume;
  // starting this session replaces it as any explicit launch does.
  bool wanted() => context.mounted && scope.scoped();
  // Until the player opens, leaving the page (into another player, say),
  // Cancel or Back on the loading screen abandons the resume.
  final route = ModalRoute.of(context);
  final abandoned = Completer<Never?>();
  PlaylistResumeLoading? loading;
  final root = Navigator.maybeOf(context, rootNavigator: true);
  final hostRoutes = <ModalRoute<dynamic>>[];
  var navigator = route?.navigator;
  while (navigator != null && navigator != root) {
    final host = ModalRoute.of(navigator.context);
    if (host == null || host.navigator == navigator) break;
    hostRoutes.add(host);
    navigator = host.navigator;
  }
  // While the loading screen is up nothing may open over it; otherwise the
  // page the resume started from must stay on top. A page in a nested
  // navigator is checked either way, since what opens there draws under the
  // loading screen.
  bool onTop() {
    final page = route;
    if (page != null && page.navigator != root && !page.isCurrent) {
      return false;
    }
    return loading?.isCurrent ??
        ((page?.isCurrent ?? true) && hostRoutes.every((host) => host.isCurrent));
  }
  bool preparing() => !abandoned.isCompleted && wanted() && onTop();
  var resolving = true;
  final ({
    Map<String, AggregatedItem> media,
    bool sourceUnavailable,
    bool offline,
  })
  resolved;
  // Only a slow server shows it, so a quick resume stays one press.
  final slow = Timer(const Duration(milliseconds: 400), () {
    if (!preparing()) return;
    loading = PlaylistResumeLoading.show(
      context,
      label: saved.playlistName ?? l10n.resume,
      onCancel: () {
        abandoned.complete(null);
        onLaunching();
      },
    );
  });
  try {
    final result = await Future.any([
      sessions.resolve(saved, () => resolving && preparing()),
      abandoned.future,
    ]).timeout(_resolveTimeout);
    // Closing our own route may expose a nested page that is technically
    // current even while a different root route owns the screen.
    if (result == null || !preparing()) return;
    resolved = result;
  } catch (_) {
    if (context.mounted && preparing()) _tell(context, l10n.unavailable);
    return;
  } finally {
    resolving = false;
    slow.cancel();
    loading?.close();
    loading = null;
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
  final syncKey = scope.key(saved.playlistId);
  final watching = scope.sync?.takeoverArmed(syncKey) ?? false
      ? watchPlaylistTakeover(root, scope.sync, syncKey, l10n)
      : null;
  try {
    final start = debugSavedPlaylistStart;
    if (!preparing()) {
      watching?.cancel();
      return;
    }
    if (start != null) onLaunching();
    final opened = start != null
        ? await start(context, plan, source)
        : await _launch(
            context,
            sessions,
            plan,
            source,
            preparing,
            scope.scoped,
            onLaunching,
          );
    if (!opened) watching?.cancel();
    if (!opened && context.mounted && wanted()) {
      _tell(context, l10n.unavailable);
    }
  } catch (_) {
    watching?.cancel();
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
  VoidCallback release,
) {
  final manager = sessions.manager;
  final selectedItem = plan.items[plan.order.occurrence];
  final audio = selectedItem.isAudioLike;
  return launchHoldingResumeClaim(
    audio: audio,
    release: release,
    launch: (startPlayback) => launchPlayerWhilePreparing(
      context,
      manager: manager,
      destination: audio ? Destinations.audioPlayer : Destinations.videoPlayer,
      startPlayback: startPlayback,
    ),
    start: (launch) => _startPlaylist(
      context,
      sessions,
      plan,
      source,
      wanted,
      scoped,
      launch,
    ),
  );
}

/// The longest an audio start keeps other resumes out. Its start goes on;
/// only the claim is let go, so a start stuck on the network cannot leave
/// Resume doing nothing until the app restarts.
const audioResumeClaimCap = Duration(seconds: 30);

/// Runs [launch] around [start], letting go of the resume claim through
/// [release] when another resume may safely begin.
///
/// The video player opens before playback starts and its launch slot keeps
/// a second one out, so another resume may prepare at once. Audio starts
/// before its player opens, so this one stays the only resume until its
/// playback has started or failed, or [cap] has passed.
@visibleForTesting
Future<bool> launchHoldingResumeClaim({
  required bool audio,
  required VoidCallback release,
  required Future<bool> Function(PlaybackStarter startPlayback) launch,
  required PlaybackStarter start,
  Duration cap = audioResumeClaimCap,
}) {
  if (!audio) release();
  return launch((session) async {
    final timer = audio ? Timer(cap, release) : null;
    try {
      return await start(session);
    } finally {
      timer?.cancel();
      release();
    }
  });
}

Future<bool> _startPlaylist(
  BuildContext context,
  PlaylistSessionPlayback sessions,
  PlaylistSessionRestore plan,
  PlaylistQueueOrigin source,
  bool Function() wanted,
  bool Function() scoped,
  PlaybackLaunchSession? launch,
) async {
  final manager = sessions.manager;
  if (launch == null ? !wanted() : !scoped() || !launch.isActive) return false;
  await runPlaybackStart(
    launch,
    () => manager.playItems(
      plan.items,
      source: source,
      playlistOrder: plan.order,
      startPosition: plan.position,
      playlistSessionOwner: sessions.launchOwner(plan),
      isRequestActive: () =>
          scoped() && (launch?.isActive ?? wanted()),
    ),
  );
  // Still this launch's queue: a later launch installs its own source.
  return (launch != null || wanted()) &&
      identical(manager.queueService.origin, source) &&
      (manager.bringupState.phase == PlaybackBringupPhase.ready ||
          manager.playbackDeferredToExternalPlayer);
}

/// Whether [origin] has a saved session, kept current as sessions are
/// created, saved, completed or dismissed.
class SavedPlaylistSessionStatus extends ChangeNotifier {
  SavedPlaylistSessionStatus(this.origin) {
    final di = GetIt.instance;
    if (!di.isRegistered<PlaylistSessionPlayback>()) return;
    final sessions = di<PlaylistSessionPlayback>();
    _store = sessions.checkpoints.store..changes.addListener(_refresh);
    _sync = playlistSyncOf(sessions)?..changes.addListener(_refresh);
    _refresh();
  }

  final PlaylistQueueOrigin origin;
  PlaylistSessionStore? _store;
  PlaylistSessionSync? _sync;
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
      // An unreadable session still counts, so it can be dismissed.
      value = await store.contains(
        origin.serverId,
        origin.userId,
        origin.playlistId,
      );
    } catch (_) {
      // A passing read failure keeps what was last known.
      return;
    }
    // Or one another device saved, to resume here.
    value = value ||
        (_sync?.remoteOf((
              server: origin.serverId,
              user: origin.userId,
              playlist: origin.playlistId,
            ))?.isActive ??
            false);
    if (_disposed || read != _reads || value == _saved) return;
    _saved = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _store?.changes.removeListener(_refresh);
    _sync?.changes.removeListener(_refresh);
    super.dispose();
  }
}
