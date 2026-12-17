import '../data/models/aggregated_item.dart';
import '../l10n/app_localizations.dart';

/// [value] as a playlist's long durations read: minutes, rounded up, under
/// a day; days and hours, to the nearest hour, from a day on.
String formatPlaylistDuration(AppLocalizations l10n, Duration value) {
  final minutes = value.isNegative ? 0 : (value.inSeconds / 60).ceil();
  if (minutes >= 24 * 60) {
    final totalHours = (minutes / 60).round();
    final days = totalHours ~/ 24;
    final hours = totalHours % 24;
    return hours == 0
        ? l10n.playlistDurationDays(days)
        : l10n.playlistDurationDaysHours(days, hours);
  }
  final hours = minutes ~/ 60;
  if (hours > 0) {
    return minutes % 60 == 0
        ? l10n.playlistDurationHours(hours)
        : l10n.playlistDurationHoursMinutes(hours, minutes % 60);
  }
  return l10n.playlistDurationMinutes(minutes);
}

/// A server playlist's combined runtime as its detail page shows it.
///
/// [total] covers the entries with a runtime, every occurrence of a duplicate
/// counted; [unknown] is how many entries have none, or null when only the
/// server's own total is known and it cannot say. Null [total] when nothing
/// is known.
typedef PlaylistRuntime = ({Duration? total, int? unknown});

/// The runtime of [playlist] from the [entries] its page loaded, when they
/// are provably the whole playlist: loaded online, unfiltered, and as many
/// as the same response reported in [reportedCount]. Otherwise the server's own aggregate, Plex's
/// playlist duration or Jellyfin/Emby's cumulative runtime, when it gave
/// one. Null when neither is known.
///
/// The loaded list wins when complete: it follows the playlist's latest
/// contents after an edit on the page and can count unknown runtimes, which
/// a server total, adding them as nothing, cannot.
PlaylistRuntime? playlistRuntimeOf({
  required AggregatedItem playlist,
  required List<AggregatedItem> entries,
  required int? reportedCount,
  required bool offline,
}) {
  final complete =
      !offline &&
      entries.isNotEmpty &&
      reportedCount != null &&
      entries.length == reportedCount;
  if (complete) {
    var micros = 0;
    var unknown = 0;
    for (final entry in entries) {
      final ticks = entry.runTimeTicks;
      if (ticks == null || ticks <= 0) {
        unknown++;
      } else {
        micros += ticks ~/ 10;
      }
    }
    return (
      total: unknown == entries.length ? null : Duration(microseconds: micros),
      unknown: unknown,
    );
  }
  final ticks =
      _ticks(playlist.rawData['CumulativeRunTimeTicks']) ??
      _ticks(playlist.rawData['RunTimeTicks']);
  if (ticks == null) return null;
  return (total: Duration(microseconds: ticks ~/ 10), unknown: null);
}

int? _ticks(Object? value) => value is num && value > 0 ? value.toInt() : null;

/// What a playlist's detail page adds beside its item count: the combined
/// runtime and, when some entries have none, how many.
List<String> playlistRuntimeParts(
  AppLocalizations l10n,
  PlaylistRuntime? runtime,
) {
  if (runtime == null) return const [];
  final total = runtime.total;
  final unknown = runtime.unknown ?? 0;
  return [
    if (total != null) formatPlaylistDuration(l10n, total),
    if (unknown > 0) l10n.playlistSessionUnknownDurations(unknown),
  ];
}
