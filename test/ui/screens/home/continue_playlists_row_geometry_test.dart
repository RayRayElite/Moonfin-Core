import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/navigation/continue_playlists.dart';
import 'package:moonfin/ui/screens/home/home_screen.dart';
import 'package:moonfin/ui/widgets/media_card.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _longName =
    'An Extremely Long Playlist Name That Never Fits On One Card Anywhere';

ContinuePlaylistEntry _entry(String id, {String? name, bool long = false}) =>
    ContinuePlaylistEntry(
      key: (server: 's', user: 'u', playlist: id),
      updatedAt: DateTime(2026, 12, 4),
      summary: PlaylistSessionSummary(
        playlistName: long ? _longName : (name ?? 'Playlist $id'),
        currentItemId: 'e$id',
        position: 3,
        total: 5120,
        positionMs: 600000,
        shuffled: true,
        repeat: 'all',
      ),
      current: AggregatedItem(
        id: 'e$id',
        serverId: 's',
        rawData: {
          'Id': 'e$id',
          'Name': long
              ? 'A Very Long Episode Title That Runs Well Past The Card Edge'
              : 'Pilot',
          'Type': 'Episode',
          'SeriesName': 'Show $id',
          'RunTimeTicks': 36000000000,
        },
      ),
    );

/// Paints where [box] ends up on screen, focus growth included.
Rect _paintedRect(RenderBox box) =>
    MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);

void main() {
  late FocusNode rowFocus;

  setUp(() => rowFocus = FocusNode());
  tearDown(() {
    rowFocus.dispose();
    PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic);
  });

  Future<ContinuePlaylistsRowGeometry> pumpRows(
    WidgetTester tester, {
    required double side,
    required double textScale,
    required bool isRowsV2,
    required bool controls,
    required bool cardExpansion,
    required List<ContinuePlaylistEntry> entries,
    double gap = 30,
  }) async {
    tester.view
      ..physicalSize = const Size(2400, 1800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late ContinuePlaylistsRowGeometry geometry;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: Scaffold(
              body: Builder(
                builder: (context) {
                  geometry = continuePlaylistsRowGeometry(
                    context,
                    side: side,
                    cardExpansion: cardExpansion,
                    isRowsV2: isRowsV2,
                    headerControls: controls,
                    gap: gap,
                  );
                  // Home pins every row to its extent, one under the next.
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        key: const ValueKey('row'),
                        height: geometry.extent,
                        child: homeTitledRowForTest(
                          context,
                          title: 'Continue Playlists',
                          isRowsV2: isRowsV2,
                          showHeaderControls: controls,
                          headerHeight: geometry.header,
                          child: continuePlaylistsCards(
                            context,
                            geometry: geometry,
                            side: side,
                            cards: entries,
                            focusColor: Colors.white,
                            cardExpansion: cardExpansion,
                            itemSpacing: MediaCard.focusGap(side),
                            focusNode: rowFocus,
                          ),
                        ),
                      ),
                      homeTitledRowForTest(
                        context,
                        title: 'Next Row',
                        isRowsV2: isRowsV2,
                        showHeaderControls: controls,
                        child: const SizedBox(height: 40),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return geometry;
  }

  void expectFits(
    WidgetTester tester,
    ContinuePlaylistsRowGeometry geometry,
    List<ContinuePlaylistEntry> entries, {
    required String scenario,
  }) {
    final row = tester.getRect(find.byKey(const ValueKey('row')));
    final nextTitle = tester.getRect(find.text('Next Row'));
    final title = tester.getRect(find.text('Continue Playlists'));
    final cardsTop = row.top + geometry.header;
    final cardsBottom = cardsTop + geometry.cards;
    expect(title.bottom, lessThanOrEqualTo(cardsTop + 0.01), reason: scenario);
    expect(nextTitle.top, greaterThanOrEqualTo(row.bottom), reason: scenario);

    final cards = find.byType(ContinuePlaylistCard);
    expect(cards, findsNWidgets(entries.length), reason: scenario);
    for (var i = 0; i < entries.length; i++) {
      final card = tester.getRect(cards.at(i));
      expect(
        card.bottom,
        lessThanOrEqualTo(cardsBottom - 5 + 0.01),
        reason: '$scenario: card $i bottom',
      );
      // Every line of text under the artwork ends above the gap, which ends
      // above the next row's title.
      for (final text
          in find
              .descendant(of: cards.at(i), matching: find.byType(Text))
              .evaluate()) {
        final box = text.renderObject! as RenderBox;
        final rect = _paintedRect(box);
        if (rect.top < card.top + card.width * 0.9) continue; // on the art
        expect(
          rect.bottom,
          lessThanOrEqualTo(cardsBottom + 0.01),
          reason: '$scenario: card $i text bottom',
        );
        expect(
          rect.bottom,
          lessThanOrEqualTo(nextTitle.top - geometry.gap + 0.01),
          reason: '$scenario: card $i text against the next row',
        );
      }
      // Grown or not, the artwork stays under the row's title. Phones keep
      // no room for growth on any row, since touch never leaves a card grown.
      if (geometry.headroom == 0 && PlatformDetection.useMobileUi) continue;
      final scale = find.descendant(
        of: cards.at(i),
        matching: find.byType(AnimatedScale),
      );
      final art = (tester.renderObject(scale) as RenderProxyBox).child!;
      expect(
        _paintedRect(art).top,
        greaterThanOrEqualTo(title.bottom - 0.01),
        reason: '$scenario: card $i artwork against the title',
      );
    }
  }

  for (final layout in [
    InterfaceLayout.desktop,
    InterfaceLayout.tv,
    InterfaceLayout.phone,
  ]) {
    for (final side in [96.0, 150.0, 220.0, 320.0]) {
      for (final textScale in [1.0, 1.5]) {
        for (final isRowsV2 in [false, true]) {
          // Only a desktop shows the title's scroll buttons.
          final controls = layout == InterfaceLayout.desktop;
          testWidgets(
            'cards and their text stay inside the row: ${layout.name}, side '
            '$side, text ×$textScale, ${isRowsV2 ? 'Modern' : 'Classic'}',
            (tester) async {
              PlatformDetection.setInterfaceLayout(layout);
              for (final cardExpansion in [true, false]) {
                for (final entries in [
                  [_entry('1', long: true)],
                  [for (var i = 0; i < 4; i++) _entry('$i', long: i.isEven)],
                ]) {
                  final scenario =
                      'expansion $cardExpansion, ${entries.length} cards';
                  final geometry = await pumpRows(
                    tester,
                    side: side,
                    textScale: textScale,
                    isRowsV2: isRowsV2,
                    controls: controls,
                    cardExpansion: cardExpansion,
                    entries: entries,
                  );
                  expectFits(
                    tester,
                    geometry,
                    entries,
                    scenario: '$scenario, unfocused',
                  );
                  rowFocus.requestFocus();
                  await tester.pumpAndSettle();
                  expect(rowFocus.hasFocus, isTrue);
                  expectFits(
                    tester,
                    geometry,
                    entries,
                    scenario: '$scenario, focused',
                  );
                  rowFocus.unfocus();
                  await tester.pumpAndSettle();
                }
              }
            },
          );
        }
      }
    }
  }

  testWidgets('the title takes exactly the room the row keeps for it', (
    tester,
  ) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.desktop);
    for (final textScale in [1.0, 1.5, 2.0]) {
      for (final isRowsV2 in [false, true]) {
        for (final controls in [false, true]) {
          final geometry = await pumpRows(
            tester,
            side: 150,
            textScale: textScale,
            isRowsV2: isRowsV2,
            controls: controls,
            cardExpansion: true,
            entries: [_entry('1')],
          );
          // The next row is laid out by its own content, so its title area
          // shows what the header really needs.
          final next = tester.getRect(
            find
                .ancestor(
                  of: find.text('Next Row'),
                  matching: find.byType(Padding),
                )
                .last,
          );
          expect(
            next.height,
            lessThanOrEqualTo(geometry.header + 0.01),
            reason: 'scale $textScale, modern $isRowsV2, buttons $controls',
          );
          expect(next.height, greaterThan(geometry.header - 1.01));
        }
      }
    }
  });

  testWidgets('a card is exactly as tall as it says, square or portrait', (
    tester,
  ) async {
    for (final textScale in [1.0, 1.3, 2.0]) {
      for (final aspect in [1.0, 2 / 3]) {
        for (final width in [100.0, 180.0, 300.0]) {
          late double expected;
          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(textScale)),
                  child: Builder(
                    builder: (context) {
                      expected = ContinuePlaylistCard.layoutHeight(
                        context,
                        width,
                        aspectRatio: aspect,
                      );
                      return Scaffold(
                        body: UnconstrainedBox(
                          alignment: Alignment.topLeft,
                          child: SizedBox(
                            width: width,
                            child: ContinuePlaylistCard(
                              entry: _entry('1', long: true),
                              width: width,
                              aspectRatio: aspect,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(
            tester.getSize(find.byType(ContinuePlaylistCard)).height,
            closeTo(expected, 0.01),
            reason: 'scale $textScale, aspect $aspect, width $width',
          );
        }
      }
    }
  });

  group('the gap under the row', () {
    test('matches Classic Row Padding', () {
      expect(
        continuePlaylistsRowGap(
          scale: 1,
          isRowsV2: false,
          expanded: false,
          classicPadding: 20,
          modernPaddingAboveDefault: 0,
        ),
        30,
      );
    });

    test('stays clear of the next row at the Modern default', () {
      // Modern rows count -40 at the default from room of their own; this
      // row has none to spare, so it never goes below its Classic default.
      expect(
        continuePlaylistsRowGap(
          scale: 1,
          isRowsV2: true,
          expanded: false,
          classicPadding: 0,
          modernPaddingAboveDefault: 0,
        ),
        30,
      );
      expect(
        continuePlaylistsRowGap(
          scale: 1.5,
          isRowsV2: true,
          expanded: false,
          classicPadding: 0,
          modernPaddingAboveDefault: 60,
        ),
        closeTo(105, 1e-9),
      );
    });

    test('adds the focused TV row shift when rows are not expanded', () {
      expect(
        continuePlaylistsRowGap(
          scale: 1,
          isRowsV2: false,
          expanded: false,
          classicPadding: 20,
          modernPaddingAboveDefault: 0,
          focusedRowShift: 20,
        ),
        50,
      );
    });
  });

  group('the gap Home works out from its settings', () {
    late UserPreferences prefs;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      final store = PreferenceStore();
      await store.init();
      prefs = UserPreferences(store);
      await prefs.set(UserPreferences.homeRowInfoOverlay, false);
      await prefs.set(UserPreferences.fullScreenRows, false);
    });

    Future<double> gapFor(
      InterfaceLayout layout,
      HomeRowsStyle style, {
      int? modernPadding,
      bool expanded = false,
      bool infoOverlay = false,
      double scale = 1,
    }) async {
      PlatformDetection.setInterfaceLayout(layout);
      await prefs.set(UserPreferences.homeRowsStyle, style);
      await prefs.set(UserPreferences.fullScreenRows, expanded);
      await prefs.set(UserPreferences.homeRowInfoOverlay, infoOverlay);
      if (modernPadding != null) {
        await prefs.set(UserPreferences.modernHomeRowsPadding, modernPadding);
      }
      return continuePlaylistsHomeRowGap(prefs, scale: scale);
    }

    test(
      'Modern and Carousel at their default padding never go negative',
      () async {
        // Their -40 at the default is what overlapped the next row's title.
        for (final style in [HomeRowsStyle.v2, HomeRowsStyle.carousel]) {
          expect(await gapFor(InterfaceLayout.desktop, style), 30);
          expect(await gapFor(InterfaceLayout.desktop, style, scale: 1.5), 45);
        }
      },
    );

    test('Modern padding raised above its default adds room', () async {
      expect(
        await gapFor(
          InterfaceLayout.desktop,
          HomeRowsStyle.v2,
          modernPadding: 460,
        ),
        130,
      );
      // Lowered below it, the row keeps what its cards need.
      expect(
        await gapFor(
          InterfaceLayout.desktop,
          HomeRowsStyle.v2,
          modernPadding: 300,
        ),
        30,
      );
    });

    test('Classic follows its Row Padding', () async {
      expect(await gapFor(InterfaceLayout.desktop, HomeRowsStyle.v1), 30);
      await prefs.set(UserPreferences.classicHomeRowsPadding, 60);
      expect(await gapFor(InterfaceLayout.desktop, HomeRowsStyle.v1), 60);
    });

    test('a TV keeps room for its focused row moving down', () async {
      expect(await gapFor(InterfaceLayout.tv, HomeRowsStyle.v1), 30 + 20);
      expect(await gapFor(InterfaceLayout.tv, HomeRowsStyle.v2), 30 + 20);
      // The info area and Expanded Rows don't move the focused row.
      expect(
        await gapFor(InterfaceLayout.tv, HomeRowsStyle.v1, infoOverlay: true),
        30,
      );
      expect(
        await gapFor(InterfaceLayout.tv, HomeRowsStyle.v1, expanded: true),
        10,
      );
    });

    test('a phone halves the Modern padding as its rows do', () async {
      expect(await gapFor(InterfaceLayout.phone, HomeRowsStyle.v2), 30);
      expect(
        await gapFor(
          InterfaceLayout.phone,
          HomeRowsStyle.v2,
          modernPadding: 460,
        ),
        80,
      );
    });
  });
}
