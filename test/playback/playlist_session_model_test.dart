import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:playback_core/playback_core.dart';

void main() {
  test('rejects an oversized encoded snapshot without truncating it', () {
    final order = List.generate(10000, (index) => index);
    final session = PlaylistSession(
      serverId: 's',
      userId: 'u',
      playlistId: 'p',
      itemIds: List.filled(order.length, 'x' * 1024),
      activeOrder: order,
      originalOrder: order,
      currentOccurrence: 0,
      positionMs: 0,
      shuffled: false,
      repeat: 'none',
    );
    expect(session.encode, throwsFormatException);
  });

  test('round trip preserves duplicate media and independent queue orders', () {
    final session = PlaylistSession(
      serverId: 'server',
      userId: 'user',
      playlistId: 'playlist',
      itemIds: ['same', 'other', 'same'],
      activeOrder: [2, 0, 1],
      originalOrder: [1, 0, 2],
      currentOccurrence: 2,
      positionMs: 1234,
      shuffled: true,
      repeat: 'all',
    );
    final restored = PlaylistSession.decode(session.encode());
    expect(restored.itemIds, ['same', 'other', 'same']);
    expect(restored.activeOrder, [2, 0, 1]);
    expect(restored.originalOrder, [1, 0, 2]);
    expect(restored.currentOccurrence, 2);
    expect(restored.positionMs, 1234);
    expect(restored.repeat, 'all');
    final encoded = session.encode();
    expect(
      () => PlaylistSession.decode(
        encoded.replaceFirst('"version":1', '"version":2'),
      ),
      throwsFormatException,
    );
    expect(
      () => PlaylistSession.decode(encoded.replaceFirst('[2,0,1]', '[2,0,0]')),
      throwsFormatException,
    );
  });

  test(
    'captures snapshot-local occurrence ids without deduplicating payloads',
    () {
      final item = Object();
      final queue = QueueService()
        ..setQueue(
          [item, 'other', item],
          startIndex: 2,
          source: const PlaylistQueueOrigin(
            serverId: 's',
            userId: 'u',
            playlistId: 'p',
          ),
        )
        ..toggleShuffle();
      addTearDown(queue.dispose);
      final live = queue.sessionSnapshot();
      final session = PlaylistSession.capture(
        live,
        positionMs: 500,
        itemId: (value) => identical(value, item) ? 'same' : 'other',
      );
      expect(session.itemIds, ['same', 'other', 'same']);
      expect(session.originalOrder, [0, 1, 2]);
      expect(session.currentOccurrence, 2);
      expect(session.activeOrder.first, 2);
    },
  );
}
