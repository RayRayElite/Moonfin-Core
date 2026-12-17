// The Spotlight playlist modal must not build one row (and one focus node) per
// playlist entry: only the rows near the viewport are mounted, while focus,
// selection and scrolling to any entry still work.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/detail/item_detail_screen.dart';
import 'package:moonfin/ui/screens/detail/spotlight/widgets/spotlight_section_modal.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:shared_preferences/shared_preferences.dart';

List<AggregatedItem> fixture(int count) => [
  for (var i = 0; i < count; i++)
    AggregatedItem(
      id: 'movie-${i ~/ 2}',
      serverId: 'fixture',
      rawData: {
        'Id': 'movie-${i ~/ 2}',
        'Name': 'Entry $i',
        'Type': 'Movie',
        'MediaType': 'Video',
        'PlaylistItemId': 'occurrence-$i',
      },
    ),
];

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
    PlatformDetection.setTvMode(true);
  });
  tearDown(() {
    PlatformDetection.setTvMode(false);
    return GetIt.instance.reset();
  });

  Future<List<int>> open(WidgetTester tester, int count) async {
    final played = <int>[];
    final tracks = fixture(count);
    DetailTrackList list() => DetailTrackList(
      tracks: tracks,
      isPlaylist: true,
      showAlbum: true,
      getFocusNode: (_) => throw StateError('No shared node ownership'),
      onPlayTrack: played.add,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              autofocus: true,
              onPressed: () => SpotlightSectionModal.show(
                context,
                title: 'Playlist',
                sections: [
                  SpotlightModalSection(
                    title: 'Playlist',
                    count: count,
                    sliverBuilder: (_) => PlaylistTrackSliver(list: list()),
                    builder: (_, _) => list(),
                  ),
                ],
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return played;
  }

  for (final count in [3, 98, 9929]) {
    testWidgets('$count entries: only the viewport is mounted', (tester) async {
      await open(tester, count);

      expect(find.widgetWithText(TrackTile, 'Entry 0'), findsOneWidget);
      expect(
        find.byType(TrackTile).evaluate().length,
        lessThan(count < 60 ? count + 1 : 60),
      );
    });
  }

  testWidgets('d-pad moves through rows and select plays the focused entry', (
    tester,
  ) async {
    final played = await open(tester, 9929);
    for (var i = 0; i < 12; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    final primary = FocusManager.instance.primaryFocus!;
    expect(
      tester.widget<TrackTile>(find.widgetWithText(TrackTile, 'Entry 12'))
          .focusNode,
      same(primary),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(played, [12]);
  });

  testWidgets('an entry far past the viewport can be reached and played', (
    tester,
  ) async {
    final played = await open(tester, 9929);
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable).last);
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pumpAndSettle();

    expect(find.text('Entry 9928'), findsOneWidget);
    await tester.tap(find.text('Entry 9928'));
    await tester.pumpAndSettle();
    expect(played, [9928]);
    expect(find.byType(TrackTile).evaluate().length, lessThan(60));
  });
}
