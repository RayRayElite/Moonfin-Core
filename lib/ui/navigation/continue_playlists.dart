import 'dart:async';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

import '../../auth/repositories/user_repository.dart';
import '../../data/models/aggregated_item.dart';
import '../../data/offline/connectivity_aware_media_server_client.dart';
import '../../data/services/connectivity_service.dart';
import '../../l10n/app_localizations.dart';
import '../../playback/playlist_session_model.dart';
import '../../playback/playlist_session_playback.dart';
import '../../playback/playlist_session_store.dart';
import '../../playback/playlist_session_sync.dart';
import '../../preference/user_preferences.dart';
import '../../util/artwork_changes.dart';
import '../../util/playlist_artwork.dart';
import '../../util/playlist_duration.dart';
import '../screens/home/home_row_card_image.dart';
import '../widgets/carousel_panel.dart';
import '../widgets/change_artwork_dialog.dart';
import '../widgets/focus/locked_focus_row.dart';
import '../widgets/media_card.dart';
import '../widgets/playlist_artwork_format_dialog.dart';
import '../widgets/simple_info_row.dart';
import 'destinations.dart';
import 'playlist_sync_ui.dart';
import 'saved_playlist_playback.dart';

/// One saved playlist session as a Continue Playlists card shows it.
class ContinuePlaylistEntry {
  const ContinuePlaylistEntry({
    required this.key,
    required this.updatedAt,
    required this.summary,
    this.playlist,
    this.current,
    this.sourceUnavailable = false,
    this.offline = false,
    this.sync,
    this.syncDevice,
  });

  final PlaylistSessionKey key;
  final DateTime updatedAt;

  /// Null when the session cannot be read; it can only be dismissed.
  final PlaylistSessionSummary? summary;

  /// The playlist and the saved movie or episode, when the server (or the
  /// downloads, offline) could describe them.
  final AggregatedItem? playlist;
  final AggregatedItem? current;

  /// The server answered that the playlist no longer exists.
  final bool sourceUnavailable;

  /// The server could not be reached when this was read.
  final bool offline;

  /// Where the session stands with the account's other devices; null or
  /// off without sync.
  final PlaylistSyncStatus? sync;

  /// The device the synced session last came from.
  final String? syncDevice;

  bool get readable => summary != null;

  String get name {
    final saved = summary?.playlistName;
    if (saved != null && saved.trim().isNotEmpty) return saved;
    final live = playlist?.name;
    return live != null && live.isNotEmpty ? live : key.playlist;
  }

  PlaylistQueueOrigin get origin => PlaylistQueueOrigin(
    serverId: key.server,
    userId: key.user,
    playlistId: key.playlist,
    name: summary?.playlistName ?? playlist?.name,
  );

  /// The saved movie or episode's own title; an episode leads with its show.
  String? get currentTitle {
    final item = current;
    if (item == null || item.name.isEmpty) return null;
    final series = item.seriesName;
    return item.type == 'Episode' && series != null && series.isNotEmpty
        ? '$series · ${item.name}'
        : item.name;
  }

  /// How far into the current movie or episode the session is, from 0 to 1,
  /// or null without a reliable duration. Never the share of the playlist.
  double? get progress {
    final runtime = current?.runtime;
    final position = summary?.positionMs;
    if (runtime == null || position == null || runtime.inMilliseconds <= 0) {
      return null;
    }
    return (position / runtime.inMilliseconds).clamp(0.0, 1.0);
  }

  Duration? get remaining {
    final runtime = current?.runtime;
    final position = summary?.positionMs;
    if (runtime == null || position == null || runtime.inMilliseconds <= 0) {
      return null;
    }
    final left = runtime - Duration(milliseconds: position);
    return left.isNegative ? Duration.zero : left;
  }
}

/// The signed-in account's saved playlist sessions, most recently played
/// first, kept current as sessions are saved, completed or dismissed.
///
/// Only the first [resolveLimit] are described from the server, in one
/// batched request, and never by reading their queues; the rest are counted
/// for View All.
class ContinuePlaylists extends ChangeNotifier {
  ContinuePlaylists({this.resolveLimit = 20, MediaServerClient? client}) {
    final di = GetIt.instance;
    if (!di.isRegistered<PlaylistSessionPlayback>()) return;
    final active =
        client ??
        (di.isRegistered<MediaServerClient>() ? di<MediaServerClient>() : null);
    final user = active?.userId;
    if (active == null || user == null) return;
    final sessions = di<PlaylistSessionPlayback>();
    _sessions = sessions;
    _active = active;
    _server = sessions.factory.serverIdOf(active);
    _user = user;
    sessions.checkpoints.store.changes.addListener(_onChanged);
    final sync = _sync = playlistSyncOf(sessions);
    if (sync != null) {
      sync.changes.addListener(_onChanged);
      // Other devices' progress: read when shown, when the app comes back
      // and now and then while it stays in front. Nothing is pushed.
      _lifecycle = AppLifecycleListener(
        onResume: () {
          _foreground = true;
          _poll();
        },
        onHide: () => _foreground = false,
      );
      _timer = Timer.periodic(_pollEvery, (_) {
        if (_foreground) _poll();
      });
      _poll();
    }
    artworkChanges.addListener(_onArtworkImage);
    if (di.isRegistered<ConnectivityService>()) {
      _connectivity = di<ConnectivityService>()..addListener(_onConnectivity);
      _wasOffline = shouldUseOfflineCatalog();
    }
  }

  final int resolveLimit;

  /// What the one batched request asks for: the cards' details and the
  /// Carousel panel's metadata, synopsis and backdrop.
  static const _describeFields =
      'PrimaryImageAspectRatio,SeriesName,Overview,Genres,CommunityRating,'
      'CriticRating,OfficialRating,RunTimeTicks,ProductionYear,'
      'ParentIndexNumber,IndexNumber,BackdropImageTags,ParentBackdropItemId,'
      'ParentBackdropImageTags';

  PlaylistSessionPlayback? _sessions;
  PlaylistSessionSync? _sync;
  AppLifecycleListener? _lifecycle;
  Timer? _timer;
  bool _foreground = true;
  static const _pollEvery = Duration(seconds: 60);
  MediaServerClient? _active;
  late final String _server;
  late final String _user;
  ConnectivityService? _connectivity;
  bool _wasOffline = false;

  List<ContinuePlaylistEntry> _entries = const [];
  bool _loaded = false;
  bool _disposed = false;
  bool _reading = false;
  bool _again = false;

  /// Looked-up items by id; null once the server said it has no such item.
  final Map<String, AggregatedItem?> _items = {};

  /// Playlists confirmed gone, or confirmed present.
  final Map<String, bool> _gone = {};

  /// Every saved session of this account, the ones past [resolveLimit]
  /// included.
  List<ContinuePlaylistEntry> get entries => _entries;

  /// Whether the first read has finished.
  bool get loaded => _loaded;

  /// Still the account and server this was made for.
  bool get scoped {
    final sessions = _sessions;
    final active = _active;
    if (sessions == null || active == null) return false;
    final di = GetIt.instance;
    return di.isRegistered<MediaServerClient>() &&
        identical(di<MediaServerClient>(), active) &&
        sessions.factory.getClientIfExists(_server)?.userId == _user;
  }

  void _onChanged() => unawaited(refresh());

  /// Reads this account's synced sessions; does nothing while sync is off
  /// and waits out the engine's backoff while Moonbase can't be reached.
  void _poll() {
    final sync = _sync;
    if (sync == null || _disposed || !scoped) return;
    unawaited(sync.refresh(_server, _user).catchError((_) {}));
  }

  void _onConnectivity() {
    final offline = shouldUseOfflineCatalog();
    if (offline == _wasOffline) return;
    _wasOffline = offline;
    // What could be described changes with the connection.
    _items.clear();
    unawaited(refresh());
  }

  /// Reads the sessions again; [force] also forgets what the server said
  /// about their items.
  Future<void> refresh({bool force = false}) async {
    if (force) {
      _items.clear();
      _gone.clear();
    }
    if (_reading) {
      _again = true;
      return;
    }
    _reading = true;
    try {
      do {
        _again = false;
        await _read();
      } while (_again && !_disposed);
    } finally {
      _reading = false;
    }
  }

  Future<void> _read() async {
    final sessions = _sessions;
    if (sessions == null || _disposed) return;
    if (!scoped) {
      // The account this was made for is gone for good: stop following it.
      _publish(const []);
      _release();
      return;
    }
    List<PlaylistSessionListing> listed;
    try {
      listed = mergeSyncedListings(
        _sync,
        _server,
        _user,
        await sessions.checkpoints.store.summariesFor(_server, _user),
      );
    } catch (_) {
      // A passing read failure keeps what was shown.
      if (!_loaded) _publish(const []);
      return;
    }
    if (_disposed || !scoped) return;
    final offline = shouldUseOfflineCatalog();
    final head = listed.take(resolveLimit).toList();
    // Show what is stored at once; descriptions follow.
    _publish([for (final entry in listed) _entry(entry, offline)]);
    await _describe(head, offline);
    if (_disposed || !scoped) return;
    _publish([for (final entry in listed) _entry(entry, offline)]);
  }

  ContinuePlaylistEntry _entry(PlaylistSessionListing listed, bool offline) {
    final summary = listed.summary;
    return ContinuePlaylistEntry(
      key: listed.key,
      updatedAt: listed.updatedAt,
      summary: summary,
      playlist: _items[listed.key.playlist],
      current: summary == null ? null : _items[summary.currentItemId],
      sourceUnavailable: _gone[listed.key.playlist] ?? false,
      offline: offline,
      sync: _sync?.statusOf(listed.key),
      syncDevice: playlistSyncDevice(_sync, listed.key),
    );
  }

  void _publish(List<ContinuePlaylistEntry> entries) {
    if (_disposed) return;
    // Saves arrive every few seconds during playback; only a change in what
    // a card shows is worth a rebuild.
    if (_loaded && _sameEntries(_entries, entries)) return;
    _entries = entries;
    _loaded = true;
    notifyListeners();
  }

  static bool _sameEntries(
    List<ContinuePlaylistEntry> a,
    List<ContinuePlaylistEntry> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      final sx = x.summary;
      final sy = y.summary;
      if (x.key != y.key ||
          x.updatedAt != y.updatedAt ||
          !identical(x.playlist, y.playlist) ||
          !identical(x.current, y.current) ||
          x.sourceUnavailable != y.sourceUnavailable ||
          x.offline != y.offline ||
          x.sync != y.sync ||
          x.syncDevice != y.syncDevice ||
          (sx == null) != (sy == null)) {
        return false;
      }
      if (sx != null && sy != null && sx.encode() != sy.encode()) return false;
    }
    return true;
  }

  /// New server artwork gets a new image tag, which only a fresh read of
  /// the playlists brings.
  void _onArtworkImage() {
    final changed = artworkChanges.value?.itemIds;
    if (_disposed || changed == null) return;
    if (!_entries.any((entry) => changed.contains(entry.key.playlist))) return;
    unawaited(refresh(force: true));
  }

  void _release() {
    artworkChanges.removeListener(_onArtworkImage);
    _sessions?.checkpoints.store.changes.removeListener(_onChanged);
    _sync?.changes.removeListener(_onChanged);
    _lifecycle?.dispose();
    _lifecycle = null;
    _timer?.cancel();
    _timer = null;
    _connectivity?.removeListener(_onConnectivity);
    _connectivity = null;
  }

  static bool _notFound(DioException error) =>
      error.response?.statusCode == 404 || error.response?.statusCode == 410;

  /// One batched request for the playlists and saved items not yet known,
  /// then, online, one small check for each playlist the batch left out.
  Future<void> _describe(
    List<PlaylistSessionListing> head,
    bool offline,
  ) async {
    final client = _sessions?.factory.getClientIfExists(_server);
    if (client == null) return;
    final wanted = <String>{
      for (final entry in head) ...[
        entry.key.playlist,
        ?entry.summary?.currentItemId,
      ],
    }..removeWhere(_items.containsKey);
    if (wanted.isNotEmpty) {
      final ids = wanted.toList(growable: false);
      final found = <String, AggregatedItem>{};
      void add(Map raw) {
        final id = raw['Id']?.toString();
        if (id == null || !wanted.contains(id)) return;
        found[id] = AggregatedItem(
          id: id,
          serverId: _server,
          rawData: raw.cast<String, dynamic>(),
        );
      }

      var answered = false;
      try {
        final data = await client.itemsApi.getItems(
          ids: ids,
          limit: ids.length,
          // The Carousel panel's details come from this same request.
          fields: _describeFields,
        );
        for (final raw in (data['Items'] as List? ?? const []).whereType<Map>()) {
          add(raw);
        }
        answered = true;
      } on DioException catch (error) {
        if (_notFound(error) && !offline) {
          // Some servers reject a whole batch over one missing item.
          answered = true;
          for (final id in ids) {
            if (_disposed || !scoped) return;
            try {
              add(await client.itemsApi.getItem(id));
            } on DioException catch (error) {
              if (!_notFound(error)) answered = false;
            } catch (_) {
              answered = false;
            }
          }
        }
      } catch (_) {
        // Cards keep their stored details.
      }
      if (_disposed || !scoped) return;
      for (final id in ids) {
        final item = found[id];
        if (item != null) {
          _items[id] = item;
        } else if (answered && !offline) {
          // Downloads describe only what was downloaded, so an offline miss
          // says nothing about the server.
          _items[id] = null;
        }
      }
    }
    if (offline) return;
    final api = onlineClientOf(client).itemsApi;
    for (final entry in head) {
      final playlist = entry.key.playlist;
      if (_gone.containsKey(playlist) ||
          !_items.containsKey(playlist) ||
          _items[playlist] != null) {
        continue;
      }
      if (_disposed || !scoped) return;
      try {
        // Touch the playlist itself, as Resume does, before calling it gone.
        await api.getPlaylistItems(playlist, startIndex: 0, limit: 1);
        _gone[playlist] = false;
      } on DioException catch (error) {
        if (_notFound(error)) _gone[playlist] = true;
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _release();
    super.dispose();
  }
}

/// Resumes [entry] straight away, as choosing its card does. A session that
/// cannot be read opens its options, where Dismiss is what is left.
Future<void> openContinuePlaylist(
  BuildContext context,
  ContinuePlaylistEntry entry,
) {
  if (!entry.readable) return showContinuePlaylistEntryActions(context, entry);
  return resumeSavedPlaylist(context, entry.origin);
}

/// The width over height of [entry]'s artwork: its playlist's shape.
double continuePlaylistAspect(
  UserPreferences prefs,
  ContinuePlaylistEntry entry,
) => playlistArtworkFormatFor(prefs, (
  server: entry.key.server,
  user: entry.key.user,
  playlist: entry.key.playlist,
)).aspectRatio;

/// [continuePlaylistAspect] with the app's settings, or square without them.
double _continuePlaylistAspectOf(ContinuePlaylistEntry entry) =>
    GetIt.instance.isRegistered<UserPreferences>()
    ? continuePlaylistAspect(GetIt.instance<UserPreferences>(), entry)
    : 1;

/// Resume, Restart, View Playlist, Artwork Format, Change Artwork (for an
/// administrator) and Dismiss for [entry].
Future<void> showContinuePlaylistEntryActions(
  BuildContext context,
  ContinuePlaylistEntry entry,
) {
  final playlist = entry.playlist;
  final reachable = !entry.sourceUnavailable && !entry.offline;
  return showContinuePlaylistActions(
    context,
    entry.origin,
    readable: entry.readable,
    onView: entry.sourceUnavailable
        ? null
        : () => context.push(
            Destinations.item(entry.key.playlist, serverId: entry.key.server),
          ),
    onArtworkFormat: entry.sourceUnavailable
        ? null
        : () => showPlaylistArtworkFormatDialog(
            context,
            target: (
              server: entry.key.server,
              user: entry.key.user,
              playlist: entry.key.playlist,
            ),
            title: entry.name,
          ),
    // The same administrator check, dialog and server upload as the
    // playlist's own menus; nothing is stored here.
    onChangeArtwork: playlist != null && reachable && _isAdministrator()
        // The dialog announces the change; every list of sessions and the
        // Home rows read the new image from it.
        ? () => ChangeArtworkDialog.show(context, item: playlist)
        : null,
  );
}

bool _isAdministrator() =>
    GetIt.instance.isRegistered<UserRepository>() &&
    (GetIt.instance<UserRepository>().currentUser?.isAdministrator ?? false);

/// A Continue Playlists card: the playlist's square artwork, its name, the
/// saved movie or episode, where it is in the queue and how much of that
/// item is left. Built on [MediaCard] so it focuses, scales and reads like
/// every other card.
class ContinuePlaylistCard extends StatelessWidget {
  const ContinuePlaylistCard({
    super.key,
    required this.entry,
    required this.width,
    this.aspectRatio = 1,
    this.focused,
    this.focusNode,
    this.focusColor,
    this.cardFocusExpansion = true,
    this.onTap,
    this.onLongPress,
    this.onHoverStart,
  });

  final ContinuePlaylistEntry entry;
  final double width;

  /// The artwork's width over its height: square playlist art by default.
  final double aspectRatio;

  /// Set when a row drives focus itself, as Home's rows do.
  final bool? focused;
  final FocusNode? focusNode;
  final Color? focusColor;
  final bool cardFocusExpansion;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onHoverStart;

  static TextStyle? _detailStyle(BuildContext context) =>
      Theme.of(context).textTheme.bodySmall?.copyWith(color: Colors.white70);

  /// The room each line under the title takes. Measured with the font that
  /// draws it, so a font taller than the usual 1.2 line still fits.
  static double detailLineHeight(BuildContext context) {
    final style =
        _detailStyle(context) ?? const TextStyle(fontSize: 12);
    final painter = TextPainter(
      text: TextSpan(text: 'Ag', style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final measured = painter.height;
    painter.dispose();
    final usual =
        MediaQuery.textScalerOf(context).scale(style.fontSize ?? 12) *
            (style.height ?? 1.2) +
        2;
    return math.max(measured, usual).ceilToDouble();
  }

  /// The gap [MediaCard] leaves between its title and a subtitle widget.
  static const double _detailGap = 2;

  /// How tall a card of [width] lays out: its artwork, the title and two
  /// fixed lines. Exact, because every line sits in a box of this height.
  static double layoutHeight(
    BuildContext context,
    double width, {
    double aspectRatio = 1,
  }) =>
      MediaCard.layoutHeight(
        context,
        width: width,
        aspectRatio: aspectRatio,
      ) +
      _detailGap +
      2 * detailLineHeight(context);

  String? _imageUrl() {
    final playlist = entry.playlist;
    final tag = playlist?.primaryImageTag;
    if (playlist == null || tag == null) return null;
    final client = GetIt.instance<PlaylistSessionPlayback>().factory
        .getClientIfExists(entry.key.server);
    return client?.imageApi.getPrimaryImageUrl(
      playlist.id,
      maxWidth: MediaCard.decodeMaxWidthFor(aspectRatio),
      tag: tag,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final summary = entry.summary;
    final subtle = _detailStyle(context);
    final line = detailLineHeight(context);
    final details = _sessionStatus(l10n, entry) ?? l10n.unavailable;
    final synced = playlistSyncBadge(l10n, entry.sync, entry.syncDevice);
    final status = entry.sourceUnavailable
        ? (Icons.link_off, l10n.playlistUnavailable)
        : entry.offline
        ? (Icons.cloud_off, l10n.playlistSessionOffline)
        : synced == null
        ? null
        : (synced.icon, synced.label);
    final progress = entry.progress;
    return MediaCard(
      key: ValueKey('continue-playlist-${entry.key.playlist}'),
      title: entry.name,
      subtitleWidget: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final text in [
            entry.sourceUnavailable
                ? l10n.playlistUnavailable
                : entry.currentTitle ?? '',
            details,
          ])
            SizedBox(
              height: line,
              width: width,
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                softWrap: false,
                style: subtle,
              ),
            ),
        ],
      ),
      imageUrl: _imageUrl(),
      itemType: 'Playlist',
      width: width,
      aspectRatio: aspectRatio,
      // The whole artwork in the playlist's shape, never cropped.
      fitImage: true,
      playedPercentage: progress == null ? null : progress * 100,
      focusColor: focusColor,
      cardFocusExpansion: cardFocusExpansion,
      externalIsFocused: focused,
      focusNode: focusNode,
      onTap: onTap,
      onLongPress: onLongPress,
      onHoverStart: onHoverStart,
      overlayOccupiesTopLeft: status != null,
      imageOverlays: [
        if (status != null)
          Positioned(
            top: 6,
            left: 6,
            child: _Badge(icon: status.$1, label: status.$2),
          ),
        if (summary != null && (summary.shuffled || summary.repeat != 'none'))
          Positioned(
            top: 6,
            right: 6,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (summary.shuffled)
                  _Badge(icon: Icons.shuffle, label: l10n.shuffle),
                if (summary.shuffled && summary.repeat != 'none')
                  const SizedBox(width: 4),
                if (summary.repeat == 'all')
                  _Badge(icon: Icons.repeat, label: l10n.queueRepeatAll),
                if (summary.repeat == 'one')
                  _Badge(icon: Icons.repeat_one, label: l10n.queueRepeatOne),
              ],
            ),
          ),
      ],
    );
  }
}

String _timeLeft(AppLocalizations l10n, Duration left) {
  final minutes = (left.inSeconds / 60).ceil();
  final hours = minutes ~/ 60;
  if (hours == 0) return l10n.guideMinutesLeft(minutes);
  if (minutes % 60 == 0) return l10n.guideHoursLeft(hours);
  return l10n.guideHoursMinutesLeft(hours, minutes % 60);
}

/// "Session 41h 20m · 12h 5m left", then how many items have no duration
/// on a line of its own, from what the session's summary saved. Empty
/// without durations.
List<String> sessionRuntimeLines(
  AppLocalizations l10n,
  PlaylistSessionSummary? summary,
) {
  final durations = summary?.durations;
  if (durations == null) return const [];
  return [
    l10n.playlistSessionRuntime(
      formatPlaylistDuration(l10n, Duration(milliseconds: durations.totalMs)),
      formatPlaylistDuration(
        l10n,
        Duration(milliseconds: durations.remainingMs),
      ),
    ),
    if (durations.unknown > 0)
      l10n.playlistSessionUnknownDurations(durations.unknown),
  ];
}

/// "N of M · time left", or null when the session cannot be read.
String? _sessionStatus(AppLocalizations l10n, ContinuePlaylistEntry entry) {
  final summary = entry.summary;
  if (summary == null) return null;
  final remaining = entry.remaining;
  return [
    l10n.playlistSessionPosition(summary.position, summary.total),
    if (remaining != null) _timeLeft(l10n, remaining),
  ].join(' · ');
}

/// The Carousel style's details panel for a saved session, the same panel
/// Home's other Carousel rows show: the playlist's name, the saved movie or
/// episode, where the session stands, its shuffle and repeat, and the saved
/// item's details and backdrop. Built only from what the cards already hold,
/// so it asks the server for nothing.
class ContinuePlaylistPanel extends StatelessWidget {
  const ContinuePlaylistPanel({
    super.key,
    required this.entry,
    required this.desktopScale,
    required this.prefs,
  });

  final ContinuePlaylistEntry entry;
  final double desktopScale;
  final UserPreferences prefs;

  /// The saved movie or episode, with an episode's show and number.
  static String? currentLead(ContinuePlaylistEntry entry) {
    final item = entry.current;
    if (item == null || item.name.isEmpty) return null;
    final series = item.seriesName;
    if (item.type == 'Episode' && series != null && series.isNotEmpty) {
      return '$series · ${SimpleInfoRow.episodeLead(item)}';
    }
    return item.name;
  }

  String? _backdropUrl(AggregatedItem? item) {
    if (item == null || !GetIt.instance.isRegistered<PlaylistSessionPlayback>()) {
      return null;
    }
    // The session's own account's server, never whichever is active.
    final client = GetIt.instance<PlaylistSessionPlayback>().factory
        .getClientIfExists(entry.key.server);
    return client == null ? null : carouselBackdropUrl(item, client.imageApi);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final summary = entry.summary;
    final current = entry.sourceUnavailable ? null : entry.current;
    final lead = entry.sourceUnavailable
        ? l10n.playlistUnavailable
        : summary == null
        ? l10n.unavailable
        : currentLead(entry) ?? '';
    return CarouselPanel(
      item:
          current ??
          AggregatedItem(
            id: entry.key.playlist,
            serverId: entry.key.server,
            rawData: const {'Type': 'Playlist'},
          ),
      desktopScale: desktopScale,
      heading: entry.name,
      lead: lead,
      status: _sessionStatus(l10n, entry),
      statusDetails: sessionRuntimeLines(l10n, summary),
      progress: current == null ? null : entry.progress,
      backdropUrl: _backdropUrl(current),
      ratings: current == null ? null : CarouselPanel.homeRatings(current, prefs),
      showOverview: !prefs.get(UserPreferences.hideHomeMediaDescription),
      mediaBadges: [
        if (entry.offline) l10n.playlistSessionOffline,
        ?playlistSyncBadge(l10n, entry.sync, entry.syncDevice)?.label,
        if (summary != null && summary.shuffled) l10n.shuffle,
        if (summary?.repeat == 'all') l10n.queueRepeatAll,
        if (summary?.repeat == 'one') l10n.queueRepeatOne,
      ],
    );
  }
}

/// A small icon over the artwork, named for screen readers.
class _Badge extends StatelessWidget {
  const _Badge({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
    label: label,
    child: Tooltip(
      message: label,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: Icon(icon, size: 14, color: Colors.white),
        ),
      ),
    ),
  );
}

/// Continue Playlists above the playlist library's grid. Takes no room while
/// there is nothing to continue.
class ContinuePlaylistsSection extends StatefulWidget {
  const ContinuePlaylistsSection({
    super.key,
    required this.focusNode,
    required this.onUp,
    required this.onDown,
    this.horizontalPadding = 16,
    this.focusColor,
    this.cardWidth = 150,
  });

  /// Focuses the row, for Up from the grid's top row.
  final FocusNode focusNode;
  final VoidCallback onUp;
  final VoidCallback onDown;
  final double horizontalPadding;
  final Color? focusColor;
  final double cardWidth;

  /// Cards shown before See All takes over.
  static const shown = 20;

  @override
  State<ContinuePlaylistsSection> createState() =>
      ContinuePlaylistsSectionState();
}

class ContinuePlaylistsSectionState extends State<ContinuePlaylistsSection> {
  late final ContinuePlaylists _sessions = ContinuePlaylists(
    resolveLimit: ContinuePlaylistsSection.shown,
  )..addListener(_changed);

  /// Whether there are cards to move focus to.
  bool get hasEntries => _sessions.entries.isNotEmpty;

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    playlistArtworkRevision.addListener(_changed);
    unawaited(_sessions.refresh());
  }

  @override
  void dispose() {
    playlistArtworkRevision.removeListener(_changed);
    _sessions
      ..removeListener(_changed)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final all = _sessions.entries;
    if (all.isEmpty) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context);
    final entries = all.take(ContinuePlaylistsSection.shown).toList();
    // [width] is the square card; a portrait one keeps its height.
    final width = widget.cardWidth;
    final aspects = [for (final entry in entries) _continuePlaylistAspectOf(entry)];
    final mixed = aspects.any((aspect) => aspect != 1);
    final expansion = MediaCard.focusHeadroom(width, expansion: true);
    // The row's padding comes out of its height.
    final height =
        ContinuePlaylistCard.layoutHeight(context, width) + expansion + 8;
    final pad = widget.horizontalPadding;
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: EdgeInsets.symmetric(horizontal: pad),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.continuePlaylists,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      color: Colors.white,
                    ),
                  ),
                ),
                if (all.length > entries.length)
                  TextButton(
                    onPressed: () => showSavedPlaylistPlayback(context),
                    child: Text(l10n.seeAll),
                  ),
              ],
            ),
          ),
          LockedFocusRow<ContinuePlaylistEntry>(
            items: entries,
            hubKey: 'continue-playlists-library',
            focusNode: widget.focusNode,
            itemKey: (entry, _) => entry.key.playlist,
            height: height,
            itemExtent: width,
            itemExtentOf: mixed ? (index) => width * aspects[index] : null,
            itemSpacing: MediaCard.focusGap(width),
            padding: EdgeInsets.fromLTRB(pad, 4 + expansion, pad, 4),
            clipBehavior: Clip.none,
            onTap: (_, entry) => unawaited(openContinuePlaylist(context, entry)),
            onLongPress: (_, entry) =>
                unawaited(showContinuePlaylistEntryActions(context, entry)),
            onVerticalNavigation: (isUp) {
              isUp ? widget.onUp() : widget.onDown();
              return true;
            },
            itemBuilder: (context, entry, index, focused) => Align(
              alignment: Alignment.bottomCenter,
              child: ContinuePlaylistCard(
                entry: entry,
                width: width * aspects[index],
                aspectRatio: aspects[index],
                focused: focused,
                focusColor: widget.focusColor,
                onTap: () => unawaited(openContinuePlaylist(context, entry)),
                onLongPress: () =>
                    unawaited(showContinuePlaylistEntryActions(context, entry)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
