// A focused card paints its ring and, in a theme with one, a glow outside its
// artwork. A grid that clips at its top edge has to leave room for both above
// the first line or the top of the focused card is cut off.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/ui/widgets/media_card.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:moonfin_design/moonfin_design.dart';

void main() {
  setUp(() => PlatformDetection.setTvMode(true));
  tearDown(() {
    PlatformDetection.setTvMode(false);
    ThemeRegistry.setActiveById(ThemeRegistry.moonfinId);
  });

  /// Room the library grid keeps above its first line (the grid calls the
  /// same function).
  double clearance({required bool neon}) =>
      MediaCard.gridTopClearance(glow: !neon);

  /// How far above the clip edge a focused card's glow is painted; negative is
  /// the amount cut off.
  Future<double> glowTopMargin(
    WidgetTester tester, {
    required double topPadding,
  }) async {
    const imageHeight = 150.0;
    final growth = imageHeight * (MediaCard.focusScale - 1);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 150,
              height: 400,
              child: ClipRect(
                child: Padding(
                  padding: EdgeInsets.only(top: topPadding + growth),
                  child: const MediaCard(
                    width: 150,
                    aspectRatio: 1,
                    externalIsFocused: true,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    final glow = find.byWidgetPredicate(
      (w) =>
          w is DecoratedBox &&
          w.decoration is BoxDecoration &&
          (w.decoration as BoxDecoration).boxShadow?.isNotEmpty == true,
    );
    final shadows = ((tester.widget<DecoratedBox>(glow.first)).decoration
            as BoxDecoration)
        .boxShadow!;
    final reach = shadows
        .map((s) => s.blurRadius + s.spreadRadius - s.offset.dy)
        .reduce((a, b) => a > b ? a : b);
    return tester.getRect(glow.first).top - reach * MediaCard.focusScale;
  }

  testWidgets('the Moonfin theme has no glow, so the ring is all that is cut', (
    tester,
  ) async {
    ThemeRegistry.setActiveById(ThemeRegistry.moonfinId);
    expect(MediaCard.focusGlowReach, 0);
    expect(MediaCard.focusRingOutset, lessThan(18));
    expect(clearance(neon: false), 18, reason: 'unchanged for this theme');
  });

  testWidgets('Glass reaches past the old 18 px, and the new room covers it', (
    tester,
  ) async {
    ThemeRegistry.setActiveById(ThemeRegistry.glassId);
    expect(MediaCard.focusGlowReach, greaterThan(18));
    expect(await glowTopMargin(tester, topPadding: 18), lessThan(0));
    expect(
      await glowTopMargin(tester, topPadding: clearance(neon: false)),
      greaterThanOrEqualTo(-0.5),
    );
  });

  testWidgets('every built-in theme is fully inside the room the grid leaves', (
    tester,
  ) async {
    for (final id in ThemeRegistry.builtInIds) {
      ThemeRegistry.setActiveById(id);
      final neon = id == ThemeRegistry.neonPulseId; // The grid draws its own.
      final glowTheme = ThemeRegistry.active.borders.focusGlow.isNotEmpty;
      if (neon || !glowTheme) continue;
      expect(
        await glowTopMargin(tester, topPadding: clearance(neon: false)),
        greaterThanOrEqualTo(-0.5),
        reason: id,
      );
    }
  });
}
