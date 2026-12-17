// Takeover claims and the owner's checkpoints racing them, against Moonbase's
// real playlist session store (Plugin repository: Go/tools/playlistsync-fixture)
// served on loopback. Each device has its own local store and checkpoint
// coordinator. Set MOONFIN_PLAYLIST_SYNC_FIXTURE to the fixture binary;
// without it these tests are skipped.
//
// A takeover could silently leave the previous device in control. The
// owner's routine checkpoint moved the revision between the takeover read and
// the claim, the claim was refused, and nothing said so.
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

  /// Runs before a POST is sent, with its body: the owner's checkpoint
  /// landing while this device's claim is on its way.
  Future<void> Function(String body)? beforePost;

  /// Every request as "METHOD path", and the bytes each way.
  final log = <String>[];
  int bytesOut = 0, bytesIn = 0;

  Future<PlaylistSyncReply> _send(String method, String path, List<int>? body, {String? ifNoneMatch}) async {
    requests++;
    if (method == 'POST' && beforePost != null && body != null) await beforePost!(utf8.decode(body));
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
    sync = PlaylistSessionSync(this.store, transportFor: (s, u) => transport, deviceName: name, clock: () => now);
    checkpoints = PlaylistSessionCheckpoint(this.store, sync: sync);
  }

  final String name;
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


bool _isClaim(String body) => body.contains('"op":"claim"');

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
  late List<PlaylistTakeoverNotice> notices;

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
    notices = [];
    final sub = b.sync.takeoverNotices.listen(notices.add);
    addTearDown(sub.cancel);
  });

  /// The owner as Moonbase holds it, read by [d].
  Future<PlaylistSyncView> head(_Device d) async {
    await d.refresh();
    return d.sync.remoteOf(key('p1'))!;
  }

  /// A is playing p1; B has read it for a takeover and is about to start.
  Future<PlaylistSession> aPlaysBReads({bool takeover = true}) async {
    await a.play(mix());
    await a.tick(mix(current: 0, ms: 3000));
    await b.refresh();
    return _resumeRemote(b, 'p1', takeover: takeover);
  }

  Future<void> expectBOwns(PlaylistSession played) async {
    expect(b.status('p1'), PlaylistSyncStatus.synced);
    final v = await head(a);
    expect(v.ownerName, 'FireTV');
    expect(v.occurrence, played.currentOccurrence);
    expect(notices, isEmpty);
    expectSame((await b.local('p1'))!, played);
  }

  Future<void> expectBLocalOnly(String owner) async {
    expect(b.status('p1'), isNot(PlaylistSyncStatus.synced));
    expect((await head(b)).ownerName, owner, reason: 'the interface shows the real owner');
    expect(notices, hasLength(1), reason: 'the user is told');
    expect(notices.single.ownerName, owner);
    // B's own checkpoints stay here; they never reach Moonbase.
    b.transport.posts.clear();
    await b.tick(mix(current: 0, ms: 99000));
    expect(b.transport.posts, isEmpty);
    expect((await b.local('p1'))!.positionMs, 99000);
  }

  test('CONTROL: takeover with a quiet owner lands on the first claim', () async {
    final taken = await aPlaysBReads();
    await b.play(taken, restored: true);
    await expectBOwns(taken);
    expect(b.transport.posts.where(_isClaim), hasLength(1));
  }, skip: skip);

  test('ordinary takeover: the owner checkpoints during the dialog or slow player start', () async {
    final taken = await aPlaysBReads();
    await a.tick(mix(current: 0, ms: 23000));
    b.transport.posts.clear();
    await b.play(taken, restored: true);
    await expectBOwns(taken);
    final claims = b.transport.posts.where(_isClaim).toList();
    expect(claims, hasLength(2), reason: 'one refused, one rebuilt on the revision it reported');
    expect(claims.last, contains('"takeover":true'));
    expect(jsonDecode(claims.last)['opId'], isNot(jsonDecode(claims.first)['opId']));
    // Exact selection is kept: the claim never writes a queue or a new occurrence.
    expect(claims.last, isNot(contains('itemIds')));
    expect(jsonDecode(claims.last)['cursor']['occurrence'], taken.currentOccurrence);
    expect(jsonDecode(claims.last)['cursor']['positionMs'], taken.positionMs);
    final v = await head(b);
    expect(v.fence, greaterThan(1));
    // The old owner is fenced and keeps its own progress.
    await a.tick(mix(current: 0, ms: 43000));
    expect(a.status('p1'), PlaylistSyncStatus.conflict);
    expect((await a.local('p1'))!.positionMs, 43000);
    expect((await head(a)).ownerName, 'FireTV');
    // The new owner's later checkpoints land, and carry the old fence's successor.
    await b.tick(mix(current: 0, ms: 9000));
    expect((await head(a)).positionMs, 9000);
  }, skip: skip);

  test('conflict dialog: "Continue from" survives the owner checkpointing while it is open', () async {
    await a.play(mix());
    await a.tick(mix(current: 0, ms: 3000));
    b.transport.online = false;
    await b.play(mix(current: 1, ms: 5000));
    b.reconnect();
    await b.refresh();
    final plan = await b.sync.prepareResume(key('p1'), local: await b.local('p1'), wanted: () => true, takeover: true);
    expect(plan, isA<ResumeConflict>());
    final remote = (plan as ResumeConflict).remote;
    await a.tick(mix(current: 0, ms: 23000));
    await a.tick(mix(current: 0, ms: 43000));
    await b.play(remote, restored: true);
    await expectBOwns(remote);
  }, skip: skip);

  test('conflict dialog: "Keep this device\'s progress" also survives routine checkpoints', () async {
    await a.play(mix());
    await a.tick(mix(current: 0, ms: 3000));
    b.transport.online = false;
    await b.play(mix(current: 1, ms: 5000));
    b.reconnect();
    await b.refresh();
    final plan = await b.sync.prepareResume(key('p1'), local: await b.local('p1'), wanted: () => true, takeover: true);
    final view = (plan as ResumeConflict).view;
    final mine = (plan).local;
    b.sync.keepLocalOnResume(key('p1'), view);
    await a.tick(mix(current: 0, ms: 23000));
    await b.play(mine, restored: true);
    expect(b.status('p1'), PlaylistSyncStatus.synced);
    final v = await head(a);
    expect(v.ownerName, 'FireTV');
    expect(v.occurrence, 1);
    expect(v.positionMs, 5000);
    expect(notices, isEmpty);
  }, skip: skip);

  /// The owner checkpoints just before each of B's first [races] claims.
  void owner(int races, {int stepMs = 20000}) {
    var claims = 0;
    var ms = 3000;
    b.transport.beforePost = (body) async {
      if (!_isClaim(body)) return;
      claims++;
      if (claims <= races) {
        ms += stepMs;
        await a.tick(mix(current: 0, ms: ms));
      }
    };
  }

  test('a further checkpoint between the refreshed read and the claim is absorbed', () async {
    final taken = await aPlaysBReads();
    owner(2);
    await b.play(taken, restored: true);
    await expectBOwns(taken);
    expect(b.transport.posts.where(_isClaim), hasLength(3));
  }, skip: skip);

  test('three consecutive checkpoint races are absorbed, with a bounded number of claims', () async {
    final taken = await aPlaysBReads();
    owner(3);
    await b.play(taken, restored: true);
    await expectBOwns(taken);
    expect(b.transport.posts.where(_isClaim), hasLength(4));
  }, skip: skip);

  test('a fourth consecutive race ends the takeover: told, local, owner unchanged, no loop', () async {
    final taken = await aPlaysBReads();
    owner(4, stepMs: 10000);
    await b.play(taken, restored: true);
    expect(b.transport.posts.where(_isClaim), hasLength(4), reason: 'no endless retries');
    await expectBLocalOnly('Windows');
    expect(notices.single.failure, PlaylistTakeoverFailure.elsewhere);
    // The previous device was never interrupted or fenced.
    await a.tick(mix(current: 0, ms: 200000));
    expect(a.status('p1'), PlaylistSyncStatus.synced);
  }, skip: skip);

  test('queue structure changed by the owner during the start is not claimed over', () async {
    final taken = await aPlaysBReads();
    await a.tick(mix(current: 4, ids: ['a', 'b', 'a', 'c', 'd'], active: [2, 0, 4, 3, 1]));
    await b.play(taken, restored: true);
    expect(b.transport.posts.where(_isClaim), hasLength(1), reason: 'no blind retry on a changed session');
    await expectBLocalOnly('Windows');
    expect((await head(a)).occurrences, 5);
  }, skip: skip);

  test('repeat or shuffle changed by the owner during the start is not claimed over', () async {
    final taken = await aPlaysBReads();
    await a.tick(mix(current: 0, ms: 23000, repeat: 'all'));
    await b.play(taken, restored: true);
    await expectBLocalOnly('Windows');
    expect((await head(a)).repeat, 'all');
  }, skip: skip);

  test('a different occurrence selected by the owner (auto-advance) is not claimed over', () async {
    final taken = await aPlaysBReads();
    await a.tick(mix(current: 3, ms: 1000));
    await b.play(taken, restored: true);
    await expectBLocalOnly('Windows');
    expect((await head(a)).occurrence, 3);
  }, skip: skip);

  test('an owner far ahead (a long dialog) is not silently overwritten with the older start', () async {
    final taken = await aPlaysBReads();
    await a.tick(mix(current: 0, ms: 3000 + 300000));
    await b.play(taken, restored: true);
    await expectBLocalOnly('Windows');
    expect((await head(a)).positionMs, 303000, reason: 'newer remote progress kept');
  }, skip: skip);

  test('ownership moving to a third device during the start leaves it there', () async {
    final taken = await aPlaysBReads();
    final c = _Device('Phone', fx);
    addTearDown(c.dispose);
    expect(await c.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await c.refresh();
    await c.play(await _resumeRemote(c, 'p1', takeover: true), restored: true);
    expect(c.status('p1'), PlaylistSyncStatus.synced);
    await b.play(taken, restored: true);
    expect(b.transport.posts.where(_isClaim), hasLength(1));
    await expectBLocalOnly('Phone');
    // The third device is still the writer.
    await c.tick(mix(current: 0, ms: 15000));
    expect(c.status('p1'), PlaylistSyncStatus.synced);
  }, skip: skip);

  test('the owner stopping during the start does not stop the takeover', () async {
    final taken = await aPlaysBReads();
    await a.stop(mix(current: 0, ms: 9000));
    await b.play(taken, restored: true);
    await expectBOwns(taken);
  }, skip: skip);

  test('dismissal during the start ends the takeover with a message, not a new session', () async {
    final taken = await aPlaysBReads();
    final c = _Device('Phone', fx);
    addTearDown(c.dispose);
    expect(await c.sync.setEnabled(server, user, true), PlaylistSyncAvailability.on);
    await c.refresh();
    c.sync.dismissed(key('p1'), takeover: true);
    await c.sync.idle();
    await b.play(taken, restored: true);
    expect(b.status('p1'), isNot(PlaylistSyncStatus.synced));
    expect(notices, hasLength(1));
    expect(notices.single.failure, PlaylistTakeoverFailure.ended);
    expect(b.transport.posts.where(_isClaim), hasLength(1));
    await b.refresh();
    expect(b.sync.remoteOf(key('p1'))?.isActive ?? false, isFalse, reason: 'not resurrected');
  }, skip: skip);

  test('a cancelled takeover claims nothing', () async {
    final taken = await aPlaysBReads();
    b.sync.cancelResume(key('p1'));
    b.transport.posts.clear();
    await b.play(taken, restored: true);
    expect(b.transport.posts.where(_isClaim), isEmpty);
    expect((await head(a)).ownerName, 'Windows');
    expect(notices, isEmpty);
  }, skip: skip);

  test('a playback that never initialized never inherits the takeover', () async {
    await aPlaysBReads(); // armed, but no playback started
    b.transport.posts.clear();
    await b.play(mix(current: 1, ms: 500)); // an ordinary Play later
    expect(b.transport.posts.join(), isNot(contains('"takeover":true')));
    expect((await head(a)).ownerName, 'Windows');
  }, skip: skip);

  test('a takeover confirmed too long ago is not acted on, and says so', () async {
    final taken = await aPlaysBReads();
    b.now = b.now.add(const Duration(minutes: 6));
    await b.play(taken, restored: true);
    expect(b.status('p1'), isNot(PlaylistSyncStatus.synced));
    expect((await head(a)).ownerName, 'Windows');
    expect(notices, hasLength(1), reason: 'a confirmation that went stale is reported, not dropped');
    expect(notices.single.ownerName, 'Windows');
  }, skip: skip);

  test('the takeover is armed by the dialog choice and consumed by the start', () async {
    final taken = await aPlaysBReads();
    expect(b.sync.takeoverArmed(key('p1')), isTrue);
    await b.play(taken, restored: true);
    expect(b.sync.takeoverArmed(key('p1')), isFalse);
    expect(a.sync.takeoverArmed(key('p1')), isFalse, reason: 'another device armed nothing');
  }, skip: skip);

  test('a lost reply to the rebuilt claim is replayed, not claimed twice', () async {
    final taken = await aPlaysBReads();
    await a.tick(mix(current: 0, ms: 23000));
    var claims = 0;
    b.transport.beforePost = (body) async {
      if (_isClaim(body) && ++claims == 2) b.transport.loseNextReply = true;
    };
    await b.play(taken, restored: true);
    b.reconnect();
    await b.refresh();
    await b.sync.idle();
    expect(b.status('p1'), PlaylistSyncStatus.synced);
    final v = await head(a);
    expect(v.ownerName, 'FireTV');
    expect(v.fence, 2, reason: 'one takeover, one new fence');
    expect(notices, isEmpty);
  }, skip: skip);

  test('a rebuilt claim that outlives the app is sent as it was, never rebuilt again', () async {
    final taken = await aPlaysBReads();
    await a.tick(mix(current: 0, ms: 23000));
    // The first refusal is answered, then the app dies before the rebuilt claim's answer.
    var claims = 0;
    b.transport.beforePost = (body) async {
      if (_isClaim(body) && ++claims == 2) {
        b.transport.loseNextReply = true;
      }
    };
    await b.play(taken, restored: true);
    final relaunched = _Device('FireTV', fx, store: b.store)..transport.online = true;
    relaunched.now = relaunched.now.add(const Duration(minutes: 1));
    await relaunched.refresh();
    await relaunched.sync.idle();
    expect((await head(a)).ownerName, 'FireTV');
  }, skip: skip);

  group('pause', () {
    test('a pause checkpoint reaches Moonbase at once and another device resumes that exact position', () async {
      await a.play(mix());
      await a.tick(mix(current: 3, ms: 61000, repeat: 'all')); // the pause checkpoint
      final v = await head(b);
      expect(v.positionMs, 61000);
      expect(v.occurrence, 3);
      expect(v.repeat, 'all');
      expect(v.ownerName, 'Windows');
      // The takeover from the paused owner starts at the paused position.
      final atB = await _resumeRemote(b, 'p1', takeover: true);
      expectSame(atB, mix(current: 3, ms: 61000, repeat: 'all'));
    }, skip: skip);

    test('a pause saved locally while Moonbase is unreachable is sent after the app restarts', () async {
      await a.play(mix());
      a.transport.online = false;
      await a.tick(mix(current: 0, ms: 61000)); // paused, saved here, not sent
      final relaunched = _Device('Windows', fx, store: a.store)..transport.online = true;
      relaunched.now = relaunched.now.add(const Duration(minutes: 10));
      await relaunched.refresh();
      await relaunched.sync.idle();
      expect((await head(b)).positionMs, 61000);
    }, skip: skip);
  });
}
