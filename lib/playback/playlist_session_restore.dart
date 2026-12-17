import 'package:playback_core/playback_core.dart';

import '../data/models/aggregated_item.dart';
import 'playlist_session_model.dart';

/// A launch plan; unavailable occurrences never rewrite the full checkpoint.
class PlaylistSessionRestore {
  const PlaylistSessionRestore(
    this.saved,
    this.items,
    this.savedOccurrences,
    this.order,
    this.position,
  );

  /// The checkpoint this plan was prepared from.
  final PlaylistSession saved;
  final List<AggregatedItem> items;

  /// For each index of [items], the occurrence in [saved] it restores.
  final List<int> savedOccurrences;
  final PlaylistPlaybackOrder order;
  final Duration position;

  int get missing => saved.itemIds.length - items.length;

  static PlaylistSessionRestore? prepare(
    PlaylistSession saved,
    Map<String, AggregatedItem> available, {
    required bool restart,
  }) {
    final items = <AggregatedItem>[];
    final savedOccurrences = <int>[];
    final remap = <int, int>{};
    for (var i = 0; i < saved.itemIds.length; i++) {
      final item = available[saved.itemIds[i]];
      if (item == null) continue;
      remap[i] = items.length;
      items.add(item);
      savedOccurrences.add(i);
    }
    final from = restart
        ? 0
        : saved.activeOrder.indexOf(saved.currentOccurrence);
    // Never jump backwards on Resume (even if repeat was enabled). The
    // user can explicitly Restart if only earlier occurrences remain.
    final selected = saved.activeOrder
        .skip(from)
        .where(remap.containsKey)
        .firstOrNull;
    if (selected == null) return null;
    List<int> translate(List<int> order) => [
      for (final occurrence in order) ?remap[occurrence],
    ];
    return PlaylistSessionRestore(
      saved,
      List.unmodifiable(items),
      List.unmodifiable(savedOccurrences),
      PlaylistPlaybackOrder(
        active: translate(saved.activeOrder),
        original: translate(saved.originalOrder),
        occurrence: remap[selected]!,
        shuffled: saved.shuffled,
        repeat: switch (saved.repeat) {
          'one' => RepeatMode.repeatOne,
          'all' => RepeatMode.repeatAll,
          _ => RepeatMode.none,
        },
      ),
      restart || selected != saved.currentOccurrence
          ? Duration.zero
          : Duration(milliseconds: saved.positionMs),
    );
  }
}

/// Keeps occurrences that were unavailable at restore in every later capture.
///
/// Only those occurrences are reinserted, keyed by their saved occurrence, so
/// duplicates stay distinct and explicit live edits (moves, removals) of the
/// restored occurrences remain authoritative.
class PlaylistSessionGaps {
  PlaylistSessionGaps._(this.saved, this._savedOf, this._unavailable);

  final PlaylistSession saved;
  final Map<Object, int> _savedOf;
  final Set<int> _unavailable;

  bool get isEmpty => _unavailable.isEmpty;

  /// Binds the live occurrences that [plan] installed. Returns null when the
  /// live queue no longer matches the plan, so the caller must not persist.
  static PlaylistSessionGaps? bind(
    PlaylistSessionRestore plan,
    PlaylistLiveQueue live, {
    required String Function(dynamic) itemId,
  }) {
    final source = live.source;
    if (source is! PlaylistQueueOrigin ||
        source.serverId != plan.saved.serverId ||
        source.userId != plan.saved.userId ||
        source.playlistId != plan.saved.playlistId ||
        live.original.length != plan.items.length ||
        live.active.length != plan.items.length) {
      return null;
    }
    final savedOf = Map<Object, int>.identity();
    for (var k = 0; k < live.original.length; k++) {
      final restored = plan.order.original[k];
      final entry = live.original[k];
      if (itemId(entry.item) != plan.items[restored].id) return null;
      savedOf[entry.identity] = plan.savedOccurrences[restored];
    }
    final present = plan.savedOccurrences.toSet();
    return PlaylistSessionGaps._(plan.saved, savedOf, {
      for (var i = 0; i < plan.saved.itemIds.length; i++)
        if (!present.contains(i)) i,
    });
  }

  /// A capture of [live] with every unavailable occurrence placed directly
  /// after its nearest saved predecessor still in the live order (at the front
  /// when none survives), in saved order. On [completed], the cursor moves to
  /// the next unavailable occurrence instead of ending the session.
  PlaylistSession merge(
    PlaylistLiveQueue live, {
    required int positionMs,
    required String Function(dynamic) itemId,
    bool completed = false,
  }) {
    final source = live.source;
    if (source is! PlaylistQueueOrigin ||
        source.serverId != saved.serverId ||
        source.userId != saved.userId ||
        source.playlistId != saved.playlistId ||
        live.current == null) {
      throw const FormatException('Playlist session scope changed');
    }
    // Tokens: a live occurrence identity, or an unavailable saved occurrence.
    List<Object> mergeOrder(
      List<({Object identity, dynamic item})> liveOrder,
      List<int> savedOrder,
    ) {
      final present = <int>{
        for (final entry in liveOrder) ?_savedOf[entry.identity],
      };
      final after = <int?, List<int>>{};
      int? anchor;
      for (final occurrence in savedOrder) {
        if (_unavailable.contains(occurrence)) {
          (after[anchor] ??= []).add(occurrence);
        } else if (present.contains(occurrence)) {
          anchor = occurrence;
        }
      }
      // A live occurrence added after restore has no saved place, so no run
      // is anchored to it.
      List<_Gap> runAfter(int? occurrence) => [
        for (final missing in after[occurrence] ?? const <int>[]) _Gap(missing),
      ];
      List<_Gap> runAfterLive(Object identity) {
        final saved = _savedOf[identity];
        return saved == null ? const [] : runAfter(saved);
      }

      return [
        ...runAfter(null),
        for (final entry in liveOrder) ...[
          entry.identity,
          ...runAfterLive(entry.identity),
        ],
      ];
    }

    final original = mergeOrder(live.original, saved.originalOrder);
    final active = mergeOrder(live.active, saved.activeOrder);
    final index = Map<Object, int>.identity();
    final gapIndex = <int, int>{};
    final itemIds = <String>[];
    final liveItems = Map<Object, dynamic>.identity()
      ..addEntries(live.original.map((e) => MapEntry(e.identity, e.item)));
    for (final token in original) {
      if (token is _Gap) {
        gapIndex[token.occurrence] = itemIds.length;
        itemIds.add(saved.itemIds[token.occurrence]);
      } else {
        if (!liveItems.containsKey(token)) {
          throw const FormatException('Queue orders differ');
        }
        index[token] = itemIds.length;
        itemIds.add(itemId(liveItems[token]));
      }
    }
    int occurrenceOf(Object token) {
      final id = token is _Gap ? gapIndex[token.occurrence] : index[token];
      if (id == null) throw const FormatException('Queue orders differ');
      return id;
    }

    final activeOrder = active.map(occurrenceOf).toList();
    var current = occurrenceOf(live.current!);
    var position = positionMs < 0 ? 0 : positionMs;
    if (completed && _unavailable.isNotEmpty) {
      final at = active.indexWhere((token) => identical(token, live.current));
      final next =
          active.skip(at + 1).whereType<_Gap>().firstOrNull ??
          active.whereType<_Gap>().first;
      current = occurrenceOf(next);
      position = 0;
    }
    return PlaylistSession(
      serverId: source.serverId,
      userId: source.userId,
      playlistId: source.playlistId,
      playlistName: source.name,
      itemIds: itemIds,
      activeOrder: activeOrder,
      originalOrder: List.generate(itemIds.length, (i) => i),
      currentOccurrence: current,
      positionMs: position,
      shuffled: live.shuffled,
      repeat: switch (live.repeat) {
        RepeatMode.none => 'none',
        RepeatMode.repeatOne => 'one',
        RepeatMode.repeatAll => 'all',
      },
    );
  }
}

class _Gap {
  const _Gap(this.occurrence);
  final int occurrence;
}
