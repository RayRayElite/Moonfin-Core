// TV navigation of the playback queue panel: reaching the toolbar from any
// row takes one key press, coming back lands on the row left, and moving
// focus onto the search row never opens the on-screen keyboard.
import 'package:custom_tv_text_field/custom_tv_text_field.dart';
import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/playback/video_queue_panel.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:playback_core/playback_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

AggregatedItem movie(int i) => AggregatedItem(
  id: 'm$i',
  serverId: 'fixture',
  rawData: {'Id': 'm$i', 'Name': 'Entry $i', 'Type': 'Movie'},
);

Widget host(QueueService queue, {bool editable = false}) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  locale: const Locale('en'),
  home: Scaffold(
    body: SizedBox(
      height: 700,
      child: VideoQueuePanel(
        queue: queue,
        onSelect: (_) async => true,
        onNext: () async => true,
        onPrevious: () async => true,
        onShuffle: () async => true,
        onRepeat: () async => true,
        onMove: editable ? (_, _, _) => true : null,
        onRemove: editable ? (_, _) => true : null,
      ),
    ),
  ),
);

void main() {
  final inputCalls = <String>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
    PlatformDetection.setTvMode(true);
    inputCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.textInput, (call) async {
      inputCalls.add(call.method);
      return null;
    });
  });
  tearDown(() {
    PlatformDetection.setTvMode(false);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.textInput, null);
    return GetIt.instance.reset();
  });

  Future<QueueService> open(WidgetTester tester, int count, int current) async {
    final queue = QueueService()
      ..setQueue([for (var i = 0; i < count; i++) movie(i)], startIndex: current);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    return queue;
  }

  String? focusedControl() => FocusManager.instance.primaryFocus?.debugLabel;

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    // A focused TV row animates continuously, so settling never finishes.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  for (final (name, current) in [('start', 0), ('middle', 4964), ('end', 9928)]) {
    testWidgets('9929 entries, from the $name: one Left reaches the controls', (
      tester,
    ) async {
      await open(tester, 9929, current);
      expect(focusedControl(), startsWith('Queue occurrence'));

      await press(tester, LogicalKeyboardKey.arrowLeft);

      expect(focusedControl(), 'Queue control shuffle');
    });
  }

  testWidgets('Down twice returns to the row that was left, scrolled back if needed', (
    tester,
  ) async {
    await open(tester, 9929, 4964);
    for (var i = 0; i < 3; i++) {
      await press(tester, LogicalKeyboardKey.arrowDown);
    }
    final left = FocusManager.instance.primaryFocus!;
    await press(tester, LogicalKeyboardKey.arrowLeft);
    expect(focusedControl(), 'Queue control shuffle');

    await press(tester, LogicalKeyboardKey.arrowDown); // to the search row
    expect(focusedControl(), isNot(startsWith('Queue occurrence')));
    await press(tester, LogicalKeyboardKey.arrowDown); // back to the list

    expect(FocusManager.instance.primaryFocus, same(left));
  });

  testWidgets('focus on the search row highlights it without opening the keyboard', (
    tester,
  ) async {
    await open(tester, 200, 0);
    await press(tester, LogicalKeyboardKey.arrowUp);

    expect(focusedControl(), 'Queue search');
    // No text-editing widget has focus, so Android has nothing to open the
    // keyboard for (a plain TextField here attaches an input connection on
    // focus alone).
    expect(
      find.byWidgetPredicate((w) => w is EditableText && w.focusNode.hasFocus),
      findsNothing,
    );
    expect(inputCalls, isNot(contains('TextInput.show')));
    expect(inputCalls, isNot(contains('TextInput.setClient')));

    // Up again continues to the header controls, still without a keyboard.
    await press(tester, LogicalKeyboardKey.arrowUp);
    expect(focusedControl(), startsWith('Queue control'));
    expect(inputCalls, isNot(contains('TextInput.show')));
  });

  testWidgets('SELECT on the search row is what opens text entry', (tester) async {
    await open(tester, 200, 0);
    await press(tester, LogicalKeyboardKey.arrowUp);
    expect(focusedControl(), 'Queue search');
    final before = inputCalls.length;

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Text entry is open now (the field's own keyboard, or the system one);
    // nothing of the kind was open while the row was merely focused.
    expect(
      inputCalls.length > before || CustomTVTextField.closeTopKeyboard(),
      isTrue,
    );
    // Let the field's keyboard overlay finish closing before teardown.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  });
}
