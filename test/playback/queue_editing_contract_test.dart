import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';

void main() {
  test('B shuffled moves restore edited baseline and removed duplicates never return', () {
    final a = {'Id': 'a'};
    final source = PlaylistQueueOrigin(playlistId: 'p', serverId: 's', userId: 'u');
    final queue = QueueService()..setQueue([a, {'Id': 'b'}, a, {'Id': 'c'}], startIndex: 2, source: source);
    addTearDown(queue.dispose);
    final original = queue.occurrences;
    expect(queue.moveOccurrence(original[3].identity, before: original[0].identity, expectedRevision: queue.revision), isTrue);
    final canonical = queue.occurrences;
    final playing = queue.currentOccurrenceIdentity;
    for (var cycle = 0; cycle < 3; cycle++) {
      queue.toggleShuffle();
      final shuffled = queue.occurrences;
      expect(queue.moveOccurrence(shuffled.first.identity, expectedRevision: queue.revision), isTrue);
      expect(queue.currentOccurrenceIdentity, same(playing));
      queue.toggleShuffle();
      expect(queue.occurrences.map((e) => e.identity), orderedEquals(canonical.map((e) => e.identity)));
    }
    queue.toggleShuffle();
    expect(queue.removeOccurrence(original[0].identity, expectedRevision: queue.revision), isTrue);
    expect(queue.removeOccurrence(playing!, expectedRevision: queue.revision), isFalse);
    queue.toggleShuffle();
    expect(queue.occurrences.map((e) => e.identity), orderedEquals(canonical.where((e) => !identical(e.identity, original[0].identity)).map((e) => e.identity)));
    expect(queue.items.where((e) => identical(e, a)), hasLength(1));
    expect(queue.source, same(source));
    expect(queue.currentOccurrenceIdentity, same(playing));
  });

  test('stale edits including safe appends reject and legacy reorder is unchanged', () {
    final queue = QueueService()..setQueue(['a', 'b', 'c']);
    addTearDown(queue.dispose);
    final snapshot = queue.occurrences;
    final revision = queue.revision;
    queue.addItems(['d']);
    expect(queue.moveOccurrence(snapshot[1].identity, expectedRevision: revision), isFalse);
    expect(queue.removeOccurrence(snapshot[1].identity, expectedRevision: revision), isFalse);
    queue.reorder(2, 0);
    queue.toggleShuffle(); queue.toggleShuffle();
    expect(queue.items, ['a', 'b', 'c', 'd']);
  });


  test('unshuffled session reordering survives a shuffle/unshuffle round trip', () {
    final a = {'Id': 'a'};
    final b = {'Id': 'b'};
    final c = {'Id': 'c'};
    final queue = QueueService()..setQueue([a, b, a, c], startIndex: 2);
    addTearDown(queue.dispose);
    final current = queue.currentOccurrenceIdentity;
    expect(queue.moveOccurrence(queue.occurrences[3].identity,
      before: queue.occurrences[0].identity, expectedRevision: queue.revision), isTrue);
    final edited = queue.items;
    expect(queue.currentIndex, 3);
    queue.toggleShuffle();
    queue.toggleShuffle();
    expect(queue.items, orderedEquals(edited));
    expect(queue.currentOccurrenceIdentity, same(current));
    expect(queue.currentIndex, 3);
  });
}
