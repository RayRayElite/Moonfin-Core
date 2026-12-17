// Two-device playlist session sync against Moonbase's real playlist session
// store, served on the loopback interface by its test fixture
// (Plugin repository: Go/tools/playlistsync-fixture). Each device has its own
// local store and checkpoint coordinator. Set MOONFIN_PLAYLIST_SYNC_FIXTURE
// to the fixture binary; without it these tests are skipped, and with it set
// to a missing file they fail.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:moonfin/playback/playlist_session_sync.dart';
import 'package:moonfin/playback/playlist_sync_protocol.dart';
import 'package:moonfin/playback/playlist_sync_transport.dart';

final _fixturePath = Platform.environment['MOONFIN_PLAYLIST_SYNC_FIXTURE'] ?? '';

class _Fixture {
  _Fixture(this.process, this.base, this.dir);
  final Process process;
  final Uri base;
  final Directory dir;

  static Future<_Fixture> start() async {
    final dir = await Directory.systemTemp.createTemp('playlist-sync-');
    Process? p;
    try {
      p = await Process.start(_fixturePath, ['-dir', dir.path]);
      final line = await p.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((l) => l.startsWith('LISTEN '))
          .timeout(const Duration(seconds: 20));
      unawaited(p.stderr.drain<void>());
      return _Fixture(p, Uri.parse('http://${line.substring(7)}'), dir);
    } catch (_) {
      // Never leave a fixture running, or its folder, when it didn't start.
      if (p != null) {
        p.kill();
        await p.exitCode;
      }
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> control(String path) async {
    final c = HttpClient();
    try {
      final res = await (await c.postUrl(base.resolve(path))).close();
      await res.drain<void>();
      expect(res.statusCode, inInclusiveRange(200, 299), reason: 'fixture accepted $path');
    } finally {
      c.close();
    }
  }

  Future<void> stop() async {
    process.kill();
    await process.exitCode;
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }
}

/// A device's connection to the fixture as one account. [online] false makes
/// every request fail as unreachable; [posts] records what was sent.
class _LoopbackTransport implements PlaylistSyncTransport {
  _LoopbackTransport(this.fx, this.account);
  final _Fixture fx;
  String account;
  bool online = true;
  bool supported = true;

  /// The next request reaches Moonbase but its answer is lost on the way back.
  bool loseNextReply = false;

  /// Requests whose path matches fail as unreachable.
  bool Function(String path)? dropWhen;

  /// Answers in Moonbase's place when it returns a reply.
  PlaylistSyncReply? Function(String method, String path)? answer;
  final posts = <String>[];
  int requests = 0;

  /// Every request as "METHOD path", and the bytes each way.
  final log = <String>[];
  int bytesOut = 0, bytesIn = 0;

  Future<PlaylistSyncReply> _send(String method, String path, List<int>? body, {String? ifNoneMatch}) async {
    requests++;
    if (!online || (dropWhen?.call(path) ?? false)) throw const PlaylistSyncUnreachable();
    log.add('$method $path');
    if (answer?.call(method, path) case final reply?) return reply;
    bytesOut += body?.length ?? 0;
    final c = HttpClient();
    try {
      final req = await c.openUrl(method, fx.base.resolve(path));
      req.headers.set('X-Test-Account', account);
      if (ifNoneMatch != null) req.headers.set('If-None-Match', ifNoneMatch);
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.add(body);
      }
      final res = await req.close();
      final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      bytesIn += bytes.length;
      if (loseNextReply) {
        loseNextReply = false;
        online = false;
        throw const PlaylistSyncUnreachable();
      }
      return PlaylistSyncReply(res.statusCode, bytes, etag: res.headers.value('etag'));
    } finally {
      c.close();
    }
  }

  @override
  Future<PlaylistSyncLimits?> capability() async {
    if (!supported) return null;
    final r = await _send('GET', '/Moonfin/Ping', null);
    return PlaylistSyncLimits.fromPing(r.json);
  }

  @override
  Future<PlaylistSyncReply> get(String path, {String? ifNoneMatch}) => _send('GET', path, null, ifNoneMatch: ifNoneMatch);

  @override
  Future<PlaylistSyncReply> post(String path, List<int> body) {
    posts.add(utf8.decode(body));
    return _send('POST', path, body);
  }
}

const server = 'srv', user = 'u1', account1 = 'plex:m1:1';

class _Device {
  _Device(this.name, _Fixture fx, {String account = account1, PlaylistSessionStore? store})
    : store = store ?? PlaylistSessionStore(NativeDatabase.memory()),
      transport = _LoopbackTransport(fx, account) {
    sync = PlaylistSessionSync(this.store, transportFor: (s, u) => transport, originFor: (s, u) => origin, deviceName: name, clock: () => now);
    checkpoints = PlaylistSessionCheckpoint(this.store, sync: sync);
  }

  final String name;
  /// The Moonbase this device is pointed at (sync origin); null elsewhere.
  String? origin = 'fixture-a';
  DateTime now = DateTime.now();
  final PlaylistSessionStore store;
  final _LoopbackTransport transport;
  late PlaylistSessionSync sync;
  late PlaylistSessionCheckpoint checkpoints;
  PlaylistCheckpointIntent? intent;

  /// A successful playback start of [s], as the checkpoint coordinator commits it.
  Future<void> play(PlaylistSession s, {bool restored = false}) async {
    intent = checkpoints.beginIntent(s.key, restored: restored);
    expect(await checkpoints.started(intent!, s), isTrue);
    await sync.idle();
  }

  Future<void> tick(PlaylistSession s) async {
    await checkpoints.checkpoint(intent!, s);
    await sync.idle();
  }

  Future<void> stop(PlaylistSession s) async {
    await checkpoints.finish(intent!, s);
    await sync.idle();
  }

  Future<PlaylistSession?> local(String playlist) => store.load(server, user, playlist);

  PlaylistSyncStatus status(String playlist) => sync.statusOf(key(playlist));

  Future<void> refresh() => sync.refresh(server, user);

  /// Back online once the retry backoff from the failed requests has passed.
  void reconnect() {
    transport.online = true;
    now = now.add(const Duration(minutes: 10));
  }

  Future<void> dispose() => store.close();
}

PlaylistSessionKey key(String playlist) => (server: server, user: user, playlist: playlist);

/// A shuffled queue with a repeated item: occurrences 0 and 2 are both "a".
PlaylistSession mix({int current = 2, int ms = 0, String repeat = 'none', String playlist = 'p1', List<String>? ids, List<int>? active}) {
  final items = ids ?? ['a', 'b', 'a', 'c'];
  return PlaylistSession(
    serverId: server,
    userId: user,
    playlistId: playlist,
    playlistName: 'Mix',
    itemIds: items,
    activeOrder: active ?? [2, 0, 3, 1],
    originalOrder: List.generate(items.length, (i) => i),
    currentOccurrence: current,
    positionMs: ms,
    shuffled: true,
    repeat: repeat,
  );
}

void expectSame(PlaylistSession a, PlaylistSession b) {
  expect(a.itemIds, b.itemIds);
  expect(a.activeOrder, b.activeOrder);
  expect(a.originalOrder, b.originalOrder);
  expect(a.currentOccurrence, b.currentOccurrence);
  expect(a.positionMs, b.positionMs);
  expect(a.shuffled, b.shuffled);
  expect(a.repeat, b.repeat);
  expect(a.playlistName, b.playlistName);
}

Future<PlaylistSession> _resumeRemote(_Device d, String playlist, {bool takeover = false}) async {
  final plan = await d.sync.prepareResume(key(playlist), local: await d.local(playlist), wanted: () => true, takeover: takeover);
  expect(plan, isA<ResumeRemote>(), reason: '${d.name} resume plan');
  return (plan as ResumeRemote).session;
}

/// What Resume plays on [d]: its own session when in step, else the synced one.
Future<PlaylistSession> _resume(_Device d, String playlist) async {
  final local = await d.local(playlist);
  final plan = await d.sync.prepareResume(key(playlist), local: local, wanted: () => true);
  return switch (plan) {
    ResumeLocal() => local!,
    ResumeRemote(:final session) => session,
    _ => throw StateError('${d.name}: unexpected $plan'),
  };
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final skip = _fixturePath.isEmpty ? 'MOONFIN_PLAYLIST_SYNC_FIXTURE not set' : null;
  if (skip == null && !File(_fixturePath).existsSync()) {
    test('the configured playlist sync fixture exists', () {
      fail('MOONFIN_PLAYLIST_SYNC_FIXTURE is set, but $_fixturePath does not exist');
    });
    return;
  }
  late _Fixture fx;
  late _Device a, b;

  setUp(() async {
    if (skip != null) return;
    fx = await _Fixture.start();
    addTearDown(fx.stop);
    a = _Device('Windows', fx);
    addTearDown(a.dispose);
    b = _Device('FireTV', fx);
    addTearDown(b.dispose);
    for (final d in [a, b]) {
      expect(await d.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    }
  });

  test('sync tied to one Moonbase turns itself off, keeping the sessions, when the Moonbase changes', () async {
    if (skip != null) return;
    a.origin = 'fixture-a';
    expect(await a.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await a.play(mix());
    await a.stop(mix(current: 2, ms: 5000));
    expect(a.status('p1'), PlaylistSyncStatus.synced);
    final sent = a.transport.posts.length;

    // The user points the app at another Moonbase: nothing is sent there.
    a.origin = 'fixture-b';
    expect(await a.sync.availability(server, user), PlaylistSyncAvailability.identityChanged);
    await a.sync.refresh(server, user);
    expect(a.transport.posts.length, sent);
    expect(a.status('p1'), PlaylistSyncStatus.off);
    expect(await a.store.customSelect('SELECT count(*) AS n FROM playlist_checkpoints').getSingle().then((r) => r.read<int>('n')), 1);

    // Sync is only back after the user turns it on for the new Moonbase.
    expect(await a.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    final again = await a.store.customSelect('SELECT origin FROM playlist_sync_scopes').getSingle();
    expect(again.read<String>('origin'), 'fixture-b');
  });

  test('choosing no Moonbase pauses sync without forgetting it', () async {
    if (skip != null) return;
    a.origin = 'fixture-a';
    expect(await a.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await a.play(mix());
    await a.stop(mix(current: 2, ms: 5000));
    final sent = a.transport.posts.length;

    a.origin = 'off';
    await a.sync.availability(server, user);
    await a.sync.refresh(server, user);
    expect(a.transport.posts.length, sent);

    a.origin = 'fixture-a';
    expect(await a.sync.availability(server, user), PlaylistSyncAvailability.on);
    expect(a.status('p1'), PlaylistSyncStatus.synced);
  });

  test('an account synced without a recorded origin must opt in again', () async {
    if (skip != null) return;
    a.origin = null;
    await a.sync.setEnabled(server, user, true); // no origin recorded
    a.origin = 'fixture-b';
    expect(await a.sync.availability(server, user), PlaylistSyncAvailability.identityChanged);
  });

  test('stop on one device, resume the exact session on the other, and back', () async {
    final start = mix();
    await a.play(start);
    await a.tick(mix(current: 3, ms: 61000, repeat: 'all'));
    await a.stop(mix(current: 3, ms: 62000, repeat: 'all'));
    expect(a.status('p1'), PlaylistSyncStatus.synced);

    await b.refresh();
    expect(b.sync.remoteOnly(server, user, {}).map((v) => v.playlistId), ['p1']);
    expect(b.status('p1'), isNot(PlaylistSyncStatus.off));
    final atB = await _resumeRemote(b, 'p1');
    expectSame(atB, mix(current: 3, ms: 62000, repeat: 'all'));
    // The repeated item keeps its own slot.
    expect(atB.itemIds[atB.currentOccurrence], 'c');

    await b.play(atB, restored: true);
    expect(b.status('p1'), PlaylistSyncStatus.synced);
    await b.tick(mix(current: 1, ms: 5000, repeat: 'all'));
    await b.stop(mix(current: 1, ms: 7000, repeat: 'all'));

    await a.refresh();
    expect(a.status('p1'), PlaylistSyncStatus.remote);
    final atA = await _resumeRemote(a, 'p1');
    expectSame(atA, mix(current: 1, ms: 7000, repeat: 'all'));
    await a.play(atA, restored: true);
    expect(a.status('p1'), PlaylistSyncStatus.synced);
    expectSame((await a.local('p1'))!, atA);
  }, skip: skip);

  test('ordinary checkpoints carry no queue; queue edits do', () async {
    await a.play(mix());
    a.transport.posts.clear();
    await a.tick(mix(current: 0, ms: 20000));
    await a.tick(mix(current: 0, ms: 40000));
    expect(a.transport.posts, hasLength(2));
    for (final p in a.transport.posts) {
      expect(p, isNot(contains('itemIds')));
      expect(utf8.encode(p).length, lessThan(4096));
    }
    // An edit adds an occurrence of "d" and plays it.
    final edited = mix(current: 4, ids: ['a', 'b', 'a', 'c', 'd'], active: [2, 0, 4, 3, 1]);
    await a.tick(edited);
    expect(a.transport.posts.last, contains('itemIds'));
    await b.refresh();
    expect(b.status('p1'), PlaylistSyncStatus.playingElsewhere);
    expectSame(await _resumeRemote(b, 'p1', takeover: true), edited);
  }, skip: skip);

  test('taking over an active session needs confirmation and leaves the old owner playing locally', () async {
    await a.play(mix());
    await a.tick(mix(current: 0, ms: 3000));
    await b.refresh();
    expect(b.status('p1'), PlaylistSyncStatus.playingElsewhere);
    final plan = await b.sync.prepareResume(key('p1'), local: null, wanted: () => true);
    expect(plan, isA<ResumePlayingElsewhere>());
    expect((plan as ResumePlayingElsewhere).view.ownerName, 'Windows');

    final taken = await _resumeRemote(b, 'p1', takeover: true);
    await b.play(taken, restored: true);
    expect(b.status('p1'), PlaylistSyncStatus.synced);

    // The old owner's next save is refused; its own progress stays.
    await a.tick(mix(current: 3, ms: 9000));
    expect(a.status('p1'), PlaylistSyncStatus.conflict);
    expect((await a.local('p1'))!.positionMs, 9000);
    await a.refresh();
    expect(a.sync.remoteOf(key('p1'))!.ownerName, 'FireTV');
  }, skip: skip);

  test('simultaneous claims: one device wins, the other keeps playing unsynced', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    final c = _Device('Phone', fx);
    addTearDown(c.dispose);
    expect(await c.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    final atB = await _resumeRemote(b, 'p1');
    final atC = await _resumeRemote(c, 'p1');
    await b.play(atB, restored: true);
    await c.play(atC, restored: true);
    expect(b.status('p1'), PlaylistSyncStatus.synced);
    expect(c.status('p1'), PlaylistSyncStatus.conflict);
    expect(await c.local('p1'), isNotNull);
  }, skip: skip);

  test('a failed or canceled start sends nothing and keeps the saved session', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    final before = b.transport.posts.length;
    await _resumeRemote(b, 'p1');
    // Playback never started on B: no claim, nothing saved there.
    await b.sync.idle();
    expect(b.transport.posts.length, before);
    expect(await b.local('p1'), isNull);
    await a.refresh();
    expect(a.status('p1'), PlaylistSyncStatus.synced);
  }, skip: skip);

  test('a slow start does not override a session that moved meanwhile', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    final atB = await _resumeRemote(b, 'p1');
    // A resumes and moves on before B's player is ready.
    await a.play(mix(ms: 1000), restored: true);
    await a.stop(mix(current: 3, ms: 3000));
    await b.play(atB, restored: true);
    expect(b.status('p1'), PlaylistSyncStatus.conflict);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 3000);
    expect(b.sync.remoteOf(key('p1'))!.ownerName, 'Windows');
  }, skip: skip);

  test('offline progress is kept and replayed after reconnecting and relaunching', () async {
    await a.play(mix());
    a.transport.online = false;
    await a.tick(mix(current: 0, ms: 20000));
    await a.stop(mix(current: 0, ms: 25000));
    expect(a.status('p1'), PlaylistSyncStatus.pending);
    // Relaunch: a new sync over the same store finds the waiting work.
    final relaunched = _Device('Windows', fx, store: a.store);
    relaunched.transport.online = true;
    await relaunched.refresh();
    expect(relaunched.status('p1'), PlaylistSyncStatus.synced);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 25000);
  }, skip: skip);

  test('conflicting offline progress is preserved, not published over newer progress', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    a.transport.online = false;
    await a.play(mix(ms: 1000), restored: true);
    await a.stop(mix(current: 3, ms: 50000));
    // Meanwhile B resumes from the synced session and moves on.
    await b.play(await _resumeRemote(b, 'p1'), restored: true);
    await b.stop(mix(current: 1, ms: 2000));
    a.reconnect();
    await a.refresh();
    expect(a.status('p1'), PlaylistSyncStatus.conflict);
    expect((await a.local('p1'))!.positionMs, 50000);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 2000);
    // Resume asks; keeping this device's progress replaces the synced one.
    final plan = await a.sync.prepareResume(key('p1'), local: await a.local('p1'), wanted: () => true);
    expect(plan, isA<ResumeConflict>());
    await a.sync.keepLocal(key('p1'));
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 50000);
  }, skip: skip);

  test('dismissal while a device is offline: its queued progress cannot bring the session back', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    await b.refresh();
    a.transport.online = false;
    await a.play(mix(ms: 1000), restored: true);
    await a.stop(mix(ms: 8000));
    expect(await b.checkpoints.dismiss(key('p1')), isFalse); // nothing saved on B
    await b.sync.idle();
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.state, 'dismissed');
    a.reconnect();
    await a.refresh();
    expect(a.status('p1'), PlaylistSyncStatus.ended);
    expect((await a.local('p1'))!.positionMs, 8000);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.state, 'dismissed');
  }, skip: skip);

  test('natural completion ends the session on every device', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    await b.play(await _resumeRemote(b, 'p1'), restored: true);
    await b.stop(mix(ms: 1000));
    await a.refresh();
    final resumed = await _resumeRemote(a, 'p1');
    await a.play(resumed, restored: true);
    expect(await a.checkpoints.complete(a.intent!, mix(current: 1, ms: 9000)), isTrue);
    await a.sync.idle();
    await b.refresh();
    expect(await b.local('p1'), isNull, reason: 'completed elsewhere with nothing new here');
    expect(b.sync.remoteOf(key('p1'))!.state, 'completed');
  }, skip: skip);

  test('import is explicit, idempotent and never overwrites a synced session', () async {
    final c = _Device('Old', fx);
    addTearDown(c.dispose);
    // Saved before sync was turned on: stays local.
    await c.play(mix(playlist: 'p2'));
    await c.play(mix(playlist: 'p3'));
    await b.play(mix(playlist: 'p3', ms: 777));
    expect(await c.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await c.refresh();
    expect(c.status('p2'), PlaylistSyncStatus.localOnly);
    final first = await c.sync.importLocal(server, user);
    expect(first.imported, 1);
    expect(first.conflicts, 1);
    final posts = c.transport.posts.length;
    final again = await c.sync.importLocal(server, user);
    expect(again.imported, 1);
    expect(c.transport.posts.length, posts, reason: 'nothing resent');
    await a.refresh();
    expect(a.sync.remoteOf(key('p3'))!.positionMs, 777);
    expect(a.sync.remoteOf(key('p2')), isNotNull);
  }, skip: skip);

  test('clearing synced sessions keeps local ones local and uploads nothing again', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    await b.play(mix(playlist: 'p2'));
    expect(await a.sync.clearRemote(server, user), isTrue);
    await b.refresh();
    expect(b.status('p2'), PlaylistSyncStatus.localOnly);
    expect(await b.local('p2'), isNotNull);
    await b.refresh();
    await a.refresh();
    expect(a.sync.remoteOnly(server, user, {}), isEmpty);
    expect(a.status('p1'), PlaylistSyncStatus.localOnly);
  }, skip: skip);

  test('a different account behind the same sign-in turns sync off', () async {
    await a.play(mix());
    a.transport.account = 'plex:m1:2';
    await a.refresh();
    expect(await a.sync.availability(server, user), PlaylistSyncAvailability.identityChanged);
    expect(a.status('p1'), PlaylistSyncStatus.off);
    final other = _Device('Other', fx, account: 'plex:m1:2');
    addTearDown(other.dispose);
    expect(await other.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await other.refresh();
    expect(other.sync.remoteOnly(server, user, {}), isEmpty);
  }, skip: skip);

  test('a restored Moonbase store makes every device reread before writing', () async {
    await a.play(mix());
    File('${fx.dir.path}/RESTORED').writeAsStringSync('');
    await fx.control('/__fixture/restart');
    await a.tick(mix(current: 0, ms: 5000));
    // The write was refused for the new incarnation; nothing was lost here.
    expect((await a.local('p1'))!.positionMs, 5000);
    await a.refresh();
    // The restored copy is older than this device's progress: a conflict
    // to resolve, never silently overwritten either way.
    expect(a.status('p1'), PlaylistSyncStatus.conflict);
    await b.refresh();
    expect(b.sync.remoteOnly(server, user, {}).single.positionMs, 0);
    await a.sync.keepLocal(key('p1'));
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 5000);
  }, skip: skip);

  test('a queue over the server limit stays local, whole', () async {
    final n = 10001;
    final big = PlaylistSession(
      serverId: server, userId: user, playlistId: 'big',
      itemIds: List.generate(n, (i) => 'i$i'),
      activeOrder: List.generate(n, (i) => n - 1 - i),
      originalOrder: List.generate(n, (i) => i),
      currentOccurrence: 5, positionMs: 0, shuffled: true, repeat: 'none',
    );
    await a.play(big);
    expect(a.status('big'), PlaylistSyncStatus.tooLarge);
    expect((await a.local('big'))!.itemIds.length, n);
    await b.refresh();
    expect(b.sync.remoteOnly(server, user, {}), isEmpty);
  }, skip: skip);

  test('sync off or unsupported: no requests, local sessions unchanged', () async {
    final off = _Device('Off', fx);
    addTearDown(off.dispose);
    await off.play(mix());
    await off.tick(mix(ms: 1000));
    await off.refresh();
    expect(off.transport.requests, 0);
    expect(off.status('p1'), PlaylistSyncStatus.off);
    final old = _Device('OldMoonbase', fx)..transport.supported = false;
    addTearDown(old.dispose);
    expect(await old.sync.setEnabled(server, user, true), PlaylistSyncAvailability.unsupported);
    await old.play(mix());
    expect(old.status('p1'), PlaylistSyncStatus.off);
    expect((await old.local('p1'))!.positionMs, 0);
  }, skip: skip);

  test('a write whose answer was lost is resent as the same operation', () async {
    await a.play(mix());
    final started = a.sync.remoteOf(key('p1'))!.revision;
    a.transport.loseNextReply = true;
    await a.stop(mix(current: 3, ms: 30000));
    expect(a.status('p1'), PlaylistSyncStatus.pending);
    a.reconnect();
    await a.refresh();
    expect(a.status('p1'), PlaylistSyncStatus.synced);
    final checkpoints = a.transport.posts.where((p) => p.contains('"op":"checkpoint"')).toList();
    expect(checkpoints, hasLength(2));
    expect(checkpoints[0], checkpoints[1], reason: 'same bytes, same opId');
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 30000);
    // One change after the start: the resent checkpoint didn't apply twice.
    expect(b.sync.remoteOf(key('p1'))!.revision, a.sync.remoteOf(key('p1'))!.revision);
    expect(b.sync.remoteOf(key('p1'))!.revision, started + 1, reason: 'applied once');
    expect(a.transport.posts.where((p) => p.contains('"op":"replace"')), hasLength(1));
  }, skip: skip);

  // Review findings: each of these lost or overwrote progress before.

  test('a dismissal made offline cannot end progress another device made since', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    await b.refresh();
    b.transport.online = false;
    expect(await b.checkpoints.dismiss(key('p1')), isFalse);
    await b.sync.idle();
    // Meanwhile A resumes and plays on.
    await a.play(await _resume(a, 'p1'), restored: true);
    await a.stop(mix(current: 3, ms: 90000));
    b.reconnect();
    await b.refresh();
    await a.refresh();
    expect(a.sync.remoteOf(key('p1'))!.state, 'active');
    expect(a.sync.remoteOf(key('p1'))!.positionMs, 90000);
    expect(a.status('p1'), PlaylistSyncStatus.synced);
    expect(b.sync.remoteOnly(server, user, {}).single.positionMs, 90000, reason: 'shown on B again');
  }, skip: skip);

  test('progress waiting to send after a relaunch survives an ending elsewhere', () async {
    await a.play(mix());
    // The last checkpoint is built and its send fails; then the app closes.
    a.transport.online = false;
    await a.tick(mix(current: 3, ms: 70000));
    final relaunched = _Device('Windows', fx, store: a.store)..transport.online = true;
    await b.refresh();
    await b.checkpoints.dismiss(key('p1'), takeover: true);
    await b.sync.idle();
    expect(b.sync.remoteOf(key('p1'))!.state, 'dismissed');
    await relaunched.refresh();
    expect((await relaunched.local('p1'))!.positionMs, 70000, reason: 'kept here');
    expect(relaunched.status('p1'), PlaylistSyncStatus.ended);
  }, skip: skip);

  test('progress waiting to send after a relaunch is not overwritten by a takeover elsewhere', () async {
    await a.play(mix());
    a.transport.online = false;
    await a.tick(mix(current: 3, ms: 70000));
    final relaunched = _Device('Windows', fx, store: a.store)..transport.online = true;
    await b.play(await _resumeRemote(b, 'p1', takeover: true), restored: true);
    await b.stop(mix(current: 1, ms: 2000));
    await relaunched.refresh();
    final plan = await relaunched.sync.prepareResume(key('p1'), local: await relaunched.local('p1'), wanted: () => true);
    expect(plan, isA<ResumeConflict>(), reason: 'asks, never silently takes the remote');
  }, skip: skip);

  test('a queue edited while an earlier queue is still being sent reaches the other device', () async {
    await a.play(mix());
    a.transport.online = false;
    final first = mix(current: 4, ids: ['a', 'b', 'a', 'c', 'd'], active: [2, 0, 4, 3, 1]);
    await a.tick(first);
    final second = mix(current: 5, ids: ['a', 'b', 'a', 'c', 'd', 'e'], active: [2, 0, 4, 5, 3, 1]);
    await a.tick(second);
    a.reconnect();
    await a.refresh();
    expect(a.status('p1'), PlaylistSyncStatus.synced);
    await b.refresh();
    final atB = await _resumeRemote(b, 'p1', takeover: true);
    expectSame(atB, second);
    expect(atB.itemIds[atB.currentOccurrence], 'e');
  }, skip: skip);

  test("this device's own claim whose answer was lost is not a takeover by another", () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    final resumed = await _resume(a, 'p1');
    a.transport.loseNextReply = true;
    await a.play(resumed, restored: true);
    a.reconnect();
    await a.refresh();
    await a.tick(mix(current: 3, ms: 9000));
    expect(a.status('p1'), PlaylistSyncStatus.synced);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 9000);
  }, skip: skip);

  test('a takeover confirmed for a Resume that never started is not used by a later Play', () async {
    await b.play(mix());
    await b.tick(mix(ms: 3000));
    await a.refresh();
    // A asked to take over, then the user cancelled before anything played.
    await a.sync.prepareResume(key('p1'), local: null, wanted: () => true, takeover: true);
    a.sync.cancelResume(key('p1'));
    await a.play(mix(ms: 0));
    expect(a.status('p1'), PlaylistSyncStatus.playingElsewhere);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.ownerName, 'FireTV', reason: 'B still owns it');
  }, skip: skip);

  // Stabilization review findings: each of these failed before its fix.

  test("a dismissal made after this device's own unanswered progress also ends that progress", () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    await a.play(await _resume(a, 'p1'), restored: true);
    // This checkpoint reaches Moonbase, but its answer is lost.
    a.transport.loseNextReply = true;
    await a.tick(mix(ms: 5000));
    await a.stop(mix(ms: 6000));
    await a.checkpoints.dismiss(key('p1'));
    await a.sync.idle();
    a.reconnect();
    await a.refresh();
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))?.state ?? 'dismissed', 'dismissed');
    expect(b.sync.remoteOnly(server, user, {}), isEmpty, reason: 'the dismissed session never comes back');
    expect(a.sync.remoteOnly(server, user, {}), isEmpty);
  }, skip: skip);

  test('a session dismissed while offline does not come back as a card', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    a.transport.online = false;
    await a.checkpoints.dismiss(key('p1'));
    await a.sync.idle();
    expect(a.sync.remoteOnly(server, user, {}), isEmpty);
    expect(a.sync.showsRemote(key('p1')), isFalse);
  }, skip: skip);

  test("a fresh Play refused while another device plays keeps this device's progress on its card", () async {
    await b.play(mix());
    await b.tick(mix(ms: 3000));
    await a.refresh();
    await a.play(mix(ms: 0));
    await a.stop(mix(current: 3, ms: 7000));
    expect(a.status('p1'), PlaylistSyncStatus.playingElsewhere);
    expect(a.sync.showsRemote(key('p1')), isFalse, reason: "the card shows this device's own progress");
    // Once B stops, A's own unsent progress is a choice, not "playing elsewhere".
    await b.stop(mix(ms: 4000));
    await a.refresh();
    expect(a.status('p1'), PlaylistSyncStatus.conflict);
    final plan = await a.sync.prepareResume(key('p1'), local: await a.local('p1'), wanted: () => true);
    expect(plan, isA<ResumeConflict>());
  }, skip: skip);

  test('a playback started while a completion is unanswered becomes the next synced session', () async {
    await a.play(mix());
    a.transport.loseNextReply = true;
    expect(await a.checkpoints.complete(a.intent!, mix(current: 1, ms: 9000)), isTrue);
    await a.sync.idle();
    await a.play(mix(ms: 0));
    await a.tick(mix(current: 0, ms: 5000));
    expect(a.status('p1'), isNot(PlaylistSyncStatus.synced), reason: 'not on Moonbase yet');
    a.reconnect();
    await a.refresh();
    await a.tick(mix(current: 0, ms: 6000));
    expect(a.status('p1'), PlaylistSyncStatus.synced);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.isActive, isTrue);
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 6000);
  }, skip: skip);

  test('progress saved just before the app stopped counts as unsent after a relaunch', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    // A checkpoint committed locally, with the app gone before sync saw it.
    final bare = PlaylistSessionCheckpoint(a.store);
    final intent = bare.beginIntent(key('p1'), restored: true);
    expect(await bare.started(intent, mix(ms: 1000)), isTrue);
    await bare.finish(intent, mix(current: 3, ms: 50000));
    final relaunched = _Device('Windows', fx, store: a.store);
    await b.refresh();
    await b.checkpoints.dismiss(key('p1'), takeover: true);
    await b.sync.idle();
    await relaunched.refresh();
    expect((await relaunched.local('p1'))?.positionMs, 50000, reason: 'kept, not removed as "ended elsewhere"');
    expect(relaunched.status('p1'), PlaylistSyncStatus.ended);
  }, skip: skip);

  test('a refused sign-in pauses sync and says so; a working one resumes it', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    final before = a.transport.requests;
    a.transport.account = ''; // the fixture answers 401 without an account
    await a.refresh();
    expect(a.sync.signInRefused(server, user), isTrue);
    final after = a.transport.requests;
    await a.refresh();
    expect(a.transport.requests, after, reason: 'no retry storm while refused');
    expect(after - before, lessThanOrEqualTo(2));
    a.transport.account = account1;
    a.now = a.now.add(const Duration(minutes: 31));
    await a.refresh();
    expect(a.sync.signInRefused(server, user), isFalse);
    expect(a.sync.lastSynced(server, user), isNotNull);
  }, skip: skip);

  test('an unchanged list costs one small conditional request', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    await b.refresh();
    final before = b.transport.requests;
    await b.refresh();
    // State, then the list answered 304 Not Modified.
    expect(b.transport.requests - before, 2);
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 1000);
  }, skip: skip);

  test('turning sync on while Moonbase is unreachable says so and keeps it off', () async {
    final c = _Device('Phone', fx)..transport.online = false;
    expect(await c.sync.setEnabled(server, user, true), PlaylistSyncAvailability.unavailable);
    c.transport.online = true;
    expect(await c.sync.availability(server, user), PlaylistSyncAvailability.off);
    await c.dispose();
  }, skip: skip);

  test('measured: queue sizes from 100 to 10,000 occurrences', () async {
    for (final n in [100, 1000, 5600, 10000]) {
      final id = 'size$n';
      // Plex rating keys are short; 24-byte IDs are a generous stand-in.
      final ids = List.generate(n, (i) => 'item-${i.toString().padLeft(19, '0')}');
      PlaylistSession at(int current, int ms) => PlaylistSession(
        serverId: server, userId: user, playlistId: id, playlistName: 'Big',
        itemIds: ids, activeOrder: List.generate(n, (i) => (i * 7919) % n),
        originalOrder: List.generate(n, (i) => i),
        currentOccurrence: current, positionMs: ms, shuffled: true, repeat: 'all',
      );
      a.transport.posts.clear();
      final w = Stopwatch()..start();
      await a.play(at(n ~/ 2, 0));
      final start = w.elapsedMilliseconds;
      w.reset();
      await a.tick(at(n ~/ 2, 15000));
      final tick = w.elapsedMilliseconds;
      await a.stop(at(n - 1, 16000));
      w.reset();
      await b.refresh();
      final resumed = await _resumeRemote(b, id);
      final resume = w.elapsedMilliseconds;
      expectSame(resumed, at(n - 1, 16000));
      final sizes = a.transport.posts.map((p) => utf8.encode(p).length).toList();
      expect(sizes.skip(1).every((b) => b < 1024), isTrue, reason: 'checkpoints carry no queue');
      // ignore: avoid_print
      print('MEASURE n=$n replaceBytes=${sizes.first} checkpointBytes=${sizes.skip(1).join('/')} '
          'startMs=$start checkpointMs=$tick refreshAndResumeMs=$resume');
    }
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

  test('three devices hand one session along and back to the first', () async {
    final c = _Device('Phone', fx);
    addTearDown(c.dispose);
    expect(await c.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await a.play(mix());
    await a.stop(mix(current: 0, ms: 1000));
    var at = mix(current: 0, ms: 1000);
    var ms = 1000;
    for (final d in [b, c, a, c, b]) {
      await d.refresh();
      final got = await _resume(d, 'p1');
      expectSame(got, at);
      await d.play(got, restored: true);
      ms += 1000;
      at = mix(current: (at.currentOccurrence + 1) % 4, ms: ms, repeat: 'all');
      await d.stop(at);
      expect(d.status('p1'), PlaylistSyncStatus.synced, reason: d.name);
    }
    for (final d in [a, b, c]) {
      await d.refresh();
      expectSame(await _resume(d, 'p1'), at);
    }
  }, skip: skip);

  test('Moonbase restarting while a change waits to send loses nothing', () async {
    await a.play(mix());
    a.transport.online = false;
    await a.stop(mix(current: 0, ms: 5000));
    expect(a.status('p1'), PlaylistSyncStatus.pending);
    await fx.control('/__fixture/restart');
    a.reconnect();
    await a.refresh();
    expect(a.status('p1'), PlaylistSyncStatus.synced);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 5000);
    expectSame(await _resumeRemote(b, 'p1'), mix(current: 0, ms: 5000));
  }, skip: skip);

  test('a large shuffled queue with repeats survives an edit and a round trip exactly', () async {
    const n = 3000;
    // Every item appears six times; shuffled; repeat one.
    final ids = List.generate(n, (i) => 'r${i % 500}');
    final active = List.generate(n, (i) => (i * 1999) % n);
    final first = mix(ids: ids, active: active, current: 1234, ms: 33000, repeat: 'one');
    await a.play(first);
    // The user removes 300 occurrences and appends 10 new ones mid-session.
    final edited = [...ids.sublist(0, 2500), ...ids.sublist(2800), for (var i = 0; i < 10; i++) 'new$i'];
    final m = edited.length;
    final editedSession = mix(ids: edited, active: List.generate(m, (i) => (i * 7) % m), current: 2701, ms: 1000, repeat: 'one');
    await a.tick(editedSession);
    await a.stop(editedSession);
    expect(a.status('p1'), PlaylistSyncStatus.synced);
    await b.refresh();
    final atB = await _resumeRemote(b, 'p1');
    expectSame(atB, editedSession);
    expect(atB.itemIds[atB.currentOccurrence], edited[2701]);
    await b.play(atB, restored: true);
    await b.stop(atB);
    await a.refresh();
    expectSame(await _resume(a, 'p1'), editedSession);
  }, skip: skip);

  test('switching accounts while a write is unanswered never sends it as the new account', () async {
    await a.play(mix());
    a.transport.loseNextReply = true;
    await a.tick(mix(current: 0, ms: 5000));
    a.transport.account = 'plex:m1:2';
    a.reconnect();
    await a.refresh();
    await a.tick(mix(current: 0, ms: 6000));
    expect(await a.sync.availability(server, user), PlaylistSyncAvailability.identityChanged);
    final other = _Device('Other', fx, account: 'plex:m1:2');
    addTearDown(other.dispose);
    expect(await other.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await other.refresh();
    expect(other.sync.remoteOnly(server, user, {}), isEmpty, reason: 'nothing reached the second account');
    expect((await a.local('p1'))!.positionMs, 6000, reason: 'local progress kept');
  }, skip: skip);

  test('measured: Continue Playlists reads summaries only, never a queue', () async {
    const sessions = 20, n = 10000;
    final ids = List.generate(n, (i) => 'item-${i.toString().padLeft(19, '0')}');
    for (var s = 0; s < sessions; s++) {
      final one = mix(playlist: 'big$s', ids: ids, active: List.generate(n, (i) => i), current: s);
      await a.play(one);
      await a.stop(one);
    }
    b.transport
      ..log.clear()
      ..bytesIn = 0;
    final rss0 = ProcessInfo.currentRss;
    final w = Stopwatch()..start();
    await b.refresh();
    final firstMs = w.elapsedMilliseconds;
    final firstBytes = b.transport.bytesIn;
    final rss1 = ProcessInfo.currentRss;
    expect(b.sync.remoteOnly(server, user, {}).length, sessions);
    expect(b.transport.log.where((l) => l.contains('/Structure')), isEmpty, reason: 'no queue downloaded for the list');
    expect(b.transport.log.where((l) => l.startsWith('POST')), isEmpty);
    b.transport.bytesIn = 0;
    w.reset();
    await b.refresh();
    final againMs = w.elapsedMilliseconds;
    final againBytes = b.transport.bytesIn;
    // A single Resume downloads one queue.
    b.transport.bytesIn = 0;
    w.reset();
    await _resumeRemote(b, 'big7');
    final resumeMs = w.elapsedMilliseconds;
    expect(b.transport.log.where((l) => l.contains('/Structure')).length, 1);
    // ignore: avoid_print
    print('MEASURE list sessions=$sessions queue=$n firstRefreshBytes=$firstBytes firstRefreshMs=$firstMs '
        'unchangedRefreshBytes=$againBytes unchangedRefreshMs=$againMs '
        'oneResumeBytes=${b.transport.bytesIn} oneResumeMs=$resumeMs rssDeltaKB=${(rss1 - rss0) ~/ 1024}');
    expect(firstBytes, lessThan(64 * 1024), reason: 'summaries, not queues');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 4)));

  test('turning sync off and on again reads the synced list afresh', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    await b.refresh();
    expect(b.sync.remoteOnly(server, user, {}), hasLength(1));
    expect(await b.sync.setEnabled(server, user, false), PlaylistSyncAvailability.off);
    expect(await b.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await b.refresh();
    expect(b.sync.remoteOnly(server, user, {}), hasLength(1), reason: 'not hidden behind a stale list tag');
  }, skip: skip);

  test('a list read that fails part-way is read in full next time', () async {
    for (var i = 0; i < 101; i++) {
      final one = mix(playlist: 'm$i', ids: ['a', 'b'], active: [0, 1], current: 0);
      await a.play(one);
      await a.stop(one);
    }
    b.transport.dropWhen = (path) => path.contains('after=');
    await b.refresh();
    b.transport.dropWhen = null;
    b.reconnect();
    await b.refresh();
    expect(b.sync.remoteOnly(server, user, {}), hasLength(101));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

  test('a playback waiting on an unanswered completion still follows it after the app restarts', () async {
    await a.play(mix());
    a.transport.loseNextReply = true;
    expect(await a.checkpoints.complete(a.intent!, mix(current: 1, ms: 9000)), isTrue);
    await a.sync.idle();
    await a.play(mix(ms: 0));
    await a.stop(mix(current: 0, ms: 5000));
    // The app stops before reconnecting; a new instance takes over the store.
    final relaunched = _Device('Windows', fx, store: a.store);
    await relaunched.refresh();
    expect(relaunched.status('p1'), PlaylistSyncStatus.synced);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.isActive, isTrue);
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 5000);
    expect(b.sync.remoteOf(key('p1'))!.active, isFalse, reason: 'it stopped before the restart');
  }, skip: skip);

  test('signing in again and turning sync back on resumes at once after a refusal', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    a.transport.account = '';
    await a.refresh();
    expect(a.sync.signInRefused(server, user), isTrue);
    a.transport.account = account1;
    expect(await a.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await a.play(mix(ms: 1000));
    await a.stop(mix(ms: 2000));
    expect(a.status('p1'), PlaylistSyncStatus.synced, reason: 'not left paused');
    // Without turning it on again, a working sign-in resumes within minutes.
    a.transport.account = '';
    await a.refresh();
    a.transport.account = account1;
    a.now = a.now.add(const Duration(minutes: 6));
    await a.refresh();
    expect(a.sync.signInRefused(server, user), isFalse);
  }, skip: skip);

  test('a session that left the list is checked again even when the list is unchanged', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.isActive, isTrue);
    await a.play(mix(ms: 1000), restored: true);
    expect(await a.checkpoints.complete(a.intent!, mix(current: 1, ms: 9000)), isTrue);
    await a.sync.idle();
    // B sees the list without p1, but can't reach p1 itself this time.
    b.transport.dropWhen = (path) => path == playlistSyncPath('p1');
    await b.refresh();
    b.transport.dropWhen = null;
    b.reconnect();
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.isActive, isFalse, reason: 'not shown as active forever');
  }, skip: skip);

  // Client sync regressions.
  test('more sessions leaving the list than one refresh checks are all checked in time', () async {
    const n = 66;
    for (var i = 0; i < n; i++) {
      final one = mix(playlist: 'e$i', ids: ['a', 'b'], active: [0, 1], current: 0);
      await a.play(one);
      await a.stop(one);
    }
    await b.refresh();
    expect(b.sync.remoteOnly(server, user, {}), hasLength(n));
    for (var i = 0; i < n; i++) {
      final one = mix(playlist: 'e$i', ids: ['a', 'b'], active: [0, 1], current: 0);
      await a.play(one, restored: true);
      expect(await a.checkpoints.complete(a.intent!, one), isTrue);
      await a.sync.idle();
    }
    await b.refresh();
    await b.refresh();
    await b.refresh();
    expect(b.sync.remoteOnly(server, user, {}), isEmpty, reason: 'none stays as an active card');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

  test('a dismissal after a first upload whose answer was lost ends that session', () async {
    a.transport.loseNextReply = true;
    await a.play(mix());
    expect(await a.checkpoints.dismiss(key('p1')), isTrue);
    await a.sync.idle();
    a.reconnect();
    await a.refresh();
    await b.refresh();
    expect(b.sync.remoteOnly(server, user, {}), isEmpty, reason: 'not back as a card elsewhere');
    expect(a.sync.remoteOnly(server, user, {}), isEmpty, reason: 'not back as a card here');
  }, skip: skip);

  test('Moonbase asking to wait pauses the whole account, not one playlist', () async {
    for (final p in ['p1', 'p2']) {
      await a.play(mix(playlist: p));
      await a.stop(mix(playlist: p, ms: 1000));
    }
    a.transport.online = false;
    for (final p in ['p1', 'p2']) {
      await a.play(mix(playlist: p, ms: 1000), restored: true);
      await a.stop(mix(playlist: p, ms: 9000));
    }
    a.reconnect();
    a.transport.answer = (method, path) => method == 'POST' && path == playlistSyncPath('p1')
        ? PlaylistSyncReply(503, utf8.encode('{"code":"busy"}'))
        : null;
    a.transport.log.clear();
    await a.refresh();
    expect(a.transport.log.where((l) => l == 'POST ${playlistSyncPath('p2')}'), isEmpty, reason: 'p2 waits too');
    expect(a.status('p2'), PlaylistSyncStatus.pending);
    final before = a.transport.requests;
    await a.refresh();
    expect(a.transport.requests, before, reason: 'the pause is kept, not cleared by the refresh');
  }, skip: skip);

  test('an ending elsewhere never removes a checkpoint saved here that sync has not taken in yet', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    // Saved here; sync hasn't been told yet.
    final bare = PlaylistSessionCheckpoint(a.store);
    final intent = bare.beginIntent(key('p1'), restored: true);
    expect(await bare.started(intent, mix(ms: 1000)), isTrue);
    await bare.finish(intent, mix(current: 3, ms: 50000));
    await b.refresh();
    await b.checkpoints.dismiss(key('p1'), takeover: true);
    await b.sync.idle();
    await a.refresh();
    expect((await a.local('p1'))?.positionMs, 50000, reason: 'kept, not removed as "ended elsewhere"');
    expect(a.status('p1'), PlaylistSyncStatus.ended);
  }, skip: skip);

  test('newer progress saved behind a waiting operation is sent after a relaunch', () async {
    await a.play(mix());
    a.transport.online = false;
    await a.stop(mix(current: 0, ms: 20000));
    expect(a.status('p1'), PlaylistSyncStatus.pending);
    // 25 s saved here; the app stops before sync is told.
    final bare = PlaylistSessionCheckpoint(a.store);
    final intent = bare.beginIntent(key('p1'), restored: true);
    expect(await bare.started(intent, mix(current: 0, ms: 20000)), isTrue);
    await bare.finish(intent, mix(current: 0, ms: 25000));
    final relaunched = _Device('Windows', fx, store: a.store);
    relaunched.now = a.now.add(const Duration(minutes: 10));
    await relaunched.refresh();
    expect(relaunched.status('p1'), PlaylistSyncStatus.synced);
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 25000);
    // Sent and in step: an ending elsewhere now ends it here too.
    await b.checkpoints.dismiss(key('p1'));
    await b.sync.idle();
    await relaunched.refresh();
    expect(await relaunched.local('p1'), isNull, reason: 'not kept as a false "ended" conflict');
  }, skip: skip);

  test('a late start note for an older checkpoint never hides a newer one after a relaunch', () async {
    await a.play(mix());
    await a.stop(mix(ms: 1000));
    // A new start at 20 s, then 25 s, saved here; sync hears of the start
    // only after both, and the app stops before it hears of the 25 s.
    final bare = PlaylistSessionCheckpoint(a.store);
    final intent = bare.beginIntent(key('p1'));
    expect(await bare.started(intent, mix(current: 0, ms: 20000)), isTrue);
    await bare.finish(intent, mix(current: 0, ms: 25000));
    a.sync.started(key('p1'), mix(current: 0, ms: 20000), restored: false);
    await a.sync.idle();
    final relaunched = _Device('Windows', fx, store: a.store);
    await relaunched.refresh();
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))!.positionMs, 25000);
  }, skip: skip);
}
