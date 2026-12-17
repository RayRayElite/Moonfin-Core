import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import 'playlist_session_model.dart';
import 'playlist_session_store.dart';
import 'playlist_sync_protocol.dart';
import 'playlist_sync_transport.dart';

/// How a playlist session stands with Moonbase, for its card.
enum PlaylistSyncStatus {
  /// Sync is off for this account, or its Moonbase doesn't offer it.
  off,

  /// Kept on this device only: never synced, or sync was cleared.
  localOnly,

  /// Moonbase has what this device has.
  synced,

  /// This device's progress is waiting to reach Moonbase.
  pending,

  /// Another device has saved newer progress; Resume continues from it.
  remote,

  /// Another device is playing it now.
  playingElsewhere,

  /// This device has progress Moonbase doesn't, and Moonbase has progress
  /// this device doesn't. Resume asks which to keep.
  conflict,

  /// Finished or dismissed on another device while this one has progress
  /// of its own.
  ended,

  /// Too large for this Moonbase, or over its storage limit; kept here.
  tooLarge,
}

/// Whether sync can be turned on for an account.
enum PlaylistSyncAvailability {
  unsupported,
  off,
  on,
  identityChanged,

  /// Moonbase couldn't be reached (or didn't answer) just now; the setting
  /// is unchanged.
  unavailable,
}

/// What Resume should do, decided from Moonbase's current head.
sealed class PlaylistResumePlan {
  const PlaylistResumePlan();
}

/// Resume this device's saved session.
class ResumeLocal extends PlaylistResumePlan {
  const ResumeLocal();
}

/// Resume the synced session, which differs from or isn't on this device.
class ResumeRemote extends PlaylistResumePlan {
  const ResumeRemote(this.session, this.view);
  final PlaylistSession session;
  final PlaylistSyncView view;
}

/// Another device is playing it now; resuming here takes it over.
class ResumePlayingElsewhere extends PlaylistResumePlan {
  const ResumePlayingElsewhere(this.view);
  final PlaylistSyncView view;
}

/// Both this device and Moonbase moved on since they last agreed.
class ResumeConflict extends PlaylistResumePlan {
  const ResumeConflict(this.remote, this.view, this.local);
  final PlaylistSession remote;
  final PlaylistSyncView view;
  final PlaylistSession local;
}

/// It was finished or dismissed elsewhere. [local] is this device's own
/// unsynced progress, if any.
class ResumeEnded extends PlaylistResumePlan {
  const ResumeEnded(this.view, this.local);
  final PlaylistSyncView view;
  final PlaylistSession? local;
}

/// Receives committed local checkpoint events.
abstract class PlaylistSessionSyncSink {
  /// Playback of [session] started successfully and its first checkpoint
  /// committed. [restored] is a Resume or Restart of a saved session.
  void started(PlaylistSessionKey key, PlaylistSession session, {required bool restored});

  void checkpointed(PlaylistSessionKey key, PlaylistSession session, {required bool playing});

  /// Genuine natural completion was committed locally.
  void completed(PlaylistSessionKey key);

  /// The user dismissed the session.
  void dismissed(PlaylistSessionKey key, {bool takeover = false});
}

/// Why a takeover the user chose did not make this device the synced owner.
enum PlaylistTakeoverFailure {
  /// The session changed in a way the user's choice no longer covers, or
  /// another device holds it now. [PlaylistTakeoverNotice.ownerName] is it.
  elsewhere,

  /// It was finished, dismissed or removed in the meantime.
  ended,

  /// Not a takeover: a Play or Restart that started on this device was
  /// refused syncing because another device is playing the session. Playback
  /// here goes on, unsynced, and the session stays with that device.
  held,
}

/// Said once when a takeover the user chose could not be completed. Playback
/// on this device goes on, unsynced, and the session stays where it is.
class PlaylistTakeoverNotice {
  const PlaylistTakeoverNotice(this.key, this.failure, this.ownerName);
  final PlaylistSessionKey key;
  final PlaylistTakeoverFailure failure;
  final String ownerName;
}

enum _LaunchKind { claim, replace }

class _Launch {
  _Launch(this.kind, this.basis, {this.takeover = false, this.remoteQueue = false, this.chosen, required this.at});
  final _LaunchKind kind;
  final int basis;

  /// The synced session the user saw and chose from, for a takeover.
  final PlaylistSyncView? chosen;
  final bool takeover;

  /// Playing the queue Moonbase holds, so it needn't be uploaded again.
  final bool remoteQueue;
  final DateTime at;
}

class _Pending {
  _Pending(this.op, this.opId, this.body, {this.sent = false, required this.builtAt, this.queueHash});
  final String op;
  final String opId;
  final String body;
  bool sent;
  final int builtAt;

  /// Whether a refusal of this start is told to the user: a playback began
  /// here without choosing a takeover. In memory only, so a start that
  /// outlives the app is never announced.
  bool announce = false;

  /// The queue this operation uploads, when it carries one.
  final String? queueHash;

  /// Carries this device's progress, as opposed to ending the session.
  bool get carriesProgress => op == 'checkpoint' || op == 'claim' || op == 'replace';

  /// Makes this device the owner.
  bool get claims => op == 'claim' || op == 'replace';

  Map<String, Object?> toJson() => {
    'op': op, 'opId': opId, 'body': body, 'sent': sent, 'builtAt': builtAt,
    if (queueHash != null) 'queueHash': queueHash,
  };

  static _Pending? parse(String? raw) {
    if (raw == null) return null;
    try {
      final j = jsonDecode(raw) as Map;
      return _Pending(j['op'] as String, j['opId'] as String, j['body'] as String,
          sent: j['sent'] == true, builtAt: (j['builtAt'] as int?) ?? 0, queueHash: j['queueHash'] as String?);
    } catch (_) {
      return null;
    }
  }
}

/// What a takeover claim in flight rests on: the session the user chose from
/// and where the playback that initialized started. Kept in memory only; a
/// claim that outlives the app is sent as it was and never refreshed.
class _TakeoverBasis {
  _TakeoverBasis(this.chosen, this.occurrence, this.positionMs, this.opId);
  final PlaylistSyncView chosen;

  /// The operation this basis was made for; any other isn't covered by it.
  String opId;
  final int occurrence;
  final int positionMs;
  int refreshes = 0;
}

class _Record {
  _Record(this.playlist);
  final String playlist;

  /// Set while a takeover the user chose is being claimed.
  _TakeoverBasis? takeoverBasis;

  /// The remote revision this device's saved session corresponds to.
  int revision = 0;

  /// This device's writer fence while it owns the session, else 0.
  int fence = 0;
  PlaylistSyncView? remote;
  _Pending? pending;

  /// Local progress not yet on Moonbase.
  bool dirty = false;
  bool playing = false;
  String? queueHash;
  String? uploadedQueueHash;

  /// 'complete' or 'dismiss' still to send.
  String? ending;
  bool endingTakeover = false;
  String? problem;

  /// The local checkpoint (`generation:sequence`) this record last took in.
  /// A different one on the device after a relaunch means progress was
  /// saved but never reached sync, so it counts as unsent.
  String? localMark;

  /// A playback that started while an ending was still unanswered; it
  /// follows that ending as a new synced session. Kept across restarts and
  /// failed attempts until the ending is settled.
  ({bool takeover})? relaunch;

  /// An ending (complete or dismiss) waiting or in flight.
  bool get isEnding => ending != null || pending?.op == 'complete' || pending?.op == 'dismiss';

  bool get owned => fence > 0 || (pending?.claims ?? false);

  /// Progress made here that Moonbase may not have: newer than the last
  /// operation built, or in an operation not yet answered.
  bool get unsent => dirty || (pending?.carriesProgress ?? false);
  bool get remoteNewer => remote != null && remote!.revision > revision;
}

class _Scope {
  _Scope(this.server, this.user);
  final String server;
  final String user;
  bool loaded = false;
  bool enabled = false;
  String? account;
  String? scope;

  /// The Moonbase this account's sync was turned on for.
  String? origin;
  int seq = 0;
  String? problem;
  PlaylistSyncLimits? limits;
  DateTime? limitsAt;
  int epoch = 0;
  DateTime? backoffUntil;
  int failures = 0;

  /// When Moonbase last answered this account successfully.
  DateTime? syncedAt;

  /// The list's last ETag, so an unchanged list costs one small 304.
  String? listEtag;
  final Map<String, _Record> records = {};
}

/// Keeps one account's playlist sessions in step with its Moonbase.
///
/// It follows the local checkpoints the player already commits (see
/// [PlaylistSessionSyncSink]); it never decides what is saved on the device.
/// Every remote change is a conditional operation, persisted with its exact
/// bytes before it is sent, so a retry after a crash or a lost reply is the
/// same request. A conflict never overwrites either side: the device keeps
/// its progress and the card says so.
class PlaylistSessionSync implements PlaylistSessionSyncSink {
  PlaylistSessionSync(
    this.store, {
    required PlaylistSyncTransport? Function(String server, String user) transportFor,
    this.originFor,
    required this.deviceName,
    DateTime Function()? clock,
    Random? random,
  }) : _clock = clock ?? DateTime.now,
       _random = random ?? Random.secure(),
       _transportFor = transportFor;

  final PlaylistSessionStore store;

  /// The transport for [server] and [user], or null when that account isn't
  /// the one signed in there now.
  final PlaylistSyncTransport? Function(String server, String user) _transportFor;

  /// Which Moonbase [server]'s account would talk to now, or null where there is
  /// only ever one. What was synced is tied
  /// to that: if it changes, sync turns itself off for the account (the sessions
  /// stay on this device) and nothing is sent to the new Moonbase until the user
  /// turns sync on again there.
  final String? Function(String server, String user)? originFor;
  final String deviceName;

  /// The transport, unless [server]'s account has sync tied to another Moonbase.
  PlaylistSyncTransport? transportFor(String server, String user) {
    final now = originFor?.call(server, user);
    // Moonbase chosen "off" talks to nothing and forgets nothing: the synced
    // state waits on the device until a Moonbase is chosen again.
    if (now == 'off') return null;
    if (now != null) {
      final s = _loaded(server, user);
      if (s != null && s.enabled) {
        // A missing origin cannot authorize uploads to a new endpoint.
        final was = s.origin;
        if (was != now) {
          s.problem = 'identity';
          s.enabled = false;
          s.epoch++;
          unawaited(_serial(() async {
            await _forgetAll(s);
            await _saveScope(s);
            _changed();
          }));
          return null;
        }
      }
    }
    return _transportFor(server, user);
  }
  final DateTime Function() _clock;
  final Random _random;

  /// Bumped whenever a status or remote session changes.
  final ValueNotifier<int> changes = ValueNotifier(0);

  final Map<String, _Scope> _scopes = {};
  final Map<PlaylistSessionKey, _Launch> _launches = {};
  Future<void> _tail = Future.value();
  String? _deviceId;

  static const _limitsTtl = Duration(minutes: 10);
  static const _launchTtl = Duration(minutes: 5);

  /// How many times a takeover claim may be rebuilt on a newer revision when
  /// only the owner's routine progress moved. Each rebuild is still a
  /// compare-and-swap, so a lost race ends here with a message.
  static const _maxTakeoverRefreshes = 3;

  /// The most the owner's position may have moved on, in the same occurrence,
  /// since what the user chose or what began playing here. It is about six
  /// checkpoints; more is a different place in the session.
  static const _routineAdvanceMs = 120000;

  final StreamController<PlaylistTakeoverNotice> _notices = StreamController.broadcast();

  /// Takeovers the user chose that could not be completed.
  Stream<PlaylistTakeoverNotice> get takeoverNotices => _notices.stream;
  static const _maxRecords = 2048;

  void _changed() => changes.value++;

  /// Runs sink work in order; a failure there (storage, an unexpected
  /// answer) leaves sync as it was rather than surfacing as an unhandled
  /// error in playback.
  void _sink(Future<void> Function() work) {
    unawaited(_serial(work).catchError((Object _) {}));
  }

  Future<T> _serial<T>(Future<T> Function() work) {
    final result = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        result.complete(await work());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  String _id(int bytes) {
    final b = List<int>.generate(bytes, (_) => _random.nextInt(256));
    return b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  }

  // ---- persistence -------------------------------------------------------

  Future<String> _device() async {
    final known = _deviceId;
    if (known != null) return known;
    final row = await store.customSelect('SELECT id FROM playlist_sync_device LIMIT 1').getSingleOrNull();
    var id = row?.read<String>('id');
    if (id == null) {
      id = 'dev-${_id(12)}';
      await store.customStatement('INSERT INTO playlist_sync_device (id) VALUES (?)', [id]);
    }
    return _deviceId = id;
  }

  Future<_Scope> _scope(String server, String user) async {
    final key = '$server\u0000$user';
    final s = _scopes[key] ??= _Scope(server, user);
    if (s.loaded) return s;
    final row = await store.customSelect(
      'SELECT enabled, account, scope, seq, problem, synced_at, origin FROM playlist_sync_scopes WHERE server_id=? AND user_id=?',
      variables: [Variable.withString(server), Variable.withString(user)],
    ).getSingleOrNull();
    if (row != null) {
      s.enabled = row.read<int>('enabled') == 1;
      s.account = row.readNullable<String>('account');
      s.scope = row.readNullable<String>('scope');
      s.origin = row.readNullable<String>('origin');
      s.seq = row.read<int>('seq');
      s.problem = row.readNullable<String>('problem');
      final at = row.readNullable<int>('synced_at');
      s.syncedAt = at == null || at == 0 ? null : DateTime.fromMillisecondsSinceEpoch(at);
    }
    final rows = await store.customSelect(
      '''SELECT playlist_id, revision, fence, remote, pending, dirty, playing, queue_hash,
      uploaded_hash, ending, ending_takeover, problem, local_mark, relaunch FROM playlist_sync_sessions
      WHERE server_id=? AND user_id=?''',
      variables: [Variable.withString(server), Variable.withString(user)],
    ).get();
    for (final r in rows) {
      final rec = _Record(r.read<String>('playlist_id'))
        ..revision = r.read<int>('revision')
        ..fence = r.read<int>('fence')
        ..pending = _Pending.parse(r.readNullable<String>('pending'))
        ..dirty = r.read<int>('dirty') == 1
        // A restart means nothing is playing here any more.
        ..playing = false
        ..queueHash = r.readNullable<String>('queue_hash')
        ..uploadedQueueHash = r.readNullable<String>('uploaded_hash')
        ..ending = r.readNullable<String>('ending')
        ..endingTakeover = r.read<int>('ending_takeover') == 1
        ..problem = r.readNullable<String>('problem')
        ..localMark = r.readNullable<String>('local_mark')
        ..relaunch = switch (r.readNullable<int>('relaunch')) { null => null, final v => (takeover: v == 1) };
      final remote = r.readNullable<String>('remote');
      if (remote != null) {
        try {
          rec.remote = PlaylistSyncView.parse(jsonDecode(remote));
        } on FormatException {
          rec.remote = null;
        }
      }
      s.records[rec.playlist] = rec;
    }
    // A checkpoint saved here whose sync record wasn't updated before the
    // app stopped is progress Moonbase hasn't seen. An operation still
    // waiting goes first with its own bytes; this newer progress follows it.
    final marks = await _localMarks(server, user);
    for (final rec in s.records.values) {
      final mark = marks[rec.playlist];
      if (rec.localMark != null && mark != null && mark != rec.localMark) {
        rec.dirty = true;
      }
    }
    // Loaded now so "playing on this device" is never mistaken for another.
    await _device();
    s.loaded = true;
    return s;
  }

  Future<Map<String, String>> _localMarks(String server, String user, [String? playlist]) async {
    final rows = await store.customSelect(
      'SELECT playlist_id, generation, sequence FROM playlist_checkpoints WHERE server_id=? AND user_id=?'
      '${playlist == null ? '' : ' AND playlist_id=?'}',
      variables: [Variable.withString(server), Variable.withString(user), if (playlist != null) Variable.withString(playlist)],
    ).get();
    return {
      for (final r in rows) r.read<String>('playlist_id'): '${r.read<int>('generation')}:${r.read<int>('sequence')}',
    };
  }

  /// Notes which local checkpoint [r] has now taken in: the saved one, if it
  /// is still [taken]. If a newer one was saved since, the mark matches no
  /// checkpoint, so after a relaunch that newer one counts as unsent.
  Future<void> _markLocal(_Scope s, _Record r, PlaylistSession taken) async {
    final row = await store.customSelect(
      'SELECT generation, sequence, payload FROM playlist_checkpoints WHERE server_id=? AND user_id=? AND playlist_id=?',
      variables: [Variable.withString(s.server), Variable.withString(s.user), Variable.withString(r.playlist)],
    ).getSingleOrNull();
    if (row == null) {
      r.localMark = null;
      return;
    }
    r.localMark = row.read<String>('payload') == taken.encode()
        ? '${row.read<int>('generation')}:${row.read<int>('sequence')}'
        : _staleMark;
  }

  /// A mark no saved checkpoint has.
  static const _staleMark = 'newer';

  Future<void> _saveScope(_Scope s) => store.customStatement(
    '''INSERT INTO playlist_sync_scopes (server_id,user_id,enabled,account,scope,seq,problem,synced_at,origin)
    VALUES (?,?,?,?,?,?,?,?,?) ON CONFLICT(server_id,user_id) DO UPDATE SET
    enabled=excluded.enabled, account=excluded.account, scope=excluded.scope,
    seq=excluded.seq, problem=excluded.problem, synced_at=excluded.synced_at,
    origin=excluded.origin''',
    [s.server, s.user, s.enabled ? 1 : 0, s.account, s.scope, s.seq, s.problem, s.syncedAt?.millisecondsSinceEpoch ?? 0, s.origin],
  );

  /// Moonbase answered this account: note the time, and that sign-in works.
  Future<void> _acknowledged(_Scope s) async {
    s.syncedAt = _clock();
    if (s.problem == 'auth') s.problem = null;
    await _saveScope(s);
  }

  /// Moonbase refused this sign-in. Wait much longer before trying again,
  /// and let the settings say so.
  Future<void> _authLost(_Scope s) async {
    s.problem = 'auth';
    s.failures = 8;
    // Long enough not to hammer Moonbase, short enough that signing in
    // again resumes without turning sync off and on.
    s.backoffUntil = _clock().add(const Duration(minutes: 5));
    await _saveScope(s);
  }

  Future<void> _save(_Scope s, _Record r) => store.customStatement(
    '''INSERT INTO playlist_sync_sessions (server_id,user_id,playlist_id,revision,fence,remote,
    pending,dirty,playing,queue_hash,uploaded_hash,ending,ending_takeover,problem,updated_at,local_mark,relaunch)
    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(server_id,user_id,playlist_id) DO UPDATE SET
    revision=excluded.revision, fence=excluded.fence, remote=excluded.remote,
    pending=excluded.pending, dirty=excluded.dirty, playing=excluded.playing,
    queue_hash=excluded.queue_hash, uploaded_hash=excluded.uploaded_hash,
    ending=excluded.ending, ending_takeover=excluded.ending_takeover,
    problem=excluded.problem, updated_at=excluded.updated_at, local_mark=excluded.local_mark,
    relaunch=excluded.relaunch''',
    [
      s.server, s.user, r.playlist, r.revision, r.fence,
      r.remote == null ? null : jsonEncode(r.remote!.toJson()),
      r.pending == null ? null : jsonEncode(r.pending!.toJson()),
      r.dirty ? 1 : 0, r.playing ? 1 : 0, r.queueHash, r.uploadedQueueHash,
      r.ending, r.endingTakeover ? 1 : 0, r.problem, _clock().millisecondsSinceEpoch, r.localMark,
      switch (r.relaunch) { null => null, (:final takeover) => takeover ? 1 : 0 },
    ],
  );

  Future<void> _forget(_Scope s, String playlist) async {
    s.records.remove(playlist);
    await store.customStatement(
      'DELETE FROM playlist_sync_sessions WHERE server_id=? AND user_id=? AND playlist_id=?',
      [s.server, s.user, playlist],
    );
  }

  Future<void> _forgetAll(_Scope s) async {
    s.records.clear();
    // The list's tag described records that are gone now.
    s.listEtag = null;
    await store.customStatement(
      'DELETE FROM playlist_sync_sessions WHERE server_id=? AND user_id=?',
      [s.server, s.user],
    );
  }

  // ---- enablement --------------------------------------------------------

  Future<PlaylistSyncLimits?> _limits(_Scope s, PlaylistSyncTransport t) async {
    final at = s.limitsAt;
    if (s.limits != null && at != null && _clock().difference(at) < _limitsTtl) {
      return s.limits;
    }
    s.limits = await t.capability();
    s.limitsAt = _clock();
    return s.limits;
  }

  /// Whether sync is on for this account, and whether it can be.
  Future<PlaylistSyncAvailability> availability(String server, String user) =>
      _serial(() async {
        final s = await _scope(server, user);
        if (s.problem == 'identity') return PlaylistSyncAvailability.identityChanged;
        final t = transportFor(server, user);
        // Tied to another Moonbase than the one in use now: turned off by that check.
        if (s.problem == 'identity') return PlaylistSyncAvailability.identityChanged;
        if (t == null) return s.enabled ? PlaylistSyncAvailability.on : PlaylistSyncAvailability.off;
        try {
          if (await _limits(s, t) == null) return PlaylistSyncAvailability.unsupported;
        } on PlaylistSyncUnreachable {
          // Can't tell now; report the setting.
        }
        return s.enabled ? PlaylistSyncAvailability.on : PlaylistSyncAvailability.off;
      });

  /// Turns sync on or off for this account. Turning it on uploads nothing:
  /// existing sessions stay on this device until imported or played again.
  Future<PlaylistSyncAvailability> setEnabled(String server, String user, bool on) =>
      _serial(() async {
        final s = await _scope(server, user);
        s.epoch++;
        if (!on) {
          s.enabled = false;
          s.problem = null;
          await _forgetAll(s);
          await _saveScope(s);
          _changed();
          return PlaylistSyncAvailability.off;
        }
        final t = transportFor(server, user);
        if (t == null) return PlaylistSyncAvailability.unavailable;
        try {
          if (await _limits(s, t) == null) return PlaylistSyncAvailability.unsupported;
          final state = await _readState(t);
          if (state == null) return PlaylistSyncAvailability.unsupported;
          s.syncedAt = _clock();
          s.account = state.account;
          s.scope = state.scope;
          s.seq = state.seq;
          s.origin = originFor?.call(server, user);
        } on PlaylistSyncUnreachable {
          return PlaylistSyncAvailability.unavailable;
        }
        s.enabled = true;
        s.problem = null;
        s.failures = 0;
        s.backoffUntil = null;
        await _saveScope(s);
        _changed();
        return PlaylistSyncAvailability.on;
      });

  Future<({String scope, String account, int seq})?> _readState(PlaylistSyncTransport t) async =>
      _parseState(await t.get(playlistSyncStatePath));

  ({String scope, String account, int seq})? _parseState(PlaylistSyncReply reply) {
    final j = reply.json;
    if (reply.status != 200 || j is! Map) return null;
    final scope = j['scope'], account = j['account'], seq = j['seq'];
    if (scope is! String || account is! String || seq is! int || j['version'] != playlistSyncVersion) {
      return null;
    }
    return (scope: scope, account: account, seq: seq);
  }

  /// Rereads the store after `scope_changed`. A different account turns sync
  /// off for this sign-in; a clear, reset or restore forgets what was synced,
  /// leaving every local session on this device.
  Future<bool> _rescope(_Scope s, PlaylistSyncTransport t) async {
    final state = await _readState(t);
    if (state == null) return false;
    s.epoch++;
    if (s.account != null && state.account != s.account) {
      s.enabled = false;
      s.problem = 'identity';
    } else {
      s.problem = null;
    }
    s.scope = state.scope;
    s.seq = state.seq;
    s.listEtag = null;
    _launches.removeWhere((k, _) => k.server == s.server && k.user == s.user);
    await _forgetAll(s);
    await _saveScope(s);
    _changed();
    return s.enabled;
  }

  // ---- status ------------------------------------------------------------

  _Scope? _loaded(String server, String user) {
    final s = _scopes['$server\u0000$user'];
    return s != null && s.loaded ? s : null;
  }

  PlaylistSyncStatus statusOf(PlaylistSessionKey key) {
    final s = _loaded(key.server, key.user);
    if (s == null || !s.enabled) return PlaylistSyncStatus.off;
    final r = s.records[key.playlist];
    if (r == null) return PlaylistSyncStatus.localOnly;
    final remote = r.remote;
    switch (r.problem) {
      case 'too_large':
        return PlaylistSyncStatus.tooLarge;
      case 'quota' || 'invalid':
        // Moonbase is full, or refused a request this version built: the
        // session stays whole on this device.
        return PlaylistSyncStatus.localOnly;
      case 'conflict' || 'superseded':
        return remote != null && remote.isActive ? PlaylistSyncStatus.conflict : PlaylistSyncStatus.localOnly;
      case 'ended':
        return PlaylistSyncStatus.ended;
      case 'owner_active':
        return PlaylistSyncStatus.playingElsewhere;
    }
    if (r.pending != null || r.ending != null || (r.dirty && r.fence > 0)) {
      return PlaylistSyncStatus.pending;
    }
    // Progress here that can't be sent without the user's choice.
    if (r.dirty && r.fence <= 0) {
      if (remote != null && remote.isActive && remote.active && remote.ownerId != _deviceId) {
        return PlaylistSyncStatus.playingElsewhere;
      }
      return remote != null && remote.isActive && r.revision > 0 ? PlaylistSyncStatus.conflict : PlaylistSyncStatus.localOnly;
    }
    if (remote != null && remote.isActive && remote.active && remote.ownerId != _deviceId) {
      return PlaylistSyncStatus.playingElsewhere;
    }
    if (r.remoteNewer && remote!.isActive) return PlaylistSyncStatus.remote;
    if (r.revision == 0) return PlaylistSyncStatus.localOnly;
    return PlaylistSyncStatus.synced;
  }

  /// The synced session Moonbase last reported for [key], if any.
  PlaylistSyncView? remoteOf(PlaylistSessionKey key) =>
      _loaded(key.server, key.user)?.records[key.playlist]?.remote;

  /// Whether Continue Playlists should show the synced session's progress
  /// rather than this device's for [key].
  bool showsRemote(PlaylistSessionKey key) {
    final r = _loaded(key.server, key.user)?.records[key.playlist];
    // Never in place of progress this device hasn't sent, or of a session
    // it is ending.
    if (r == null || r.unsent || r.problem != null || r.isEnding) return false;
    final status = statusOf(key);
    return status == PlaylistSyncStatus.remote || status == PlaylistSyncStatus.playingElsewhere;
  }

  /// Whether sync is saved as on for this account, whatever its Moonbase
  /// offers right now.
  bool enabledFor(String server, String user) => _loaded(server, user)?.enabled ?? false;

  /// When Moonbase last answered this account, if ever.
  DateTime? lastSynced(String server, String user) => _loaded(server, user)?.syncedAt;

  /// How many of this account's sessions have changes waiting to be sent.
  int waiting(String server, String user) {
    final s = _loaded(server, user);
    if (s == null || !s.enabled) return 0;
    return s.records.values.where((r) => r.pending != null || r.ending != null || (r.dirty && r.fence > 0)).length;
  }

  /// Whether Moonbase last refused this account's sign-in.
  bool signInRefused(String server, String user) => _loaded(server, user)?.problem == 'auth';

  /// Active synced sessions with no saved session on this device, so
  /// Continue Playlists can show them.
  List<PlaylistSyncView> remoteOnly(String server, String user, Set<String> local) {
    final s = _loaded(server, user);
    if (s == null || !s.enabled) return const [];
    return [
      for (final r in s.records.values)
        if (!local.contains(r.playlist) && r.remote != null && r.remote!.isActive && r.problem == null && !r.isEnding) r.remote!,
    ];
  }

  // ---- refresh -----------------------------------------------------------

  /// Reads the account's synced sessions and sends anything waiting. Never
  /// downloads a queue.
  Future<void> refresh(String server, String user) => _serial(() async {
    final s = await _scope(server, user);
    if (!s.enabled) return;
    final t = transportFor(server, user);
    if (t == null) return;
    final until = s.backoffUntil;
    if (until != null && _clock().isBefore(until)) return;
    try {
      final stateReply = await t.get(playlistSyncStatePath);
      if (stateReply.status == 401 || stateReply.status == 403) {
        await _authLost(s);
        return;
      }
      final state = _parseState(stateReply);
      if (state == null) return;
      if (s.problem == 'auth') s.problem = null;
      if (state.scope != s.scope || state.account != s.account) {
        if (!await _rescope(s, t)) return;
      } else {
        s.seq = state.seq;
      }
      // Taken after any rescope above, which starts a new epoch.
      final epoch = s.epoch;
      final seen = <String>{};
      String? after;
      final pageSize = min(100, max(1, s.limits?.maxPageSize ?? 100));
      var unchanged = false;
      // Kept only once every page has been taken in, and only for a list
      // that fits one page (the tag covers that page alone).
      String? tag;
      var onePage = false;
      // At most a few pages: the server keeps at most maxSessions.
      for (var page = 0; page < 20; page++) {
        final reply = await t.get(
          '$playlistSyncListPath?limit=$pageSize${after == null ? '' : '&after=${Uri.encodeQueryComponent(after)}'}',
          ifNoneMatch: page == 0 ? s.listEtag : null,
        );
        if (s.epoch != epoch) return;
        if (page == 0 && reply.status == 304) {
          // Nothing changed since the last read.
          unchanged = true;
          break;
        }
        if (page == 0) {
          tag = reply.etag;
          s.listEtag = null;
        }
        final j = reply.json;
        if (reply.status != 200 || j is! Map || j['items'] is! List) return;
        if (j['scope'] != s.scope) {
          await _rescope(s, t);
          return;
        }
        final locals = (await store.keysFor(server, user)).map((k) => k.playlist).toSet();
        for (final item in j['items'] as List) {
          final v = PlaylistSyncView.parse(item);
          if (v == null) continue;
          seen.add(v.playlistId);
          await _observe(s, v, hasLocal: locals.contains(v.playlistId));
        }
        final next = j['next'];
        if (next is! String || next.isEmpty) {
          onePage = page == 0;
          break;
        }
        after = next;
      }
      // Sessions that left the active list ended or were cleared elsewhere.
      // At most 64 are checked per refresh; the rest wait for the next one.
      var checked = 0;
      var settled = true;
      for (final r in unchanged ? const <_Record>[] : s.records.values.toList()) {
        if (seen.contains(r.playlist) || r.remote == null || !r.remote!.isActive) continue;
        if (++checked > 64) {
          settled = false;
          break;
        }
        if (!await _reread(s, t, r)) settled = false;
        if (s.epoch != epoch) return;
      }
      // Everything the list led to has been taken in: an unchanged list can
      // now skip it all. Until then the next refresh reads it again, so no
      // session that left it is skipped by a 304.
      if (onePage && settled) s.listEtag = tag;
      final done = await _flush(s, t, epoch);
      if (done && s.problem != 'auth') {
        s.failures = 0;
        s.backoffUntil = null;
        await _acknowledged(s);
      }
    } on PlaylistSyncUnreachable catch (e) {
      _backoff(s, e.retryAfter);
    } finally {
      await _trim(s);
      _changed();
    }
  });

  /// Reads one session again. True when Moonbase's answer settled it.
  Future<bool> _reread(_Scope s, PlaylistSyncTransport t, _Record r) async {
    final reply = await t.get(playlistSyncPath(r.playlist));
    if (reply.status == 404) {
      // Gone without a tombstone: cleared. What this device has stays here.
      r
        ..revision = 0
        ..fence = 0
        ..remote = null
        ..pending = null;
      await _save(s, r);
      return true;
    }
    // Busy, or the sign-in refused: try again next time.
    if (reply.status >= 500 || reply.status == 401 || reply.status == 403) return false;
    final j = reply.json;
    final v = reply.status == 200 && j is Map ? PlaylistSyncView.parse(j['session']) : null;
    if (v == null) {
      // An answer that will not change: what Moonbase holds can't be shown,
      // so it is no longer offered as a card, and it stops being checked.
      r.remote = null;
      await _save(s, r);
      return true;
    }
    final locals = (await store.keysFor(s.server, s.user)).map((k) => k.playlist).toSet();
    await _observe(s, v, hasLocal: locals.contains(v.playlistId));
    return true;
  }

  /// Takes in what Moonbase says about one session.
  Future<void> _observe(_Scope s, PlaylistSyncView v, {required bool hasLocal}) async {
    final r = s.records[v.playlistId] ??= _Record(v.playlistId)
      // A session saved only on this device isn't the synced one.
      ..problem = hasLocal ? 'conflict' : null
      ..dirty = hasLocal;
    if (r.remote != null && v.revision < r.remote!.revision) {
      // Older than what was already seen: a restored store the scope
      // didn't catch. Ignore it rather than go back.
      return;
    }
    r.remote = v;
    if (!v.isActive && r.pending?.sent == true && (r.pending!.op == 'complete' || r.pending!.op == 'dismiss')) {
      // This device's own ending, sent with its answer lost: resending it
      // settles whether this ending is that one.
      await _save(s, r);
      return;
    }
    // A claim or replace of this device's own still waiting for its answer
    // explains a new fence; sending it again settles which it was.
    final claiming = r.pending?.claims ?? false;
    if (r.fence > 0 && v.fence != r.fence && !claiming) {
      // Claimed elsewhere. This device may play on, unsynced.
      r.fence = 0;
      if (r.unsent || r.playing) {
        r
          ..problem = 'superseded'
          ..dirty = true;
      }
    }
    if (!v.isActive) {
      r.fence = 0;
      if (r.ending != null) {
        r.ending = null;
        r.pending = null;
      }
      if (r.unsent || r.playing) {
        r
          ..problem = 'ended'
          ..dirty = true;
      } else if (hasLocal && !await _removeIfTaken(s, r)) {
        // A checkpoint saved here that sync hasn't taken in yet: newer
        // progress of this device's own, kept.
        r
          ..problem = 'ended'
          ..dirty = true;
      } else if (hasLocal) {
        // Finished or dismissed on another device and nothing new here:
        // it ended here too.
        r.problem = null;
        r.revision = v.revision;
      } else {
        r.revision = v.revision;
      }
    } else if (!hasLocal && !r.unsent) {
      // Nothing on this device: the remote session is the whole story.
      r.problem = null;
    } else if (r.problem == 'owner_active' && !v.active) {
      // The other device stopped. What this device played since is a
      // conflict for the user to resolve; with nothing new, it's in step.
      r.problem = r.unsent ? 'conflict' : null;
    }
    await _save(s, r);
  }

  /// Removes [r]'s local checkpoint, but only the one sync last took in.
  /// False when a newer one was saved meanwhile.
  Future<bool> _removeIfTaken(_Scope s, _Record r) async {
    final mark = r.localMark;
    final current = (await _localMarks(s.server, s.user, r.playlist))[r.playlist];
    if (current == null) return true;
    if (mark != null && mark != current) return false;
    final parts = current.split(':');
    // Conditional on the same generation and sequence, so a checkpoint
    // committed after the read above is never removed.
    final removed = await store.customUpdate(
      '''DELETE FROM playlist_checkpoints WHERE server_id=? AND user_id=? AND playlist_id=?
      AND generation=? AND sequence=?''',
      variables: [
        Variable.withString(s.server), Variable.withString(s.user), Variable.withString(r.playlist),
        Variable.withInt(int.parse(parts[0])), Variable.withInt(int.parse(parts[1])),
      ],
    );
    if (removed == 1) {
      store.changes.value++;
      return true;
    }
    return (await _localMarks(s.server, s.user, r.playlist))[r.playlist] == null;
  }

  /// Whether Moonbase asked this account to wait.
  bool _paused(_Scope s) {
    final until = s.backoffUntil;
    // A wait that ends right now is still a pause for this pass.
    return until != null && !until.isBefore(_clock());
  }

  void _backoff(_Scope s, Duration? retryAfter) {
    s.failures = min(s.failures + 1, 8);
    final base = retryAfter ?? Duration(seconds: 5 * (1 << (s.failures - 1)));
    final capped = base > const Duration(minutes: 5) ? const Duration(minutes: 5) : base;
    final jitter = Duration(milliseconds: _random.nextInt(capped.inMilliseconds ~/ 4 + 1));
    s.backoffUntil = _clock().add(capped + jitter);
  }

  Future<void> _trim(_Scope s) async {
    if (s.records.length <= _maxRecords) return;
    final ended = s.records.values
        .where((r) => r.pending == null && !r.dirty && (r.remote == null || !r.remote!.isActive))
        .toList();
    for (final r in ended.take(s.records.length - _maxRecords)) {
      await _forget(s, r.playlist);
    }
  }

  // ---- outbox ------------------------------------------------------------

  Future<_Pending> _build(_Scope s, String op, Map<String, Object?> fields, {String? opId, String? queueHash}) async {
    final body = <String, Object?>{
      'op': op,
      'opId': opId ?? 'op-${_id(12)}',
      'scope': s.scope,
      'device': {'id': await _device(), 'name': deviceName},
      ...fields,
    };
    return _Pending(op, body['opId'] as String, jsonEncode(body),
        builtAt: _clock().millisecondsSinceEpoch, queueHash: queueHash);
  }

  /// The body for an operation carrying this device's session. Null when
  /// it's over the server's limits, which marks the record.
  Future<_Pending?> _withSession(
    _Scope s,
    _Record r,
    String op,
    PlaylistSession session, {
    required Map<String, Object?> fields,
    required bool structure,
    String? opId,
  }) async {
    final limits = s.limits;
    if (structure && limits != null) {
      final bytes = utf8.encode(jsonEncode(playlistSyncStructure(session))).length;
      if (session.itemIds.length > limits.maxOccurrences || bytes > limits.maxStructureBytes) {
        r.problem = 'too_large';
        r.pending = null;
        return null;
      }
    }
    return _build(s, op, {
      ...fields,
      if (structure) 'structure': playlistSyncStructure(session),
      'cursor': playlistSyncCursor(session, playing: r.playing),
    }, opId: opId, queueHash: structure ? playlistSyncQueueHash(session) : null);
  }

  /// Sends what is waiting, one session at a time. A session's operations
  /// go in order: the waiting one first, then its newest local checkpoint,
  /// then an ending. False when it stopped because Moonbase asked the whole
  /// account to wait (busy, or the sign-in refused).
  Future<bool> _flush(_Scope s, PlaylistSyncTransport t, int epoch) async {
    for (final r in s.records.values.toList()) {
      if (s.epoch != epoch) return true;
      for (var step = 0; step < 4 && s.epoch == epoch; step++) {
        // Moonbase already said no (ended, taken over, conflicting): what
        // waits here stays until the user chooses.
        if (r.problem != null) break;
        if (r.pending == null && !await _next(s, r)) break;
        final p = r.pending!;
        if (!p.sent && p.op == 'claim' && p.body.contains('"takeover":true') &&
            _clock().millisecondsSinceEpoch - p.builtAt > _launchTtl.inMilliseconds) {
          // The user confirmed taking over minutes ago, from what they saw
          // then. Don't act on it now: the progress stays here for a choice.
          r
            ..pending = null
            ..takeoverBasis = null
            ..dirty = true
            ..problem = 'conflict';
          await _save(s, r);
          _takeoverFailed(s, r.playlist, PlaylistTakeoverFailure.elsewhere, r.remote?.ownerName);
          _changed();
          break;
        }
        p.sent = true;
        await _save(s, r);
        final reply = await t.post(playlistSyncPath(r.playlist), utf8.encode(p.body));
        if (s.epoch != epoch) return true;
        if (!await _settle(s, t, r, p, reply)) {
          // The other sessions wait too, until the pause is over.
          if (_paused(s)) return false;
          break;
        }
      }
    }
    return true;
  }

  /// Builds the next operation from the local store. False when nothing is
  /// to be sent now.
  Future<bool> _next(_Scope s, _Record r) async {
    if (r.problem != null) return false;
    final ending = r.ending;
    if (ending == 'complete' && r.fence > 0) {
      r.pending = await _build(s, 'complete', {'expectRevision': r.revision, 'fence': r.fence});
      r.ending = null;
      return true;
    }
    if (ending != null && ending.startsWith('dismiss')) {
      final seen = int.tryParse(ending.split(':').last) ?? r.revision;
      r.ending = null;
      if (seen <= 0) return false;
      r.pending = await _build(s, 'dismiss', {'expectRevision': seen, if (r.endingTakeover) 'takeover': true});
      return true;
    }
    if (!r.dirty || r.fence <= 0) return false;
    final PlaylistSession? local;
    try {
      local = await store.load(s.server, s.user, r.playlist);
    } on FormatException {
      return false;
    }
    if (local == null) {
      r.dirty = false;
      return false;
    }
    final hash = playlistSyncQueueHash(local);
    r.pending = await _withSession(s, r, 'checkpoint', local,
        fields: {'expectRevision': r.revision, 'fence': r.fence},
        structure: hash != r.uploadedQueueHash);
    if (r.pending == null) return false;
    r.queueHash = hash;
    r.dirty = false;
    // What is sent now is what sync has taken in.
    await _markLocal(s, r, local);
    return true;
  }

  /// Applies Moonbase's answer to [p]. True to carry on with this session.
  Future<bool> _settle(_Scope s, PlaylistSyncTransport t, _Record r, _Pending p, PlaylistSyncReply reply) async {
    final j = reply.json;
    final view = j is Map ? PlaylistSyncView.parse(j['session']) : null;
    if (reply.status == 200 && j is Map) {
      final result = j['result'];
      if (result is! Map || result['revision'] is! int || view == null) return false;
      r.revision = result['revision'] as int;
      r.remote = view;
      r.pending = null;
      r.problem = null;
      if (p.op == 'claim' || p.op == 'replace') {
        r
          ..fence = result['fence'] as int
          ..takeoverBasis = null;
      }
      if (p.queueHash != null) r.uploadedQueueHash = p.queueHash;
      if (p.op == 'complete' || p.op == 'dismiss') {
        r
          ..fence = 0
          ..dirty = false;
      }
      // The user dismissed after this device's own progress, which only now
      // landed: the dismissal covers that progress too.
      final ending = r.ending;
      if (p.carriesProgress && ending != null && ending.startsWith('dismiss:')) {
        r.ending = 'dismiss:${r.revision}';
      }
      if (j['seq'] is int) s.seq = j['seq'] as int;
      // A playback started while this ending was unanswered becomes the
      // next synced session, as a deliberate new one.
      final again = r.relaunch;
      if (again != null && (p.op == 'complete' || p.op == 'dismiss')) {
        r.relaunch = null;
        final local = await store.load(s.server, s.user, r.playlist);
        if (local != null) {
          // Whether it still plays is what that playback last reported.
          r.queueHash = playlistSyncQueueHash(local);
          r.pending = await _withSession(s, r, 'replace', local,
              fields: {'expectRevision': r.revision, if (again.takeover) 'takeover': true}, structure: true);
          await _markLocal(s, r, local);
          r.dirty = false;
        }
      }
      await _save(s, r);
      await _acknowledged(s);
      _changed();
      return true;
    }
    final code = reply.code;
    // Whether this device has progress Moonbase didn't take.
    final had = r.unsent || r.playing;
    if (p.op == 'dismiss' && (code == 'revision_mismatch' || code == 'owner_active')) {
      // Moved on or playing elsewhere since the user dismissed what they
      // saw: that newer session stays.
      r
        ..remote = view ?? r.remote
        ..fence = 0
        // A playback started here since the dismissal is this device's own
        // progress, kept to be sent or offered like any other.
        ..dirty = r.relaunch != null
        ..relaunch = null
        ..problem = null
        ..pending = null;
      await _save(s, r);
      _changed();
      return false;
    }
    switch ((reply.status, code)) {
      case (409, 'scope_changed'):
        if (p.claims && p.body.contains('"takeover":true')) {
          _takeoverFailed(s, r.playlist, PlaylistTakeoverFailure.elsewhere, r.remote?.ownerName);
        }
        await _rescope(s, t);
        return false;
      case (409, 'fence_mismatch'):
        // Another device took it over. Playback here may go on, unsynced.
        r
          ..fence = 0
          ..remote = view ?? r.remote
          ..dirty = had
          ..problem = had ? 'superseded' : null;
      case (409, 'revision_mismatch'):
        if (view != null && r.fence > 0 && view.fence == r.fence && view.ownerId == _deviceId) {
          // Ours landed earlier and its reply was lost; carry on from it.
          r
            ..revision = view.revision
            ..remote = view
            ..dirty = true;
        } else if (view != null && await _refreshTakeover(s, r, p, view)) {
          // Only the owner's routine progress moved since the user chose:
          // the same claim goes again on the revision just read.
          return true;
        } else {
          r
            ..remote = view ?? r.remote
            ..problem = 'conflict'
            ..dirty = true;
          if (p.op != 'checkpoint') r.fence = 0;
          // Refused because another device is playing it now.
          if (view != null &&
              view.isActive &&
              view.active &&
              view.ownerId != _deviceId)
            _announceHeld(s, r, p, view);
        }
      case (409, 'owner_active'):
        r
          ..remote = view ?? r.remote
          ..problem = 'owner_active'
          ..dirty = true;
        final holder = view ?? r.remote;
        if (holder?.ownerId != _deviceId) _announceHeld(s, r, p, holder);
      case (409, 'terminal'):
        r
          ..remote = view ?? r.remote
          ..fence = 0
          ..dirty = had
          ..problem = had ? 'ended' : null;
        if (view != null && !had) r.revision = view.revision;
      case (409, 'basis_stale'):
        // Endings this device can no longer see happened since it last
        // read the account; one of them may have been this session. It
        // stays here, local, until the user adds it again.
        final state = await _readState(t);
        if (state != null) s.seq = state.seq;
        r
          ..revision = 0
          ..fence = 0
          ..remote = null
          ..dirty = false
          ..problem = null;
      case (404, _):
        r
          ..revision = 0
          ..fence = 0
          ..remote = null
          ..problem = had ? 'conflict' : null;
      case (413, _):
        r.problem = 'too_large';
      case (507, _):
        r.problem = 'quota';
      case (401 || 403, _):
        // Signed out or no longer allowed: keep it for later, and wait for
        // a working sign-in rather than retrying every few minutes.
        p.sent = true;
        await _save(s, r);
        await _authLost(s);
        _changed();
        return false;
      case (503, _):
        await _save(s, r);
        _backoff(s, null);
        return false;
      default:
        // A request this version shouldn't have built. Keep the session
        // here rather than retry it.
        r.problem = 'invalid';
    }
    if (r.relaunch != null && (p.op == 'complete' || p.op == 'dismiss' || r.problem != null)) {
      // The ending was refused, or will not be sent: the playback that was
      // to follow it is this device's own progress.
      r
        ..relaunch = null
        ..dirty = true;
    }
    r
      ..pending = null
      ..takeoverBasis = null;
    await _save(s, r);
    if (p.claims && p.body.contains('"takeover":true')) {
      final ended = reply.status == 404 || code == 'terminal' || (view != null && !view.isActive);
      _takeoverFailed(s, r.playlist, ended ? PlaylistTakeoverFailure.ended : PlaylistTakeoverFailure.elsewhere,
          view?.ownerName ?? r.remote?.ownerName);
    }
    _changed();
    return false;
  }

  /// Tells the UI, once, that a playback started here without a takeover was
  /// refused syncing because another device holds the session. Never for an
  /// operation that was not announced, one whose playback has stopped, or a
  /// start older than the confirmation window.
  void _announceHeld(
    _Scope s,
    _Record r,
    _Pending p,
    PlaylistSyncView? holder,
  ) {
    if (!p.announce || !p.claims || !r.playing) return;
    p.announce = false;
    final age = _clock().millisecondsSinceEpoch - p.builtAt;
    if (age > _launchTtl.inMilliseconds) return;
    _takeoverFailed(
      s,
      r.playlist,
      PlaylistTakeoverFailure.held,
      holder?.ownerName,
    );
  }

  /// Tells the UI that a takeover the user chose did not happen.
  void _takeoverFailed(_Scope s, String playlist, PlaylistTakeoverFailure why, String? owner) {
    if (_notices.isClosed) return;
    _notices.add(PlaylistTakeoverNotice((server: s.server, user: s.user, playlist: playlist), why, owner ?? ''));
  }

  /// Whether the owner has only moved on in the way an active session does,
  /// and the takeover the user chose still holds: the same owner, fence,
  /// epoch, queue and selection, at most [_routineAdvanceMs] further along.
  bool _routineAdvance(_TakeoverBasis basis, _Pending p, PlaylistSyncView now) {
    final chosen = basis.chosen;
    if (!now.isActive ||
        now.epoch != chosen.epoch ||
        now.ownerId != chosen.ownerId ||
        now.fence != chosen.fence ||
        now.structure != chosen.structure ||
        now.occurrences != chosen.occurrences ||
        now.shuffled != chosen.shuffled ||
        now.repeat != chosen.repeat ||
        now.occurrence != chosen.occurrence ||
        now.currentItemId != chosen.currentItemId) {
      return false;
    }
    // A claim continues what began playing here; it must be that selection.
    if (p.op == 'claim' && basis.occurrence != now.occurrence) return false;
    final moved = now.positionMs - basis.positionMs;
    return moved >= 0 && moved <= _routineAdvanceMs;
  }

  /// Rebuilds a takeover claim on the revision [now] just reported, when
  /// that is safe. The claim is still conditional on it, so a newer change
  /// is refused again; after [_maxTakeoverRefreshes] it is left refused.
  Future<bool> _refreshTakeover(_Scope s, _Record r, _Pending p, PlaylistSyncView now) async {
    final basis = r.takeoverBasis;
    if (basis == null || basis.opId != p.opId || !p.claims || r.ending != null || basis.refreshes >= _maxTakeoverRefreshes) {
      return false;
    }
    if (!_routineAdvance(basis, p, now)) return false;
    final Object? decoded = jsonDecode(p.body);
    if (decoded is! Map<String, Object?> || decoded['takeover'] != true) return false;
    basis.refreshes++;
    final opId = 'op-${_id(12)}';
    basis.opId = opId;
    final body = {...decoded, 'opId': opId, 'expectRevision': now.revision};
    // builtAt stays: the user's confirmation doesn't get younger.
    r
      ..pending = _Pending(p.op, opId, jsonEncode(body), builtAt: p.builtAt, queueHash: p.queueHash)
      ..remote = now;
    await _save(s, r);
    return true;
  }

  /// Sends what is waiting for this account, without rereading its list.
  /// Runs inside the serial queue.
  Future<void> _flushScope(_Scope s) async {
    final t = transportFor(s.server, s.user);
    if (!s.enabled || t == null) return;
    final until = s.backoffUntil;
    if (until != null && _clock().isBefore(until)) return;
    try {
      if (await _flush(s, t, s.epoch) && s.problem != 'auth') {
        s.failures = 0;
        s.backoffUntil = null;
      }
    } on PlaylistSyncUnreachable catch (e) {
      _backoff(s, e.retryAfter);
    } finally {
      _changed();
    }
  }

  // ---- resume ------------------------------------------------------------

  /// Decides what Resume of [key] continues from. [local] is this device's
  /// saved session. Offline, or with sync off, that's always the local one.
  Future<PlaylistResumePlan> prepareResume(
    PlaylistSessionKey key, {
    required PlaylistSession? local,
    required bool Function() wanted,
    bool takeover = false,
  }) => _serial(() async {
    // Whatever an earlier Resume armed is decided again now.
    _launches.remove(key);
    final s = await _scope(key.server, key.user);
    if (!s.enabled) return const ResumeLocal();
    final t = transportFor(key.server, key.user);
    if (t == null) return const ResumeLocal();
    final epoch = s.epoch;
    try {
      final reply = await t.get(playlistSyncPath(key.playlist));
      if (!wanted() || s.epoch != epoch) return const ResumeLocal();
      final r = s.records[key.playlist];
      if (reply.status == 404) {
        if (r != null) {
          r
            ..revision = 0
            ..fence = 0
            ..remote = null;
          await _save(s, r);
        }
        return const ResumeLocal();
      }
      final j = reply.json;
      final view = j is Map ? PlaylistSyncView.parse(j['session']) : null;
      if (reply.status != 200 || view == null) return const ResumeLocal();
      if (j is Map && j['scope'] != s.scope) {
        await _rescope(s, t);
        return const ResumeLocal();
      }
      await _observe(s, view, hasLocal: local != null);
      final rec = s.records[key.playlist]!;
      if (!view.isActive) {
        final still = await store.load(key.server, key.user, key.playlist);
        return ResumeEnded(view, still);
      }
      if (!takeover && view.active && view.ownerId != await _device()) {
        return ResumePlayingElsewhere(view);
      }
      final inStep = local != null && rec.revision == view.revision && rec.problem == null;
      if (inStep) {
        _launch(key, _LaunchKind.claim, view.revision, takeover: takeover, chosen: view);
        return const ResumeLocal();
      }
      final remote = await _fetch(t, key, view);
      if (remote == null || !wanted()) return const ResumeLocal();
      _launch(key, _LaunchKind.claim, view.revision, takeover: takeover, remoteQueue: true, chosen: view);
      if (local != null && (rec.unsent || rec.problem != null)) {
        return ResumeConflict(remote, view, local);
      }
      return ResumeRemote(remote, view);
    } on PlaylistSyncUnreachable {
      return const ResumeLocal();
    }
  });

  Future<PlaylistSession?> _fetch(PlaylistSyncTransport t, PlaylistSessionKey key, PlaylistSyncView view) async {
    final digest = view.structure;
    if (digest == null) return null;
    final reply = await t.get('${playlistSyncPath(key.playlist)}/Structure?digest=$digest');
    if (reply.status != 200) return null;
    try {
      return playlistSyncSession(serverId: key.server, userId: key.user, view: view, structureBytes: reply.bytes);
    } on FormatException {
      return null;
    }
  }

  void _launch(
    PlaylistSessionKey key,
    _LaunchKind kind,
    int basis, {
    bool takeover = false,
    bool remoteQueue = false,
    PlaylistSyncView? chosen,
  }) {
    _launches[key] = _Launch(kind, basis, takeover: takeover, remoteQueue: remoteQueue, chosen: chosen, at: _clock());
  }

  /// Forgets what [prepareResume] armed for [key], when the user cancelled
  /// or nothing started.
  void cancelResume(PlaylistSessionKey key) => _launches.remove(key);

  /// Whether [key] has a takeover armed: Resume was prepared after the user
  /// chose to take over, or to keep this device's progress over the synced.
  bool takeoverArmed(PlaylistSessionKey key) => _launches[key]?.takeover ?? false;

  /// The user chose to resume [key] from this device's own progress over
  /// the synced [view]: once it starts, it replaces the synced session.
  void keepLocalOnResume(PlaylistSessionKey key, PlaylistSyncView view) {
    _launch(key, _LaunchKind.replace, view.revision, takeover: true, chosen: view);
  }

  // ---- sink --------------------------------------------------------------

  @override
  void started(PlaylistSessionKey key, PlaylistSession session, {required bool restored}) {
    // Only a Resume or Restart uses what its Resume prepared; a fresh Play
    // never inherits a takeover.
    final armed = _launches.remove(key);
    final launch = restored ? armed : null;
    _sink(() async {
      final s = await _scope(key.server, key.user);
      if (!s.enabled) return;
      final fresh = launch != null && _clock().difference(launch.at) < _launchTtl ? launch : null;
      var r = s.records[key.playlist];
      if (launch != null && launch.takeover && fresh == null) {
        // Confirmed too long ago to act on now: the user's choice is not
        // carried out, and they are told.
        _takeoverFailed(s, key.playlist, PlaylistTakeoverFailure.elsewhere, launch.chosen?.ownerName);
      }
      r?.takeoverBasis = null;
      if (r != null && (r.pending?.sent ?? false)) {
        // An earlier operation may have landed with its answer lost. It goes
        // first, as sent; this playback follows as ordinary progress, so a
        // takeover chosen for it is not carried out.
        if (fresh != null && fresh.takeover) {
          _takeoverFailed(s, key.playlist, PlaylistTakeoverFailure.elsewhere, fresh.chosen?.ownerName);
        }
        r
          ..playing = true
          ..dirty = true
          ..queueHash = playlistSyncQueueHash(session);
        // If that operation ends the session, this playback starts the next.
        if (r.isEnding) r.relaunch = (takeover: fresh?.takeover ?? false);
        await _markLocal(s, r, session);
        await _save(s, r);
        await _flushScope(s);
        return;
      }
      if (restored && fresh == null && (r == null || r.revision == 0)) {
        // A session kept only on this device stays here until imported.
        return;
      }
      r ??= s.records[key.playlist] = _Record(key.playlist);
      r
        ..playing = true
        ..queueHash = playlistSyncQueueHash(session)
        ..ending = null
        ..relaunch = null
        ..problem = null;
      if (fresh != null && fresh.remoteQueue) r.uploadedQueueHash = r.queueHash;
      final takeover = fresh?.takeover ?? false;
      // A queue edited here and not yet sent can't go with a claim (a claim
      // never changes the queue), so that start replaces the session
      // instead: the cursor never points into the old queue.
      final queueChanged = r.uploadedQueueHash != null && r.queueHash != r.uploadedQueueHash;
      if (restored && (fresh == null || fresh.kind == _LaunchKind.claim) && !queueChanged) {
        r.pending = await _withSession(s, r, 'claim', session,
            fields: {'expectRevision': fresh?.basis ?? r.revision, if (takeover) 'takeover': true}, structure: false);
      } else {
        final expect = fresh?.basis ?? r.remote?.revision ?? r.revision;
        r.pending = await _withSession(s, r, 'replace', session,
            fields: {'expectRevision': expect, if (expect == 0) 'basis': s.seq, if (takeover) 'takeover': true},
            structure: true);
      }
      final chosen = fresh?.chosen;
      // A start whose confirmed takeover went stale was already told.
      if (!takeover && launch?.takeover != true) r.pending?.announce = true;
      r.takeoverBasis = takeover && chosen != null && r.pending != null
          ? _TakeoverBasis(
              chosen,
              session.currentOccurrence,
              // A claim continues what is playing here; a replace is judged
              // against what the user chose over.
              r.pending!.op == 'claim' ? session.positionMs : chosen.positionMs,
              r.pending!.opId,
            )
          : null;
      r.dirty = false;
      await _markLocal(s, r, session);
      await _save(s, r);
      await _flushScope(s);
    });
  }

  @override
  void checkpointed(PlaylistSessionKey key, PlaylistSession session, {required bool playing}) {
    _sink(() async {
      final s = await _scope(key.server, key.user);
      final r = s.records[key.playlist];
      if (!s.enabled || r == null) return;
      r
        ..dirty = true
        ..playing = playing
        ..queueHash = playlistSyncQueueHash(session);
      // A waiting checkpoint not yet sent is replaced by the newer one.
      if (r.pending != null && !r.pending!.sent && r.pending!.op == 'checkpoint') r.pending = null;
      await _markLocal(s, r, session);
      await _save(s, r);
      await _flushScope(s);
    });
  }

  @override
  void completed(PlaylistSessionKey key) {
    _sink(() async {
      final s = await _scope(key.server, key.user);
      final r = s.records[key.playlist];
      if (!s.enabled || r == null || !r.owned) return;
      r
        ..ending = 'complete'
        ..dirty = false
        ..playing = false;
      if (r.pending != null && !r.pending!.sent && r.pending!.op == 'checkpoint') r.pending = null;
      await _save(s, r);
      await _flushScope(s);
    });
  }

  @override
  void dismissed(PlaylistSessionKey key, {bool takeover = false}) {
    _sink(() async {
      final s = await _scope(key.server, key.user);
      final r = s.records[key.playlist];
      // A first upload sent with its answer lost may have created it: the
      // dismissal waits behind it, for the revision its answer gives.
      final creating = r != null && (r.pending?.sent ?? false) && r.pending!.claims;
      if (!s.enabled || r == null || (r.revision <= 0 && r.remote == null && !creating)) return;
      // Only what the user saw is dismissed: newer progress from elsewhere
      // by the time this is sent stays.
      final seen = r.remote?.revision ?? r.revision;
      r
        ..ending = 'dismiss:$seen'
        ..endingTakeover = takeover
        ..dirty = false
        ..playing = false
        ..problem = null;
      if (r.pending != null && !r.pending!.sent) r.pending = null;
      await _save(s, r);
      await _flushScope(s);
    });
  }

  // ---- explicit actions --------------------------------------------------

  /// Uploads this account's sessions kept only on this device. Never
  /// overwrites a synced one: those come back as conflicts to resolve.
  /// Safe to run again.
  Future<({int imported, int conflicts, int skipped})> importLocal(String server, String user) async {
    // Builds on the account as it is now, with what is already synced known.
    await refresh(server, user);
    await _serial(() async {
      final s = await _scope(server, user);
      if (!s.enabled) return;
      for (final key in await store.keysFor(server, user)) {
        final existing = s.records[key.playlist];
        // Already synced, on its way, or known to exist on Moonbase: never
        // overwritten by an import.
        if (existing != null && (existing.revision > 0 || existing.pending != null || existing.remote != null)) continue;
        final PlaylistSession? local;
        try {
          local = await store.load(server, user, key.playlist);
        } on FormatException {
          continue;
        }
        if (local == null) continue;
        final r = s.records[key.playlist] = existing ?? _Record(key.playlist);
        r
          ..problem = null
          ..playing = false
          ..queueHash = playlistSyncQueueHash(local);
        // Same session, same operation: an interrupted import retried is
        // recognized as the same request.
        final opId = 'imp-${sha256.convert(utf8.encode('${s.scope}\u0000${s.seq}\u0000${local.encode()}')).toString().substring(0, 32)}';
        r.pending = await _withSession(s, r, 'replace', local,
            fields: {'expectRevision': 0, 'basis': s.seq},
            structure: true, opId: opId);
        await _markLocal(s, r, local);
        await _save(s, r);
      }
    });
    await refresh(server, user);
    var imported = 0, conflicts = 0, skipped = 0;
    final s = await _serial(() => _scope(server, user));
    for (final key in await store.keysFor(server, user)) {
      switch (statusOf(key)) {
        case PlaylistSyncStatus.synced || PlaylistSyncStatus.pending:
          imported++;
        case PlaylistSyncStatus.conflict || PlaylistSyncStatus.playingElsewhere || PlaylistSyncStatus.remote:
          conflicts++;
        default:
          skipped++;
      }
    }
    assert(s.loaded);
    return (imported: imported, conflicts: conflicts, skipped: skipped);
  }

  /// Replaces the synced session with this device's own progress. The
  /// explicit recovery action for a conflict or an ending elsewhere.
  Future<void> keepLocal(PlaylistSessionKey key) async {
    await _serial(() async {
      final s = await _scope(key.server, key.user);
      if (!s.enabled) return;
      final local = await store.load(key.server, key.user, key.playlist);
      if (local == null) return;
      final r = s.records[key.playlist] ??= _Record(key.playlist);
      final expect = r.remote?.revision ?? 0;
      r
        ..problem = null
        ..playing = false
        ..ending = null
        ..queueHash = playlistSyncQueueHash(local);
      r.pending = await _withSession(s, r, 'replace', local,
          fields: {'expectRevision': expect, if (expect == 0) 'basis': s.seq, 'takeover': true}, structure: true);
      await _markLocal(s, r, local);
      await _save(s, r);
    });
    await refresh(key.server, key.user);
  }

  /// Deletes every synced session of this account on Moonbase. Sessions
  /// saved on this device stay here, and nothing is uploaded again unless
  /// the user imports or plays.
  Future<bool> clearRemote(String server, String user) => _serial(() async {
    final s = await _scope(server, user);
    final t = transportFor(server, user);
    if (!s.enabled || t == null) return false;
    try {
      final reply = await t.post(playlistSyncClearPath, utf8.encode(jsonEncode({'scope': s.scope})));
      if (reply.status == 409) {
        await _rescope(s, t);
        return false;
      }
      final j = reply.json;
      if (reply.status != 200 || j is! Map) return false;
      s.epoch++;
      s.scope = j['scope'] as String?;
      s.seq = (j['seq'] as int?) ?? s.seq;
      _launches.removeWhere((k, _) => k.server == server && k.user == user);
      await _forgetAll(s);
      await _saveScope(s);
      _changed();
      return true;
    } on PlaylistSyncUnreachable {
      return false;
    }
  });

  /// Forgets in-flight launches and stops publishing for an account that
  /// is no longer signed in here.
  void signedOut(String server, String user) {
    _launches.removeWhere((k, _) => k.server == server && k.user == user);
    final s = _scopes['$server\u0000$user'];
    if (s != null) s.epoch++;
  }

  /// Waits for everything queued so far (tests).
  @visibleForTesting
  Future<void> idle() => _serial(() async {});
}
