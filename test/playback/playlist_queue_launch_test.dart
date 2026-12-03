import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:server_core/server_core.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/playback/playlist_queue_origin.dart';
import 'package:moonfin/playback/queue_source.dart';
import 'package:playback_core/playback_core.dart';

class _Client extends Fake implements MediaServerClient {
  _Client(this.userId);
  @override
  final String? userId;
}

class _Factory extends Fake implements MediaServerClientFactory {
  @override
  final clients = <String, MediaServerClient>{};
  @override
  MediaServerClient? getClientIfExists(String id) => clients[id];
  @override
  String serverIdOf(MediaServerClient client) =>
      clients.entries.firstWhere((e) => identical(e.value, client)).key;
}

void main() {
  late _Factory factory;
  setUp(() async {
    await GetIt.instance.reset();
    factory = _Factory()..clients['server-a'] = _Client('user-a');
    GetIt.instance.registerSingleton<MediaServerClientFactory>(factory);
  });
  tearDown(() => GetIt.instance.reset());

  test(
    'explicit playlist carries actual id, name and matching server user',
    () {
      final playlist = AggregatedItem(
        id: 'playlist-7',
        serverId: 'server-a',
        rawData: {'Type': 'Playlist', 'Name': 'Mixed favourites'},
      );
      final origin = playlistQueueOriginFor(playlist)!;
      expect(origin.playlistId, 'playlist-7');
      expect(origin.serverId, 'server-a');
      expect(origin.userId, 'user-a');
      expect(origin.name, 'Mixed favourites');
      final source = queueSourceFor(playlist);
      expect(source, isA<PlaylistQueueOrigin>());
      expect(source?.kind, QueueSourceKind.playlist);
      expect((source as PlaylistQueueOrigin).playlistId, origin.playlistId);
    },
  );

  for (final missing in ['factory', 'server', 'user']) {
    test(
      'canonical source retains classification without $missing metadata',
      () {
        if (missing == 'user') factory.clients['server-a'] = _Client(null);
        if (missing == 'factory') {
          GetIt.instance.unregister<MediaServerClientFactory>();
        }
        final item = AggregatedItem(
          id: 'playlist-7',
          serverId: missing == 'server' ? 'unavailable' : 'server-a',
          rawData: {'Type': 'Playlist', 'Name': 'Mixed favourites'},
        );
        final source = queueSourceFor(item);
        expect(source?.kind, QueueSourceKind.playlist);
        expect(source, isNot(isA<PlaylistQueueOrigin>()));
        final queue = QueueService();
        addTearDown(queue.dispose);
        queue.setQueue(['item'], source: source);
        expect(queue.source, same(source));
        expect(queue.origin, isNull);
      },
    );
  }

  for (final kind in ['Movie', 'Episode', 'BoxSet', 'CollectionFolder', '']) {
    test('$kind never acquires playlist origin from its title', () {
      expect(
        playlistQueueOriginFor(
          AggregatedItem(
            id: 'p',
            serverId: 'server-a',
            rawData: {'Type': kind, 'Name': 'Mixed favourites'},
          ),
        ),
        isNull,
      );
    });
  }
  for (final missing in ['playlist', 'server', 'user', 'factory']) {
    test('missing $missing identity does not prevent an unlabelled launch', () {
      if (missing == 'user') factory.clients['server-a'] = _Client(null);
      if (missing == 'factory') {
        GetIt.instance.unregister<MediaServerClientFactory>();
      }
      expect(
        playlistQueueOriginFor(
          AggregatedItem(
            id: missing == 'playlist' ? '' : 'p',
            serverId: missing == 'server' ? 'unknown' : 'server-a',
            rawData: {'Type': 'Playlist'},
          ),
        ),
        isNull,
      );
    });
  }

  test(
    'same-named playlist ids retain independent server and account scopes',
    () {
      factory.clients['server-b'] = _Client('user-b');
      AggregatedItem item(String server) => AggregatedItem(
        id: '7',
        serverId: server,
        rawData: {'Type': 'Playlist', 'Name': 'Same name'},
      );
      final first = playlistQueueOriginFor(item('server-a'))!;
      final otherServer = playlistQueueOriginFor(item('server-b'))!;
      factory.clients['server-a'] = _Client('user-c');
      final otherUser = playlistQueueOriginFor(item('server-a'))!;
      expect(first.name, otherServer.name);
      expect(first.serverId, isNot(otherServer.serverId));
      expect(first.userId, isNot(otherUser.userId));
      expect(first.userId, 'user-a');
    },
  );
}
