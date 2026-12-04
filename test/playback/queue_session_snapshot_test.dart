import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';

void main() {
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
