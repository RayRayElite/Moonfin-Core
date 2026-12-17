// The queue panel's shuffle and repeat toggles must tell every state apart
// without relying on a subtle shade, and keep an accurate accessible label.
import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/ui/screens/playback/video_queue_panel.dart';
import 'package:playback_core/playback_core.dart';

AggregatedItem movie(int i) => AggregatedItem(
  id: 'm$i', serverId: 'fixture', rawData: {'Id': 'm$i', 'Name': 'Entry $i', 'Type': 'Movie'},
);

void main() {
  late QueueService queue;
  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
        body: SizedBox(
          height: 420,
          child: VideoQueuePanel(
            queue: queue,
            onSelect: (_) async => true,
            onNext: () async => true,
            onPrevious: () async => true,
            onShuffle: () async { queue.toggleShuffle(); return true; },
            onRepeat: () async { queue.toggleRepeat(); return true; },
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
    queue = QueueService()..setQueue([for (var i = 0; i < 5; i++) movie(i)]);
  });
  tearDown(() {
    queue.dispose();
    return GetIt.instance.reset();
  });

  Icon iconOf(WidgetTester tester, String key) => tester.widget<Icon>(
    find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(Icon)));
  bool barShown(String key) => find.byKey(ValueKey('$key-active')).evaluate().isNotEmpty;

  testWidgets('repeat: off, all and one differ in icon, colour, bar and label', (tester) async {
    await pump(tester);
    final seen = <String>{};
    final expected = [
      (Icons.repeat, false, 'Repeat: off'),
      (Icons.repeat, true, 'Repeat: all'),
      (Icons.repeat_one, true, 'Repeat: one'),
    ];
    for (final (icon, active, label) in expected) {
      final shown = iconOf(tester, 'queue-repeat');
      expect(shown.icon, icon, reason: label);
      expect(barShown('queue-repeat'), active, reason: label);
      expect(find.byTooltip(label), findsOneWidget);
      seen.add('${shown.icon!.codePoint}/${shown.color}/$active');
      await tester.tap(find.byKey(const ValueKey('queue-repeat')));
      await tester.pumpAndSettle();
    }
    expect(seen.length, 3, reason: 'every state is visually distinct');
    // Cycling order is unchanged: off -> all -> one -> off.
    expect(queue.repeatMode, RepeatMode.none);
  });

  testWidgets('shuffle: off and on differ and are labelled', (tester) async {
    await pump(tester);
    expect(iconOf(tester, 'queue-shuffle').icon, Icons.shuffle);
    expect(barShown('queue-shuffle'), isFalse);
    expect(find.byTooltip('Shuffle: Off'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('queue-shuffle')));
    await tester.pumpAndSettle();

    expect(iconOf(tester, 'queue-shuffle').icon, Icons.shuffle);
    expect(barShown('queue-shuffle'), isTrue);
    expect(find.byTooltip('Shuffle'), findsOneWidget);
  });

  testWidgets('the active mode stays distinguishable while the button has focus', (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('queue-repeat')));
    await tester.pumpAndSettle();
    final button = tester.widget<IconButton>(find.byKey(const ValueKey('queue-repeat')));
    button.focusNode!.requestFocus();
    await tester.pump();

    expect(button.focusNode!.hasPrimaryFocus, isTrue);
    expect(iconOf(tester, 'queue-repeat').icon, Icons.repeat);
    expect(barShown('queue-repeat'), isTrue);
  });

  testWidgets('semantics report the mode and the selected state', (tester) async {
    final handle = tester.ensureSemantics();
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('queue-repeat')));
    await tester.pumpAndSettle();

    final node = tester.getSemantics(find.byKey(const ValueKey('queue-repeat')));
    expect(node.tooltip, 'Repeat: all');
    // ignore: deprecated_member_use
    expect(node.hasFlag(SemanticsFlag.hasSelectedState), isTrue);
    handle.dispose();
  });
}
