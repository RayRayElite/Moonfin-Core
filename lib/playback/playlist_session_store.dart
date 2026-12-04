import 'package:flutter/foundation.dart';
import 'package:drift/drift.dart';

import 'playlist_session_model.dart';

class _Superseded implements Exception {
  const _Superseded();
}

class _CommitFence extends QueryInterceptor {
  _CommitFence(this.isCurrent);
  final bool Function() isCurrent;

  @override
  Future<void> commitTransaction(TransactionExecutor inner) {
    if (!isCurrent()) throw const _Superseded();
    // Once dispatched, a commit can succeed even if ownership changes before
    // acknowledgement. The coordinator orders later writes and deletes after it.
    return inner.send();
  }
}

/// A lease belongs to one storage key and one durable generation.
class PlaylistSessionLease {
  const PlaylistSessionLease._(
    this.serverId,
    this.userId,
    this.playlistId,
    this.generation,
  );
  final String serverId;
  final String userId;
  final String playlistId;
  final int generation;
}

/// Transactional local checkpoint store. An executor is explicitly supplied
/// by the platform: no production location is assumed by this foundation.
class PlaylistSessionStore extends GeneratedDatabase {
  PlaylistSessionStore(super.executor);

  static const maxSessions = 256;
  static const maxTotalBytes = 64 * 1024 * 1024;

  /// Bumped after a session is created or removed, so a page can show
  /// whether its playlist has one.
  final ValueNotifier<int> changes = ValueNotifier(0);

  void _changed() => changes.value++;

  @override
  int get schemaVersion => 1;
  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];
  @override
  List<DatabaseSchemaEntity> get allSchemaEntities => const [];
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (_) async {
      // Drift records the schema version after onCreate. A process exit in
      // between must allow initialization to resume without reusing a lease.
      await customStatement(
        'CREATE TABLE IF NOT EXISTS playlist_generation (value INTEGER NOT NULL)',
      );
      await customStatement('''INSERT INTO playlist_generation
        SELECT 0 WHERE NOT EXISTS (SELECT 1 FROM playlist_generation)''');
      await customStatement('''CREATE TABLE IF NOT EXISTS playlist_checkpoints (
      server_id TEXT NOT NULL, user_id TEXT NOT NULL, playlist_id TEXT NOT NULL,
      generation INTEGER NOT NULL, sequence INTEGER NOT NULL,
      payload TEXT NOT NULL, payload_bytes INTEGER NOT NULL,
      PRIMARY KEY (server_id, user_id, playlist_id))''');
      for (final event in ['INSERT', 'UPDATE OF payload']) {
        await customStatement(
          '''CREATE TRIGGER IF NOT EXISTS playlist_limit_${event.split(' ').first}
        AFTER $event ON playlist_checkpoints
        WHEN (SELECT count(*) > $maxSessions OR
          sum(payload_bytes) > $maxTotalBytes FROM playlist_checkpoints)
        BEGIN SELECT RAISE(ABORT, 'Playlist checkpoint storage is full'); END''',
        );
      }
    },
  );

  void _checkKey(String server, String user, String playlist) {
    if (![server, user, playlist].every(PlaylistSession.validId)) {
      throw ArgumentError('A canonical server, user and playlist are required');
    }
  }

  Future<T> _ownedTransaction<T>(
    bool Function() isCurrent,
    Future<T> Function() action,
  ) => runWithInterceptor(
    () => transaction(action, requireNew: true),
    interceptor: _CommitFence(isCurrent),
  );

  /// Advance the lease and install the first checkpoint in one transaction.
  Future<PlaylistSessionLease?> replace(
    PlaylistSession session, {
    required bool Function() isCurrent,
  }) async {
    final key = session.key;
    final payload = session.encode();
    try {
      final lease = await _ownedTransaction(isCurrent, () async {
        if (!isCurrent()) return null;
        // The database-wide counter never recycles a lease after deletion.
        await customStatement('UPDATE playlist_generation SET value=value+1');
        final row = await customSelect('SELECT value FROM playlist_generation')
            .getSingle();
        final generation = row.read<int>('value');
        await customStatement(
          '''INSERT INTO playlist_checkpoints
        (server_id,user_id,playlist_id,generation,sequence,payload,payload_bytes)
        VALUES (?,?,?,?,0,?,length(CAST(? AS BLOB)))
        ON CONFLICT(server_id,user_id,playlist_id) DO UPDATE SET
        generation=excluded.generation, sequence=0,
        payload=excluded.payload, payload_bytes=excluded.payload_bytes''',
          [key.server, key.user, key.playlist, generation, payload, payload],
        );
        return PlaylistSessionLease._(
          key.server,
          key.user,
          key.playlist,
          generation,
        );
      });
      if (lease != null) _changed();
      return lease;
    } on _Superseded {
      return null;
    }
  }

  Future<bool> save(
    PlaylistSessionLease lease,
    int sequence,
    PlaylistSession session, {
    bool Function()? isCurrent,
  }) async {
    if (sequence <= 0 ||
        session.serverId != lease.serverId ||
        session.userId != lease.userId ||
        session.playlistId != lease.playlistId) {
      throw ArgumentError('Checkpoint key or sequence does not match lease');
    }
    final payload = session.encode();
    Future<int> write() => customUpdate(
      '''UPDATE playlist_checkpoints
      SET payload=?, payload_bytes=length(CAST(? AS BLOB)), sequence=?
      WHERE server_id=? AND user_id=? AND playlist_id=? AND generation=? AND sequence<?''',
      variables: [
        Variable.withString(payload),
        Variable.withString(payload),
        Variable.withInt(sequence),
        Variable.withString(lease.serverId),
        Variable.withString(lease.userId),
        Variable.withString(lease.playlistId),
        Variable.withInt(lease.generation),
        Variable.withInt(sequence),
      ],
    );
    if (isCurrent == null) return await write() == 1;
    try {
      return await _ownedTransaction(isCurrent, () async {
        if (!isCurrent()) return false;
        return await write() == 1;
      });
    } on _Superseded {
      return false;
    }
  }

  Future<bool> remove(PlaylistSessionLease lease, int sequence) async {
    if (sequence <= 0) throw ArgumentError.value(sequence, 'sequence');
    final count = await customUpdate(
      '''DELETE FROM playlist_checkpoints
      WHERE server_id=? AND user_id=? AND playlist_id=? AND generation=? AND sequence<?''',
      variables: [
        Variable.withString(lease.serverId),
        Variable.withString(lease.userId),
        Variable.withString(lease.playlistId),
        Variable.withInt(lease.generation),
        Variable.withInt(sequence),
      ],
    );
    if (count == 1) _changed();
    return count == 1;
  }

  Future<bool> removeKey(PlaylistSessionKey key) async {
    _checkKey(key.server, key.user, key.playlist);
    final count = await customUpdate(
      '''DELETE FROM playlist_checkpoints
      WHERE server_id=? AND user_id=? AND playlist_id=?''',
      variables: [
        Variable.withString(key.server),
        Variable.withString(key.user),
        Variable.withString(key.playlist),
      ],
    );
    if (count == 1) _changed();
    return count == 1;
  }

  Future<List<PlaylistSessionKey>> keysFor(String server, String user) async {
    final rows = await customSelect(
      '''SELECT playlist_id FROM playlist_checkpoints
      WHERE server_id=? AND user_id=? ORDER BY playlist_id''',
      variables: [Variable.withString(server), Variable.withString(user)],
    ).get();
    return [for (final row in rows)
      (server: server, user: user, playlist: row.read<String>('playlist_id'))];
  }

  Future<PlaylistSession?> load(
    String server,
    String user,
    String playlist,
  ) async {
    _checkKey(server, user, playlist);
    final row = await customSelect(
      '''SELECT CASE WHEN length(CAST(payload AS BLOB)) <= ?
      THEN payload END AS payload FROM playlist_checkpoints
      WHERE server_id=? AND user_id=? AND playlist_id=?''',
      variables: [
        Variable.withInt(PlaylistSession.maxBytes),
        Variable.withString(server),
        Variable.withString(user),
        Variable.withString(playlist),
      ],
    ).getSingleOrNull();
    if (row == null) return null;
    final payload = row.readNullable<String>('payload');
    if (payload == null) {
      throw const FormatException('Stored session exceeds storage limit');
    }
    final result = PlaylistSession.decode(payload);
    if (result.serverId != server ||
        result.userId != user ||
        result.playlistId != playlist) {
      throw const FormatException(
        'Stored session key does not match its record',
      );
    }
    return result;
  }
}
