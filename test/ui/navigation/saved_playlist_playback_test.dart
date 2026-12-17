import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin/data/database/offline_database.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/offline/offline_catalog.dart';
import 'package:moonfin/data/services/connectivity_service.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_playback.dart';
import 'package:moonfin/playback/playlist_session_restore.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:moonfin/ui/navigation/playback_launcher.dart';
import 'package:moonfin/ui/navigation/playlist_resume_loading.dart';
import 'package:moonfin/ui/navigation/saved_playlist_playback.dart';
import 'package:moonfin/ui/screens/detail/detail_buttons.dart';
import 'package:moonfin/ui/screens/detail/playlist_sort_filter_bar.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/ui/widgets/overlay_sheet.dart';
import 'package:moonfin/util/focus/open_popup.dart';
import 'package:moonfin/ui/widgets/playback/player_loading_overlay.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

class _Client extends Fake implements MediaServerClient {
  @override
  String? userId = 'u';

  @override
  final _PlaylistApi itemsApi = _PlaylistApi();
}

class _PlaylistApi extends Fake implements ItemsApi {
  final offsets = <int>[];
  bool includeTotal = true;
  void Function()? afterPage;

  @override
  Future<Map<String, dynamic>> getPlaylistItems(
    String playlistId, {int? startIndex, int? limit, String? fields}
  ) async {
    final offset = startIndex!;
    offsets.add(offset);
    final page = switch (offset) {
      0 => [('z', 'Zulu', false, '0')],
      1 => [('a', 'Alpha', true, '1')],
      2 => [('a', 'Alpha', true, '2'), ('b', 'Beta', true, '3')],
      4 => <(String, String, bool, String)>[],
      _ => throw StateError('unexpected page'),
    };
    afterPage?.call();
    return {if (includeTotal) 'TotalRecordCount': 4, 'Items': [
      for (final (id, name, favorite, occurrence) in page)
        <String, dynamic>{
          'Id': id, 'Name': name, 'Type': 'Movie', 'PlaylistItemId': occurrence,
          'UserData': <String, dynamic>{'IsFavorite': favorite},
        },
    ]};
  }
}

class _Factory extends Fake implements MediaServerClientFactory {
  _Factory(this.client);
  final MediaServerClient client;
  @override
  MediaServerClient? getClientIfExists(String serverId) =>
      serverId == 's' ? client : null;
  @override
  String serverIdOf(MediaServerClient client) => 's';
}

class _Manager extends Fake implements PlaybackManager {
  @override
  final QueueService queueService = QueueService();
}

class _Catalog extends Fake implements OfflineCatalog {
  _Catalog([this.entries = const []]);
  @override
  final List<OfflineEntry> entries;
}

class _Offline extends Fake implements OfflineStreamResolver {}

class _NoConnectivity extends Fake implements ConnectivityService {
  @override
  bool get canReachServer => false;
}

class _DamagedDownload extends _Offline {
  @override
  Future<OfflineStreamResult?> resolve(
    String itemId, {bool Function(String serverId)? matchesServer}
  ) async {
    if (itemId == 'a') throw const FormatException('invalid download JSON');
    return const OfflineStreamResult(url: 'local.mp4', mediaStreams: [], mediaSourceId: 'b');
  }
}

/// Resolves saved items from [available] instead of the server.
class _Sessions extends PlaylistSessionPlayback {
  _Sessions(MediaServerClient client, PlaylistSessionStore store)
    : super(
        _Manager(),
        _Factory(client),
        PlaylistSessionCheckpoint(store),
        _Catalog(),
        _Offline(),
      );

  Set<String> available = {'a', 'b'};
  int resolves = 0;
  Future<void>? gate;
  Object? failure;

  @override
  Future<
    ({Map<String, AggregatedItem> media, bool sourceUnavailable, bool offline})
  >
  resolve(PlaylistSession saved, bool Function() wanted) async {
    resolves++;
    await gate;
    if (failure case final error?) throw error;
    return (
      media: {
        for (final id in saved.itemIds.toSet())
          if (available.contains(id))
            id: AggregatedItem(id: id, serverId: 's', rawData: {'Id': id}),
      },
      sourceUnavailable: false,
      offline: false,
    );
  }
}

PlaylistSession _session(String playlist, String name) => PlaylistSession(
  serverId: 's',
  userId: 'u',
  playlistId: playlist,
  playlistName: name,
  itemIds: ['a', 'b', 'a'],
  activeOrder: [2, 0, 1],
  originalOrder: [0, 1, 2],
  currentOccurrence: 0,
  positionMs: 5000,
  shuffled: true,
  repeat: 'none',
);

const _p1 = PlaylistQueueOrigin(serverId: 's', userId: 'u', playlistId: 'p1');

void main() {
  late PlaylistSessionStore store;
  late _Sessions sessions;
  late List<PlaylistSessionRestore> launched;

  setUp(() async {
    final client = _Client();
    store = PlaylistSessionStore(NativeDatabase.memory());
    sessions = _Sessions(client, store);
    launched = [];
    debugSavedPlaylistStart = (context, plan, source) async {
      launched.add(plan);
      return true;
    };
    final di = GetIt.instance;
    di.registerSingleton<MediaServerClient>(client);
    di.registerSingleton<PlaylistSessionPlayback>(sessions);
    for (final (id, name) in [('p1', 'Morning'), ('p2', 'Evening')]) {
      await store.replace(_session(id, name), isCurrent: () => true);
    }
  });
  tearDown(() async {
    debugSavedPlaylistStart = null;
    await GetIt.instance.reset();
    await store.close();
  });

  test('fresh view spans short server pages and preserves duplicate occurrences', () async {
    final client = GetIt.instance<MediaServerClient>() as _Client;
    final items = await sessions.freshItems(_p1, wanted: () => true);
    expect(client.itemsApi.offsets, [0, 1, 2]);
    expect(items.map((item) => item.id), ['z', 'a', 'a', 'b']);
    final view = playlistTrackView(
      sortBy: LibrarySortBy.name,
      sortDirection: SortDirection.descending,
      playedFilter: PlayedStatusFilter.all,
      favoriteOnly: true,
    );
    final matching = view(items);
    expect(matching.map((item) => item.rawData['PlaylistItemId']), ['3', '1', '2']);
    final shuffle = PlaylistPlaybackOrder.freshShuffle(matching.length);
    expect(shuffle.original.map((occurrence) => matching[occurrence].id), ['b', 'a', 'a']);
    expect(view([items.first]), isEmpty);
  });

  test('a fresh page read cannot complete with a different account', () async {
    final client = GetIt.instance<MediaServerClient>() as _Client;
    client.itemsApi.afterPage = () => client.userId = 'other';
    await expectLater(sessions.freshItems(_p1, wanted: () => true), throwsStateError);
    expect(client.itemsApi.offsets, [0]);
  });

  test('a short page without a total does not end the playlist', () async {
    final client = GetIt.instance<MediaServerClient>() as _Client;
    client.itemsApi.includeTotal = false;
    final items = await sessions.freshItems(_p1, wanted: () => true);
    expect(client.itemsApi.offsets, [0, 1, 2, 4]);
    expect(items.map((item) => item.id), ['z', 'a', 'a', 'b']);
  });

  test('one damaged offline entry leaves the remaining media and stored order intact', () async {
    GetIt.instance.registerSingleton<ConnectivityService>(_NoConnectivity());
    OfflineEntry entry(String id) => OfflineEntry(DownloadedItem(
      itemId: id, serverId: 's', type: 'Movie', name: id, metadataJson: '{}',
      downloadStatus: 2, downloadProgress: 1, fileSizeBytes: 1, playbackPositionTicks: 0,
      progressSynced: true, qualityPreset: 'original', downloadSource: 'server',
    ), {'Id': id, 'Type': 'Movie'});
    final playback = PlaylistSessionPlayback(
      sessions.manager, sessions.factory, sessions.checkpoints,
      _Catalog([entry('a'), entry('b')]), _DamagedDownload(),
    );
    final saved = (await store.load('s', 'u', 'p1'))!;
    final result = await playback.resolve(saved, () => true);
    expect(result.offline, isTrue);
    expect(result.media.keys, ['b']);
    expect((await store.load('s', 'u', 'p1'))!.itemIds, ['a', 'b', 'a']);
  });

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
  }

  Future<void> host(WidgetTester tester, void Function(BuildContext) onTap) =>
      tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => onTap(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

  Future<void> press(
    WidgetTester tester,
    void Function(BuildContext) onTap,
  ) async {
    await host(tester, onTap);
    await tester.tap(find.text('open'));
    await settle(tester);
  }

  group('Resume from the playlist page', () {
    testWidgets('starts the saved session at once, without any dialog', (
      tester,
    ) async {
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.byType(Dialog), findsNothing);
      expect(launched, hasLength(1));
      final plan = launched.single;
      expect(plan.position, const Duration(milliseconds: 5000));
      expect(plan.items[plan.order.occurrence].id, 'a');
      // The saved copy of the duplicate, in the saved shuffled order.
      expect(plan.order.occurrence, 0);
      expect(plan.order.active, [2, 0, 1]);
      expect(plan.order.shuffled, isTrue);
    });

    testWidgets('only asks when unavailable media needs a decision', (
      tester,
    ) async {
      sessions.available = {'a'};
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.text('Resume & Skip'), findsOneWidget);
      expect(launched, isEmpty);
      await tester.tap(find.text('Cancel'));
      await settle(tester);
      expect(launched, isEmpty);

      await tester.tap(find.text('open'));
      await settle(tester);
      await tester.tap(find.text('Resume & Skip'));
      await settle(tester);
      expect(launched.single.missing, 1);
    });

    testWidgets('a second press while resolving does not start twice', (
      tester,
    ) async {
      await host(tester, (context) {
        resumeSavedPlaylist(context, _p1);
        resumeSavedPlaylist(context, _p1);
      });
      await tester.tap(find.text('open'));
      await settle(tester);
      expect(sessions.resolves, 1);
      expect(launched, hasLength(1));
    });
  });

  group('Resume edge cases', () {
    testWidgets('a session that cannot be read offers only Dismiss', (
      tester,
    ) async {
      await tester.runAsync(
        () => store.customStatement(
          "UPDATE playlist_checkpoints SET payload='{}' WHERE playlist_id='p1'",
        ),
      );
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.text('Restart'), findsNothing);
      await tester.tap(find.text('Dismiss'));
      await settle(tester);
      expect(launched, isEmpty);
      final remaining = await tester.runAsync(() => store.keysFor('s', 'u'));
      expect(remaining?.map((key) => key.playlist), ['p2']);
    });

    testWidgets('a start that fails says so', (tester) async {
      debugSavedPlaylistStart = (context, plan, source) async => false;
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.text('Unavailable'), findsOneWidget);
    });

    testWidgets('a start whose items cannot be read says so', (tester) async {
      sessions.failure = StateError('server');
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.text('Unavailable'), findsOneWidget);
      expect(launched, isEmpty);
    });

    testWidgets('leaving the page while it loads abandons the resume', (
      tester,
    ) async {
      final gate = Completer<void>();
      sessions.gate = gate.future;
      late BuildContext page;
      await press(tester, (context) {
        page = context;
        resumeSavedPlaylist(context, _p1);
      });
      Navigator.of(
        page,
      ).push(MaterialPageRoute<void>(builder: (_) => const Text('elsewhere')));
      await tester.pumpAndSettle();
      gate.complete();
      await settle(tester);
      expect(launched, isEmpty);
      expect(find.text('elsewhere'), findsOneWidget);
    });
  });

  group('loading a large session', () {
    /// Starts a resume that waits on [gate], past the point a slow load
    /// shows. The loading animation never settles, so time is pumped.
    Future<void> startSlow(
      WidgetTester tester,
      Completer<void> gate, {
      PlaylistQueueOrigin origin = _p1,
      void Function(BuildContext)? also,
    }) async {
      sessions.gate = gate.future;
      await host(tester, (context) {
        resumeSavedPlaylist(context, origin);
        also?.call(context);
      });
      await tester.tap(find.text('open'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PlaylistResumeLoadingView), findsOneWidget);
    }

    Future<void> finish(WidgetTester tester, Completer<void> gate) async {
      if (!gate.isCompleted) gate.complete();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await settle(tester);
    }

    testWidgets('a quick resume shows no loading screen', (tester) async {
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.byType(PlaylistResumeLoadingView), findsNothing);
      expect(launched, hasLength(1));
    });

    testWidgets(
      'a slow one shows the player loading animation, not a snackbar, '
      'and clears it once playback starts',
      (tester) async {
        final gate = Completer<void>();
        await startSlow(tester, gate);
        expect(find.byType(PlaylistResumeLoadingView), findsOneWidget);
        expect(find.byType(PlayerLoadingOverlay), findsOneWidget);
        expect(find.text('MORNING'), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
        // Cancel holds focus, so a remote can reach it at once.
        final cancel = find.widgetWithText(OutlinedButton, 'Cancel');
        expect(cancel, findsOneWidget);
        expect(
          Focus.of(tester.element(find.text('Cancel'))).hasPrimaryFocus,
          isTrue,
        );
        await finish(tester, gate);
        expect(find.byType(PlaylistResumeLoadingView), findsNothing);
        expect(launched, hasLength(1));
      },
    );

    testWidgets('Cancel stops the resume and clears the screen', (
      tester,
    ) async {
      final gate = Completer<void>();
      await startSlow(tester, gate);
      await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(PlaylistResumeLoadingView), findsNothing);
      expect(launched, isEmpty);
      expect(find.text('Unavailable'), findsNothing);
      // A new attempt can finish before the cancelled request comes back.
      sessions.gate = Future<void>.value();
      await tester.tap(find.text('open'));
      await settle(tester);
      expect(launched, hasLength(1));
      await finish(tester, gate);
      expect(launched, hasLength(1));
    });

    for (final key in [
      LogicalKeyboardKey.escape,
      LogicalKeyboardKey.backspace,
    ]) {
      testWidgets('${key.keyLabel} cancels it too', (tester) async {
        final gate = Completer<void>();
        await startSlow(tester, gate);
        await tester.sendKeyEvent(key);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(PlaylistResumeLoadingView), findsNothing);
        await finish(tester, gate);
        expect(launched, isEmpty);
      });
    }

    testWidgets(
      'it is a popup the app-wide Back handling leaves to close itself',
      (tester) async {
        final gate = Completer<void>();
        late BuildContext page;
        await startSlow(tester, gate, also: (context) => page = context);
        final root = Navigator.of(page, rootNavigator: true);
        final popup = openPopupFor(
          focus: FocusManager.instance.primaryFocus,
          root: root,
        );
        expect(popup, isNotNull);
        expect(
          focusIsInside(FocusManager.instance.primaryFocus, popup!.route),
          isTrue,
        );
        DialogBackSuppressor.newBackPress();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        // Android's own route pop that follows the key is swallowed, so the
        // page underneath stays.
        expect(DialogBackSuppressor.consume(), isTrue);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(PlaylistResumeLoadingView), findsNothing);
        expect(find.text('open'), findsOneWidget);
        await finish(tester, gate);
        expect(launched, isEmpty);
      },
    );

    testWidgets('a failure clears it and says so', (tester) async {
      final gate = Completer<void>();
      sessions.failure = StateError('server');
      await startSlow(tester, gate);
      expect(find.byType(PlaylistResumeLoadingView), findsOneWidget);
      await finish(tester, gate);
      expect(find.byType(PlaylistResumeLoadingView), findsNothing);
      expect(find.text('Unavailable'), findsOneWidget);
      expect(launched, isEmpty);
    });

    testWidgets('missing media is still asked about once it has loaded', (
      tester,
    ) async {
      final gate = Completer<void>();
      sessions.available = {'a'};
      await startSlow(tester, gate);
      await finish(tester, gate);
      expect(find.byType(PlaylistResumeLoadingView), findsNothing);
      expect(find.text('Resume & Skip'), findsOneWidget);
      await tester.tap(find.text('Resume & Skip'));
      await settle(tester);
      expect(launched.single.missing, 1);
    });

    testWidgets('another resume pressed meanwhile starts nothing', (
      tester,
    ) async {
      final gate = Completer<void>();
      late BuildContext page;
      await startSlow(tester, gate, also: (context) => page = context);
      // As a second card pressed before the screen covered the page.
      unawaited(
        resumeSavedPlaylist(
          page,
          const PlaylistQueueOrigin(
            serverId: 's',
            userId: 'u',
            playlistId: 'p2',
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await finish(tester, gate);
      expect(sessions.resolves, 1);
      expect(launched, hasLength(1));
      expect(find.byType(PlaylistResumeLoadingView), findsNothing);
    });

    testWidgets('a screen opened over it abandons the resume and clears it', (
      tester,
    ) async {
      final gate = Completer<void>();
      late BuildContext page;
      await startSlow(tester, gate, also: (context) => page = context);
      expect(find.byType(PlaylistResumeLoadingView), findsOneWidget);
      unawaited(
        Navigator.of(page).push(
          MaterialPageRoute<void>(builder: (_) => const Text('elsewhere')),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await finish(tester, gate);
      expect(launched, isEmpty);
      expect(find.byType(PlaylistResumeLoadingView), findsNothing);
      expect(find.text('elsewhere'), findsOneWidget);
    });
  });

  for (final slow in [false, true]) {
    testWidgets('a root dialog blocks nested Resume (loading shown: $slow)', (tester) async {
      final gate = Completer<void>();
      sessions.gate = gate.future;
      late BuildContext page;
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Navigator(onGenerateRoute: (_) => MaterialPageRoute<void>(
          builder: (context) {
            page = context;
            return const Scaffold(body: Text('nested page'));
          },
        )),
      ));
      unawaited(resumeSavedPlaylist(page, _p1));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      if (slow) {
        await tester.pump(const Duration(milliseconds: 450));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(PlaylistResumeLoadingView), findsOneWidget);
      }
      unawaited(showDialog<void>(context: page, builder: (_) => const AlertDialog(
        content: Text('root dialog'),
      )));
      gate.complete();
      await settle(tester);
      expect(find.text('root dialog'), findsOneWidget);
      expect(find.byType(PlaylistResumeLoadingView), findsNothing);
      expect(launched, isEmpty);
    });
  }

  testWidgets('a player that never finishes opening does not block Resume', (
    tester,
  ) async {
    // As when a jump elsewhere removes the player before its launch settles.
    debugSavedPlaylistStart = (context, plan, source) {
      launched.add(plan);
      return Completer<bool>().future;
    };
    await press(tester, (context) => resumeSavedPlaylist(context, _p1));
    expect(launched, hasLength(1));
    await press(
      tester,
      (context) => resumeSavedPlaylist(
        context,
        const PlaylistQueueOrigin(serverId: 's', userId: 'u', playlistId: 'p2'),
      ),
    );
    expect(launched, hasLength(2));
  });

  group('secondary actions', () {
    testWidgets('Restart starts the saved order from 0:00', (tester) async {
      await press(tester, (context) => showSavedPlaylistActions(context, _p1));
      expect(find.text('Restart'), findsOneWidget);
      expect(find.text('Dismiss'), findsOneWidget);
      await tester.tap(find.text('Restart'));
      await settle(tester);
      expect(launched.single.position, Duration.zero);
    });

    testWidgets('Dismiss removes only this saved session', (tester) async {
      await press(tester, (context) => showSavedPlaylistActions(context, _p1));
      await tester.tap(find.text('Dismiss'));
      await settle(tester);
      expect(launched, isEmpty);
      final remaining = await tester.runAsync(() => store.keysFor('s', 'u'));
      expect(remaining?.map((key) => key.playlist), ['p2']);
    });
  });

  group('saved playlists list', () {
    testWidgets('lists each saved playlist of this account', (tester) async {
      await press(tester, showSavedPlaylistPlayback);
      expect(find.text('Morning'), findsOneWidget);
      expect(find.text('Evening'), findsOneWidget);
    });

    testWidgets('choosing a playlist resumes it directly', (tester) async {
      await press(tester, showSavedPlaylistPlayback);
      await tester.tap(find.text('Evening'));
      await settle(tester);
      expect(find.byType(Dialog), findsNothing);
      expect(launched.single.saved.playlistId, 'p2');
    });

    testWidgets('each entry offers Restart and Dismiss', (tester) async {
      await press(tester, showSavedPlaylistPlayback);
      await tester.longPress(find.text('Morning'));
      await tester.pumpAndSettle();
      expect(find.text('Restart'), findsOneWidget);
      await tester.tap(find.text('Dismiss'));
      await settle(tester);
      final remaining = await tester.runAsync(() => store.keysFor('s', 'u'));
      expect(remaining?.map((key) => key.playlist), ['p2']);
    });
  });

  test('saved status follows creation and removal', () async {
    final status = SavedPlaylistSessionStatus(_p1);
    addTearDown(status.dispose);
    final other = SavedPlaylistSessionStatus(
      const PlaylistQueueOrigin(serverId: 's', userId: 'u', playlistId: 'p3'),
    );
    addTearDown(other.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(status.saved, isTrue);
    expect(other.saved, isFalse);

    await sessions.checkpoints.dismiss((
      server: 's',
      user: 'u',
      playlist: 'p1',
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(status.saved, isFalse);

    await store.replace(_session('p3', 'Night'), isCurrent: () => true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(other.saved, isTrue);
  });

  test('playlists put Resume before Shuffle unless the user arranged them', () {
    final defaults = [
      DetailButton.seerrRequest,
      DetailButton.shuffle,
      DetailButton.restart,
      DetailButton.audio,
    ];
    expect(DetailButton.resumeBeforeShuffle(defaults), [
      DetailButton.seerrRequest,
      DetailButton.restart,
      DetailButton.shuffle,
      DetailButton.audio,
    ]);
    final arranged = [
      DetailButton.restart,
      DetailButton.audio,
      DetailButton.shuffle,
    ];
    expect(DetailButton.resumeBeforeShuffle(arranged), arranged);
  });

  group('the resume claim while a player opens', () {
    // Stands in for launchPlayerWhilePreparing: audio starts before its
    // player opens, video opens first and starts behind it.
    Future<bool> launcher(PlaybackStarter startPlayback) =>
        startPlayback(null);

    test('audio holds it until its start settles, then lets it go', () async {
      var released = 0;
      final start = Completer<bool>();
      final launch = launchHoldingResumeClaim(
        audio: true,
        release: () => released++,
        launch: launcher,
        start: (_) => start.future,
      );
      await pumpEventQueue();
      expect(released, 0, reason: 'a second resume would race this start');
      start.complete(true);
      expect(await launch, isTrue);
      expect(released, greaterThan(0));
    });

    test('a failed audio start lets it go too', () async {
      var released = 0;
      await expectLater(
        launchHoldingResumeClaim(
          audio: true,
          release: () => released++,
          launch: launcher,
          start: (_) async => throw StateError('stream'),
        ),
        throwsStateError,
      );
      expect(released, greaterThan(0));
    });

    testWidgets('an audio start that never settles lets it go at the cap', (
      tester,
    ) async {
      var released = 0;
      final start = Completer<bool>();
      unawaited(
        launchHoldingResumeClaim(
          audio: true,
          release: () => released++,
          launch: launcher,
          start: (_) => start.future,
        ),
      );
      await tester.pump(audioResumeClaimCap - const Duration(seconds: 1));
      expect(released, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(released, 1, reason: 'Resume works again while it hangs');
      start.complete(false);
      await tester.pump();
    });

    test('video lets it go before its player opens', () async {
      var released = 0;
      var releasedBeforeStart = false;
      await launchHoldingResumeClaim(
        audio: false,
        release: () => released++,
        launch: (startPlayback) {
          releasedBeforeStart = released > 0;
          return startPlayback(null);
        },
        start: (_) async => true,
      );
      expect(releasedBeforeStart, isTrue);
    });
  });
}
