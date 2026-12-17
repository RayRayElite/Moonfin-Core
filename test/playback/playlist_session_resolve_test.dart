import 'dart:async';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/offline/offline_catalog.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_playback.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

DioException _status(int code) => DioException(
  requestOptions: RequestOptions(),
  response: Response(requestOptions: RequestOptions(), statusCode: code),
  type: DioExceptionType.badResponse,
);

/// A server that answers ID lookups after a delay the test controls and
/// records how many requests were open at once. Only the three calls
/// `PlaylistSessionPlayback.resolve` makes are answered.
class _Items extends Fake implements ItemsApi {
  _Items(this.known);

  /// IDs the server still has; anything else is gone.
  final Set<String> known;

  /// Delay for the n-th lookup (0-based, in the order it was sent).
  Duration Function(int n) delay = (_) => Duration.zero;

  /// When set, a lookup of a batch with a missing ID fails with this status,
  /// as Jellyfin and Emby can do, instead of leaving the ID out (Plex).
  int? statusForMissing;

  /// Throws this for the n-th lookup instead of answering.
  Object? Function(int n)? fail;

  /// Items whose lookup answers without playable media.
  final Set<String> unplayable = {};

  var sent = 0;
  var inFlight = 0;
  var maxInFlight = 0;
  var singles = 0;
  final sentBatches = <List<String>>[];

  Map<String, dynamic> _raw(String id) => {
    'Id': id,
    'MediaSources': unplayable.contains(id)
        ? <Object>[]
        : [
            {'Id': id},
          ],
    'RunTimeTicks': 6000000000,
  };

  Future<T> _answer<T>(int n, FutureOr<T> Function() build) async {
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    try {
      await Future<void>.delayed(delay(n));
      final error = fail?.call(n);
      if (error != null) throw error;
      return await build();
    } finally {
      inFlight--;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    final named = invocation.namedArguments;
    if (name == #getPlaylistItems) {
      return Future.value(<String, dynamic>{
        'Items': <Object>[],
        'TotalRecordCount': 0,
      });
    }
    if (name == #getItems) {
      final ids = (named[#ids] as List).cast<String>();
      sentBatches.add(ids);
      return _answer(sent++, () {
        final present = ids.where(known.contains).toList();
        if (present.length != ids.length && statusForMissing != null) {
          throw _status(statusForMissing!);
        }
        return <String, dynamic>{'Items': present.map(_raw).toList()};
      });
    }
    if (name == #getItem) {
      singles++;
      final id = invocation.positionalArguments.first as String;
      return _answer(sent++, () {
        if (!known.contains(id)) throw _status(404);
        return _raw(id);
      });
    }
    return super.noSuchMethod(invocation);
  }
}

class _Client extends Fake implements MediaServerClient {
  _Client(this.userId, this.itemsApi);
  @override
  final String? userId;
  @override
  final ItemsApi itemsApi;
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

class _Catalog extends Fake implements OfflineCatalog {}

class _Offline extends Fake implements OfflineStreamResolver {}

PlaylistSession _saved(List<String> ids) => PlaylistSession(
  serverId: 's',
  userId: 'u',
  playlistId: 'p',
  itemIds: ids,
  activeOrder: [for (var i = 0; i < ids.length; i++) i],
  originalOrder: [for (var i = 0; i < ids.length; i++) i],
  currentOccurrence: 0,
  positionMs: 0,
  shuffled: false,
  repeat: 'none',
);

void main() {
  late _Items items;
  late _Manager manager;
  late PlaylistSessionStore store;
  late PlaylistSessionPlayback sessions;

  List<String> ids(int count) => [for (var i = 0; i < count; i++) 'i$i'];

  void server(Iterable<String> have) {
    items = _Items(have.toSet());
    final factory = _Factory()..byServer['s'] = _Client('u', items);
    manager = _Manager();
    store = PlaylistSessionStore(NativeDatabase.memory());
    sessions = PlaylistSessionPlayback(
      manager,
      factory,
      PlaylistSessionCheckpoint(store),
      _Catalog(),
      _Offline(),
    );
  }

  tearDown(() async {
    manager.queueService.dispose();
    await store.close();
  });

  test('resolves every ID, in batches, with the requests overlapping', () async {
    final all = ids(1000);
    server(all);
    items.delay = (_) => const Duration(milliseconds: 5);

    final result = await sessions.resolve(_saved(all), () => true);

    expect(result.media.keys, all, reason: 'none dropped, saved order kept');
    expect(items.sentBatches, hasLength(20));
    expect(items.sentBatches.every((b) => b.length <= 50), isTrue);
    expect(items.maxInFlight, greaterThan(1));
    expect(items.maxInFlight, lessThanOrEqualTo(PlaylistSessionPlayback.lookupConcurrency));
  });

  test('responses that arrive out of order do not change the result order', () async {
    final all = ids(400);
    server(all);
    // The first requests are the slowest, so their answers land last.
    items.delay = (n) => Duration(milliseconds: 40 - n * 4);

    final result = await sessions.resolve(_saved(all), () => true);

    expect(result.media.keys, all);
  });

  test('duplicate saved occurrences are looked up once', () async {
    server(['a', 'b']);
    final result = await sessions.resolve(_saved(['a', 'b', 'a', 'a']), () => true);

    expect(items.sentBatches.expand((b) => b), ['a', 'b']);
    expect(result.media.keys, ['a', 'b']);
  });

  test('an ID the server no longer has is left out; the rest still resolve (Plex)', () async {
    final all = ids(120);
    server(all.where((id) => id != 'i77'));

    final result = await sessions.resolve(_saved(all), () => true);

    expect(result.media.length, 119);
    expect(result.media.containsKey('i77'), isFalse);
  });

  test('a batch rejected as not found is retried per ID, losing only the gone IDs', () async {
    final all = ids(120);
    server(all.where((id) => id != 'i77' && id != 'i3'));
    items.statusForMissing = 404;

    final result = await sessions.resolve(_saved(all), () => true);

    expect(result.media.keys, all.where((id) => id != 'i77' && id != 'i3'));
    expect(items.singles, 100, reason: 'only the two batches holding a gone ID');
  });

  test('items without playable media are not offered for restore', () async {
    server(['a', 'b', 'c']);
    items.unplayable.add('b');

    final result = await sessions.resolve(_saved(['a', 'b', 'c']), () => true);

    expect(result.media.keys, ['a', 'c']);
  });

  test('a server error fails the resolve and stops starting new lookups', () async {
    final all = ids(2000); // 40 batches
    server(all);
    items.delay = (_) => const Duration(milliseconds: 5);
    items.fail = (n) => n == 2 ? _status(500) : null;

    await expectLater(
      sessions.resolve(_saved(all), () => true),
      throwsA(isA<DioException>()),
    );

    expect(
      items.sentBatches.length,
      lessThan(10),
      reason: 'the remaining ~35 batches must not be sent after the failure',
    );
  });

  test('leaving the screen mid-resolve throws and stops further lookups', () async {
    final all = ids(2000);
    server(all);
    items.delay = (_) => const Duration(milliseconds: 5);
    var wanted = true;

    final done = sessions.resolve(_saved(all), () => wanted);
    await Future<void>.delayed(const Duration(milliseconds: 12));
    wanted = false;

    await expectLater(done, throwsA(isA<StateError>()));
    final afterLeave = items.sentBatches.length;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(items.sentBatches.length, afterLeave, reason: 'nothing started later');
    expect(afterLeave, lessThan(40));
  });

  test('answers that land after the caller left are discarded', () async {
    final all = ids(100);
    server(all);
    items.delay = (_) => const Duration(milliseconds: 10);
    var wanted = true;

    final done = sessions.resolve(_saved(all), () => wanted);
    // Both lookups are already in flight; only their answers are pending.
    await Future<void>.delayed(const Duration(milliseconds: 3));
    wanted = false;

    await expectLater(done, throwsA(isA<StateError>()));
  });

  test('a 9,929-item queue resolves completely with the small request count', () async {
    final all = ids(9929);
    server(all);
    items.delay = (_) => const Duration(milliseconds: 4);
    final watch = Stopwatch()..start();

    final result = await sessions.resolve(_saved(all), () => true);
    watch.stop();

    expect(result.media.length, 9929);
    expect(items.sentBatches, hasLength(199));
    // ignore: avoid_print
    print(
      'RESOLVE_BENCH items=9929 requests=${items.sentBatches.length} '
      'latency=4ms maxInFlight=${items.maxInFlight} elapsed=${watch.elapsedMilliseconds}ms',
    );
  });
}
