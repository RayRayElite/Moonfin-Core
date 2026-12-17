import 'dart:async';
import 'package:flutter/gestures.dart';

import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/playback/player_media_row.dart';

import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/ui/screens/playback/video_queue_panel.dart';
import 'package:moonfin/ui/widgets/track_selector_dialog.dart';
import 'package:playback_core/playback_core.dart';

AggregatedItem movie(String id, String name) => AggregatedItem(
  id: id,
  serverId: 'fixture',
  rawData: {'Id': id, 'Name': name, 'Type': 'Movie'},
);

Widget host(
  QueueService queue, {
  Future<void> Function(int)? select,
  Future<void> Function()? next,
  Future<void> Function()? previous,
  bool Function()? canNavigate,
  bool Function()? canChangeModes,
  bool Function()? canEdit,
  bool Function(Object, Object?, int)? move,
  bool Function(Object, int)? remove,
  Future<bool> Function()? shuffle,
  Future<bool> Function()? repeat,
  String? Function()? readOnlyReason,
  Listenable? navigationChanges,
  String? Function(dynamic)? imageUrlForItem,
  bool showOverview = true,
  void Function(String)? onError,
  Future<bool> Function(int)? selectResult,
}) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  locale: const Locale('en'),
  home: Scaffold(
    body: SizedBox(
      height: 420,
      child: VideoQueuePanel(
        queue: queue,
        imageUrlForItem: imageUrlForItem,
        showOverview: showOverview,
        canNavigate: canNavigate,
        canChangeModes: canChangeModes,
        canEdit: canEdit,
        onMove: move,
        onRemove: remove,
        onShuffle: shuffle,
        onRepeat: repeat,
        readOnlyReason: readOnlyReason,
        navigationChanges: navigationChanges,
        onError: onError,
        onSelect: selectResult ?? (i) async { await select?.call(i); return true; },
        onNext: () async { await next?.call(); return true; },
        onPrevious: () async { await previous?.call(); return true; },
      ),
    ),
  ),
);

void main() {
  testWidgets('search toolbar is aligned and separated from queue rows', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'First'), movie('b', 'Second')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('queue-search'));
    final jump = find.byKey(const ValueKey('queue-jump-position'));
    final first = find.byKey(const ValueKey('queue-item-0'));
    void checkGeometry(Finder bottom) {
      final searchRect = tester.getRect(search);
      final jumpRect = tester.getRect(jump);
      final itemRect = tester.getRect(first);
      expect(searchRect.left, itemRect.left);
      expect(jumpRect.right, itemRect.right);
      expect(jumpRect.center.dy, closeTo(searchRect.center.dy, 1));
      expect(itemRect.top - tester.getRect(bottom).bottom, greaterThanOrEqualTo(8));
      expect(jumpRect.size.width, greaterThanOrEqualTo(48));
      expect(jumpRect.size.height, greaterThanOrEqualTo(48));
    }
    checkGeometry(search);
    await tester.enterText(search, 'First');
    await tester.pumpAndSettle();
    checkGeometry(find.text('1 of 2 matches'));
    await tester.tap(find.byTooltip('Clear'));
    await tester.pumpAndSettle();
    expect(find.text('Second'), findsOneWidget);
    checkGeometry(search);
  });

  testWidgets('search selects the original occurrence without changing queue order', (tester) async {
    final shared = movie('same', 'Matched movie');
    final queue = QueueService()..setQueue([movie('a', 'Other'), shared, shared]);
    addTearDown(queue.dispose);
    final before = queue.occurrences.map((e) => e.identity).toList();
    int? selected;
    await tester.pumpWidget(host(queue, select: (i) async { selected = i; }));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-search')), 'MATCHED');
    await tester.pumpAndSettle();
    expect(find.text('Other'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('queue-item-2')));
    await tester.pumpAndSettle();
    expect(selected, 2);
    expect(queue.occurrences.map((e) => e.identity).toList(), before);
  });

  testWidgets('episode search handles series and season episode metadata', (tester) async {
    final episode = AggregatedItem(id: 'ep', serverId: 'fixture', rawData: {
      'Id': 'ep', 'Name': 'The Arrival', 'Type': 'Episode', 'SeriesName': 'Voyager',
      'ParentIndexNumber': 2, 'IndexNumber': 7,
    });
    final queue = QueueService()..setQueue([movie('a', 'Other'), episode]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    for (final term in ['voyager', 'season 2', 'episode 7', 's02e07', 'the arrival']) {
      await tester.enterText(find.byKey(const ValueKey('queue-search')), term);
      await tester.pumpAndSettle();
      expect(find.text('The Arrival'), findsOneWidget, reason: term);
      expect(find.text('Other'), findsNothing, reason: term);
    }
    await tester.enterText(find.byKey(const ValueKey('queue-search')), 'not present');
    await tester.pumpAndSettle();
    expect(find.text('No results'), findsOneWidget);
    await tester.tap(find.byTooltip('Clear'));
    await tester.pumpAndSettle();
    expect(find.text('Other'), findsOneWidget);
  });

  testWidgets('keyboard can move from search to position jump and return focus', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'First'), movie('b', 'Second')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-search')));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    final jump = tester.widget<IconButton>(find.byKey(const ValueKey('queue-jump-position')));
    expect(jump.focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-position-input')), '2');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(jump.focusNode!.hasFocus, isTrue);
    expect(queue.currentIndex, 0);
  });

  testWidgets('search also matches displayed movie metadata', (tester) async {
    final film = AggregatedItem(id: 'a', serverId: 'fixture', rawData: {
      'Id': 'a', 'Name': 'Film', 'Type': 'Movie', 'ProductionYear': 1998, 'OfficialRating': 'PG-13',
    });
    final queue = QueueService()..setQueue([film, movie('b', 'Other')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-search')), '1998');
    await tester.pumpAndSettle();
    expect(find.text('Film'), findsOneWidget);
    expect(find.text('Other'), findsNothing);
  });

  testWidgets('filtered move up uses the adjacent original occurrence', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'One'), movie('b', 'Hidden'), movie('c', 'Match')]);
    addTearDown(queue.dispose);
    final moved = queue.occurrences[2].identity;
    final hidden = queue.occurrences[1].identity;
    await tester.pumpWidget(host(queue,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-search')), 'Match');
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(moved)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move Up'));
    await tester.pumpAndSettle();
    expect(queue.occurrences[1].identity, same(moved));
    expect(queue.occurrences[2].identity, same(hidden));
  });

  testWidgets('jump to current clears a filter that hides the active occurrence', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'Active'), movie('b', 'Matched')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-search')), 'Matched');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-jump-current')));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byKey(const ValueKey('queue-search'))).controller!.text, isEmpty);
    expect(find.text('Active'), findsOneWidget);
    expect(queue.currentIndex, 0);
  });

  testWidgets('jump to position reveals the last original occurrence without playback', (tester) async {
    final queue = QueueService()..setQueue([for (var i = 0; i < 40; i++) movie('$i', 'Item $i')]);
    addTearDown(queue.dispose);
    var selections = 0;
    await tester.pumpWidget(host(queue, select: (_) async { selections++; }));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-jump-position')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-position-input')), '40');
    await tester.tap(find.byKey(const ValueKey('queue-position-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('queue-item-39')), findsOneWidget);
    expect(selections, 0);
    expect(queue.currentIndex, 0);
  });

  testWidgets('closing the queue route dismisses its position picker', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: const Scaffold(body: Text('Player')),
    ));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    final panelRoute = DialogRoute<void>(
      context: navigator.context,
      builder: (_) => Dialog(child: VideoQueuePanel(
        queue: queue, onSelect: (_) async => true,
        onNext: () async => true, onPrevious: () async => true,
      )),
    );
    unawaited(navigator.push(panelRoute));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-jump-position')));
    await tester.pumpAndSettle();
    final picker = find.byKey(const ValueKey('queue-position-input'));
    expect(picker, findsOneWidget);
    navigator.removeRoute(panelRoute);
    await tester.pumpAndSettle();
    expect(picker, findsNothing);
    expect(navigator.canPop(), isFalse);
  });

  testWidgets('search remains lazy for a 1239 item queue and playback does not scroll it', (tester) async {
    final queue = QueueService()..setQueue([for (var i = 0; i < 1239; i++) movie('$i', 'Entry $i')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-search')), 'Entry 12');
    await tester.pumpAndSettle();
    expect(find.byType(PlayerMediaRow).evaluate().length, lessThan(30));
    expect(find.text('50 of 1239 matches'), findsOneWidget);
    final controller = tester.widget<RawScrollbar>(find.byKey(const ValueKey('queue-scrollbar'))).controller!;
    final before = controller.offset;
    queue.jumpTo(1200);
    await tester.pumpAndSettle();
    expect(controller.offset, before);
  });

  testWidgets('position dialog refuses a queue replaced before submission', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'Old'), movie('b', 'Old 2')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-jump-position')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-position-input')), '2');
    queue.setQueue([movie('c', 'New'), movie('d', 'New 2')]);
    await tester.tap(find.byKey(const ValueKey('queue-position-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('queue-position-input')), findsOneWidget);
    expect(find.text('The queue changed. Close and reopen this action.'), findsOneWidget);
    expect(queue.currentIndex, 0);
  });

  testWidgets('a pending position jump does not follow a replaced queue', (tester) async {
    final queue = QueueService()..setQueue([for (var i = 0; i < 40; i++) movie('$i', 'Old $i')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    final controller = tester.widget<RawScrollbar>(find.byKey(const ValueKey('queue-scrollbar'))).controller!;
    await tester.tap(find.byKey(const ValueKey('queue-jump-position')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-position-input')), '40');
    await tester.tap(find.byKey(const ValueKey('queue-position-confirm')));
    queue.setQueue([for (var i = 0; i < 40; i++) movie('n$i', 'New $i')]);
    await tester.pumpAndSettle();
    expect(controller.offset, 0);
    expect(queue.currentIndex, 0);
  });

  testWidgets('jump rejects invalid positions and rechecks queue length', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-jump-position')));
    await tester.pumpAndSettle();
    for (final value in ['0', '3', '']) {
      await tester.enterText(find.byKey(const ValueKey('queue-position-input')), value);
      await tester.tap(find.byKey(const ValueKey('queue-position-confirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('queue-position-input')), findsOneWidget);
    }
    await tester.enterText(find.byKey(const ValueKey('queue-position-input')), '2');
    queue.removeAt(1);
    await tester.tap(find.byKey(const ValueKey('queue-position-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('queue-position-input')), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-jump-position')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('queue-position-input')), '1');
    await tester.tap(find.byKey(const ValueKey('queue-position-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('queue-item-0')), findsOneWidget);
    expect(queue.currentIndex, 0);
  });

  testWidgets('an open row menu is dismissed if its lazy anchor leaves the list', (tester) async {
    final queue = QueueService()..setQueue([for (var i = 0; i < 40; i++) movie('$i', 'Item $i')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(queue.occurrences[1].identity)));
    final controller = tester.widget<RawScrollbar>(find.byKey(const ValueKey('queue-scrollbar'))).controller!;
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsNothing);
    expect(find.byType(ReorderableListView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final backKey in [LogicalKeyboardKey.escape, LogicalKeyboardKey.goBack,
      LogicalKeyboardKey.browserBack, LogicalKeyboardKey.gameButtonB, LogicalKeyboardKey.backspace, null]) {
  testWidgets('menu Back closes only the menu in the player dialog: $backKey', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(builder: (context) => Scaffold(body: TextButton(
        onPressed: () => showStyledPlayerDialog<void>(context, title: 'Playback queue', showCancel: true,
          builder: (_) => VideoQueuePanel(queue: queue,
            onMove: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
            onRemove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision),
            onSelect: (_) async => true, onNext: () async => true, onPrevious: () async => true)),
        child: const Text('Open')))),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(ValueKey<Object>(queue.occurrences[1].identity)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(queue.occurrences[1].identity)));
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsOneWidget);
    if (backKey == null) {
      await tester.binding.handlePopRoute();
    } else if (backKey == LogicalKeyboardKey.goBack || backKey == LogicalKeyboardKey.browserBack) {
      await tester.sendKeyEvent(backKey, physicalKey: PhysicalKeyboardKey.escape, platform: 'web');
    } else {
      await tester.sendKeyEvent(backKey);
    }
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsNothing);
    expect(find.byType(VideoQueuePanel), findsOneWidget);
    expect(find.byType(ReorderableListView), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsNothing);
  });
  }

  testWidgets('layout can dispose an open lazy anchor without trapping system Back', (tester) async {
    tester.view.physicalSize = const Size(1400, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final queue = QueueService()..setQueue([for (var i = 0; i < 20; i++) movie('$i', 'Item $i')]);
    final height = ValueNotifier(800.0);
    addTearDown(queue.dispose);
    addTearDown(height.dispose);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(builder: (context) => Scaffold(body: TextButton(
        onPressed: () => showStyledPlayerDialog<void>(context, title: 'Playback queue',
          builder: (_) => ValueListenableBuilder<double>(valueListenable: height,
            builder: (_, value, _) => SizedBox(height: value, child: VideoQueuePanel(queue: queue,
              onMove: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
              onRemove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision),
              onSelect: (_) async => true, onNext: () async => true, onPrevious: () async => true)))),
        child: const Text('Open')))),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    final anchor = ValueKey<Object>(queue.occurrences[3].identity);
    await tester.tap(find.byKey(anchor));
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsOneWidget);
    height.value = 180;
    await tester.pumpAndSettle();
    expect(find.byKey(anchor), findsNothing);
    expect(find.text('Move Up'), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('losing edit permission with a menu open does not trap Back', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
    final editable = ValueNotifier(true);
    addTearDown(queue.dispose);
    addTearDown(editable.dispose);
    await tester.pumpWidget(host(queue, canEdit: () => editable.value, navigationChanges: editable,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(queue.occurrences[1].identity)));
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsOneWidget);
    editable.value = false;
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsNothing);
    final scope = tester.widget<PopScope<dynamic>>(find.byWidgetPredicate((widget) => widget is PopScope).last);
    expect(scope.canPop, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('permission revoked during pending navigation does not restore edit mode', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
    final allowed = ValueNotifier(true);
    final pending = Completer<bool>();
    addTearDown(queue.dispose);
    addTearDown(allowed.dispose);
    await tester.pumpWidget(host(queue,
      canEdit: () => allowed.value, navigationChanges: allowed,
      move: (_, _, _) => true, remove: (_, _) => true,
      shuffle: () => pending.future,
    ));
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    expect(find.byType(ReorderableListView), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('queue-shuffle')));
    await tester.pump();
    allowed.value = false;
    allowed.value = true;
    pending.complete(true);
    await tester.pumpAndSettle();
    expect(find.byType(ReorderableListView), findsNothing);
  });

  testWidgets('changes from a replacement queue still reach the panel', (tester) async {
    final old = QueueService()..setQueue([movie('a', 'A')]);
    final replacement = QueueService()..setQueue([movie('b', 'B')]);
    addTearDown(old.dispose);
    addTearDown(replacement.dispose);
    await tester.pumpWidget(host(old));
    await tester.pumpAndSettle();
    await tester.pumpWidget(host(replacement));
    await tester.pumpAndSettle();
    replacement.setQueue([movie('c', 'C')]);
    await tester.pumpAndSettle();
    expect(find.text('C'), findsOneWidget);
    expect(find.text('B'), findsNothing);
  });

  testWidgets('queue mutation closes a menu before its row is removed', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B'), movie('c', 'C')]);
    addTearDown(queue.dispose);
    final target = queue.occurrences[1].identity;
    await tester.pumpWidget(host(queue,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(target)));
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsOneWidget);
    queue.removeOccurrence(target, expectedRevision: queue.revision);
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsNothing);
    expect(find.byType(ReorderableListView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('external reorder dismisses an open row menu', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B'), movie('c', 'C')]);
    addTearDown(queue.dispose);
    final target = queue.occurrences[1].identity;
    await tester.pumpWidget(host(queue,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(target)));
    await tester.pumpAndSettle();
    queue.moveOccurrence(target, before: null, expectedRevision: queue.revision);
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsNothing);
    expect(find.byType(ReorderableListView), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keyboard row action keeps edit mode and recovers focus for repeated edits', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B'), movie('c', 'C')]);
    addTearDown(queue.dispose);
    final target = queue.occurrences[1].identity;
    await tester.pumpWidget(host(queue,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    Focus.of(tester.element(find.text('B'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(queue.occurrences[2].identity, same(target));
    expect(find.byType(ReorderableListView), findsOneWidget);
    expect(Focus.of(tester.element(find.text('B'))).hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsOneWidget);
    final anchor = tester.getRect(find.byKey(ValueKey<Object>(target)));
    final menu = tester.getRect(find.text('Move Up'));
    expect((menu.center.dx - anchor.center.dx).abs(), lessThan(250));
    expect((menu.center.dy - anchor.center.dy).abs(), lessThan(200));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('edit mode exits when the queue becomes non-editable', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
    addTearDown(queue.dispose);
    var editable = true;
    await tester.pumpWidget(host(queue, canEdit: () => editable,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byType(ReorderableListView), findsOneWidget);
    editable = false;
    queue.addItems([movie('c', 'C')]);
    await tester.pumpAndSettle();
    expect(find.byType(ReorderableListView), findsNothing);
    expect(find.textContaining('not your saved playlist'), findsNothing);
    editable = true;
    queue.addItems([movie('d', 'D')]);
    await tester.pumpAndSettle();
    expect(find.byType(ReorderableListView), findsNothing);
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    expect(find.byType(ReorderableListView), findsOneWidget);
  });

  testWidgets('drag reorder maps post-removal indexes to the exact occurrence', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B'), movie('c', 'C')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue, canEdit: () => true,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    List<String> ids() => [for (final o in queue.occurrences) (o.item as AggregatedItem).id];
    void drop(int from, int to) {
      final list = tester.widget<ReorderableListView>(find.byType(ReorderableListView));
      list.onReorderStart!(from);
      list.onReorderItem!(from, to);
    }
    drop(0, 1);
    await tester.pumpAndSettle();
    expect(ids(), ['b', 'a', 'c']);
    drop(0, 2);
    await tester.pumpAndSettle();
    expect(ids(), ['a', 'c', 'b']);
    drop(2, 0);
    await tester.pumpAndSettle();
    expect(ids(), ['b', 'a', 'c']);
  });

  testWidgets('drag drop rejects indexes after a same-size queue replacement', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B'), movie('c', 'C')]);
    addTearDown(queue.dispose);
    var moves = 0;
    await tester.pumpWidget(host(queue, canEdit: () => true,
      move: (id, anchor, revision) {
        moves++;
        return queue.moveOccurrence(id, before: anchor, expectedRevision: revision);
      },
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    ReorderableListView list() => tester.widget(find.byType(ReorderableListView));
    list().onReorderStart?.call(0);
    queue.setQueue([movie('x', 'X'), movie('y', 'Y'), movie('z', 'Z')]);
    await tester.pumpAndSettle();
    list().onReorderItem!(0, 1);
    await tester.pumpAndSettle();
    expect(moves, 0);
  });

  testWidgets('focus restoration scrolls an unmounted row back instead of using a stale node', (tester) async {
    final queue = QueueService()..setQueue([for (var i = 0; i < 40; i++) movie('i$i', 'I$i')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue, canEdit: () => true,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    final row = find.byKey(ValueKey<Object>(queue.occurrences.first.identity));
    expect(row, findsOneWidget);
    tester.widget<ReorderableListView>(find.byType(ReorderableListView)).onReorderStart!(0);
    final controller = tester.widget<RawScrollbar>(find.byKey(const ValueKey('queue-scrollbar'))).controller!;
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(row, findsNothing);
    tester.widget<ReorderableListView>(find.byType(ReorderableListView)).onReorderItem!(0, 5);
    await tester.pumpAndSettle();
    expect(queue.occurrences[5].item, isA<AggregatedItem>().having((i) => i.id, 'id', 'i0'));
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Queue occurrence 0');
  });

  testWidgets('explicit editor moves duplicate occurrences and forbids current removal', (tester) async {
    final a = movie('a', 'A');
    final queue = QueueService()..setQueue([a, movie('b', 'B'), a]);
    addTearDown(queue.dispose);
    final current = queue.currentOccurrenceIdentity!;
    final other = queue.occurrences[2].identity;
    await tester.pumpWidget(host(queue, canEdit: () => true,
      move: (id, anchor, revision) => queue.moveOccurrence(id, before: anchor, expectedRevision: revision),
      remove: (id, revision) => queue.removeOccurrence(id, expectedRevision: revision)));
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    expect(find.byType(ReorderableListView), findsOneWidget);
    expect(find.textContaining('not your saved playlist'), findsOneWidget);
    final controller = tester.widget<RawScrollbar>(find.byKey(const ValueKey('queue-scrollbar'))).controller!;
    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(ValueKey<Object>(other)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(other)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move Up'));
    await tester.pumpAndSettle();
    expect(queue.occurrences[1].identity, same(other));
    expect(queue.currentOccurrenceIdentity, same(current));
    await tester.tap(find.byKey(const ValueKey('queue-jump-current')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(ValueKey<Object>(current)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(current)));
    await tester.pumpAndSettle();
    expect(tester.widget<MenuItemButton>(find.ancestor(of: find.text('The playing item cannot be removed'), matching: find.byType(MenuItemButton))).onPressed, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(ValueKey<Object>(other)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(other)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(queue.items.where((e) => identical(e, a)), hasLength(1));
    expect(queue.currentOccurrenceIdentity, same(current));
  });


  testWidgets('long queue has a draggable mouse scrollbar without losing lazy or touch navigation', (tester) async {
    final items = List.generate(1239, (i) => movie('$i', 'Entry $i'));
    final queue = QueueService()..setQueue(items);
    addTearDown(queue.dispose);
    final current = queue.currentOccurrenceIdentity!;
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    final bar = find.byKey(const ValueKey('queue-scrollbar'));
    expect(bar, findsOneWidget);
    final widget = tester.widget<RawScrollbar>(bar);
    expect(widget.interactive, isTrue);
    expect(widget.thumbVisibility, isTrue);
    final controller = widget.controller!;
    final rect = tester.getRect(bar);
    final drag = await tester.startGesture(
      Offset(rect.right - 8, rect.top + 12), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 200));
    await drag.moveTo(Offset(rect.right - 8, rect.bottom - 12));
    await drag.up();
    await drag.removePointer();
    await tester.pumpAndSettle();
    expect(controller.offset, greaterThan(controller.position.maxScrollExtent * .75));
    expect(find.byType(PlayerMediaRow).evaluate().length, lessThan(30));
    expect(queue.currentIndex, 0);
    expect(queue.currentOccurrenceIdentity, same(current));
    final beforeTouch = controller.offset;
    await tester.drag(find.byType(ListView), const Offset(0, 180));
    await tester.pumpAndSettle();
    expect(controller.offset, lessThan(beforeTouch));
    expect(queue.currentOccurrenceIdentity, same(current));
    await tester.tap(find.byKey(const ValueKey('queue-jump-current')));
    await tester.pumpAndSettle();
    expect(controller.offset, 0);
    expect(queue.currentOccurrenceIdentity, same(current));
  });


  for (final scale in [1.0, 2.0]) {
    testWidgets('constrained header stays scrollable with a usable queue scale=$scale', (tester) async {
      tester.view.physicalSize = const Size(240, 200);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')],
        source: const PlaylistQueueOrigin(playlistId: 'p', serverId: 's', userId: 'u', name: 'A playlist heading'));
      addTearDown(queue.dispose);
      await tester.pumpWidget(host(queue, canNavigate: () => false,
        readOnlyReason: () => 'Group playback controls this queue. You can browse, but cannot change it.'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byType(ListView)).height, greaterThanOrEqualTo(96));
      await tester.ensureVisible(find.byKey(const ValueKey('queue-jump-current')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('queue-jump-current')).hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('transient busy modes do not claim a permanent read-only reason', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue, canChangeModes: () => false,
      shuffle: () async => true, repeat: () async => true));
    await tester.pumpAndSettle();
    expect(find.textContaining('read-only'), findsNothing);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-shuffle'))).onPressed, isNull);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-repeat'))).onPressed, isNull);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-jump-current'))).onPressed, isNotNull);
  });


  testWidgets('old mode callback cannot change a replacement queue', (tester) async {
    final a = movie('a', 'A');
    final queue = QueueService()..setQueue([a, a]);
    addTearDown(queue.dispose);
    var calls = 0;
    await tester.pumpWidget(host(queue, repeat: () async { calls++; queue.toggleRepeat(); return true; }));
    final oldButton = tester.widget<IconButton>(find.byKey(const ValueKey('queue-repeat')));
    queue.setQueue([a, a]);
    oldButton.onPressed!();
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(queue.repeatMode, RepeatMode.none);
  });


  testWidgets('queue mode buttons follow live state and existing cycle', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue,
      shuffle: () async { queue.toggleShuffle(); return true; },
      repeat: () async { queue.toggleRepeat(); return true; }));
    await tester.tap(find.byKey(const ValueKey('queue-shuffle')));
    await tester.pumpAndSettle();
    expect(queue.isShuffled, isTrue);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-shuffle'))).isSelected, isTrue);
    for (final label in ['Repeat: all', 'Repeat: one', 'Repeat: off']) {
      await tester.tap(find.byKey(const ValueKey('queue-repeat')));
      await tester.pumpAndSettle();
      expect(find.byTooltip(label), findsOneWidget);
    }
    queue.toggleShuffle();
    queue.toggleRepeat();
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-shuffle'))).isSelected, isFalse);
    expect(find.byTooltip('Repeat: all'), findsOneWidget);
  });

  testWidgets('explicit current jump stays lazy and does not steal focus', (tester) async {
    final queue = QueueService()..setQueue(List.generate(1239, (i) => movie('$i', 'Row $i')), startIndex: 1205);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    final controller = tester.widget<ListView>(find.byType(ListView)).controller!;
    controller.jumpTo(0);
    await tester.pumpAndSettle();
    final jump = find.byKey(const ValueKey('queue-jump-current'));
    final jumpFocus = Focus.of(tester.element(find.byIcon(Icons.my_location)));
    jumpFocus.requestFocus();
    await tester.tap(jump);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('queue-item-1205')), findsOneWidget);
    expect(find.byType(PlayerMediaRow).evaluate().length, lessThan(20));
    expect(FocusManager.instance.primaryFocus, same(jumpFocus));
    controller.jumpTo(0);
    queue.jumpTo(1100);
    await tester.pumpAndSettle();
    expect(controller.offset, 0);
  });

  testWidgets('current jump rejects mutation before its post-frame callback', (tester) async {
    final queue = QueueService()..setQueue(List.generate(100, (i) => movie('$i', 'Row $i')));
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    final controller = tester.widget<ListView>(find.byType(ListView)).controller!;
    queue.jumpTo(80);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-jump-current')));
    queue.jumpTo(2);
    await tester.pumpAndSettle();
    expect(controller.offset, 0);
  });

  testWidgets('old duplicate row callback rejects a changed occurrence epoch', (tester) async {
    final a = movie('same', 'Same');
    final queue = QueueService()..setQueue([a, a]);
    addTearDown(queue.dispose);
    var calls = 0;
    await tester.pumpWidget(host(queue, select: (_) async { calls++; }));
    await tester.pumpAndSettle();
    final row = tester.widget<PlayerMediaRow>(find.byKey(const ValueKey('queue-item-1')));
    queue.setQueue([a, a]);
    row.onSelect!();
    await tester.pumpAndSettle();
    expect(calls, 0);
  });

  for (final width in [240.0, 320.0, 760.0]) {
    testWidgets('read-only and narrow queue controls remain browsable width=$width', (tester) async {
      tester.view.physicalSize = Size(width, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
      addTearDown(queue.dispose);
      var edits = 0;
      await tester.pumpWidget(host(queue, canNavigate: () => false,
        readOnlyReason: () => 'Group playback controls this queue. You can browse, but cannot change it.',
        shuffle: () async { edits++; return true; }, repeat: () async { edits++; return true; }));
      await tester.pumpAndSettle();
      expect(find.textContaining('Group playback controls'), findsOneWidget);
      expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-shuffle'))).onPressed, isNull);
      expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-repeat'))).onPressed, isNull);
      expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-jump-current'))).onPressed, isNotNull);
      expect(edits, 0);
      expect(tester.takeException(), isNull);
    });
  }


  testWidgets('queue exposes mode controls and explicit jump to current', (tester) async {
    final queue = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    expect(find.byKey(const ValueKey('queue-shuffle')), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-repeat')), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-jump-current')), findsOneWidget);
  });


  testWidgets('playlist name is live queue context without replacing occurrence counter', (tester) async {
    final queue = QueueService();
    addTearDown(queue.dispose);
    const origin = PlaylistQueueOrigin(playlistId: 'p', serverId: 's', userId: 'u', name: 'Mixed favourites');
    queue.setQueue([movie('a', 'Movie A'), movie('b', 'Movie B')], startIndex: 1, source: origin);
    await tester.pumpWidget(host(queue));
    expect(find.text('Mixed favourites'), findsOneWidget);
    expect(find.text('2 / 2'), findsOneWidget);
    queue.setQueue([movie('c', 'Movie C')]);
    await tester.pump();
    expect(find.text('Mixed favourites'), findsNothing);
    expect(find.text('1 / 1'), findsOneWidget);
  });

  testWidgets('long playlist names remain bounded above a large live queue', (tester) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final queue = QueueService();
    addTearDown(queue.dispose);
    final name = List.filled(30, 'Long playlist name').join(' ');
    queue.setQueue(List.generate(1239, (i) => movie('$i', 'Movie $i')),
      startIndex: 1204, source: PlaylistQueueOrigin(
        playlistId: 'p', serverId: 's', userId: 'u', name: name));
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    final title = tester.widget<Text>(find.text(name));
    expect(title.maxLines, 1);
    expect(title.overflow, TextOverflow.ellipsis);
    expect(find.text('1205 / 1239'), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-item-1204')), findsOneWidget);
    expect(find.byType(PlayerMediaRow).evaluate().length, lessThan(20));
    expect(tester.takeException(), isNull);
    queue.setQueue([movie('ordinary', 'Ordinary movie')],
      source: const PlaylistQueueOrigin(playlistId: 'unknown-name', serverId: 's', userId: 'u'));
    await tester.pumpAndSettle();
    expect(find.text(name), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final enabled in [false, true]) {
    testWidgets('shared Episode-style rows retain default focus policy enabled=$enabled', (tester) async {
      final node = FocusNode();
      addTearDown(node.dispose);
      var calls = 0;
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: Scaffold(body: PlayerMediaRow(
          item: movie('episode', 'Episode row'), imageUrl: null,
          isPlaying: false, showOverview: false, focusNode: node,
          onSelect: enabled ? () { calls++; } : null,
        )),
      ));
      node.requestFocus();
      await tester.pump();
      expect(node.hasFocus, enabled);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(calls, enabled ? 1 : 0);
    });
  }

  testWidgets('read-only queue supports D-pad browsing without activation', (tester) async {
    final queue = QueueService()..setQueue(List.generate(50, (i) => movie('$i', 'Row $i')));
    addTearDown(queue.dispose);
    var calls = 0;
    await tester.pumpWidget(host(queue, canNavigate: () => false, select: (_) async { calls++; }));
    await tester.pumpAndSettle();
    expect(Focus.of(tester.element(find.text('Row 0'))).hasFocus, isTrue);
    for (var i = 0; i < 10; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    expect(find.text('Row 10'), findsOneWidget);
    expect(Focus.of(tester.element(find.text('Row 10'))).hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.tap(find.text('Row 10'));
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(queue.currentIndex, 0);
  });


  testWidgets('startup failure after cursor commit permits retry of that current occurrence', (tester) async {
    final queue = QueueService();
    addTearDown(queue.dispose);
    queue.setQueue([movie('a', 'A'), movie('b', 'B')]);
    var calls = 0;
    await tester.pumpWidget(host(queue, select: (index) async {
      calls++;
      queue.jumpTo(index);
      if (calls == 1) throw StateError('fixture startup failed');
    }));
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pumpAndSettle();
    expect(queue.currentIndex, 1);
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pumpAndSettle();
    expect(calls, 2);
  });

  testWidgets('handled failures report safe diagnostics and contain hook failures', (tester) async {
    final queue = QueueService();
    addTearDown(queue.dispose);
    queue.setQueue([movie('a', 'A'), movie('b', 'B')]);
    final messages = <String>[];
    await tester.pumpWidget(host(queue, select: (_) async {
      throw StateError('https://private.invalid/?X-Plex-Token=fixture-secret');
    }, onError: (message) {
      messages.add(message);
      throw StateError('fixture logger failure');
    }));
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pumpAndSettle();
    expect(messages, hasLength(1));
    expect(messages.single, contains('select'));
    expect(messages.single, contains('StateError'));
    expect(messages.single, isNot(contains('fixture-secret')));
    expect(messages.single, isNot(contains('private.invalid')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('rejected navigation is quiet and does not become a playback failure', (tester) async {
    final queue = QueueService();
    addTearDown(queue.dispose);
    queue.setQueue([movie('a', 'A'), movie('b', 'B')]);
    var diagnostics = 0;
    await tester.pumpWidget(host(queue, selectResult: (_) async => false,
      onError: (_) => diagnostics++));
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pumpAndSettle();
    expect(queue.currentIndex, 0);
    expect(diagnostics, 0);
    expect(find.text('Error'), findsNothing);
  });

  testWidgets('late failure cannot attach retry state to a replacement queue', (tester) async {
    final queue = QueueService();
    addTearDown(queue.dispose);
    final gate = Completer<void>();
    var calls = 0;
    queue.setQueue([movie('a', 'A'), movie('b', 'B')]);
    await tester.pumpWidget(host(queue, select: (index) async {
      calls++;
      queue.jumpTo(index);
      await gate.future;
    }));
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pump();
    queue.setQueue([movie('new', 'New')]);
    gate.completeError(StateError('fixture old request failure'));
    await tester.pumpAndSettle();
    expect(find.text('Error'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('queue-item-0')));
    await tester.pumpAndSettle();
    expect(calls, 1);
  });

  testWidgets('a replaced service drops its pending selection without blocking the new queue', (tester) async {
    final old = QueueService()..setQueue([movie('a', 'A'), movie('b', 'B')]);
    final next = QueueService()..setQueue([movie('c', 'C'), movie('d', 'D')]);
    addTearDown(old.dispose);
    addTearDown(next.dispose);
    final pending = Completer<void>();
    await tester.pumpWidget(host(old, select: (_) => pending.future));
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pump();
    var selections = 0;
    await tester.pumpWidget(host(next, select: (_) async { selections++; }));
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pump();
    pending.completeError(StateError('obsolete request'));
    await tester.pumpAndSettle();
    expect(selections, 1);
    expect(find.text('Error'), findsNothing);
  });

  testWidgets('failed duplicate remains retryable after a mode change and append', (tester) async {
    final queue = QueueService();
    addTearDown(queue.dispose);
    final entry = movie('same', 'Same');
    queue.setQueue([entry, entry]);
    var attempts = 0;
    await tester.pumpWidget(host(queue, select: (index) async {
      queue.jumpTo(index);
      if (++attempts == 1) throw StateError('fixture failure');
    }, shuffle: () async {
      queue.toggleShuffle();
      return true;
    }));
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-shuffle')));
    await tester.pumpAndSettle();
    expect(queue.isShuffled, isTrue);
    queue.addToQueue(entry);
    await tester.pumpAndSettle();
    expect(find.text('Error'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('queue-item-0')));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.text('Error'), findsNothing);
  });

  testWidgets('failure retry entitlement does not follow an identical-object duplicate', (tester) async {
    final queue = QueueService();
    addTearDown(queue.dispose);
    final repeated = movie('same', 'Same');
    queue.setQueue([repeated, repeated]);
    var calls = 0;
    await tester.pumpWidget(host(queue, select: (index) async {
      calls++;
      queue.jumpTo(index);
      throw StateError('fixture failed occurrence');
    }));
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pumpAndSettle();
    queue.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-item-0')));
    await tester.pumpAndSettle();
    expect(calls, 1);
  });

  setUp(() async {
    await GetIt.instance.reset();
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
  });
  tearDown(() => GetIt.instance.reset());
  testWidgets('unknown media does not acquire a misleading movie label', (
    tester,
  ) async {
    final queue = QueueService()
      ..setQueue([
        const AggregatedItem(id: 'unknown', serverId: 'fixture', rawData: {}),
      ]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<PlayerMediaRow>(find.byKey(const ValueKey('queue-item-0')))
          .contextLabel,
      isEmpty,
    );
  });
  testWidgets(
    'card metadata and missing artwork degrade without losing queue actions',
    (tester) async {
      final film = AggregatedItem(
        id: 'f',
        serverId: 'fixture',
        rawData: {
          'Name': 'Fixture Movie',
          'Type': 'Movie',
          'ProductionYear': 2026,
          'OfficialRating': 'PG',
          'Overview': 'A fixture overview.',
        },
      );
      final queue = QueueService()..setQueue([film, movie('missing', '')]);
      addTearDown(queue.dispose);
      await tester.pumpWidget(
        host(
          queue,
          imageUrlForItem: (_) => throw StateError('offline fixture'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Movie · 2026 · PG'), findsOneWidget);
      expect(find.text('A fixture overview.'), findsOneWidget);
      expect(
        tester
            .widget<PlayerMediaRow>(find.byKey(const ValueKey('queue-item-1')))
            .title,
        isNotEmpty,
      );
      expect(find.byType(ClipRRect), findsNWidgets(2));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(host(queue, showOverview: false));
      await tester.pumpAndSettle();
      expect(find.text('A fixture overview.'), findsNothing);
    },
  );

  testWidgets('keyboard focus does not change the playing occurrence marker', (
    tester,
  ) async {
    final queue = QueueService()
      ..setQueue([movie('a', 'First'), movie('b', 'Second')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(Focus.of(tester.element(find.text('Second'))).hasFocus, isTrue);
    expect(
      tester
          .widget<PlayerMediaRow>(find.byKey(const ValueKey('queue-item-0')))
          .isPlaying,
      isTrue,
    );
    expect(
      tester
          .widget<PlayerMediaRow>(find.byKey(const ValueKey('queue-item-1')))
          .isPlaying,
      isFalse,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('queue-item-0')),
        matching: find.byTooltip('Now Playing'),
      ),
      findsOneWidget,
    );
    expect(queue.currentIndex, 0);
  });

  testWidgets(
    'narrow touch layouts retain landscape art and readable bounded cards',
    (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final queue = QueueService()
        ..setQueue([
          movie('a', 'A very long movie title that must not overflow the card'),
          movie('b', 'Second'),
        ]);
      addTearDown(queue.dispose);
      var selected = -1;
      await tester.pumpWidget(
        host(
          queue,
          select: (i) async {
            selected = i;
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('queue-item-1')));
      await tester.pumpAndSettle();
      expect(selected, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'queue media cards provide landscape placeholders and a playing marker',
    (tester) async {
      final queue = QueueService()
        ..setQueue([movie('a', 'First'), movie('b', 'Second')]);
      addTearDown(queue.dispose);
      await tester.pumpWidget(host(queue));
      await tester.pumpAndSettle();
      expect(find.byType(ClipRRect), findsNWidgets(2));
      expect(find.byTooltip('Now Playing'), findsOneWidget);
      expect(find.text('1 / 2'), findsOneWidget);
      for (final thumb in find.byType(ClipRRect).evaluate()) {
        final size = tester.getSize(find.byWidget(thumb.widget));
        expect(size.width / size.height, closeTo(16 / 9, 0.01));
      }
    },
  );
  testWidgets('short queues fit their content instead of filling the dialog', (
    tester,
  ) async {
    final queue = QueueService()
      ..setQueue([movie('a', 'First'), movie('b', 'Second')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(host(queue));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(ListView)).height, lessThan(300));
  });
  testWidgets('pending keyboard navigation retains row focus', (tester) async {
    final queue = QueueService()
      ..setQueue([movie('a', 'First'), movie('b', 'Second')]);
    addTearDown(queue.dispose);
    final gate = Completer<void>();
    await tester.pumpWidget(
      host(
        queue,
        select: (index) async {
          await gate.future;
          queue.jumpTo(index);
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(Focus.of(tester.element(find.text('Second'))).hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(Focus.of(tester.element(find.text('Second'))).hasFocus, isTrue);
    gate.complete();
    await tester.pumpAndSettle();
    expect(Focus.of(tester.element(find.text('Second'))).hasFocus, isTrue);
  });
  testWidgets(
    'empty and single queues keep explicit boundary controls disabled',
    (tester) async {
      final queue = QueueService();
      addTearDown(queue.dispose);
      await tester.pumpWidget(host(queue));
      await tester.pumpAndSettle();
      expect(find.text('Queue is empty'), findsOneWidget);
      queue.setQueue([movie('one', 'Only item')]);
      await tester.pumpAndSettle();
      expect(find.text('Only item'), findsOneWidget);
      for (final label in ['Previous queue item', 'Next queue item']) {
        expect(
          tester
              .widget<IconButton>(
                find.byWidgetPredicate(
                  (w) => w is IconButton && w.tooltip == label,
                ),
              )
              .onPressed,
          isNull,
        );
      }
    },
  );
  testWidgets(
    'closing a panel during pending navigation does not set state after disposal',
    (tester) async {
      final queue = QueueService()
        ..setQueue([movie('a', 'First'), movie('b', 'Second')]);
      addTearDown(queue.dispose);
      final gate = Completer<void>();
      await tester.pumpWidget(host(queue, select: (i) => gate.future));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('queue-item-1')));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      gate.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'coordinated playback can show the queue without allowing local navigation',
    (tester) async {
      final queue = QueueService()
        ..setQueue([movie('a', 'First'), movie('b', 'Second')]);
      addTearDown(queue.dispose);
      final allowed = ValueNotifier(false);
      addTearDown(allowed.dispose);
      var calls = 0;
      await tester.pumpWidget(
        host(
          queue,
          canNavigate: () => allowed.value,
          navigationChanges: allowed,
          next: () async {
            calls++;
          },
          select: (i) async {
            calls++;
          },
        ),
      );
      await tester.pumpAndSettle();
      final next = find.byWidgetPredicate(
        (w) => w is IconButton && w.tooltip == 'Next queue item',
      );
      expect(tester.widget<IconButton>(next).onPressed, isNull);
      expect(
        tester
            .widget<PlayerMediaRow>(find.byKey(const ValueKey('queue-item-1')))
            .onSelect,
        isNull,
      );
      expect(find.text('Second'), findsOneWidget);
      final disabledSemantics = find.descendant(
        of: find.byKey(const ValueKey('queue-item-1')),
        matching: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.button == true,
        ),
      );
      expect(
        tester.widget<Semantics>(disabledSemantics).properties.enabled,
        isFalse,
      );
      allowed.value = true;
      await tester.pumpAndSettle();
      await tester.tap(next);
      await tester.pumpAndSettle();
      expect(calls, 1);
    },
  );

  testWidgets(
    'opens a long queue at the current episode and supports D-pad selection',
    (tester) async {
      final queue = QueueService()
        ..setQueue(
          List.generate(
            200,
            (i) => AggregatedItem(
              id: 'e-$i',
              serverId: 'fixture',
              rawData: {
                'Id': 'e-$i',
                'Name': 'Episode $i',
                'Type': 'Episode',
                'SeriesName': 'Fixture Series',
                'ParentIndexNumber': 2,
                'IndexNumber': 3,
              },
            ),
          ),
          startIndex: 80,
        );
      addTearDown(queue.dispose);
      final selected = <int>[];
      await tester.pumpWidget(
        host(
          queue,
          select: (index) async {
            selected.add(index);
            queue.jumpTo(index);
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Episode 80'), findsOneWidget);
      expect(find.text('Fixture Series · S2 E3'), findsWidgets);
      expect(
        find.byType(PlayerMediaRow).evaluate().length,
        lessThan(queue.length),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, [81]);
      expect(queue.currentIndex, 81);
    },
  );
  testWidgets('a playback failure is contained and permits retry', (
    tester,
  ) async {
    final queue = QueueService()
      ..setQueue([movie('a', 'First'), movie('b', 'Second')]);
    addTearDown(queue.dispose);
    var attempts = 0;
    await tester.pumpWidget(
      host(
        queue,
        select: (index) async {
          if (attempts++ == 0) throw StateError('fixture failure');
          queue.jumpTo(index);
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Error'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    await tester.pumpAndSettle();
    expect(queue.currentIndex, 1);
    expect(find.text('Error'), findsNothing);
  });
  testWidgets('explicit queue controls follow first and last boundaries', (
    tester,
  ) async {
    final queue = QueueService()
      ..setQueue([movie('a', 'First'), movie('b', 'Second')]);
    addTearDown(queue.dispose);
    await tester.pumpWidget(
      host(
        queue,
        next: () async {
          queue.next();
        },
        previous: () async {
          queue.previous();
        },
      ),
    );
    await tester.pumpAndSettle();
    IconButton button(String label) => tester.widget<IconButton>(
      find.byWidgetPredicate((w) => w is IconButton && w.tooltip == label),
    );
    expect(button('Previous queue item').onPressed, isNull);
    expect(button('Next queue item').onPressed, isNotNull);
    await tester.tap(find.byTooltip('Next queue item'));
    await tester.pumpAndSettle();
    expect(queue.currentIndex, 1);
    expect(button('Next queue item').onPressed, isNull);
    expect(button('Previous queue item').onPressed, isNotNull);
    await tester.tap(find.byTooltip('Previous queue item'));
    await tester.pumpAndSettle();
    expect(queue.currentIndex, 0);
  });
  testWidgets(
    'selects the requested duplicate occurrence once while navigation is pending',
    (tester) async {
      final repeated = movie('same', 'Repeat film');
      final original = [repeated, movie('other', 'Other film'), repeated];
      final queue = QueueService()..setQueue(original);
      addTearDown(queue.dispose);
      final pending = Completer<void>();
      final selected = <int>[];
      await tester.pumpWidget(
        host(
          queue,
          select: (index) async {
            selected.add(index);
            await pending.future;
            queue.jumpTo(index);
          },
        ),
      );
      await tester.pumpAndSettle();
      final controller = tester.widget<RawScrollbar>(find.byKey(const ValueKey('queue-scrollbar'))).controller!;
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('queue-item-2')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('queue-item-2')));
      await tester.pump();
      expect(selected, [2]);
      expect(queue.items, orderedEquals(original));
      pending.complete();
      await tester.pumpAndSettle();
      expect(queue.currentIndex, 2);
      expect(queue.items, orderedEquals(original));
    },
  );
  testWidgets(
    'queue shows ordered duplicate occurrences and reacts to current index',
    (tester) async {
      final repeated = movie('same', 'Repeat film');
      final queue = QueueService()
        ..setQueue([repeated, movie('other', 'Other film'), repeated]);
      addTearDown(queue.dispose);
      await tester.pumpWidget(host(queue));
      await tester.pumpAndSettle();
      expect(find.text('Repeat film'), findsNWidgets(2));
      PlayerMediaRow tile(int i) =>
          tester.widget<PlayerMediaRow>(find.byKey(ValueKey('queue-item-$i')));
      expect(tile(0).isPlaying, isTrue);
      expect(tile(2).isPlaying, isFalse);
      queue.jumpTo(2);
      await tester.pumpAndSettle();
      expect(tile(0).isPlaying, isFalse);
      expect(tile(2).isPlaying, isTrue);
    },
  );
}
