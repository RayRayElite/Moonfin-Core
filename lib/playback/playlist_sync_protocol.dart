import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'playlist_session_model.dart';

/// Wire format of Moonbase's playlist sessions v1 (see the Plugin
/// repository's shared/PlaylistSessions/v1/README.md). Everything read from
/// the server is validated here before the app uses it.
const playlistSyncVersion = 1;

/// What a Moonbase said it syncs, from Ping's `playlistSessionsV1`.
class PlaylistSyncLimits {
  const PlaylistSyncLimits({
    required this.maxOccurrences,
    required this.maxStructureBytes,
    required this.maxCursorBytes,
    required this.maxSessions,
    required this.maxPageSize,
    required this.activeWindowMs,
  });

  final int maxOccurrences;
  final int maxStructureBytes;
  final int maxCursorBytes;
  final int maxSessions;
  final int maxPageSize;
  final int activeWindowMs;

  /// Null unless [ping] offers version 1 with sane limits.
  static PlaylistSyncLimits? fromPing(Object? ping) {
    if (ping is! Map) return null;
    final cap = ping['playlistSessionsV1'];
    if (cap is! Map || cap['version'] != playlistSyncVersion) return null;
    final l = cap['limits'];
    if (l is! Map) return null;
    int? n(String k, int lo, int hi) {
      final v = l[k];
      return v is int && v >= lo && v <= hi ? v : null;
    }

    final occ = n('maxOccurrences', 1, PlaylistSession.maxOccurrences);
    final sb = n('maxStructureBytes', 1024, PlaylistSession.maxBytes);
    final cb = n('maxCursorBytes', 512, 1 << 20);
    final ses = n('maxSessions', 1, 1 << 20);
    final page = n('maxPageSize', 1, 1000);
    final win = n('activeWindowMs', 1000, 3600000);
    if ([occ, sb, cb, ses, page, win].contains(null)) return null;
    return PlaylistSyncLimits(
      maxOccurrences: occ!,
      maxStructureBytes: sb!,
      maxCursorBytes: cb!,
      maxSessions: ses!,
      maxPageSize: page!,
      activeWindowMs: win!,
    );
  }
}

/// A session's queue as Moonbase stores it.
Map<String, Object?> playlistSyncStructure(PlaylistSession s) => {
  'schema': 1,
  'name': s.playlistName,
  'itemIds': s.itemIds,
  'activeOrder': s.activeOrder,
  'originalOrder': s.originalOrder,
  'shuffled': s.shuffled,
};

/// Local fingerprint of a session's queue, to tell when a checkpoint has to
/// carry it. Not the server's digest.
String playlistSyncQueueHash(PlaylistSession s) =>
    sha256.convert(utf8.encode(jsonEncode(playlistSyncStructure(s)))).toString();

/// A session's cursor: what ordinary checkpoints carry.
Map<String, Object?> playlistSyncCursor(
  PlaylistSession s, {
  required bool playing,
}) => {
  'occurrence': s.currentOccurrence,
  'positionMs': s.positionMs,
  'repeat': s.repeat,
  'playing': playing,
  if (s.durations case final d?)
    'durations': {
      'totalMs': d.totalMs,
      'remainingMs': d.remainingMs,
      'unknown': d.unknown,
    },
};

/// One session as Moonbase reports it, never its queue.
class PlaylistSyncView {
  const PlaylistSyncView({
    required this.playlistId,
    required this.state,
    required this.epoch,
    required this.revision,
    required this.fence,
    required this.ownerId,
    required this.ownerName,
    required this.active,
    required this.structure,
    required this.name,
    required this.occurrences,
    required this.shuffled,
    required this.position,
    required this.currentItemId,
    required this.occurrence,
    required this.positionMs,
    required this.repeat,
    required this.durations,
    required this.updatedAt,
  });

  final String playlistId;
  final String state;
  final int epoch;
  final int revision;
  final int fence;
  final String ownerId;
  final String ownerName;
  final bool active;
  final String? structure;
  final String? name;
  final int occurrences;
  final bool shuffled;
  final int position;
  final String? currentItemId;
  final int occurrence;
  final int positionMs;
  final String repeat;
  final PlaylistSessionDurations? durations;
  final DateTime updatedAt;

  bool get isActive => state == 'active';

  /// The card this session shows. Null for an ended one.
  PlaylistSessionSummary? get summary {
    final item = currentItemId;
    if (!isActive || item == null || occurrences <= 0) return null;
    return PlaylistSessionSummary(
      playlistName: name,
      currentItemId: item,
      position: position,
      total: occurrences,
      positionMs: positionMs,
      shuffled: shuffled,
      repeat: repeat,
      durations: durations,
    );
  }

  Map<String, Object?> toJson() => {
    'playlistId': playlistId,
    'state': state,
    'epoch': epoch,
    'revision': revision,
    'fence': fence,
    'owner': {'id': ownerId, 'name': ownerName},
    'active': active,
    'structure': structure,
    'name': name,
    'occurrences': occurrences,
    'shuffled': shuffled,
    'position': position,
    'currentItemId': currentItemId,
    if (isActive)
      'cursor': {
        'occurrence': occurrence,
        'positionMs': positionMs,
        'repeat': repeat,
        'playing': false,
        if (durations case final d?)
          'durations': {
            'totalMs': d.totalMs,
            'remainingMs': d.remainingMs,
            'unknown': d.unknown,
          },
      },
    'updatedAt': updatedAt.millisecondsSinceEpoch,
  };

  /// Null for anything that isn't a well-formed view.
  static PlaylistSyncView? parse(Object? json) {
    if (json is! Map) return null;
    try {
      final id = json['playlistId'] as String;
      final state = json['state'] as String;
      if (!PlaylistSession.validId(id) ||
          !const {'active', 'dismissed', 'completed'}.contains(state)) {
        return null;
      }
      final owner = (json['owner'] as Map?) ?? const {};
      final cursor = json['cursor'] as Map?;
      final active = state == 'active';
      final occurrences = (json['occurrences'] as int?) ?? 0;
      final position = (json['position'] as int?) ?? 0;
      final occurrence = (cursor?['occurrence'] as int?) ?? 0;
      final positionMs = (cursor?['positionMs'] as int?) ?? 0;
      final repeat = (cursor?['repeat'] as String?) ?? 'none';
      final item = json['currentItemId'] as String?;
      final revision = json['revision'] as int;
      final fence = json['fence'] as int;
      final epoch = json['epoch'] as int;
      if (revision <= 0 || fence < 0 || epoch < 0) return null;
      if (active &&
          (cursor == null ||
              item == null ||
              !PlaylistSession.validId(item) ||
              occurrences <= 0 ||
              occurrences > PlaylistSession.maxOccurrences ||
              position < 1 ||
              position > occurrences ||
              occurrence < 0 ||
              occurrence >= occurrences ||
              positionMs < 0 ||
              !const {'none', 'one', 'all'}.contains(repeat))) {
        return null;
      }
      PlaylistSessionDurations? durations;
      final d = cursor?['durations'];
      if (d is Map &&
          d['totalMs'] is int &&
          d['remainingMs'] is int &&
          d['unknown'] is int) {
        final t = d['totalMs'] as int, r = d['remainingMs'] as int;
        if (t > 0 && r >= 0 && r <= t && (d['unknown'] as int) >= 0) {
          durations = (totalMs: t, remainingMs: r, unknown: d['unknown'] as int);
        }
      }
      final name = json['name'] as String?;
      // Past what a DateTime can hold: a damaged head, skipped like any other.
      final updatedAt = (json['updatedAt'] as int?) ?? 0;
      if (updatedAt.abs() > _maxDateMs) return null;
      return PlaylistSyncView(
        playlistId: id,
        state: state,
        epoch: epoch,
        revision: revision,
        fence: fence,
        ownerId: (owner['id'] as String?) ?? '',
        ownerName: _bounded((owner['name'] as String?) ?? '', 128),
        active: json['active'] == true && active,
        structure: json['structure'] as String?,
        name: name == null ? null : _bounded(name, 4096),
        occurrences: occurrences,
        shuffled: json['shuffled'] == true,
        position: position,
        currentItemId: item,
        occurrence: occurrence,
        positionMs: positionMs,
        repeat: repeat,
        durations: durations,
        updatedAt: DateTime.fromMillisecondsSinceEpoch(updatedAt),
      );
    } on TypeError {
      return null;
    }
  }
}

const _maxDateMs = 8640000000000000;

String _bounded(String s, int max) => s.length <= max ? s : s.substring(0, max);

/// The session to resume from a stored queue and its head. Throws a
/// [FormatException] when they don't make one valid session, or the queue
/// isn't the one the head names.
PlaylistSession playlistSyncSession({
  required String serverId,
  required String userId,
  required PlaylistSyncView view,
  required List<int> structureBytes,
}) {
  if (!view.isActive) throw const FormatException('Session has ended');
  if (view.structure != null &&
      sha256.convert(structureBytes).toString() != view.structure) {
    throw const FormatException('Queue does not match its digest');
  }
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(structureBytes));
  } on FormatException {
    rethrow;
  }
  if (json is! Map || json['schema'] != 1) {
    throw const FormatException('Unsupported queue');
  }
  try {
    final session = PlaylistSession(
      serverId: serverId,
      userId: userId,
      playlistId: view.playlistId,
      playlistName: json['name'] as String?,
      itemIds: (json['itemIds'] as List).cast<String>(),
      activeOrder: (json['activeOrder'] as List).cast<int>(),
      originalOrder: (json['originalOrder'] as List).cast<int>(),
      currentOccurrence: view.occurrence,
      positionMs: view.positionMs,
      shuffled: json['shuffled'] as bool,
      repeat: view.repeat,
    );
    // The head's derived place and size must agree with the queue it names.
    if (session.itemIds.length != view.occurrences ||
        session.itemIds[session.currentOccurrence] != view.currentItemId ||
        session.activeOrder.indexOf(session.currentOccurrence) + 1 !=
            view.position) {
      throw const FormatException('Head does not match its queue');
    }
    return session;
  } on TypeError {
    throw const FormatException('Invalid queue');
  }
}
