import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';

void main() {
  test('existing mutations preserve duplicate occurrence and original order', () {
    final a = {'Id': 'a'};
    final b = {'Id': 'b'};
    final c = {'Id': 'c'};
    final queue = QueueService()..setQueue([a, b, a], startIndex: 2);
    addTearDown(queue.dispose);
    queue.reorder(0, 3);
    expect(queue.currentIndex, 1);
    expect(queue.currentItem, same(a));
    queue.toggleShuffle();
    queue.addItems([c]);
    queue.insertNext(b);
    queue.removeAt(queue.length - 1);
    expect(queue.currentItem, same(a));
    queue.toggleShuffle();
    expect(queue.currentItem, same(a));
    expect(queue.items.where((item) => identical(item, a)).length, 2);
  });

  for (final count in [0, 1]) {
    test('existing shuffle and repeat boundaries size=$count', () {
      final queue = QueueService()..setQueue(List.generate(count, (i) => i));
      addTearDown(queue.dispose);
      queue.toggleShuffle();
      expect(queue.isShuffled, isFalse);
      expect(queue.length, count);
      for (final mode in [RepeatMode.repeatAll, RepeatMode.repeatOne, RepeatMode.none]) {
        queue.toggleRepeat();
        expect(queue.repeatMode, mode);
      }
      expect(queue.currentIndex, count == 0 ? -1 : 0);
    });
  }


  for (final selected in [0, 2]) {
    test('shuffle restores selected repeated reference occurrence $selected', () {
      final a = {'Id': 'a'};
      final b = {'Id': 'b'};
      final source = PlaylistQueueOrigin(playlistId: 'p', serverId: 's', userId: 'u');
      final queue = QueueService()..setQueue([a, b, a], startIndex: selected, source: source);
      addTearDown(queue.dispose);
      queue.toggleShuffle();
      expect(queue.currentItem, same(a));
      expect(queue.currentIndex, 0);
      expect(queue.items.where((item) => identical(item, a)), hasLength(2));
      expect(queue.source, same(source));
      queue.toggleShuffle();
      expect(queue.items, [a, b, a]);
      expect(queue.currentIndex, selected);
      expect(queue.currentItem, same(a));
    });
  }
}
