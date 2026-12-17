import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_restore.dart';
import 'package:playback_core/playback_core.dart';

const _origin = PlaylistQueueOrigin(
  playlistId: 'p',
  serverId: 's',
  userId: 'u',
  name: 'Mix',
);

PlaylistSession _saved({
  required List<String> ids,
  required List<int> active,
  List<int>? original,
  required int current,
  int positionMs = 0,
  bool shuffled = false,
  String repeat = 'none',
}) => PlaylistSession(
  serverId: 's',
  userId: 'u',
  playlistId: 'p',
  playlistName: 'Mix',
  itemIds: ids,
  activeOrder: active,
  originalOrder: original ?? List.generate(ids.length, (i) => i),
  currentOccurrence: current,
  positionMs: positionMs,
  shuffled: shuffled,
  repeat: repeat,
);

Map<String, AggregatedItem> _available(Iterable<String> ids) => {
  for (final id in ids)
    id: AggregatedItem(id: id, serverId: 's', rawData: {'Id': id}),
};

/// Installs a restore plan the way PlaybackManager.playItems does.
QueueService _play(PlaylistSessionRestore plan) {
  final queue = QueueService();
  addTearDown(queue.dispose);
  queue.restoreSessionQueue(
    plan.items,
    activeOrder: plan.order.active,
    originalOrder: plan.order.original,
    currentOccurrence: plan.order.occurrence,
    shuffled: plan.order.shuffled,
    repeat: plan.order.repeat,
    source: _origin,
  );
  return queue;
}

String _id(dynamic item) => (item as AggregatedItem).id;

List<String> _activeIds(PlaylistSession s) => [
  for (final o in s.activeOrder) s.itemIds[o],
];
List<String> _originalIds(PlaylistSession s) => [
  for (final o in s.originalOrder) s.itemIds[o],
];

PlaylistSession _merge(
  PlaylistSessionGaps gaps,
  QueueService queue, {
  int positionMs = 0,
  bool completed = false,
}) => gaps.merge(
  queue.sessionSnapshot(),
  positionMs: positionMs,
  itemId: _id,
  completed: completed,
);

void main() {
  group('restore plan', () {
    test('Resume keeps duplicates, both orders and the saved time', () {
      final saved = _saved(
        ids: ['a', 'b', 'a', 'c'],
        active: [3, 2, 0, 1],
        current: 2,
        positionMs: 9000,
        shuffled: true,
        repeat: 'all',
      );
      final plan = PlaylistSessionRestore.prepare(
        saved,
        _available(['a', 'b', 'c']),
        restart: false,
      )!;
      expect(plan.missing, 0);
      expect(plan.position, const Duration(seconds: 9));
      expect(plan.order.repeat, RepeatMode.repeatAll);
      final queue = _play(plan);
      expect(queue.items.map(_id), ['c', 'a', 'a', 'b']);
      expect(queue.currentIndex, 1);
      final occurrences = queue.sessionSnapshot().active;
      expect(occurrences[1].identity, isNot(same(occurrences[2].identity)));
    });

    test(
      'Restart keeps the saved active order and starts at its first occurrence',
      () {
        final saved = _saved(
          ids: ['a', 'b', 'c'],
          active: [2, 0, 1],
          current: 1,
          positionMs: 5000,
          shuffled: true,
        );
        final plan = PlaylistSessionRestore.prepare(
          saved,
          _available(['a', 'b', 'c']),
          restart: true,
        )!;
        expect(plan.position, Duration.zero);
        expect(_play(plan).currentIndex, 0);
        expect(plan.items[plan.order.occurrence].id, 'c');
      },
    );

    test(
      'Resume never moves backwards past an unavailable current occurrence',
      () {
        final saved = _saved(
          ids: ['a', 'b', 'c'],
          active: [0, 1, 2],
          current: 1,
          positionMs: 5000,
        );
        final plan = PlaylistSessionRestore.prepare(
          saved,
          _available(['a', 'c']),
          restart: false,
        )!;
        expect(plan.items[plan.order.occurrence].id, 'c');
        expect(plan.position, Duration.zero);
        expect(
          PlaylistSessionRestore.prepare(
            _saved(ids: ['a', 'b'], active: [0, 1], current: 1),
            _available(['a']),
            restart: false,
          ),
          isNull,
        );
      },
    );
  });

  group('unavailable occurrences', () {
    test(
      'a capture reinserts each unavailable occurrence at its saved place',
      () {
        // Duplicates: the second 'b' is missing only because its media is gone.
        final saved = _saved(
          ids: ['a', 'b', 'c', 'd', 'e'],
          active: [4, 0, 1, 2, 3],
          original: [0, 1, 2, 3, 4],
          current: 0,
          shuffled: true,
        );
        final plan = PlaylistSessionRestore.prepare(
          saved,
          _available(['a', 'c', 'e']),
          restart: false,
        )!;
        expect(plan.missing, 2);
        final queue = _play(plan);
        final gaps = PlaylistSessionGaps.bind(
          plan,
          queue.sessionSnapshot(),
          itemId: _id,
        )!;
        final merged = _merge(gaps, queue, positionMs: 1200);
        expect(_activeIds(merged), ['e', 'a', 'b', 'c', 'd']);
        expect(_originalIds(merged), ['a', 'b', 'c', 'd', 'e']);
        expect(merged.itemIds[merged.currentOccurrence], 'a');
        expect(merged.positionMs, 1200);
        expect(merged.shuffled, isTrue);
      },
    );

    test(
      'duplicate media keep separate identities when only one is unavailable',
      () {
        final saved = _saved(
          ids: ['x', 'y', 'x', 'z'],
          active: [0, 1, 2, 3],
          current: 0,
        );
        // 'x' resolves, so both x occurrences survive; only 'y' is unavailable.
        final plan = PlaylistSessionRestore.prepare(
          saved,
          _available(['x', 'z']),
          restart: false,
        )!;
        final queue = _play(plan);
        final gaps = PlaylistSessionGaps.bind(
          plan,
          queue.sessionSnapshot(),
          itemId: _id,
        )!;
        final merged = _merge(gaps, queue);
        expect(_activeIds(merged), ['x', 'y', 'x', 'z']);
        expect(merged.itemIds.length, 4);
      },
    );

    test('an explicit removal stays removed and moves keep the live order', () {
      final saved = _saved(
        ids: ['a', 'b', 'c', 'd', 'e'],
        active: [0, 1, 2, 3, 4],
        current: 0,
      );
      final plan = PlaylistSessionRestore.prepare(
        saved,
        _available(['a', 'b', 'd', 'e']),
        restart: false,
      )!; // 'c' is unavailable and anchored after 'b'.
      final queue = _play(plan);
      final gaps = PlaylistSessionGaps.bind(
        plan,
        queue.sessionSnapshot(),
        itemId: _id,
      )!;
      final live = queue.sessionSnapshot();
      // Move 'b' to the end, then remove 'd'.
      expect(
        queue.moveOccurrence(
          live.active[1].identity,
          expectedRevision: queue.revision,
        ),
        isTrue,
      );
      final afterMove = queue.sessionSnapshot();
      expect(
        queue.removeOccurrence(
          afterMove.active[1].identity,
          expectedRevision: queue.revision,
        ),
        isTrue,
      );
      final merged = _merge(gaps, queue);
      expect(_activeIds(merged), ['a', 'e', 'b', 'c']);
      expect(merged.itemIds, isNot(contains('d')));
    });

    test('a run with no surviving predecessor goes first in saved order', () {
      final saved = _saved(
        ids: ['a', 'b', 'c', 'd'],
        active: [0, 1, 2, 3],
        current: 2,
      );
      final plan = PlaylistSessionRestore.prepare(
        saved,
        _available(['c', 'd']),
        restart: false,
      )!;
      final queue = _play(plan);
      final gaps = PlaylistSessionGaps.bind(
        plan,
        queue.sessionSnapshot(),
        itemId: _id,
      )!;
      expect(_activeIds(_merge(gaps, queue)), ['a', 'b', 'c', 'd']);
      // Removing the only possible anchor still yields the same deterministic place.
      final saved2 = _saved(
        ids: ['a', 'b', 'c', 'd'],
        active: [0, 1, 2, 3],
        current: 0,
      );
      final plan2 = PlaylistSessionRestore.prepare(
        saved2,
        _available(['a', 'c', 'd']),
        restart: false,
      )!; // 'b' anchors after 'a'.
      final queue2 = _play(plan2);
      final gaps2 = PlaylistSessionGaps.bind(
        plan2,
        queue2.sessionSnapshot(),
        itemId: _id,
      )!;
      final live2 = queue2.sessionSnapshot();
      expect(
        queue2.removeOccurrence(
          live2.active[2].identity,
          expectedRevision: queue2.revision,
        ),
        isTrue,
      ); // remove 'd'
      expect(_activeIds(_merge(gaps2, queue2)), ['a', 'b', 'c']);
    });

    test('completion keeps the session and points at the next unavailable occurrence', () {
      final saved = _saved(
        ids: ['a', 'b', 'c', 'd'],
        active: [0, 1, 2, 3],
        current: 0,
      );
      final plan = PlaylistSessionRestore.prepare(
        saved,
        _available(['a', 'c']),
        restart: false,
      )!;
      final queue = _play(plan);
      final gaps = PlaylistSessionGaps.bind(
        plan,
        queue.sessionSnapshot(),
        itemId: _id,
      )!;
      queue.next(); // now on 'c', the last playable occurrence
      final done = _merge(gaps, queue, positionMs: 4000, completed: true);
      expect(done.itemIds[done.currentOccurrence], 'd');
      expect(done.positionMs, 0);
      expect(_activeIds(done), ['a', 'b', 'c', 'd']);
    });

    test(
      'completion with no unavailable occurrence ahead wraps to the first one',
      () {
        final saved = _saved(
          ids: ['a', 'b', 'c'],
          active: [0, 1, 2],
          current: 0,
        );
        final plan = PlaylistSessionRestore.prepare(
          saved,
          _available(['a', 'c']),
          restart: false,
        )!;
        final queue = _play(plan);
        final gaps = PlaylistSessionGaps.bind(
          plan,
          queue.sessionSnapshot(),
          itemId: _id,
        )!;
        queue.next();
        final done = _merge(gaps, queue, completed: true);
        expect(done.itemIds[done.currentOccurrence], 'b');
      },
    );

    test('binding refuses a live queue that no longer matches the plan', () {
      final saved = _saved(ids: ['a', 'b', 'c'], active: [0, 1, 2], current: 0);
      final plan = PlaylistSessionRestore.prepare(
        saved,
        _available(['a', 'c']),
        restart: false,
      )!;
      final other = QueueService()
        ..setQueue([
          AggregatedItem(id: 'a', serverId: 's', rawData: const {}),
        ], source: _origin);
      addTearDown(other.dispose);
      expect(
        PlaylistSessionGaps.bind(plan, other.sessionSnapshot(), itemId: _id),
        isNull,
      );
    });
  });
}
