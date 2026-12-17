import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';

void main() {
  test('restore binds duplicate occurrences to both saved permutations', () {
    final queue = QueueService();
    addTearDown(queue.dispose);
    const origin = PlaylistQueueOrigin(
      playlistId: 'p',
      serverId: 's',
      userId: 'u',
    );
    queue.restoreSessionQueue(
      ['duplicate', 'middle', 'duplicate'],
      activeOrder: [2, 0, 1],
      originalOrder: [1, 0, 2],
      currentOccurrence: 0,
      shuffled: true,
      repeat: RepeatMode.repeatAll,
      source: origin,
    );
    final snapshot = queue.sessionSnapshot();
    expect(snapshot.source, same(origin));
    expect(snapshot.repeat, RepeatMode.repeatAll);
    expect(snapshot.shuffled, isTrue);
    expect(snapshot.current, same(snapshot.active[1].identity));
    expect(snapshot.active[0].identity, same(snapshot.original[2].identity));
    expect(snapshot.active[1].identity, same(snapshot.original[1].identity));
    queue.toggleShuffle();
    expect(queue.items, ['middle', 'duplicate', 'duplicate']);
    expect(queue.currentIndex, 1);
  });

  test('snapshot preserves duplicate occurrences in both queue orders', () {
    final duplicate = Object();
    final queue = QueueService()
      ..setQueue([duplicate, 'middle', duplicate], startIndex: 2)
      ..toggleShuffle();
    final snapshot = queue.sessionSnapshot();
    expect(snapshot.active.length, 3);
    expect(snapshot.original.length, 3);
    expect(snapshot.current, same(snapshot.active.first.identity));
    expect(snapshot.original[0].item, same(duplicate));
    expect(snapshot.original[2].item, same(duplicate));
    expect(
      snapshot.original[0].identity,
      isNot(same(snapshot.original[2].identity)),
    );
    expect(
      snapshot.active.map((e) => e.identity).toSet(),
      snapshot.original.map((e) => e.identity).toSet(),
    );
    queue.clear();
    expect(snapshot.active.length, 3);
    expect(snapshot.original.length, 3);
    queue.dispose();
  });
}
