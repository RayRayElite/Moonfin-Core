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
    sessions = PlaylistSessionPlayback(manager, factory, PlaylistSessionCheckpoint(store), _Catalog(), _Offline());
  });
  tearDown(() async {
    manager.queueService.dispose();
    await store.close();
  });

  // Regression test for slow repeat/shuffle changes on large queues. Measures
  // the work one change causes below the UI:
  // the queue operation and the session capture that follows it. Printed for
  // the record; asserts only that the work completes and keeps the mode.
  for (final n in [98, 554, 5599, 9929]) {
    test('mode change costs at $n entries', () async {
      final q = manager.queueService;
      q.setQueue([for (var i = 0; i < n; i++) _item('i$i')], source: _origin);
      final owner = Object();
      await sessions.capture(PlaylistPlaybackEvent.ready, owner, Duration.zero);
      final w = Stopwatch();
      int us(void Function() f) { w..reset()..start(); f(); w.stop(); return w.elapsedMicroseconds; }
      final repeat = us(q.toggleRepeat);
      w..reset()..start();
      await sessions.capture(PlaylistPlaybackEvent.checkpoint, owner, const Duration(seconds: 3));
      final captureRepeat = w.elapsedMicroseconds;
      final shuffle = us(q.toggleShuffle);
      w..reset()..start();
      await sessions.capture(PlaylistPlaybackEvent.checkpoint, owner, const Duration(seconds: 3));
      final captureShuffle = w.elapsedMicroseconds;
      final snap = us(() => q.occurrences);
      // ignore: avoid_print
      print('MODE_BENCH n=$n toggleRepeat=${repeat}us captureAfterRepeat=${captureRepeat}us '
          'toggleShuffle=${shuffle}us captureAfterShuffle=${captureShuffle}us occurrencesSnapshot=${snap}us');
      // Before the fix a snapshot cost ~2 ms per entry (63 s at 9,929), which
      // made every repeat/shuffle change take seconds at 5,599 entries. The
      // bounds are loose enough for a loaded CI machine.
      expect(snap, lessThan(500000), reason: 'queue snapshot of $n entries');
      if (n >= 554) {
        expect(captureRepeat, lessThan(5000000));
        expect(captureShuffle, lessThan(5000000));
      }
      expect(q.repeatMode, RepeatMode.repeatAll);
      expect((await store.load('s', 'u', 'p'))!.repeat, 'all');
    });
  }
}
