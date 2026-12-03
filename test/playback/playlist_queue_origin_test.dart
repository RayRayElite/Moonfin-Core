import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';

void main() {
  test(
    'playlist origin belongs to the live queue, not duplicate media items',
    () {
      final queue = QueueService();
      addTearDown(queue.dispose);
      const origin = PlaylistQueueOrigin(
        playlistId: 'playlist-7',
        serverId: 'server-a',
        userId: 'user-a',
        name: 'Mixed favourites',
      );
      final movie = {'Id': 'duplicate', 'Type': 'Movie'};
      queue.setQueue([movie, movie], startIndex: 1, source: origin);
      expect(queue.source, same(origin));
      expect(queue.source?.kind, QueueSourceKind.playlist);
      expect(queue.origin, same(origin));
      expect(queue.currentIndex, 1);
      expect(queue.items, [movie, movie]);
      queue.jumpTo(0);
      expect(queue.origin, same(origin));
    },
  );

  test(
    'source provenance survives existing navigation, edits and shuffle/repeat',
    () {
      final queue = QueueService();
      addTearDown(queue.dispose);
      const origin = PlaylistQueueOrigin(
        playlistId: 'p',
        serverId: 's',
        userId: 'u',
      );
      queue.setQueue(['a', 'b', 'c'], source: origin);
      for (final action in <void Function()>[
        () {
          queue.next();
        },
        () {
          queue.previous();
        },
        queue.toggleShuffle,
        queue.toggleShuffle,
        queue.toggleRepeat,
        () => queue.insertNext('d'),
        () => queue.addToQueue('e'),
        () => queue.addItems(['f']),
        () => queue.reorder(1, 3),
        () => queue.removeAt(1),
      ]) {
        action();
        expect(queue.origin, same(origin));
      }
      queue.setQueue(['ordinary']);
      expect(queue.origin, isNull);
    },
  );

  for (final operation in [
    'clear',
    'empty replacement',
    'remove last',
    'dispose',
  ]) {
    test('$operation releases playlist provenance with its queue', () {
      final queue = QueueService();
      const origin = PlaylistQueueOrigin(
        playlistId: 'playlist',
        serverId: 'server',
        userId: 'user',
      );
      queue.setQueue(['item'], source: origin);
      switch (operation) {
        case 'clear':
          queue.clear();
        case 'empty replacement':
          queue.setQueue([], source: origin);
        case 'remove last':
          queue.removeAt(0);
        case 'dispose':
          queue.dispose();
      }
      expect(queue.origin, isNull);
      if (operation != 'dispose') queue.dispose();
    });
  }
}
