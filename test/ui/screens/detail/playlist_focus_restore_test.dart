import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/navigation/route_lifecycle_observer.dart';
import 'package:moonfin/ui/screens/detail/item_detail_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// [count] playlist entries; every pair of neighbours is the same media item
/// (a duplicate occurrence) but has its own playlist entry ID.
List<AggregatedItem> fixture(int count, {Set<int> without = const {}}) => [
  for (var i = 0; i < count; i++)
    if (!without.contains(i))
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

/// A playlist under a "top" control, as on the detail page.
class _Harness {
  final section = GlobalKey<PlaylistTrackSliverState>();
  final navigator = GlobalKey<NavigatorState>();
  final scroll = ScrollController();
  final top = FocusNode(debugLabel: 'top');
  final other = FocusNode(debugLabel: 'other');
  final played = <int>[];

  /// What the page does on return from the player in the failure being
  /// guarded against: focus goes to the top control.
  bool grabTopOnReturn = false;

  Widget app(List<AggregatedItem> tracks) => MaterialApp(
    navigatorKey: navigator,
    navigatorObservers: [routeLifecycleObserver, _ReturnObserver(this)],
    home: Scaffold(
      body: CustomScrollView(
        controller: scroll,
        slivers: [
          SliverToBoxAdapter(
            child: Focus(focusNode: top, child: const SizedBox(height: 40)),
          ),
          SliverToBoxAdapter(
            child: Focus(focusNode: other, child: const SizedBox(height: 10)),
          ),
          PlaylistTrackSliver(
            key: section,
            list: DetailTrackList(
              tracks: tracks,
              isPlaylist: true,
              getFocusNode: (_) => throw StateError('No shared node ownership'),
              onPlayTrack: (index) {
                played.add(index);
                navigator.currentState!.push<void>(
                  MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(body: Text('Player')),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    ),
  );

  void dispose() {
    scroll.dispose();
    top.dispose();
    other.dispose();
  }
}

class _ReturnObserver extends NavigatorObserver {
  _ReturnObserver(this.harness);
  final _Harness harness;
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (!harness.grabTopOnReturn) return;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => harness.top.requestFocus(),
    );
  }
}

void main() {
  late _Harness h;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
    h = _Harness();
  });
  tearDown(() {
    h.dispose();
    return GetIt.instance.reset();
  });

  /// Focuses entry [index] by walking down from the first row.
  Future<void> walkTo(WidgetTester tester, int index) async {
    expect(h.section.currentState!.focusFirst(), isTrue);
    await tester.pumpAndSettle();
    for (var i = 0; i < index; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
  }

  bool rowHasFocus(WidgetTester tester, String name) => tester
      .widget<TrackTile>(find.widgetWithText(TrackTile, name))
      .focusNode!
      .hasPrimaryFocus;

  testWidgets('focus the page moved to the top on return goes back to the row', (
    tester,
  ) async {
    await tester.pumpWidget(h.app(fixture(554)));
    await walkTo(tester, 40);
    expect(rowHasFocus(tester, 'Entry 40'), isTrue);

    h.grabTopOnReturn = true;
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(h.played, [40]);
    h.navigator.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    expect(rowHasFocus(tester, 'Entry 40'), isTrue);
    expect(h.top.hasFocus, isFalse);
  });

  testWidgets('a screen opened from a control outside the rows gives focus back to it', (
    tester,
  ) async {
    await tester.pumpWidget(h.app(fixture(554)));
    await walkTo(tester, 12); // A row was focused earlier...
    h.other.requestFocus(); // ...then the user moved to a button above.
    await tester.pumpAndSettle();

    h.navigator.currentState!.push<void>(
      MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Dialog'))),
    );
    await tester.pumpAndSettle();
    h.grabTopOnReturn = false;
    h.navigator.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();

    expect(h.other.hasFocus, isTrue);
    expect(find.widgetWithText(TrackTile, 'Entry 12').evaluate().isEmpty ||
        !rowHasFocus(tester, 'Entry 12'), isTrue);
  });

  testWidgets('a row the list scrolled away from is brought back and focused', (
    tester,
  ) async {
    await tester.pumpWidget(h.app(fixture(9929)));
    await walkTo(tester, 30);
    h.top.requestFocus();
    await tester.pumpAndSettle();
    // Far from the remembered row, which has released its node by now.
    h.scroll.jumpTo(h.scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.text('Entry 30'), findsNothing);

    expect(h.section.currentState!.restoreFocus(), isTrue);
    await tester.pumpAndSettle();

    expect(rowHasFocus(tester, 'Entry 30'), isTrue);
    // Only the rows near the target are mounted, never the whole list.
    expect(find.byType(TrackTile).evaluate().length, lessThan(60));
  });

  testWidgets('the exact duplicate occurrence is restored, not its twin', (
    tester,
  ) async {
    await tester.pumpWidget(h.app(fixture(200)));
    await walkTo(tester, 21); // Entry 21 and Entry 20 are the same media.
    h.top.requestFocus();
    await tester.pumpAndSettle();
    h.scroll.jumpTo(0);
    await tester.pumpAndSettle();

    expect(h.section.currentState!.restoreFocus(), isTrue);
    await tester.pumpAndSettle();

    expect(rowHasFocus(tester, 'Entry 21'), isTrue);
  });

  testWidgets('a removed occurrence hands focus to the row that took its place', (
    tester,
  ) async {
    await tester.pumpWidget(h.app(fixture(200)));
    await walkTo(tester, 24);
    h.top.requestFocus();
    await tester.pumpAndSettle();

    await tester.pumpWidget(h.app(fixture(200, without: {24})));
    await tester.pumpAndSettle();
    expect(find.text('Entry 24'), findsNothing);

    expect(h.section.currentState!.restoreFocus(), isTrue);
    await tester.pumpAndSettle();

    expect(rowHasFocus(tester, 'Entry 25'), isTrue);
  });

  testWidgets('a shorter list clamps to its last row', (tester) async {
    await tester.pumpWidget(h.app(fixture(200)));
    await walkTo(tester, 30);
    h.top.requestFocus();
    await tester.pumpAndSettle();

    await tester.pumpWidget(h.app(fixture(10)));
    await tester.pumpAndSettle();

    expect(h.section.currentState!.restoreFocus(), isTrue);
    await tester.pumpAndSettle();
    expect(rowHasFocus(tester, 'Entry 9'), isTrue);
  });

  testWidgets('does nothing before any row was focused or while one has focus', (
    tester,
  ) async {
    await tester.pumpWidget(h.app(fixture(50)));
    await tester.pumpAndSettle();
    expect(h.section.currentState!.restoreFocus(), isFalse);

    await walkTo(tester, 5);
    expect(h.section.currentState!.restoreFocus(), isFalse);
    expect(rowHasFocus(tester, 'Entry 5'), isTrue);
  });

  testWidgets('a restore the user moved away from does not steal focus back', (
    tester,
  ) async {
    await tester.pumpWidget(h.app(fixture(9929)));
    await walkTo(tester, 30);
    h.top.requestFocus();
    await tester.pumpAndSettle();
    h.scroll.jumpTo(h.scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();

    expect(h.section.currentState!.restoreFocus(), isTrue);
    // Before the revealed row mounts, the user moves focus elsewhere.
    h.other.requestFocus();
    await tester.pumpAndSettle();

    expect(h.other.hasFocus, isTrue);
  });

  testWidgets('leaving the page cancels a restore still waiting', (tester) async {
    await tester.pumpWidget(h.app(fixture(9929)));
    await walkTo(tester, 30);
    h.top.requestFocus();
    await tester.pumpAndSettle();
    h.scroll.jumpTo(h.scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(h.section.currentState!.restoreFocus(), isTrue);

    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });
}
