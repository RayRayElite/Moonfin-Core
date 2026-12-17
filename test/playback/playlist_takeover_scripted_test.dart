// The takeover refresh rule, against a scripted in-memory Moonbase. Runs in
// ordinary CI: unlike playlist_takeover_basis_test.dart it needs no fixture
// binary, so the boundaries of "only the owner's routine progress moved" are
// always covered. The real-store tests stay the integration check.
//
// The fake keeps one session and answers like Moonbase's playlist session
// routes for the operations a takeover uses: revision-conditional claim and
// replace, the owner's checkpoint landing while a claim is on its way, and
// the read routes (state, list, head, queue).
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:moonfin/playback/playlist_session_sync.dart';
import 'package:moonfin/playback/playlist_sync_protocol.dart';
import 'package:moonfin/playback/playlist_sync_transport.dart';

const server = 'srv', user = 'u1', scope = 'scope-1', account = 'plex:m1:1';
const ownerId = 'dev-owner', ownerName = 'Windows';

PlaylistSessionKey key([String playlist = 'p1']) => (server: server, user: user, playlist: playlist);

/// A shuffled queue with a repeated item: occurrences 0 and 2 are both "a".
PlaylistSession mix({int current = 2, int ms = 0, String repeat = 'none', List<String>? ids, List<int>? active, bool shuffled = true}) {
  final items = ids ?? ['a', 'b', 'a', 'c'];
  return PlaylistSession(
    serverId: server,
    userId: user,
    playlistId: 'p1',
    playlistName: 'Mix',
    itemIds: items,
    activeOrder: active ?? [2, 0, 3, 1],
    originalOrder: List.generate(items.length, (i) => i),
    currentOccurrence: current,
    positionMs: ms,
    shuffled: shuffled,
    repeat: repeat,
  );
}

/// Moonbase's side: one synced session and the routes a takeover touches.
class _Moonbase {
  var structure = playlistSyncStructure(mix());
  var epoch = 1, revision = 1, fence = 1, seq = 1;
  var id = ownerId, name = ownerName;
  var state = 'active', active = true;
  var occurrence = 0, positionMs = 3000;
  var repeat = 'none';
  final posts = <Map<String, Object?>>[];

  /// Runs before a POST is handled: the owner's checkpoint landing while this
  /// device's claim is on its way.
  Future<void> Function(Map<String, Object?> body)? beforePost;

  List<int> get _structureBytes => utf8.encode(jsonEncode(structure));
  String get digest => sha256.convert(_structureBytes).toString();

  /// The owner's routine progress: the revision moves, nothing else does.
  void advance(int ms) {
    positionMs += ms;
    revision++;
  }

  /// The owner edited its queue.
  void editQueue(PlaylistSession next) {
    structure = playlistSyncStructure(next);
    revision++;
  }

  Map<String, Object?> view() {
    final ids = (structure['itemIds'] as List).cast<String>();
    final order = (structure['activeOrder'] as List).cast<int>();
    return {
      'playlistId': 'p1',
      'state': state,
      'epoch': epoch,
      'revision': revision,
      'fence': fence,
      'owner': {'id': id, 'name': name},
      'active': active,
      'structure': digest,
      'name': structure['name'],
      'occurrences': ids.length,
      'shuffled': structure['shuffled'],
      'position': order.indexOf(occurrence) + 1,
      'currentItemId': ids[occurrence],
      if (state == 'active')
        'cursor': {'occurrence': occurrence, 'positionMs': positionMs, 'repeat': repeat, 'playing': true},
      'updatedAt': DateTime(2026, 12, 6).millisecondsSinceEpoch,
    };
  }

  PlaylistSyncReply _json(int status, Object body) => PlaylistSyncReply(status, utf8.encode(jsonEncode(body)));
  PlaylistSyncReply _conflict(String code) => _json(409, {'code': code, 'session': view()});

  PlaylistSyncReply get(String path) {
    if (path == playlistSyncStatePath) {
      return _json(200, {'version': 1, 'scope': scope, 'account': account, 'seq': seq});
    }
    if (path.startsWith('$playlistSyncListPath?')) {
      return _json(200, {'scope': scope, 'items': [view()], 'next': ''});
    }
    if (path.startsWith('${playlistSyncPath('p1')}/Structure')) {
      return path.endsWith('digest=$digest') ? PlaylistSyncReply(200, _structureBytes) : _json(404, {'code': 'not_found'});
    }
    if (path == playlistSyncPath('p1')) return _json(200, {'scope': scope, 'session': view()});
    return _json(404, {'code': 'not_found'});
  }

  PlaylistSyncReply post(Map<String, Object?> b) {
    posts.add(b);
    final op = b['op'];
    final device = (b['device'] as Map)['id'] as String;
    final deviceName = (b['device'] as Map)['name'] as String;
    final expect = b['expectRevision'] as int? ?? 0;
    final cursor = b['cursor'] as Map?;
    if (op == 'claim' || op == 'replace') {
      if (expect != revision) return _conflict('revision_mismatch');
      if (state == 'active' && active && id != device && b['takeover'] != true) return _conflict('owner_active');
      fence++;
      id = device;
      name = deviceName;
      if (op == 'replace') structure = (b['structure'] as Map).cast<String, Object?>();
      occurrence = cursor!['occurrence'] as int;
      positionMs = cursor['positionMs'] as int;
      repeat = cursor['repeat'] as String;
      revision++;
      seq++;
      return _json(200, {'result': {'revision': revision, 'fence': fence}, 'session': view(), 'seq': seq});
    }
    if (op == 'checkpoint') {
      if (b['fence'] != fence) return _conflict('fence_mismatch');
      if (expect != revision) return _conflict('revision_mismatch');
      occurrence = cursor!['occurrence'] as int;
      positionMs = cursor['positionMs'] as int;
      repeat = cursor['repeat'] as String;
      revision++;
      return _json(200, {'result': {'revision': revision, 'fence': fence}, 'session': view(), 'seq': seq});
    }
    return _json(400, {'code': 'invalid'});
  }
}

class _Transport implements PlaylistSyncTransport {
  _Transport(this.mb);
  final _Moonbase mb;
  var online = true;
  final posts = <Map<String, Object?>>[];

  @override
  Future<PlaylistSyncLimits?> capability() async {
    if (!online) throw const PlaylistSyncUnreachable();
    return PlaylistSyncLimits.fromPing({
      'playlistSessionsV1': {
        'version': 1,
        'limits': {
          'maxOccurrences': 10000,
          'maxStructureBytes': 2 << 20,
          'maxCursorBytes': 4096,
          'maxSessions': 256,
          'maxPageSize': 100,
          'activeWindowMs': 90000,
        },
      },
    });
  }

  @override
  Future<PlaylistSyncReply> get(String path, {String? ifNoneMatch}) async {
    if (!online) throw const PlaylistSyncUnreachable();
    return mb.get(path);
  }

  @override
  Future<PlaylistSyncReply> post(String path, List<int> body) async {
    final b = (jsonDecode(utf8.decode(body)) as Map).cast<String, Object?>();
    posts.add(b);
    if (mb.beforePost != null) await mb.beforePost!(b);
    if (!online) throw const PlaylistSyncUnreachable();
    return mb.post(b);
  }
}

/// The device that takes over: a real sync and checkpoint coordinator over an
/// in-memory store, as Fire TV is in the integration tests.
class _Device {
  _Device(_Moonbase mb)
    : store = PlaylistSessionStore(NativeDatabase.memory()),
      transport = _Transport(mb) {
    sync = PlaylistSessionSync(store, transportFor: (s, u) => transport, deviceName: 'FireTV', clock: () => now);
    checkpoints = PlaylistSessionCheckpoint(store, sync: sync);
  }

  var now = DateTime(2026, 12, 6, 12);
  final PlaylistSessionStore store;
  final _Transport transport;
  late PlaylistSessionSync sync;
  late PlaylistSessionCheckpoint checkpoints;
  PlaylistCheckpointIntent? intent;

  Future<void> play(PlaylistSession s, {bool restored = false}) async {
    intent = checkpoints.beginIntent(s.key, restored: restored);
    expect(await checkpoints.started(intent!, s), isTrue);
    await sync.idle();
  }

  Future<void> tick(PlaylistSession s) async {
    await checkpoints.checkpoint(intent!, s);
    await sync.idle();
  }

  Future<PlaylistSession?> local() => store.load(server, user, 'p1');
  PlaylistSyncStatus get status => sync.statusOf(key());

  void reconnect() {
    transport.online = true;
    now = now.add(const Duration(minutes: 10));
  }

  Future<PlaylistResumePlan> resume({bool takeover = true}) async =>
      sync.prepareResume(key(), local: await local(), wanted: () => true, takeover: takeover);

  Future<PlaylistSession> resumeRemote() async {
    await sync.refresh(server, user);
    final plan = await resume();
    expect(plan, isA<ResumeRemote>());
    return (plan as ResumeRemote).session;
  }
}

bool _claim(Map<String, Object?> b) => b['op'] == 'claim';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late _Moonbase mb;
  late _Device b;
  late List<PlaylistTakeoverNotice> notices;

  setUp(() async {
    mb = _Moonbase();
    b = _Device(mb);
    addTearDown(b.store.close);
    expect(await b.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    notices = [];
    final sub = b.sync.takeoverNotices.listen(notices.add);
    addTearDown(sub.cancel);
  });

  /// The owner checkpoints just before each of this device's first [races]
  /// claims, [stepMs] further on each time.
  void owner(int races, {int stepMs = 20000, void Function()? change}) {
    var claims = 0;
    mb.beforePost = (body) async {
      if (!_claim(body)) return;
      claims++;
      if (claims <= races) {
        change == null ? mb.advance(stepMs) : change();
      }
    };
  }

  Future<void> expectTakenOver(PlaylistSession played, {required int claims}) async {
    expect(notices, isEmpty);
    expect(mb.id, isNot(ownerId), reason: 'the takeover landed');
    expect(mb.name, 'FireTV');
    expect(mb.fence, 2);
    expect(mb.occurrence, played.currentOccurrence);
    expect(b.status, PlaylistSyncStatus.synced);
    expect(b.transport.posts.where(_claim), hasLength(claims));
  }

  Future<void> expectRefused({required int claims, PlaylistTakeoverFailure failure = PlaylistTakeoverFailure.elsewhere, String? owner = ownerName}) async {
    expect(b.transport.posts.where(_claim), hasLength(claims), reason: 'no endless retries');
    expect(notices, hasLength(1), reason: 'the user is told');
    expect(notices.single.failure, failure);
    expect(notices.single.ownerName, owner);
    expect(b.status, isNot(PlaylistSyncStatus.synced));
    // The owner was never fenced by this device.
    expect(mb.fence, 1);
    expect(mb.id, ownerId);
  }

  group('a takeover claim refused for a moved revision', () {
    test('CONTROL: a quiet owner is claimed on the first attempt', () async {
      final taken = await b.resumeRemote();
      await b.play(taken, restored: true);
      await expectTakenOver(taken, claims: 1);
    });

    test('0 ms of progress (only the revision moved) is absorbed with one rebuilt claim', () async {
      final taken = await b.resumeRemote();
      owner(1, change: () => mb.advance(0));
      await b.play(taken, restored: true);
      await expectTakenOver(taken, claims: 2);
      final claims = b.transport.posts.where(_claim).toList();
      expect(claims.last['takeover'], true);
      expect(claims.last['opId'], isNot(claims.first['opId']));
      expect(claims.last['expectRevision'], greaterThan(claims.first['expectRevision'] as int));
      // The claim never writes a queue or a different occurrence.
      expect(claims.last.containsKey('structure'), isFalse);
      expect((claims.last['cursor'] as Map)['occurrence'], taken.currentOccurrence);
      expect((claims.last['cursor'] as Map)['positionMs'], taken.positionMs);
    });

    test('exactly 120 000 ms of owner progress is still absorbed', () async {
      final taken = await b.resumeRemote();
      owner(1, stepMs: 120000);
      await b.play(taken, restored: true);
      await expectTakenOver(taken, claims: 2);
    });

    test('120 001 ms is refused: told, no second claim, owner untouched', () async {
      final taken = await b.resumeRemote();
      owner(1, stepMs: 120001);
      await b.play(taken, restored: true);
      await expectRefused(claims: 1);
      expect(mb.positionMs, 3000 + 120001);
    });

    test('the owner seeking backward is refused', () async {
      final taken = await b.resumeRemote();
      owner(1, change: () {
        mb.positionMs -= 1000;
        mb.revision++;
      });
      await b.play(taken, restored: true);
      await expectRefused(claims: 1);
    });

    test('progress is measured from what the user chose, not cumulatively per refresh', () async {
      final taken = await b.resumeRemote();
      // 50 s, 50 s and 50 s: each step is routine, but 150 s since the choice is not.
      owner(3, stepMs: 50000);
      await b.play(taken, restored: true);
      await expectRefused(claims: 3);
      expect(mb.positionMs, 3000 + 150000);
    });

    test('three consecutive races are absorbed with at most four claims', () async {
      final taken = await b.resumeRemote();
      owner(3, stepMs: 10000);
      await b.play(taken, restored: true);
      await expectTakenOver(taken, claims: 4);
    });

    test('a fourth consecutive race ends the takeover: bounded, told, owner untouched', () async {
      final taken = await b.resumeRemote();
      owner(4, stepMs: 10000);
      await b.play(taken, restored: true);
      await expectRefused(claims: 4);
    });

    test('the owner changing to another occurrence is refused', () async {
      final taken = await b.resumeRemote();
      owner(1, change: () {
        mb.occurrence = 1;
        mb.positionMs = 3000;
        mb.revision++;
      });
      await b.play(taken, restored: true);
      await expectRefused(claims: 1);
    });

    test('the owner turning repeat on is refused', () async {
      final taken = await b.resumeRemote();
      owner(1, change: () {
        mb.repeat = 'all';
        mb.positionMs += 5000;
        mb.revision++;
      });
      await b.play(taken, restored: true);
      await expectRefused(claims: 1);
    });

    test('the owner editing the queue is refused', () async {
      final taken = await b.resumeRemote();
      owner(1, change: () => mb.editQueue(mix(ids: ['a', 'b', 'a', 'c', 'd'], active: [2, 0, 3, 1, 4])));
      await b.play(taken, restored: true);
      await expectRefused(claims: 1);
    });

    test('the owner turning shuffle off is refused', () async {
      final taken = await b.resumeRemote();
      owner(1, change: () => mb.editQueue(mix(active: [0, 1, 2, 3], shuffled: false)));
      await b.play(taken, restored: true);
      await expectRefused(claims: 1);
    });

    test('another device claiming first (new owner and fence) is refused', () async {
      final taken = await b.resumeRemote();
      owner(1, change: () {
        mb.id = 'dev-third';
        mb.name = 'Phone';
        mb.fence++;
        mb.positionMs += 2000;
        mb.revision++;
      });
      await b.play(taken, restored: true);
      expect(b.transport.posts.where(_claim), hasLength(1));
      expect(notices.single.failure, PlaylistTakeoverFailure.elsewhere);
      expect(notices.single.ownerName, 'Phone');
      expect(mb.id, 'dev-third');
      expect(mb.fence, 2, reason: 'nothing claimed over the other device');
      expect(b.status, isNot(PlaylistSyncStatus.synced));
    });

    test('a session that ended meanwhile is reported as ended', () async {
      final taken = await b.resumeRemote();
      owner(1, change: () {
        mb.state = 'completed';
        mb.revision++;
      });
      await b.play(taken, restored: true);
      await expectRefused(claims: 1, failure: PlaylistTakeoverFailure.ended);
    });

    test('a claim for another occurrence than the one chosen is not refreshed', () async {
      final taken = await b.resumeRemote();
      // The session that actually starts here is on occurrence 1; the head
      // the user chose, and the owner, are on occurrence 0.
      final other = mix(current: 1, ms: 3000);
      expect(other.currentOccurrence, isNot(taken.currentOccurrence));
      owner(1, stepMs: 1000);
      await b.play(other, restored: true);
      await expectRefused(claims: 1);
      expect(mb.occurrence, 0);
    });

    test('an ordinary Play (not restored) never inherits the takeover', () async {
      await b.resumeRemote();
      await b.play(mix(current: 1, ms: 500));
      expect(b.transport.posts.where((p) => p['takeover'] == true), isEmpty);
      expect(mb.id, ownerId, reason: 'a fresh Play does not take over');
    });
  });

  group('keep this device\'s progress over the synced session', () {
    /// This device played on its own while offline; the owner played on.
    Future<(ResumeConflict, PlaylistSession)> conflict() async {
      await b.sync.refresh(server, user);
      b.transport.online = false;
      await b.play(mix(current: 1, ms: 5000));
      b.reconnect();
      await b.sync.refresh(server, user);
      final plan = await b.resume();
      expect(plan, isA<ResumeConflict>());
      return (plan as ResumeConflict, plan.local);
    }

    test('after routine owner checkpoints the replacement lands with this device\'s own queue and position', () async {
      final (plan, mine) = await conflict();
      b.sync.keepLocalOnResume(key(), plan.view);
      mb.advance(20000);
      await b.play(mine, restored: true);
      expect(notices, isEmpty);
      expect(mb.name, 'FireTV');
      expect(mb.occurrence, 1);
      expect(mb.positionMs, 5000);
      expect(b.status, PlaylistSyncStatus.synced);
    });

    test('a failed replacement after the owner changed the queue is told and changes nothing', () async {
      final (plan, mine) = await conflict();
      b.sync.keepLocalOnResume(key(), plan.view);
      mb.editQueue(mix(ids: ['a', 'b', 'a', 'c', 'd'], active: [2, 0, 3, 1, 4]));
      final before = (mb.revision, mb.fence, mb.digest, mb.positionMs);
      await b.play(mine, restored: true);
      expect(notices, hasLength(1));
      expect(notices.single.failure, PlaylistTakeoverFailure.elsewhere);
      expect(notices.single.ownerName, ownerName);
      expect((mb.revision, mb.fence, mb.digest, mb.positionMs), before, reason: 'Moonbase unchanged');
      expect(mb.id, ownerId);
      // The progress stays here, local, with its own queue.
      final local = await b.local();
      expect(local!.currentOccurrence, 1);
      expect(local.positionMs, 5000);
      expect(local.itemIds, hasLength(4));
      expect(b.status, isNot(PlaylistSyncStatus.synced));
      expect(b.transport.posts.where((p) => p['op'] == 'replace' && p['takeover'] == true), hasLength(1), reason: 'not retried');
    });

    test('a failed replacement after the owner jumped far on is told and changes nothing', () async {
      final (plan, mine) = await conflict();
      b.sync.keepLocalOnResume(key(), plan.view);
      mb.advance(120001);
      final before = (mb.revision, mb.fence, mb.positionMs);
      await b.play(mine, restored: true);
      expect(notices.single.failure, PlaylistTakeoverFailure.elsewhere);
      expect((mb.revision, mb.fence, mb.positionMs), before);
      expect(mb.id, ownerId);
      expect((await b.local())!.positionMs, 5000);
    });

    test('a failed replacement after the owner moved to another occurrence is told and changes nothing', () async {
      final (plan, mine) = await conflict();
      b.sync.keepLocalOnResume(key(), plan.view);
      mb.occurrence = 2;
      mb.positionMs = 100;
      mb.revision++;
      await b.play(mine, restored: true);
      expect(notices.single.failure, PlaylistTakeoverFailure.elsewhere);
      expect(mb.id, ownerId);
      expect(mb.occurrence, 2);
    });
  });

  group('playback started here while another device holds the session', () {
    /// Only [notices] of this kind matter here.
    List<PlaylistTakeoverNotice> held() => notices
        .where((n) => n.failure == PlaylistTakeoverFailure.held)
        .toList();

    Future<void> expectHeldOnce({String owner = ownerName}) async {
      expect(held(), hasLength(1), reason: 'the user is told, once');
      expect(held().single.ownerName, owner);
      expect(notices, hasLength(1), reason: 'and only that');
      expect(mb.id, ownerId, reason: 'the owner keeps the session');
      expect(mb.fence, 1, reason: 'and was never fenced');
      expect(b.status, isNot(PlaylistSyncStatus.synced));
    }

    test('a fresh Play refused with owner_active is told, not retried, and ownership stays', () async {
      await b.sync.refresh(server, user);
      await b.play(mix(current: 1, ms: 700));
      await expectHeldOnce();
      expect(
        b.transport.posts.where((p) => p['op'] == 'replace'),
        hasLength(1),
      );
      expect(
        b.transport.posts.where((p) => p['takeover'] == true),
        isEmpty,
        reason: 'no takeover is attempted',
      );
      // Playback here goes on locally and never reaches Moonbase.
      b.transport.posts.clear();
      await b.tick(mix(current: 1, ms: 9000));
      expect(b.transport.posts, isEmpty);
      expect((await b.local())!.positionMs, 9000);
      expect(mb.positionMs, 3000);
    });

    test('a fresh Play refused because the owner checkpointed since the last read is told too', () async {
      await b.sync.refresh(server, user);
      mb.advance(20000);
      await b.play(mix(current: 1, ms: 700));
      await expectHeldOnce();
      expect(
        b.transport.posts.where((p) => p['op'] == 'replace'),
        hasLength(1),
      );
    });

    test('a fresh Play over a session whose owner is no longer playing is not told: it just starts', () async {
      mb.active = false;
      await b.sync.refresh(server, user);
      await b.play(mix(current: 1, ms: 700));
      expect(notices, isEmpty);
      expect(mb.name, 'FireTV');
      expect(b.status, PlaylistSyncStatus.synced);
    });

    test('a fresh Play when nothing is synced yet is not told', () async {
      mb.state = 'completed';
      await b.sync.refresh(server, user);
      await b.play(mix(current: 1, ms: 700));
      expect(held(), isEmpty);
    });

    test('a stale revision with an idle owner is a conflict for the user to choose, without a toast', () async {
      mb.active = false;
      await b.sync.refresh(server, user);
      mb.advance(1000);
      await b.play(mix(current: 1, ms: 700));
      expect(notices, isEmpty);
      expect(mb.id, ownerId);
    });

    test('a Restart refused with owner_active (the owner began playing after the plan) is told', () async {
      mb.active = false;
      await b.sync.refresh(server, user);
      final plan = await b.resume(takeover: false);
      expect(plan, isA<ResumeRemote>());
      mb.active = true;
      await b.play((plan as ResumeRemote).session, restored: true);
      await expectHeldOnce();
      expect(b.transport.posts.where(_claim), hasLength(1));
    });

    test('a Restart that lands is not told', () async {
      mb.active = false;
      await b.sync.refresh(server, user);
      final plan = await b.resume(takeover: false);
      await b.play((plan as ResumeRemote).session, restored: true);
      expect(notices, isEmpty);
      expect(mb.name, 'FireTV');
      expect(b.status, PlaylistSyncStatus.synced);
    });

    test(
      'a refused takeover is told as a takeover, never also as held',
      () async {
        final taken = await b.resumeRemote();
        owner(1, stepMs: 120001);
        await b.play(taken, restored: true);
        expect(notices.map((n) => n.failure), [
          PlaylistTakeoverFailure.elsewhere,
        ]);
      },
    );

    test(
      'a confirmed takeover that started too late is told once, as a takeover',
      () async {
        final taken = await b.resumeRemote();
        b.now = b.now.add(const Duration(minutes: 6));
        await b.play(taken, restored: true);
        await b.sync.idle();
        expect(notices.map((n) => n.failure), [
          PlaylistTakeoverFailure.elsewhere,
        ]);
      },
    );

    test('sync turned off: nothing is sent and nothing is told', () async {
      await b.sync.refresh(server, user);
      expect(
        await b.sync.setEnabled(server, user, false),
        PlaylistSyncAvailability.off,
      );
      b.transport.posts.clear();
      await b.play(mix(current: 1, ms: 700));
      expect(b.transport.posts, isEmpty);
      expect(notices, isEmpty);
    });

    test('a playback that failed to initialize (superseded intent) sends nothing and tells nothing', () async {
      await b.sync.refresh(server, user);
      final stale = b.checkpoints.beginIntent(key(), restored: false);
      b.checkpoints.beginIntent(key(), restored: false);
      expect(await b.checkpoints.started(stale, mix(current: 1)), isFalse);
      await b.sync.idle();
      expect(b.transport.posts, isEmpty);
      expect(notices, isEmpty);
    });

    test(
      'an answer that arrives after the playback stopped is not told',
      () async {
        await b.sync.refresh(server, user);
        b.transport.online = false;
        await b.play(mix(current: 1, ms: 700));
        await b.checkpoints.finish(b.intent!, mix(current: 1, ms: 5000));
        await b.sync.idle();
        b.reconnect();
        b.now = b.now.subtract(const Duration(minutes: 9));
        await b.sync.refresh(server, user);
        expect(notices, isEmpty);
      },
    );

    test('a start that waited out an outage past the confirmation window is not told', () async {
      await b.sync.refresh(server, user);
      b.transport.online = false;
      await b.play(mix(current: 1, ms: 700));
      b.reconnect(); // ten minutes on
      await b.sync.refresh(server, user);
      expect(notices, isEmpty);
      expect(mb.id, ownerId);
    });

    test('a start that waited out a brief outage is told once, however often Moonbase is read after', () async {
      await b.sync.refresh(server, user);
      b.transport.online = false;
      await b.play(mix(current: 1, ms: 700));
      b.transport.online = true;
      b.now = b.now.add(const Duration(minutes: 2));
      await b.sync.refresh(server, user);
      await b.sync.refresh(server, user);
      b.now = b.now.add(const Duration(minutes: 2));
      await b.sync.refresh(server, user);
      await expectHeldOnce();
    });
  });
}
