import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/detail/item_detail_screen.dart';
import 'package:moonfin/ui/screens/detail/modern/modern_portrait_layout.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:shared_preferences/shared_preferences.dart';

List<AggregatedItem> fixture(int count) => List.generate(count, (i) {
  final id = 'movie-${i ~/ 2}';
  return AggregatedItem(
    id: id,
    serverId: 'fixture',
    rawData: {
      'Id': id,
      'Name': 'Entry $i',
      'Type': 'Movie',
      'MediaType': 'Video',
      'PlaylistItemId': 'occurrence-$i',
    },
  );
});

void main() {
  const baseline = bool.fromEnvironment('PLAYLIST_BASELINE');
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
  });
  tearDown(() => GetIt.instance.reset());

  testWidgets('crosses the cache boundary and selects the exact occurrence', (
    tester,
  ) async {
    final tracks = fixture(98);
    final section = GlobalKey<PlaylistTrackSliverState>();
    final navigator = GlobalKey<NavigatorState>();
    final scroll = ScrollController();
    final selected = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: Scaffold(
          body: ModernPortraitLayout(
            backdrop: const SizedBox.shrink(),
            hero: const Text('Playlist'),
            tabBar: null,
            topInset: 0,
            scrollController: scroll,
            tabContent: const SizedBox.shrink(),
            tabSliver: SliverMainAxisGroup(
              slivers: [
                const SliverToBoxAdapter(child: SizedBox(height: 40)),
                PlaylistTrackSliver(
                  key: section,
                  list: DetailTrackList(
                    tracks: tracks,
                    isPlaylist: true,
                    getFocusNode: (_) =>
                        throw StateError('No shared node ownership'),
                    onPlayTrack: (index) {
                      selected.add(index);
                      navigator.currentState!.push<void>(
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              const Scaffold(body: Text('Player placeholder')),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    expect(section.currentState!.focusFirst(), isTrue);
    await tester.pumpAndSettle();
    final first = FocusManager.instance.primaryFocus!;
    for (var i = 0; i < 24; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    final row = tester.widget<TrackTile>(
      find.widgetWithText(TrackTile, 'Entry 24'),
    );
    expect(row.focusNode!.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(selected, [24]);
    expect(find.text('Player placeholder'), findsOneWidget);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(row.focusNode!.hasPrimaryFocus, isTrue);
    expect(find.text('Entry 0'), findsNothing);
    expect(() => first.addListener(() {}), throwsFlutterError);
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Entry 97'));
    expect(selected, [24, 97]);
    await tester.pumpWidget(const SizedBox.shrink());
    scroll.dispose();
  });

  testWidgets('desktop drag reorders lazily in the detail viewport', (
    tester,
  ) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.desktop);
    addTearDown(
      () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
    );
    final moves = <(int, int)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              PlaylistTrackSliver(
                list: DetailTrackList(
                  tracks: fixture(554),
                  isPlaylist: true,
                  reorderable: true,
                  getFocusNode: (_) =>
                      throw StateError('No shared node ownership'),
                  onPlayTrack: (_) {},
                  onReorder: (from, to) => moves.add((from, to)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.byType(TrackTile).evaluate().length, inInclusiveRange(3, 32));
    await tester.drag(
      find.byType(ReorderableDragStartListener).first,
      const Offset(0, 170),
    );
    await tester.pumpAndSettle();
    expect(moves, [(0, 3)]);
  });

  testWidgets(
    'duplicate media keep distinct focus nodes across sort and filter',
    (tester) async {
      final tracks = fixture(98);
      final section = GlobalKey<PlaylistTrackSliverState>();
      final order = ValueNotifier(tracks);
      addTearDown(order.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: order,
              builder: (context, rows, _) => CustomScrollView(
                slivers: [
                  PlaylistTrackSliver(
                    key: section,
                    list: DetailTrackList(
                      tracks: rows,
                      isPlaylist: true,
                      getFocusNode: (_) =>
                          throw StateError('No shared node ownership'),
                      onPlayTrack: (_) {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      FocusNode nodeFor(int index) => tester
          .widget<TrackTile>(find.widgetWithText(TrackTile, 'Entry $index'))
          .focusNode!;
      final first = nodeFor(0);
      final second = nodeFor(1);
      expect(first, isNot(same(second)));
      second.requestFocus();
      await tester.pumpAndSettle();
      order.value = [tracks[1], tracks[0], ...tracks.skip(2)];
      await tester.pumpAndSettle();
      expect(nodeFor(1), same(second));
      expect(second.hasPrimaryFocus, isTrue);
      order.value = [tracks[0], ...tracks.skip(2)];
      await tester.pumpAndSettle();
      expect(() => second.addListener(() {}), throwsFlutterError);
      expect(section.currentState!.focusFirst(), isTrue);
      await tester.pumpAndSettle();
      expect(nodeFor(0).hasPrimaryFocus, isTrue);
    },
  );

  for (final count in [3, 18, 98, 554, 1080, 5094, 9929]) {
    testWidgets('playlist viewport with $count occurrences', (tester) async {
      final tracks = fixture(count);
      final nodes = <String, FocusNode>{};
      final list = DetailTrackList(
        tracks: tracks,
        getFocusNode: (id) => nodes.putIfAbsent(id, FocusNode.new),
        onPlayTrack: (_) {},
        isPlaylist: true,
      );
      final clock = Stopwatch()..start();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ModernPortraitLayout(
              backdrop: const SizedBox.shrink(),
              hero: const Text('Playlist'),
              tabBar: null,
              topInset: 0,
              tabContent: baseline ? list : const SizedBox.shrink(),
              tabSliver: baseline ? null : PlaylistTrackSliver(list: list),
            ),
          ),
        ),
      );
      final mountUs = clock.elapsedMicroseconds;
      final mounted = find.byType(TrackTile).evaluate().length;
      final rowNodes = tester
          .widgetList<TrackTile>(find.byType(TrackTile))
          .map((row) => row.focusNode!)
          .toSet();
      final attached = rowNodes
          .where((node) => node.context?.mounted == true)
          .length;
      clock.reset();
      await tester.pumpWidget(const SizedBox.shrink());
      final leaveUs = clock.elapsedMicroseconds;
      final remaining = rowNodes
          .where((node) => node.context?.mounted == true)
          .length;
      for (final node in nodes.values) {
        node.dispose();
      }
      debugPrint(
        'PLAYLIST,$count,$mounted,$attached,${rowNodes.length},$remaining,$mountUs,$leaveUs',
      );
      expect(remaining, 0);
      expect(mounted, greaterThan(0));
      if (!baseline) {
        expect(mounted, lessThanOrEqualTo(32));
        expect(rowNodes.length, mounted);
        expect(nodes, isEmpty);
        for (final node in rowNodes) {
          expect(() => node.addListener(() {}), throwsFlutterError);
        }
      }
    });
  }
}
