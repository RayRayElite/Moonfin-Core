import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/offline/offline_catalog.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_playback.dart';
import 'package:moonfin/playback/playlist_session_restore.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:moonfin/playback/playlist_session_sync.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

class _Client extends Fake implements MediaServerClient {
  _Client(this.userId);
  @override
  final String? userId;
}

class _Factory extends Fake implements MediaServerClientFactory {
  final byServer = <String, MediaServerClient>{};
  @override
  MediaServerClient? getClientIfExists(String serverId) => byServer[serverId];
}

class _Manager extends Fake implements PlaybackManager {
  @override
  final QueueService queueService = QueueService();
}

/// Records every call the sync layer would receive.
class _Sink implements PlaylistSessionSyncSink {
  final calls = <String>[];
  @override
  void started(PlaylistSessionKey key, PlaylistSession session, {required bool restored}) => calls.add('started');
  @override
  void checkpointed(PlaylistSessionKey key, PlaylistSession session, {required bool playing}) => calls.add('checkpointed');
  @override
  void completed(PlaylistSessionKey key) => calls.add('completed');
  @override
  void dismissed(PlaylistSessionKey key, {bool takeover = false}) => calls.add('dismissed');
}

class _Catalog extends Fake implements OfflineCatalog {}

class _Offline extends Fake implements OfflineStreamResolver {}

AggregatedItem _item(String id, [String server = 's']) =>
    AggregatedItem(id: id, serverId: server, rawData: {'Id': id});

const _origin = PlaylistQueueOrigin(
  playlistId: 'p',
  serverId: 's',
  userId: 'u',
);

void main() {
  late _Factory factory;
  late _Manager manager;
  late PlaylistSessionStore store;
  late PlaylistSessionPlayback sessions;

  setUp(() {
    factory = _Factory()..byServer['s'] = _Client('u');
    manager = _Manager();
    store = PlaylistSessionStore(NativeDatabase.memory());
    sessions = PlaylistSessionPlayback(
      manager,
      factory,
      PlaylistSessionCheckpoint(store),
      _Catalog(),
      _Offline(),
    );
  });
  tearDown(() async {
    manager.queueService.dispose();
    await store.close();
  });

  Future<PlaylistSession?> saved() => store.load('s', 'u', 'p');

  test('playback that is not from a saved playlist gives sync nothing to send', () async {
    final sink = _Sink();
    sessions = PlaylistSessionPlayback(manager, factory, PlaylistSessionCheckpoint(store, sync: sink), _Catalog(), _Offline());
    // An album or a single episode: a queue with no playlist origin.
    manager.queueService.setQueue([_item('a'), _item('b')]);
    final owner = Object();
    for (final event in PlaylistPlaybackEvent.values) {
      await sessions.capture(event, owner, const Duration(seconds: 5));
      manager.queueService.next();
    }
    expect(sink.calls, isEmpty);
    // The same steps from a playlist do reach it, so the check above is real.
    manager.queueService.setQueue([_item('a'), _item('b')], source: _origin);
    final second = Object();
    await sessions.capture(PlaylistPlaybackEvent.ready, second, Duration.zero);
    await sessions.capture(PlaylistPlaybackEvent.checkpoint, second, const Duration(seconds: 3));
    expect(sink.calls, containsAllInOrder(['started', 'checkpointed']));
  });

  test(
    'fresh launch commits only on ready and later captures follow its owner',
    () async {
      manager.queueService.setQueue([_item('a'), _item('b')], source: _origin);
      final owner = Object();
      await sessions.capture(
        PlaylistPlaybackEvent.checkpoint,
        owner,
        Duration.zero,
      );
      expect(await saved(), isNull, reason: 'no ready, no ownership');
      await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
      manager.queueService.next();
      await sessions.capture(
        PlaylistPlaybackEvent.checkpoint,
        owner,
        const Duration(seconds: 7),
      );
      final value = (await saved())!;
      expect(value.itemIds[value.currentOccurrence], 'b');
      expect(value.positionMs, 7000);
      // A stale owner cannot write after a newer launch began.
      final newer = Object();
      manager.queueService.setQueue([_item('a'), _item('b')], source: _origin);
      await sessions.capture(PlaylistPlaybackEvent.ready, newer, Duration.zero);
      manager.queueService.next();
      await sessions.capture(
        PlaylistPlaybackEvent.checkpoint,
        owner,
        const Duration(seconds: 99),
      );
      expect((await saved())!.positionMs, 0);
    },
  );

  test('a signed-out or switched account cannot write the session', () async {
    manager.queueService.setQueue([_item('a')], source: _origin);
    final owner = Object();
    await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
    factory.byServer['s'] = _Client('someone-else');
    await sessions.capture(
      PlaylistPlaybackEvent.departing,
      owner,
      const Duration(seconds: 50),
    );
    expect((await saved())!.positionMs, 0);
  });

  test(
    'an occurrence from another server is left out of the session',
    () async {
      factory.byServer['other'] = _Client('u');
      manager.queueService.setQueue([
        _item('a'),
        _item('x', 'other'),
        _item('b'),
      ], source: _origin);
      final owner = Object();
      await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
      expect((await saved())!.itemIds, ['a', 'b']);
      // While the foreign occurrence plays nothing is saved, and saving resumes
      // after it.
      manager.queueService.next();
      await sessions.capture(
        PlaylistPlaybackEvent.checkpoint,
        owner,
        const Duration(seconds: 5),
      );
      expect((await saved())!.positionMs, 0);
      manager.queueService.next();
      await sessions.capture(
        PlaylistPlaybackEvent.checkpoint,
        owner,
        const Duration(seconds: 8),
      );
      final value = (await saved())!;
      expect(value.itemIds[value.currentOccurrence], 'b');
      expect(value.positionMs, 8000);
    },
  );

  test(
    'the playlist completes even when a track from another server ends it',
    () async {
      factory.byServer['other'] = _Client('u');
      manager.queueService.setQueue([
        _item('a'),
        _item('x', 'other'),
      ], source: _origin);
      final owner = Object();
      await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
      manager.queueService.next();
      await sessions.capture(
        PlaylistPlaybackEvent.completed,
        owner,
        Duration.zero,
      );
      expect(await saved(), isNull);
    },
  );

  test(
    'Stop during a track from another server saves the next playlist entry',
    () async {
      factory.byServer['other'] = _Client('u');
      manager.queueService.setQueue([
        _item('a'),
        _item('x', 'other'),
        _item('b'),
      ], source: _origin);
      final owner = Object();
      await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
      manager.queueService.next();
      await sessions.capture(
        PlaylistPlaybackEvent.departing,
        owner,
        const Duration(seconds: 40),
      );
      final value = (await saved())!;
      expect(value.itemIds[value.currentOccurrence], 'b');
      expect(value.positionMs, 0);
    },
  );

  test('natural completion removes a fully restored session', () async {
    manager.queueService.setQueue([_item('a')], source: _origin);
    final owner = Object();
    await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
    expect(await saved(), isNotNull);
    await sessions.capture(
      PlaylistPlaybackEvent.completed,
      owner,
      Duration.zero,
    );
    expect(await saved(), isNull);
  });

  group('Resume & Skip', () {
    final original = PlaylistSession(
      serverId: 's',
      userId: 'u',
      playlistId: 'p',
      itemIds: ['a', 'gone', 'c', 'a'],
      activeOrder: [0, 1, 2, 3],
      originalOrder: [0, 1, 2, 3],
      currentOccurrence: 0,
      positionMs: 0,
      shuffled: false,
      repeat: 'none',
    );

    PlaylistSessionRestore launch() {
      final plan = PlaylistSessionRestore.prepare(original, {
        'a': _item('a'),
        'c': _item('c'),
      }, restart: false)!;
      manager.queueService.restoreSessionQueue(
        plan.items,
        activeOrder: plan.order.active,
        originalOrder: plan.order.original,
        currentOccurrence: plan.order.occurrence,
        shuffled: plan.order.shuffled,
        repeat: plan.order.repeat,
        source: _origin,
      );
      return plan;
    }

    test(
      'keeps saving progress without dropping the unavailable occurrence',
      () async {
        final owner = sessions.launchOwner(launch());
        await sessions.capture(
          PlaylistPlaybackEvent.ready,
          owner,
          Duration.zero,
        );
        manager.queueService.next();
        await sessions.capture(
          PlaylistPlaybackEvent.departing,
          owner,
          const Duration(seconds: 12),
        );
        final value = (await saved())!;
        expect(
          [for (final o in value.activeOrder) value.itemIds[o]],
          ['a', 'gone', 'c', 'a'],
        );
        expect(value.itemIds[value.currentOccurrence], 'c');
        expect(value.currentOccurrence, 2);
        expect(value.positionMs, 12000);
      },
    );

    test('completing the playable occurrences keeps the session', () async {
      final owner = sessions.launchOwner(launch());
      await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
      manager.queueService
        ..next()
        ..next();
      await sessions.capture(
        PlaylistPlaybackEvent.completed,
        owner,
        Duration.zero,
      );
      final value = (await saved())!;
      // Nothing unavailable lies ahead, so the cursor wraps to the first one.
      expect(value.itemIds[value.currentOccurrence], 'gone');
      expect(value.positionMs, 0);
      expect(value.itemIds, hasLength(4));
    });

    test(
      'a queue that no longer matches the plan is never persisted',
      () async {
        final owner = sessions.launchOwner(launch());
        manager.queueService.setQueue([_item('a')], source: _origin);
        await sessions.capture(
          PlaylistPlaybackEvent.ready,
          owner,
          Duration.zero,
        );
        await sessions.capture(
          PlaylistPlaybackEvent.departing,
          owner,
          const Duration(seconds: 3),
        );
        expect(await saved(), isNull);
      },
    );
  });

  group('durations in the saved summary', () {
    AggregatedItem timed(String id, int? minutes) => AggregatedItem(
      id: id,
      serverId: 's',
      rawData: {
        'Id': id,
        'RunTimeTicks': ?(minutes == null ? null : minutes * 60 * 10000000),
      },
    );

    Future<PlaylistSessionDurations?> savedDurations() async =>
        (await store.summariesFor('s', 'u')).single.summary?.durations;

    test('come from the queue the player holds, edits included', () async {
      manager.queueService.setQueue([
        timed('a', 10),
        timed('b', 20),
        timed('a', 10),
        timed('live', null),
      ], source: _origin);
      final owner = Object();
      await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
      manager.queueService.next();
      await sessions.capture(
        PlaylistPlaybackEvent.checkpoint,
        owner,
        const Duration(minutes: 5),
      );
      expect(await savedDurations(), (
        totalMs: const Duration(minutes: 40).inMilliseconds,
        remainingMs: const Duration(minutes: 15 + 10).inMilliseconds,
        unknown: 1,
      ));
    });

    test('missing media counts as unknown', () async {
      final original = PlaylistSession(
        serverId: 's',
        userId: 'u',
        playlistId: 'p',
        itemIds: ['a', 'gone', 'c'],
        activeOrder: [0, 1, 2],
        originalOrder: [0, 1, 2],
        currentOccurrence: 0,
        positionMs: 0,
        shuffled: false,
        repeat: 'all',
      );
      final plan = PlaylistSessionRestore.prepare(original, {
        'a': timed('a', 10),
        'c': timed('c', 30),
      }, restart: false)!;
      manager.queueService.restoreSessionQueue(
        plan.items,
        activeOrder: plan.order.active,
        originalOrder: plan.order.original,
        currentOccurrence: plan.order.occurrence,
        shuffled: plan.order.shuffled,
        repeat: plan.order.repeat,
        source: _origin,
      );
      final owner = sessions.launchOwner(plan);
      await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
      expect(await savedDurations(), (
        totalMs: const Duration(minutes: 40).inMilliseconds,
        remainingMs: const Duration(minutes: 40).inMilliseconds,
        unknown: 1,
      ));
    });
  });
}
