import 'package:flutter/foundation.dart';
import 'package:drift/drift.dart';

import 'playlist_session_model.dart';

/// One saved session as listed for Continue Playlists. [summary] is null
/// when the session cannot be read.
typedef PlaylistSessionListing = ({
  PlaylistSessionKey key,
  DateTime updatedAt,
  PlaylistSessionSummary? summary,
});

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
  PlaylistSessionStore(super.executor, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;

  static const maxSessions = 256;
  static const maxTotalBytes = 64 * 1024 * 1024;

  /// Bumped after a session is created, saved or removed, so a page can show
  /// whether its playlist has one and what it was last playing.
  final ValueNotifier<int> changes = ValueNotifier(0);

  void _changed() => changes.value++;

  @override
  int get schemaVersion => 5;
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
      updated_at INTEGER NOT NULL DEFAULT 0, summary TEXT,
      PRIMARY KEY (server_id, user_id, playlist_id))''');
      await _addSummaryColumns();
      await _addSyncTables();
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
    onUpgrade: (_, from, _) async {
      if (from < 2) await _addSummaryColumns();
      if (from < 5) await _addSyncTables();
    },
    // The sync origin column is added without raising the
    // schema version, so a build from before it can still open this database
    // (the extra nullable column is ignored); a rollback keeps its sessions.
    beforeOpen: (_) async {
      final columns = {
        for (final row in await customSelect('PRAGMA table_info(playlist_sync_scopes)').get())
          row.read<String>('name'),
      };
      if (columns.isNotEmpty && !columns.contains('origin')) {
        await customStatement('ALTER TABLE playlist_sync_scopes ADD COLUMN origin TEXT');
      }
    },
  );

  /// Version 3 keeps what was synced with Moonbase (see
  /// `playlist_session_sync.dart`) beside the checkpoints, never in them:
  /// this device's id, each account's sync switch and scope, and each
  /// session's last known synced state with the one operation waiting to
  /// be sent. The checkpoints and their limits are unchanged.
  Future<void> _addSyncTables() async {
    await customStatement(
      'CREATE TABLE IF NOT EXISTS playlist_sync_device (id TEXT NOT NULL)',
    );
    await customStatement('''CREATE TABLE IF NOT EXISTS playlist_sync_scopes (
      server_id TEXT NOT NULL, user_id TEXT NOT NULL,
      enabled INTEGER NOT NULL DEFAULT 0, account TEXT, scope TEXT,
      seq INTEGER NOT NULL DEFAULT 0, problem TEXT,
      PRIMARY KEY (server_id, user_id))''');
    await customStatement('''CREATE TABLE IF NOT EXISTS playlist_sync_sessions (
      server_id TEXT NOT NULL, user_id TEXT NOT NULL, playlist_id TEXT NOT NULL,
      revision INTEGER NOT NULL DEFAULT 0, fence INTEGER NOT NULL DEFAULT 0,
      remote TEXT, pending TEXT, dirty INTEGER NOT NULL DEFAULT 0,
      playing INTEGER NOT NULL DEFAULT 0, queue_hash TEXT, uploaded_hash TEXT,
      ending TEXT, ending_takeover INTEGER NOT NULL DEFAULT 0, problem TEXT,
      updated_at INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (server_id, user_id, playlist_id))''');
    // When Moonbase last answered each account, which local checkpoint each
    // sync record last took in, and a playback waiting to follow an
    // unanswered ending (1 = it took over). Added to tables an earlier build
    // may have made.
    for (final (table, column, type) in [
      ('playlist_sync_scopes', 'synced_at', 'INTEGER NOT NULL DEFAULT 0'),
      ('playlist_sync_scopes', 'origin', 'TEXT'),
      ('playlist_sync_sessions', 'local_mark', 'TEXT'),
      ('playlist_sync_sessions', 'relaunch', 'INTEGER'),
    ]) {
      final columns = {
        for (final row in await customSelect('PRAGMA table_info($table)').get())
          row.read<String>('name'),
      };
      if (!columns.contains(column)) {
        await customStatement('ALTER TABLE $table ADD COLUMN $column $type');
      }
    }
  }

  /// Version 2 keeps when each session was last saved and what its card
  /// shows. Sessions saved before then have neither until their next save.
  /// Also run on create, in case an interrupted first start left the table
  /// without them.
  Future<void> _addSummaryColumns() async {
    final columns = {
      for (final row in await customSelect(
        'PRAGMA table_info(playlist_checkpoints)',
      ).get())
        row.read<String>('name'),
    };
    if (!columns.contains('updated_at')) {
      await customStatement(
        'ALTER TABLE playlist_checkpoints '
        'ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!columns.contains('summary')) {
      await customStatement(
        'ALTER TABLE playlist_checkpoints ADD COLUMN summary TEXT',
      );
    }
  }

  int get _now => _clock().millisecondsSinceEpoch;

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
    final summary = PlaylistSessionSummary.of(session).encode();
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
        (server_id,user_id,playlist_id,generation,sequence,payload,payload_bytes,
        updated_at,summary)
        VALUES (?,?,?,?,0,?,length(CAST(? AS BLOB)),?,?)
        ON CONFLICT(server_id,user_id,playlist_id) DO UPDATE SET
        generation=excluded.generation, sequence=0,
        payload=excluded.payload, payload_bytes=excluded.payload_bytes,
        updated_at=excluded.updated_at, summary=excluded.summary''',
          [
            key.server,
            key.user,
            key.playlist,
            generation,
            payload,
            payload,
            _now,
            summary,
          ],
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
    final summary = PlaylistSessionSummary.of(session).encode();
    Future<int> write() => customUpdate(
      '''UPDATE playlist_checkpoints
      SET payload=?, payload_bytes=length(CAST(? AS BLOB)), sequence=?,
      updated_at=?, summary=?
      WHERE server_id=? AND user_id=? AND playlist_id=? AND generation=? AND sequence<?''',
      variables: [
        Variable.withString(payload),
        Variable.withString(payload),
        Variable.withInt(sequence),
        Variable.withInt(_now),
        Variable.withString(summary),
        Variable.withString(lease.serverId),
        Variable.withString(lease.userId),
        Variable.withString(lease.playlistId),
        Variable.withInt(lease.generation),
        Variable.withInt(sequence),
      ],
    );
    bool saved;
    if (isCurrent == null) {
      saved = await write() == 1;
    } else {
      try {
        saved = await _ownedTransaction(isCurrent, () async {
          if (!isCurrent()) return false;
          return await write() == 1;
        });
      } on _Superseded {
        saved = false;
      }
    }
    if (saved) _changed();
    return saved;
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

  /// Whether [playlist] has a saved session, without reading its queue.
  Future<bool> contains(String server, String user, String playlist) async {
    _checkKey(server, user, playlist);
    final row = await customSelect(
      '''SELECT 1 FROM playlist_checkpoints
      WHERE server_id=? AND user_id=? AND playlist_id=?''',
      variables: [
        Variable.withString(server),
        Variable.withString(user),
        Variable.withString(playlist),
      ],
    ).getSingleOrNull();
    return row != null;
  }

  /// Checkpoints found unreadable, by key and lease generation, so a listing
  /// does not decode them again until they are replaced.
  final Set<String> _unreadable = {};

  /// This account's sessions, most recently played first. A session saved
  /// before summaries existed is read once here and its summary stored, so
  /// its queue is not decoded again; one that cannot be read comes back with
  /// a null summary so it can still be dismissed.
  Future<List<PlaylistSessionListing>> summariesFor(
    String server,
    String user,
  ) async {
    final rows = await customSelect(
      '''SELECT playlist_id, generation, updated_at, summary
      FROM playlist_checkpoints
      WHERE server_id=? AND user_id=?
      ORDER BY updated_at DESC, playlist_id''',
      variables: [Variable.withString(server), Variable.withString(user)],
    ).get();
    final listings = <PlaylistSessionListing>[];
    for (final row in rows) {
      final playlist = row.read<String>('playlist_id');
      var summary = PlaylistSessionSummary.decode(
        row.readNullable<String>('summary'),
      );
      final unreadable =
          '$server\u0000$user\u0000$playlist\u0000'
          '${row.read<int>('generation')}';
      if (summary == null && !_unreadable.contains(unreadable)) {
        try {
          final saved = await load(server, user, playlist);
          // Removed since the list was read.
          if (saved == null) continue;
          summary = PlaylistSessionSummary.of(saved);
          // Only fills a missing summary: a save in between already wrote
          // a newer one. The payload, lease and sequence are untouched.
          await customUpdate(
            '''UPDATE playlist_checkpoints SET summary=?
            WHERE server_id=? AND user_id=? AND playlist_id=?
            AND generation=? AND summary IS NULL''',
            variables: [
              Variable.withString(summary.encode()),
              Variable.withString(server),
              Variable.withString(user),
              Variable.withString(playlist),
              Variable.withInt(row.read<int>('generation')),
            ],
          );
        } on FormatException {
          _unreadable.add(unreadable);
        }
      }
      listings.add((
        key: (server: server, user: user, playlist: playlist),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(
          row.read<int>('updated_at'),
        ),
        summary: summary,
      ));
    }
    return listings;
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
