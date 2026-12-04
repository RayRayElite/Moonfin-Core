import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:sqlite3/sqlite3.dart';

PlaylistSession session(String playlist, {int pos = 0, int current = 1}) =>
    PlaylistSession(
      serverId: 'server',
      userId: 'user',
      playlistId: playlist,
      playlistName: 'Name $playlist',
      itemIds: ['a', 'b', 'a'],
      activeOrder: [2, 0, 1],
      originalOrder: [0, 1, 2],
      currentOccurrence: current,
      positionMs: pos,
      shuffled: true,
      repeat: 'all',
    );

void main() {
  test('a summary places the current occurrence in the active order', () {
    final summary = PlaylistSessionSummary.of(session('p', pos: 90, current: 0));
    expect(summary.currentItemId, 'a');
    expect(summary.position, 2, reason: 'occurrence 0 is second when active');
    expect(summary.total, 3);
    expect(summary.positionMs, 90);
    expect(summary.shuffled, isTrue);
    expect(summary.repeat, 'all');
    expect(summary.playlistName, 'Name p');
    final decoded = PlaylistSessionSummary.decode(summary.encode())!;
    expect(decoded.position, 2);
    expect(decoded.currentItemId, 'a');
  });

  test('a malformed summary decodes to null', () {
    expect(PlaylistSessionSummary.decode(null), isNull);
    expect(PlaylistSessionSummary.decode('nonsense'), isNull);
    expect(PlaylistSessionSummary.decode('{"item":"a"}'), isNull);
    expect(
      PlaylistSessionSummary.decode(
        '{"item":"a","position":4,"total":3,"positionMs":0,'
        '"shuffled":false,"repeat":"none"}',
      ),
      isNull,
    );
  });

  test('lists most recently played first and follows saves', () async {
    var now = DateTime(2026, 12, 4, 10);
    final store = PlaylistSessionStore(
      NativeDatabase.memory(),
      clock: () => now,
    );
    addTearDown(store.close);
    var changes = 0;
    store.changes.addListener(() => changes++);
    final one = (await store.replace(session('one'), isCurrent: () => true))!;
    now = now.add(const Duration(minutes: 1));
    await store.replace(session('two'), isCurrent: () => true);
    expect(changes, 2);
    var listed = await store.summariesFor('server', 'user');
    expect(listed.map((l) => l.key.playlist), ['two', 'one']);

    now = now.add(const Duration(minutes: 1));
    expect(await store.save(one, 1, session('one', pos: 42, current: 2)), isTrue);
    expect(changes, 3, reason: 'a save updates what a card shows');
    listed = await store.summariesFor('server', 'user');
    expect(listed.map((l) => l.key.playlist), ['one', 'two']);
    expect(listed.first.summary!.positionMs, 42);
    expect(listed.first.summary!.position, 1);
    expect(listed.first.updatedAt, now);

    expect(await store.save(one, 1, session('one', pos: 7)), isFalse);
    expect(changes, 3, reason: 'a rejected stale save changes nothing');
    expect(await store.summariesFor('server', 'other'), isEmpty);
  });

  test('contains answers without reading the queue', () async {
    final store = PlaylistSessionStore(NativeDatabase.memory());
    addTearDown(store.close);
    expect(await store.contains('server', 'user', 'one'), isFalse);
    await store.replace(session('one'), isCurrent: () => true);
    expect(await store.contains('server', 'user', 'one'), isTrue);
    expect(await store.contains('server', 'other', 'one'), isFalse);
  });

  test('upgrades a version 1 database and summarizes its sessions', () async {
    final directory = await Directory(
      Platform.environment['TMPDIR'] ?? Directory.systemTemp.path,
    ).createTemp('playlist_summary_test_');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/sessions.sqlite');
    final legacy = sqlite3.open(file.path);
    try {
      legacy.execute('CREATE TABLE playlist_generation (value INTEGER NOT NULL)');
      legacy.execute('INSERT INTO playlist_generation VALUES (3)');
      legacy.execute('''CREATE TABLE playlist_checkpoints (
      server_id TEXT NOT NULL, user_id TEXT NOT NULL, playlist_id TEXT NOT NULL,
      generation INTEGER NOT NULL, sequence INTEGER NOT NULL,
      payload TEXT NOT NULL, payload_bytes INTEGER NOT NULL,
      PRIMARY KEY (server_id, user_id, playlist_id))''');
      final payload = session('old', pos: 5000, current: 2).encode();
      legacy.execute(
        'INSERT INTO playlist_checkpoints VALUES (?,?,?,?,?,?,?)',
        ['server', 'user', 'old', 3, 4, payload, payload.length],
      );
      legacy.execute(
        'INSERT INTO playlist_checkpoints VALUES (?,?,?,?,?,?,?)',
        ['server', 'user', 'broken', 2, 1, '{', 1],
      );
      legacy.execute('PRAGMA user_version = 1');
    } finally {
      legacy.dispose();
    }
    final store = PlaylistSessionStore(
      NativeDatabase(file),
      clock: () => DateTime(2026, 12, 4),
    );
    addTearDown(store.close);
    final listed = await store.summariesFor('server', 'user');
    expect(listed.map((l) => l.key.playlist), ['broken', 'old']);
    expect(listed.first.summary, isNull, reason: 'unreadable but dismissable');
    expect(listed.last.summary!.positionMs, 5000);
    expect(listed.last.summary!.position, 1);
    expect((await store.load('server', 'user', 'old'))!.positionMs, 5000);
    final stored = await store.customSelect(
      "SELECT playlist_id, summary FROM playlist_checkpoints ORDER BY playlist_id",
    ).get();
    expect(stored.first.readNullable<String>('summary'), isNull);
    expect(
      PlaylistSessionSummary.decode(stored.last.readNullable<String>('summary'))!
          .positionMs,
      5000,
      reason: 'the queue is decoded once, then its summary is kept',
    );
    final lease = await store.replace(session('new'), isCurrent: () => true);
    expect(lease!.generation, 4, reason: 'the lease counter carries on');
    expect(
      (await store.summariesFor('server', 'user')).first.key.playlist,
      'new',
    );
  });
}
