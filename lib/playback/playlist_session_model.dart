import 'dart:convert';
import 'dart:typed_data';

import 'package:playback_core/playback_core.dart';

typedef PlaylistSessionKey = ({String server, String user, String playlist});

/// How long a saved session runs, from the runtimes its queue held when it
/// was saved. [totalMs] covers every occurrence once, duplicates included;
/// [remainingMs] is the rest of the current occurrence and everything after
/// it in the active order, one pass with no repeats. [unknown] counts the
/// occurrences with no runtime, missing media included, which neither sum
/// covers.
typedef PlaylistSessionDurations = ({
  int totalMs,
  int remainingMs,
  int unknown,
});

/// The shape of [QueueService.sessionSnapshot].
typedef PlaylistLiveQueue = ({
  List<({Object identity, dynamic item})> active,
  List<({Object identity, dynamic item})> original,
  Object? current,
  QueueSource? source,
  RepeatMode repeat,
  bool shuffled,
});

class _BoundedBytes implements Sink<List<int>> {
  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (data.length > PlaylistSession.maxBytes - bytes.length) {
      throw const FormatException('Playlist session exceeds storage limit');
    }
    bytes.add(data);
  }

  @override
  void close() {}
}

/// A playlist checkpoint. Occurrence IDs are local to this snapshot: each is
/// an index into [itemIds], not a media ID or an in-memory queue identity.
class PlaylistSession {
  PlaylistSession({
    required this.serverId,
    required this.userId,
    required this.playlistId,
    required List<String> itemIds,
    required List<int> activeOrder,
    required List<int> originalOrder,
    required this.currentOccurrence,
    required this.positionMs,
    required this.shuffled,
    required this.repeat,
    this.playlistName,
    this.durations,
  }) : itemIds = _boundedCopy(itemIds),
       activeOrder = _boundedCopy(activeOrder),
       originalOrder = _boundedCopy(originalOrder) {
    if (!validId(serverId) ||
        !validId(userId) ||
        !validId(playlistId) ||
        this.itemIds.isEmpty ||
        this.itemIds.length > maxOccurrences ||
        this.itemIds.any((item) => !validId(item)) ||
        (playlistName?.length ?? 0) > 4096 ||
        positionMs < 0 ||
        !const {'none', 'one', 'all'}.contains(repeat) ||
        !_isPermutation(this.activeOrder, this.itemIds.length) ||
        !_isPermutation(this.originalOrder, this.itemIds.length) ||
        currentOccurrence < 0 ||
        currentOccurrence >= this.itemIds.length) {
      throw const FormatException('Invalid playlist session');
    }
  }

  static const maxOccurrences = 100000;
  static const maxBytes = 8 * 1024 * 1024;
  static const schemaVersion = 1;
  final String serverId;
  final String userId;
  final String playlistId;
  final String? playlistName;
  final List<String> itemIds;
  final List<int> activeOrder;
  final List<int> originalOrder;
  final int currentOccurrence;
  final int positionMs;
  final bool shuffled;
  final String repeat;

  /// Kept only in the summary beside the checkpoint, never in its payload.
  final PlaylistSessionDurations? durations;

  PlaylistSession._withDurations(PlaylistSession from, this.durations)
    : serverId = from.serverId,
      userId = from.userId,
      playlistId = from.playlistId,
      playlistName = from.playlistName,
      itemIds = from.itemIds,
      activeOrder = from.activeOrder,
      originalOrder = from.originalOrder,
      currentOccurrence = from.currentOccurrence,
      positionMs = from.positionMs,
      shuffled = from.shuffled,
      repeat = from.repeat;

  /// This session with its [durations] measured by [runtimeMs], which gives
  /// an item's runtime or null when it has none. Null durations when no
  /// occurrence has a runtime. One pass over the order, the same as a
  /// capture's own.
  PlaylistSession measured(int? Function(String itemId) runtimeMs) {
    var total = 0;
    var remaining = 0;
    var unknown = 0;
    var known = 0;
    final at = activeOrder.indexOf(currentOccurrence);
    for (var index = 0; index < activeOrder.length; index++) {
      final ms = runtimeMs(itemIds[activeOrder[index]]);
      if (ms == null || ms <= 0) {
        unknown++;
        continue;
      }
      known++;
      total += ms;
      if (index == at) {
        remaining += ms > positionMs ? ms - positionMs : 0;
      } else if (index > at) {
        remaining += ms;
      }
    }
    return PlaylistSession._withDurations(
      this,
      known == 0
          ? null
          : (totalMs: total, remainingMs: remaining, unknown: unknown),
    );
  }

  PlaylistSessionKey get key =>
      (server: serverId, user: userId, playlist: playlistId);

  static bool validId(String value) =>
      value.length <= 1024 && value.trim().isNotEmpty;

  static List<T> _boundedCopy<T>(List<T> values) {
    if (values.length > maxOccurrences) {
      throw const FormatException('Playlist session exceeds occurrence limit');
    }
    return List.unmodifiable(values);
  }

  /// Maps runtime-only occurrence tokens to snapshot-local IDs in one capture.
  static PlaylistSession capture(
    PlaylistLiveQueue live, {
    required int positionMs,
    required String Function(dynamic) itemId,
  }) {
    final source = live.source;
    if (source is! PlaylistQueueOrigin || live.current == null) {
      throw const FormatException(
        'A scoped playlist and current occurrence are required',
      );
    }
    if (live.original.length > maxOccurrences ||
        live.active.length != live.original.length) {
      throw const FormatException('Invalid playlist order lengths');
    }
    final identities = Map<Object, int>.identity();
    for (var index = 0; index < live.original.length; index++) {
      if (identities.containsKey(live.original[index].identity)) {
        throw const FormatException('Duplicate occurrence identity');
      }
      identities[live.original[index].identity] = index;
    }
    final active = live.active.map((entry) {
      final id = identities[entry.identity];
      if (id == null) throw const FormatException('Queue orders differ');
      return id;
    }).toList();
    final current = identities[live.current];
    if (current == null) {
      throw const FormatException('Current occurrence is missing');
    }
    return PlaylistSession(
      serverId: source.serverId,
      userId: source.userId,
      playlistId: source.playlistId,
      playlistName: source.name,
      itemIds: live.original.map((entry) => itemId(entry.item)).toList(),
      activeOrder: active,
      originalOrder: List.generate(live.original.length, (index) => index),
      currentOccurrence: current,
      positionMs: positionMs,
      shuffled: live.shuffled,
      repeat: switch (live.repeat) {
        RepeatMode.none => 'none',
        RepeatMode.repeatOne => 'one',
        RepeatMode.repeatAll => 'all',
      },
    );
  }

  static bool _isPermutation(List<int> values, int length) =>
      values.length == length &&
      values.every((n) => n >= 0 && n < length) &&
      values.toSet().length == length;

  String encode() {
    final output = _BoundedBytes();
    final encoder = const JsonEncoder()
        .fuse(utf8.encoder)
        .startChunkedConversion(output);
    encoder.add({
      'version': schemaVersion,
      'serverId': serverId,
      'userId': userId,
      'playlistId': playlistId,
      'playlistName': playlistName,
      'itemIds': itemIds,
      'activeOrder': activeOrder,
      'originalOrder': originalOrder,
      'currentOccurrence': currentOccurrence,
      'positionMs': positionMs,
      'shuffled': shuffled,
      'repeat': repeat,
    });
    encoder.close();
    return utf8.decode(output.bytes.takeBytes());
  }

  static PlaylistSession decode(String raw) {
    if (raw.length > maxBytes || utf8.encode(raw).length > maxBytes) {
      throw const FormatException('Playlist session exceeds storage limit');
    }
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      if (map['version'] is! int || map['version'] != schemaVersion) {
        throw const FormatException('Unsupported playlist session version');
      }
      return PlaylistSession(
        serverId: map['serverId'] as String,
        userId: map['userId'] as String,
        playlistId: map['playlistId'] as String,
        playlistName: map['playlistName'] as String?,
        itemIds: (map['itemIds'] as List).cast<String>(),
        activeOrder: (map['activeOrder'] as List).cast<int>(),
        originalOrder: (map['originalOrder'] as List).cast<int>(),
        currentOccurrence: map['currentOccurrence'] as int,
        positionMs: map['positionMs'] as int,
        shuffled: map['shuffled'] as bool,
        repeat: map['repeat'] as String,
      );
    } on FormatException {
      rethrow;
    } on TypeError {
      throw const FormatException('Invalid playlist session data');
    }
  }
}

/// What a Continue Playlists card shows of a saved session, stored beside its
/// checkpoint so listing sessions never decodes a whole queue.
class PlaylistSessionSummary {
  const PlaylistSessionSummary({
    required this.playlistName,
    required this.currentItemId,
    required this.position,
    required this.total,
    required this.positionMs,
    required this.shuffled,
    required this.repeat,
    this.durations,
  });

  /// [position] counts from one through the saved active order, so it says
  /// where the session is, not how much of it has been watched.
  factory PlaylistSessionSummary.of(PlaylistSession session) =>
      PlaylistSessionSummary(
        playlistName: session.playlistName,
        currentItemId: session.itemIds[session.currentOccurrence],
        position: session.activeOrder.indexOf(session.currentOccurrence) + 1,
        total: session.itemIds.length,
        positionMs: session.positionMs,
        shuffled: session.shuffled,
        repeat: session.repeat,
        durations: session.durations,
      );

  final String? playlistName;
  final String currentItemId;
  final int position;
  final int total;
  final int positionMs;
  final bool shuffled;
  final String repeat;

  /// Null for a summary saved before durations were kept, or for a queue
  /// with no runtimes.
  final PlaylistSessionDurations? durations;

  String encode() => jsonEncode({
    'name': playlistName,
    'item': currentItemId,
    'position': position,
    'total': total,
    'positionMs': positionMs,
    'shuffled': shuffled,
    'repeat': repeat,
    if (durations case final d?) ...{
      'totalMs': d.totalMs,
      'remainingMs': d.remainingMs,
      'unknown': d.unknown,
    },
  });

  static PlaylistSessionDurations? _durations(Map<String, dynamic> map) {
    final total = map['totalMs'];
    final remaining = map['remainingMs'];
    final unknown = map['unknown'];
    if (total is! int || remaining is! int || unknown is! int) return null;
    if (total <= 0 || remaining < 0 || remaining > total || unknown < 0) {
      return null;
    }
    return (totalMs: total, remainingMs: remaining, unknown: unknown);
  }

  /// Null for anything this version did not write, so the caller can read
  /// the checkpoint itself instead.
  static PlaylistSessionSummary? decode(String? raw) {
    if (raw == null) return null;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final summary = PlaylistSessionSummary(
        playlistName: map['name'] as String?,
        currentItemId: map['item'] as String,
        position: map['position'] as int,
        total: map['total'] as int,
        positionMs: map['positionMs'] as int,
        shuffled: map['shuffled'] as bool,
        repeat: map['repeat'] as String,
        // A malformed duration loses only the duration, not the session.
        durations: _durations(map),
      );
      final valid =
          PlaylistSession.validId(summary.currentItemId) &&
          summary.total > 0 &&
          summary.position >= 1 &&
          summary.position <= summary.total &&
          summary.positionMs >= 0 &&
          const {'none', 'one', 'all'}.contains(summary.repeat);
      return valid ? summary : null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }
}
