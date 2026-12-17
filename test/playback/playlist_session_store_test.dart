import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:sqlite3/sqlite3.dart';

PlaylistSession fixture(String playlist, int pos) => PlaylistSession(
  serverId: 'server',
  userId: 'user',
  playlistId: playlist,
  itemIds: ['a', 'a'],
  activeOrder: [1, 0],
  originalOrder: [0, 1],
  currentOccurrence: 1,
  positionMs: pos,
  shuffled: true,
  repeat: 'none',
);

void main() {
  test('reopens a database interrupted during first schema creation', () async {
    final directory = await Directory(
      Platform.environment['TMPDIR'] ?? Directory.systemTemp.path,
    ).createTemp('playlist_schema_test_');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/sessions.sqlite');
    final partial = sqlite3.open(file.path);
    try {
      partial.execute(
        'CREATE TABLE playlist_generation (value INTEGER NOT NULL)',
      );
      partial.execute('INSERT INTO playlist_generation VALUES (17)');
    } finally {
      partial.dispose();
    }
    final store = PlaylistSessionStore(NativeDatabase(file));
    addTearDown(store.close);
    final lease = await store.replace(
      fixture('one', 12),
      isCurrent: () => true,
    );
    expect(lease?.generation, 18);
    expect((await store.load('server', 'user', 'one'))!.positionMs, 12);
  });

  test('ownership loss before commit rolls back payload and lease', () async {
    final store = PlaylistSessionStore(NativeDatabase.memory());
    addTearDown(store.close);
    final original = (await store.replace(
      fixture('one', 12),
      isCurrent: () => true,
    ))!;
    var checks = 0;
    expect(
      await store.replace(fixture('one', 99), isCurrent: () => ++checks == 1),
      isNull,
    );
    expect((await store.load('server', 'user', 'one'))!.positionMs, 12);
    expect(await store.save(original, 2, fixture('one', 14)), isTrue);
    expect(await store.save(original, 1, fixture('one', 13)), isFalse);
    expect((await store.load('server', 'user', 'one'))!.positionMs, 14);
  });

  test(
    'full store rejects new records without evicting saved playlists',
    () async {
      final store = PlaylistSessionStore(NativeDatabase.memory());
      addTearDown(store.close);
      for (var i = 0; i < PlaylistSessionStore.maxSessions; i++) {
        await store.replace(fixture('$i', i), isCurrent: () => true);
      }
      await expectLater(
        store.replace(fixture('extra', 1), isCurrent: () => true),
        throwsException,
      );
      expect((await store.load('server', 'user', '0'))!.positionMs, 0);
      await store.replace(fixture('0', 99), isCurrent: () => true);
      expect((await store.load('server', 'user', '0'))!.positionMs, 99);
      expect(await store.removeKey(fixture('0', 0).key), isTrue);
      expect(
        await store.replace(fixture('extra', 1), isCurrent: () => true),
        isNotNull,
      );
    },
  );

  test('corrupt payload fails explicitly and remains dismissible', () async {
    final store = PlaylistSessionStore(NativeDatabase.memory());
    addTearDown(store.close);
    await store.replace(fixture('bad', 1), isCurrent: () => true);
    await store.replace(fixture('good', 2), isCurrent: () => true);
    await store.customStatement(
      "UPDATE playlist_checkpoints SET payload='{' WHERE playlist_id='bad'",
    );
    await expectLater(
      store.load('server', 'user', 'bad'),
      throwsFormatException,
    );
    expect((await store.load('server', 'user', 'good'))!.positionMs, 2);
    expect(await store.removeKey(fixture('bad', 0).key), isTrue);
  });

  test('durable claims fence stale writes and deletion for each key', () async {
    final store = PlaylistSessionStore(NativeDatabase.memory());
    addTearDown(store.close);
    final first = (await store.replace(
      fixture('one', 11),
      isCurrent: () => true,
    ))!;
    final second = (await store.replace(
      fixture('one', 12),
      isCurrent: () => true,
    ))!;
    expect(await store.save(first, 2, fixture('one', 99)), isFalse);
    expect((await store.load('server', 'user', 'one'))!.positionMs, 12);
    expect(await store.remove(second, 1), isTrue);
    expect(await store.save(second, 1, fixture('one', 99)), isFalse);
    expect(await store.load('server', 'user', 'one'), isNull);
    await store.replace(fixture('one', 14), isCurrent: () => true);
    expect(await store.save(second, 8, fixture('one', 99)), isFalse);
    expect((await store.load('server', 'user', 'one'))!.positionMs, 14);
    await store.replace(fixture('two', 25), isCurrent: () => true);
    expect((await store.load('server', 'user', 'two'))!.positionMs, 25);
  });

  test(
    'committed records survive close and preserve account isolation',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'playlist_store_test_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final path = File('${directory.path}/sessions.sqlite');
      var store = PlaylistSessionStore(NativeDatabase.createInBackground(path));
      await store.replace(fixture('one', 42), isCurrent: () => true);
      await store.close();
      store = PlaylistSessionStore(NativeDatabase.createInBackground(path));
      expect((await store.load('server', 'user', 'one'))!.positionMs, 42);
      expect(await store.load('server', 'different-user', 'one'), isNull);
      expect(await store.load('different-server', 'user', 'one'), isNull);
      await store.close();
    },
  );
}
