import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../../playback/playlist_session_model.dart';
import '../../playback/playlist_session_playback.dart';
import '../../playback/playlist_session_store.dart';
import '../../playback/playlist_session_sync.dart';
import '../widgets/overlay_sheet.dart';

/// The sync engine behind [sessions], when the app was built with one.
PlaylistSessionSync? playlistSyncOf(PlaylistSessionPlayback? sessions) {
  final sink = sessions?.checkpoints.sync;
  return sink is PlaylistSessionSync ? sink : null;
}

/// What a takeover that could not be completed says, for the user.
String playlistTakeoverMessage(AppLocalizations l10n, PlaylistTakeoverNotice notice) =>
    switch (notice.failure) {
      PlaylistTakeoverFailure.elsewhere when notice.ownerName.isEmpty => l10n.playlistSyncTakeoverFailedGeneric,
      PlaylistTakeoverFailure.elsewhere => l10n.playlistSyncTakeoverFailedElsewhere(notice.ownerName),
      PlaylistTakeoverFailure.ended => l10n.playlistSyncTakeoverFailedEnded,
      PlaylistTakeoverFailure.held when notice.ownerName.isEmpty => l10n.playlistSyncHeldElsewhereGeneric,
      PlaylistTakeoverFailure.held => l10n.playlistSyncHeldElsewhere(notice.ownerName),
    };

/// How long after a takeover starts its outcome is still reported. A claim
/// is answered within seconds; this covers one waiting out a brief outage.
const playlistTakeoverWatch = Duration(minutes: 6);

/// A takeover being watched; see [watchPlaylistTakeover].
class PlaylistTakeoverWatch {
  PlaylistTakeoverWatch._(this._key, this._sub);
  final PlaylistSessionKey _key;
  final StreamSubscription<PlaylistTakeoverNotice> _sub;

  static final Map<PlaylistSessionKey, PlaylistTakeoverWatch> _active = {};

  void cancel() {
    if (identical(_active[_key], this)) _active.remove(_key);
    unawaited(_sub.cancel());
  }
}

/// Tells the user, over whatever screen is up, if the takeover of [key] that
/// is starting could not be completed: playback goes on here without syncing
/// and the session stays with its real owner. Cancel it when nothing starts.
/// A newer takeover of the same session replaces an older watch, and an
/// outcome later than [playlistTakeoverWatch] is not reported. [now] is the
/// clock the window is measured on; tests pass their own.
PlaylistTakeoverWatch? watchPlaylistTakeover(
  NavigatorState? root,
  PlaylistSessionSync? sync,
  PlaylistSessionKey key,
  AppLocalizations l10n, {
  DateTime Function() now = DateTime.now,
}) {
  if (root == null || sync == null) return null;
  PlaylistTakeoverWatch._active[key]?.cancel();
  late final PlaylistTakeoverWatch watch;
  final until = now().add(playlistTakeoverWatch);
  // A playback that merely started here is told by [watchPlaylistHeld].
  final sub = sync.takeoverNotices.where((n) => n.key == key && n.failure != PlaylistTakeoverFailure.held).listen((notice) {
    watch.cancel();
    if (now().isAfter(until)) return;
    showPlaylistSyncToast(root, playlistTakeoverMessage(l10n, notice));
  });
  watch = PlaylistTakeoverWatch._(key, sub);
  PlaylistTakeoverWatch._active[key] = watch;
  return watch;
}

/// Tells the user, over whatever screen is up, when playback that started
/// here without a takeover (a fresh Play, a Restart) could not sync because
/// another device is playing the session. Playback goes on here; nothing is
/// asked. Each refusal is reported once, by the engine, for the playback that
/// caused it. Cancel the returned subscription to stop.
StreamSubscription<PlaylistTakeoverNotice>? watchPlaylistHeld(
  NavigatorState? Function() root,
  PlaylistSessionSync? sync,
  AppLocalizations? Function() l10n,
) {
  if (sync == null) return null;
  return sync.takeoverNotices.where((n) => n.failure == PlaylistTakeoverFailure.held).listen((notice) {
    final navigator = root();
    final strings = l10n();
    if (navigator == null || strings == null) return;
    showPlaylistSyncToast(navigator, playlistTakeoverMessage(strings, notice));
  });
}

/// A short message above everything, which needs no Scaffold: the player
/// screens have none.
void showPlaylistSyncToast(NavigatorState root, String message) {
  final overlay = root.overlay;
  if (overlay == null) return;
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (context) => Positioned(
      left: 24,
      right: 24,
      bottom: 48,
      child: IgnorePointer(
        child: Center(
          child: Material(
            color: Colors.black87,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
              child: Text(message, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 16)),
            ),
          ),
        ),
      ),
    ),
  );
  overlay.insert(entry);
  Timer(const Duration(seconds: 8), () {
    if (entry.mounted) entry.remove();
  });
}

/// [listed] with what sync knows: a session another device played further
/// or is playing shows that progress, and an active synced session with
/// nothing saved here is added. Nothing changes while sync is off.
List<PlaylistSessionListing> mergeSyncedListings(
  PlaylistSessionSync? sync,
  String server,
  String user,
  List<PlaylistSessionListing> listed,
) {
  if (sync == null) return listed;
  final local = {for (final entry in listed) entry.key.playlist};
  final remoteOnly = sync.remoteOnly(server, user, local);
  var changed = remoteOnly.isNotEmpty;
  final merged = <PlaylistSessionListing>[
    for (final entry in listed)
      if (sync.showsRemote(entry.key) && sync.remoteOf(entry.key)?.summary != null)
        () {
          changed = true;
          final view = sync.remoteOf(entry.key)!;
          return (key: entry.key, updatedAt: view.updatedAt, summary: view.summary);
        }()
      else
        entry,
    for (final view in remoteOnly)
      if (view.summary != null)
        (
          key: (server: server, user: user, playlist: view.playlistId),
          updatedAt: view.updatedAt,
          summary: view.summary,
        ),
  ];
  if (!changed) return listed;
  merged.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  return merged;
}

/// The icon and words for a session's sync state, or null when there is
/// nothing to say (sync off).
({IconData icon, String label})? playlistSyncBadge(
  AppLocalizations l10n,
  PlaylistSyncStatus? status,
  String? device,
) {
  final name = device == null || device.trim().isEmpty ? '?' : device;
  return switch (status) {
    null || PlaylistSyncStatus.off => null,
    PlaylistSyncStatus.synced => (icon: Icons.cloud_done_outlined, label: l10n.playlistSyncStatusSynced),
    PlaylistSyncStatus.pending => (icon: Icons.cloud_upload_outlined, label: l10n.playlistSyncStatusPending),
    PlaylistSyncStatus.localOnly => (icon: Icons.smartphone, label: l10n.playlistSyncStatusLocalOnly),
    PlaylistSyncStatus.remote => (icon: Icons.devices, label: l10n.playlistSyncStatusRemote(name)),
    PlaylistSyncStatus.playingElsewhere =>
      (icon: Icons.devices_other, label: l10n.playlistSyncStatusPlayingElsewhere(name)),
    PlaylistSyncStatus.conflict => (icon: Icons.sync_problem, label: l10n.playlistSyncStatusConflict(name)),
    PlaylistSyncStatus.ended => (icon: Icons.event_busy, label: l10n.playlistSyncStatusEnded(name)),
    PlaylistSyncStatus.tooLarge => (icon: Icons.sync_disabled, label: l10n.playlistSyncStatusTooLarge),
  };
}

/// [at] as a short local date and time ("today" shows only the time).
String playlistSyncTime(BuildContext context, DateTime at) {
  final m = MaterialLocalizations.of(context);
  final time = m.formatTimeOfDay(TimeOfDay.fromDateTime(at));
  final now = DateTime.now();
  if (at.year == now.year && at.month == now.month && at.day == now.day) return time;
  return '${m.formatShortDate(at)} $time';
}

/// The device named on [key]'s synced session, if any.
String? playlistSyncDevice(PlaylistSessionSync? sync, PlaylistSessionKey key) =>
    sync?.remoteOf(key)?.ownerName;

/// Turns sync on or off for the signed-in account, adds this device's
/// sessions, or clears the synced ones. [scoped] is checked after every
/// await, so a switched account stops it.
Future<void> showPlaylistSyncSettings(
  BuildContext context, {
  required PlaylistSessionSync sync,
  required String server,
  required String user,
  required bool Function() scoped,
}) async {
  final l10n = AppLocalizations.of(context);
  var availability = await sync.availability(server, user);
  if (!context.mounted || !scoped()) return;
  String? message;
  var busy = false;
  await showFocusRestoringDialog<void>(
    context: context,
    // Rebuilt whenever sync changes, so the last sync, waiting count and
    // sign-in warning stay current while it is open.
    builder: (dialog) => ListenableBuilder(
      listenable: sync.changes,
      builder: (dialog, _) => StatefulBuilder(
        builder: (dialog, setState) {
          final on = availability == PlaylistSyncAvailability.on;
          // Saved as on even when this Moonbase no longer offers it: it can
          // still be turned off.
          final saved = sync.enabledFor(server, user);
          Future<void> run(Future<void> Function() work) async {
            // Never acts for an account that is no longer the signed-in one.
            if (busy || !scoped()) return;
            setState(() => busy = true);
            try {
              await work();
            } catch (_) {
              message = l10n.unavailable;
            } finally {
              if (dialog.mounted) setState(() => busy = false);
            }
          }

          return AlertDialog(
            title: Text(l10n.playlistSyncTitle),
            content: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    autofocus: true,
                    title: Text(l10n.playlistSyncTitle),
                    subtitle: Text(l10n.playlistSyncDescription),
                    value: on || saved,
                    onChanged: busy || (availability == PlaylistSyncAvailability.unsupported && !saved)
                        ? null
                        : (value) => run(() async {
                            final next = await sync.setEnabled(server, user, value);
                            if (!scoped()) return;
                            availability = next;
                            message = null;
                            if (next == PlaylistSyncAvailability.on) {
                              unawaited(sync.refresh(server, user));
                            }
                          }),
                  ),
                  if (availability == PlaylistSyncAvailability.unsupported)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text(l10n.playlistSyncUnsupported),
                    ),
                  if (availability == PlaylistSyncAvailability.identityChanged)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text(l10n.playlistSyncIdentityChanged),
                    ),
                  if (availability == PlaylistSyncAvailability.unavailable)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text(l10n.playlistSyncUnavailable),
                    ),
                  if (on) ...[
                    if (sync.signInRefused(server, user))
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Text(l10n.playlistSyncSignInRefused),
                      ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                      child: Text(
                        [
                          switch (sync.lastSynced(server, user)) {
                            final at? => l10n.playlistSyncLastSynced(playlistSyncTime(dialog, at)),
                            null => l10n.playlistSyncNeverSynced,
                          },
                          if (sync.waiting(server, user) case final count when count > 0)
                            l10n.playlistSyncWaiting(count),
                        ].join(' · '),
                        style: Theme.of(dialog).textTheme.bodySmall,
                      ),
                    ),
                  ],
                  if (on) ...[
                    ListTile(
                      leading: const Icon(Icons.cloud_upload_outlined),
                      title: Text(l10n.playlistSyncImport),
                      enabled: !busy,
                      onTap: () => run(() async {
                        final result = await sync.importLocal(server, user);
                        if (!scoped()) return;
                        message = l10n.playlistSyncImported(result.imported, result.conflicts);
                      }),
                    ),
                    ListTile(
                      leading: const Icon(Icons.delete_sweep_outlined),
                      title: Text(l10n.playlistSyncClear),
                      enabled: !busy,
                      onTap: () => run(() async {
                        final sure = await showFocusRestoringDialog<bool>(
                          context: dialog,
                          builder: (confirm) => AlertDialog(
                            content: Text(l10n.playlistSyncClearConfirm),
                            actions: [
                              TextButton(
                                autofocus: true,
                                onPressed: () => Navigator.of(confirm).pop(false),
                                child: Text(l10n.cancel),
                              ),
                              FilledButton(
                                onPressed: () => Navigator.of(confirm).pop(true),
                                child: Text(l10n.playlistSyncClear),
                              ),
                            ],
                          ),
                        );
                        if (sure != true || !scoped()) return;
                        final cleared = await sync.clearRemote(server, user);
                        message = cleared ? l10n.playlistSyncCleared : l10n.unavailable;
                      }),
                    ),
                  ],
                  if (busy) const LinearProgressIndicator(),
                  if (message case final text?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                      child: Text(text),
                    ),
                ],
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
      ),
    ),
  );
}
