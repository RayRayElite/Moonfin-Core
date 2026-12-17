import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/ui/widgets/media_card.dart';
import 'package:moonfin/ui/widgets/playlist_grid_cell.dart';

/// One grid row: cells of the grid's shape, each holding a playlist card of
/// its own shape, as the playlist library lays them out.
Widget _row({
  required double cellAspect,
  required Map<String, double> cards,
  double cellWidth = 150,
}) {
  // The artwork area takes the grid's shape; the label sits under it.
  final cellHeight = cellWidth / cellAspect + 60;
  return MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final MapEntry(key: name, value: aspect) in cards.entries)
              SizedBox(
                key: ValueKey(name),
                width: cellWidth,
                height: cellHeight,
                child: PlaylistGridCell(
                  aspectRatio: aspect,
                  cellAspectRatio: cellAspect,
                  child: MediaCard(
                    title: name,
                    subtitle: '12 items',
                    width: double.infinity,
                    aspectRatio: aspect,
                    fitImage: true,
                    itemType: 'Playlist',
                    onTap: () {},
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
  );
}

Rect _artwork(WidgetTester tester, String name) => tester.getRect(
  find
      .descendant(
        of: find.byKey(ValueKey(name)),
        matching: find.byType(AspectRatio),
      )
      .first,
);

void main() {
  testWidgets('in a portrait grid a square playlist sits on the row\'s '
      'baseline, so every title and item count lines up', (tester) async {
    await tester.pumpWidget(
      _row(cellAspect: 2 / 3, cards: {'Tall': 2 / 3, 'Flat': 1, 'Also': 2 / 3}),
    );
    expect(tester.takeException(), isNull);

    final tall = _artwork(tester, 'Tall');
    final flat = _artwork(tester, 'Flat');
    // Whole artwork in its own shape: the full width, square, no stretch.
    expect(flat.width, closeTo(150, 0.01));
    expect(flat.height, closeTo(150, 0.01));
    expect(tall.height, closeTo(225, 0.01));
    // Bottom-aligned inside the reserved artwork area, nothing drawn above.
    expect(flat.bottom, closeTo(tall.bottom, 0.01));

    final titles = [
      for (final name in ['Tall', 'Flat', 'Also'])
        tester.getTopLeft(find.text(name)).dy,
    ];
    expect(titles.toSet(), hasLength(1));
    final counts = tester
        .widgetList<Text>(find.text('12 items'))
        .map((text) => tester.getTopLeft(find.byWidget(text)).dy)
        .toSet();
    expect(counts, hasLength(1));
  });

  testWidgets('in a square grid a portrait playlist keeps the row\'s height, '
      'narrower and centred', (tester) async {
    await tester.pumpWidget(
      _row(cellAspect: 1, cards: {'Flat': 1, 'Tall': 2 / 3}),
    );
    expect(tester.takeException(), isNull);

    final flat = _artwork(tester, 'Flat');
    final tall = _artwork(tester, 'Tall');
    expect(tall.height, closeTo(flat.height, 0.01));
    expect(tall.width, closeTo(100, 0.01));
    final cell = tester.getRect(find.byKey(const ValueKey('Tall')));
    expect(tall.center.dx, closeTo(cell.center.dx, 0.01));
    expect(
      tester.getTopLeft(find.text('Tall')).dy,
      closeTo(tester.getTopLeft(find.text('Flat')).dy, 0.01),
    );
  });

  testWidgets('a playlist in the grid\'s own shape is left as it is', (
    tester,
  ) async {
    const card = SizedBox(key: ValueKey('card'));
    await tester.pumpWidget(
      const PlaylistGridCell(aspectRatio: 1, cellAspectRatio: 1, child: card),
    );
    expect(find.byType(Padding), findsNothing);
    expect(find.byType(FractionallySizedBox), findsNothing);
  });
}
