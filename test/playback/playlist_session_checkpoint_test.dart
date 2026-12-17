import 'dart:async';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryInterceptor, TransactionExecutor;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_store.dart';

PlaylistSession snapshot(int position, {String repeat = 'none'}) =>
    PlaylistSession(
      serverId: 's',
      userId: 'u',
      playlistId: 'p',
      itemIds: ['a'],
      activeOrder: [0],
      originalOrder: [0],
      currentOccurrence: 0,
      positionMs: position,
      shuffled: false,
      repeat: repeat,
    );

class _HeldWriteStore extends PlaylistSessionStore {
  _HeldWriteStore() : super(NativeDatabase.memory());
  final entered = Completer<void>();
  final release = Completer<void>();
  bool holdNext = false;

  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    await super.customStatement(statement, args);
    if (holdNext && statement.startsWith('INSERT INTO playlist_checkpoints')) {
      holdNext = false;
      entered.complete();
      await release.future;
    }
  }
}

class _HeldCommit extends QueryInterceptor {
  final dispatched = Completer<void>();
  final release = Completer<void>();
  bool holdNext = false;

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    if (holdNext) {
      holdNext = false;
      dispatched.complete();
      await release.future;
    }
    await inner.send();
  }
}

void main() {
  test('account change before commit preserves the old checkpoint', () async {
    final store = _HeldWriteStore();
    addTearDown(store.close);
    final coordinator = PlaylistSessionCheckpoint(store);
    final key = snapshot(0).key;
    await coordinator.started(coordinator.beginIntent(key), snapshot(10));
    var accountStillActive = true;
    final replacement = coordinator.beginIntent(
      key,
      isScopeActive: () => accountStillActive,
    );
    store.holdNext = true;
    final pending = coordinator.started(replacement, snapshot(20));
    await store.entered.future;
    accountStillActive = false;
    store.release.complete();
    expect(await pending, isFalse);
    expect((await store.load('s', 'u', 'p'))!.positionMs, 10);
  });
  test(
    'completion queued before a failed replacement preserves the checkpoint',
    () async {
      final store = PlaylistSessionStore(NativeDatabase.memory());
      addTearDown(store.close);
      final coordinator = PlaylistSessionCheckpoint(store);
      expect(
        await coordinator.started(
          coordinator.beginIntent(snapshot(0).key),
          snapshot(10),
        ),
        isTrue,
      );
      await store.customStatement('''CREATE TRIGGER fail_checkpoint
      BEFORE UPDATE OF payload ON playlist_checkpoints
      BEGIN SELECT RAISE(ABORT, 'forced write failure'); END''');
      final replacement = coordinator.beginIntent(snapshot(0).key);
      final started = expectLater(
        coordinator.started(replacement, snapshot(20)),
        throwsException,
      );
      final completed = coordinator.complete(replacement, snapshot(30));
      await started;
      expect(await completed, isFalse);
      expect((await store.load('s', 'u', 'p'))!.positionMs, 10);
    },
  );

  test('completion queued before a superseded replacement preserves the checkpoint', () async {
    final store = _HeldWriteStore();
    addTearDown(store.close);
    final coordinator = PlaylistSessionCheckpoint(store);
    expect(
      await coordinator.started(
        coordinator.beginIntent(snapshot(0).key),
        snapshot(10),
      ),
      isTrue,
    );
    final replacement = coordinator.beginIntent(snapshot(0).key);
    store.holdNext = true;
    final started = coordinator.started(replacement, snapshot(20));
    await store.entered.future;
    final completed = coordinator.complete(replacement, snapshot(30));
    final newest = coordinator.beginIntent(snapshot(0).key);
    store.release.complete();
    expect(await started, isFalse);
    expect(await completed, isFalse);
    expect((await store.load('s', 'u', 'p'))!.positionMs, 10);
    expect(await coordinator.started(newest, snapshot(40)), isTrue);
  });

  test('natural completion removes a checkpoint even while its commit is dispatched', () async {
    final gate = _HeldCommit();
    final store = PlaylistSessionStore(
      NativeDatabase.memory().interceptWith(gate),
    );
    addTearDown(store.close);
    final coordinator = PlaylistSessionCheckpoint(store);
    final owner = coordinator.beginIntent(snapshot(0).key);
    gate.holdNext = true;
    final accepted = coordinator.started(owner, snapshot(10));
    await gate.dispatched.future;
    final completed = coordinator.complete(owner, snapshot(20));
    gate.release.complete();
    expect(await accepted, isTrue);
    expect(await completed, isTrue);
    expect(await store.load('s', 'u', 'p'), isNull);
  });

  test(
    'a dispatched commit reports durability without restoring local ownership',
    () async {
      final gate = _HeldCommit();
      final store = PlaylistSessionStore(
        NativeDatabase.memory().interceptWith(gate),
      );
      addTearDown(store.close);
      final coordinator = PlaylistSessionCheckpoint(store);
      final first = coordinator.beginIntent(snapshot(0).key);
      gate.holdNext = true;
      final accepted = coordinator.started(first, snapshot(10));
      await gate.dispatched.future;
      final next = coordinator.beginIntent(snapshot(0).key);
      gate.release.complete();
      expect(await accepted, isTrue);
      expect(await coordinator.checkpoint(first, snapshot(99)), isFalse);
      expect(await coordinator.checkpoint(next, snapshot(90)), isFalse);
      expect((await store.load('s', 'u', 'p'))!.positionMs, 10);
    },
  );

  test('old queued drain cannot consume a replacement final capture', () async {
    final store = PlaylistSessionStore(NativeDatabase.memory());
    addTearDown(store.close);
    final coordinator = PlaylistSessionCheckpoint(store);
    final first = coordinator.beginIntent(snapshot(0).key);
    expect(await coordinator.started(first, snapshot(10)), isTrue);
    final stale = coordinator.checkpoint(first, snapshot(19));
    final next = coordinator.beginIntent(snapshot(0).key);
    final starting = coordinator.started(next, snapshot(20));
    final finishing = coordinator.finish(next, snapshot(29));
    expect(await stale, isFalse);
    expect(await starting, isTrue);
    expect(await finishing, isTrue);
    expect((await store.load('s', 'u', 'p'))!.positionMs, 29);
  });

  test(
    'finish keeps the departing capture while initial persistence is held',
    () async {
      final store = _HeldWriteStore()..holdNext = true;
      addTearDown(store.close);
      final coordinator = PlaylistSessionCheckpoint(store);
      final owner = coordinator.beginIntent(snapshot(0).key);
      final started = coordinator.started(owner, snapshot(10));
      await store.entered.future;
      final finishing = coordinator.finish(owner, snapshot(20));
      store.release.complete();
      expect(await started, isTrue);
      expect(await finishing, isTrue);
      expect(await coordinator.checkpoint(owner, snapshot(99)), isFalse);
      expect((await store.load('s', 'u', 'p'))!.positionMs, 20);
    },
  );

  test(
    'superseded queued starts release before the held write finishes',
    () async {
      final store = _HeldWriteStore()..holdNext = true;
      addTearDown(store.close);
      final coordinator = PlaylistSessionCheckpoint(store);
      final first = coordinator.beginIntent(snapshot(0).key);
      final held = coordinator.started(first, snapshot(10));
      await store.entered.future;
      final skipped = coordinator.beginIntent(snapshot(0).key);
      final stale = coordinator.started(skipped, snapshot(20));
      final last = coordinator.beginIntent(snapshot(0).key);
      final latest = coordinator.started(last, snapshot(30));
      final ready = await Future.any([
        stale,
        Future.delayed(Duration.zero, () => null),
      ]);
      store.release.complete();
      expect(await held, isFalse);
      expect(await latest, isTrue);
      expect(ready, isFalse);
      expect((await store.load('s', 'u', 'p'))!.positionMs, 30);
    },
  );

  test(
    'only owned natural completion with repeat off removes a session',
    () async {
      final store = PlaylistSessionStore(NativeDatabase.memory());
      addTearDown(store.close);
      final coordinator = PlaylistSessionCheckpoint(store);
      final owner = coordinator.beginIntent(snapshot(0).key);
      expect(await coordinator.started(owner, snapshot(1)), isTrue);
      expect(
        await coordinator.complete(owner, snapshot(2, repeat: 'all')),
        isFalse,
      );
      expect(
        await coordinator.complete(owner, snapshot(2, repeat: 'one')),
        isFalse,
      );
      expect((await store.load('s', 'u', 'p'))!.positionMs, 1);
      final queued = coordinator.checkpoint(owner, snapshot(2));
      final completion = coordinator.complete(owner, snapshot(3));
      expect(await queued, isFalse);
      expect(await completion, isTrue);
      expect(await store.load('s', 'u', 'p'), isNull);
    },
  );

  test(
    'dismissal invalidates a scoped intent before playback reports ready',
    () async {
      final store = PlaylistSessionStore(NativeDatabase.memory());
      addTearDown(store.close);
      final coordinator = PlaylistSessionCheckpoint(store);
      final owner = coordinator.beginIntent(snapshot(0).key);
      expect(await coordinator.started(owner, snapshot(1)), isTrue);
      final pending = coordinator.beginIntent(snapshot(0).key);
      expect(await coordinator.dismiss(snapshot(0).key), isTrue);
      expect(await coordinator.started(pending, snapshot(2)), isFalse);
      expect(await store.load('s', 'u', 'p'), isNull);
    },
  );

  test(
    'coalesces pending captures and flushes the departing capture',
    () async {
      final store = PlaylistSessionStore(NativeDatabase.memory());
      addTearDown(store.close);
      final coordinator = PlaylistSessionCheckpoint(store);
      final owner = coordinator.beginIntent(snapshot(0).key);
      expect(await coordinator.started(owner, snapshot(1)), isTrue);
      final old = coordinator.checkpoint(owner, snapshot(2));
      final newer = coordinator.checkpoint(owner, snapshot(3));
      final finalWrite = coordinator.finish(owner, snapshot(4));
      expect(await coordinator.checkpoint(owner, snapshot(5)), isFalse);
      expect(await old, isFalse);
      expect(await newer, isFalse);
      expect(await finalWrite, isTrue);
      expect((await store.load('s', 'u', 'p'))!.positionMs, 4);
      expect(await coordinator.checkpoint(owner, snapshot(6)), isFalse);
    },
  );

  test('removal fences a replacement with an uncommitted SQL write', () async {
    final store = _HeldWriteStore();
    addTearDown(store.close);
    final coordinator = PlaylistSessionCheckpoint(store);
    final first = coordinator.beginIntent(snapshot(0).key);
    expect(await coordinator.started(first, snapshot(10)), isTrue);
    final replacement = coordinator.beginIntent(snapshot(0).key);
    store.holdNext = true;
    final pending = coordinator.started(replacement, snapshot(20));
    await store.entered.future;
    final removed = coordinator.remove(replacement);
    store.release.complete();
    expect(await pending, isFalse);
    expect(await removed, isTrue);
    expect(await store.load('s', 'u', 'p'), isNull);
  });

  test(
    'rejected first write preserves payload and does not grant ownership',
    () async {
      final store = PlaylistSessionStore(NativeDatabase.memory());
      addTearDown(store.close);
      final oldLease = (await store.replace(
        snapshot(10),
        isCurrent: () => true,
      ))!;
      await store.customStatement('''CREATE TRIGGER fail_checkpoint
      BEFORE UPDATE OF payload ON playlist_checkpoints
      BEGIN SELECT RAISE(ABORT, 'forced write failure'); END''');
      final coordinator = PlaylistSessionCheckpoint(store);
      final replacement = coordinator.beginIntent(snapshot(0).key);
      await expectLater(
        coordinator.started(replacement, snapshot(20)),
        throwsException,
      );
      await store.customStatement('DROP TRIGGER fail_checkpoint');
      expect(await coordinator.checkpoint(replacement, snapshot(90)), isFalse);
      expect(await coordinator.complete(replacement, snapshot(100)), isFalse);
      expect((await store.load('s', 'u', 'p'))!.positionMs, 10);
      expect(await store.save(oldLease, 2, snapshot(11)), isTrue);
      expect((await store.load('s', 'u', 'p'))!.positionMs, 11);
    },
  );

  test('failed replacement preserves prior checkpoint and stale owners cannot write', () async {
    final store = PlaylistSessionStore(NativeDatabase.memory());
    addTearDown(store.close);
    final coordinator = PlaylistSessionCheckpoint(store);
    final first = coordinator.beginIntent(snapshot(0).key);
    expect(await coordinator.started(first, snapshot(10)), isTrue);
    final second = coordinator.beginIntent(snapshot(0).key);
    expect(await coordinator.checkpoint(first, snapshot(90)), isFalse);
    expect((await store.load('s', 'u', 'p'))!.positionMs, 10);
    expect(await coordinator.started(second, snapshot(20)), isTrue);
    expect(await coordinator.remove(second), isTrue);
    expect(await coordinator.checkpoint(second, snapshot(99)), isFalse);
    expect(await store.load('s', 'u', 'p'), isNull);
  });
}
