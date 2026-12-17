import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/offline/offline_catalog.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_playback.dart';
import 'package:moonfin/playback/playlist_session_restore.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:moonfin/ui/navigation/continue_playlists.dart';
import 'package:moonfin/ui/screens/browse/library_browse_screen.dart' show gridLineStart;
import 'package:moonfin/util/artwork_changes.dart';
import 'package:moonfin/ui/navigation/saved_playlist_playback.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/widgets/bounded_network_image.dart';
import 'package:moonfin/ui/widgets/carousel_panel.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:moonfin/util/playlist_duration.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

const _tenMinutes = 10 * 60 * 10000000;

/// Answers item lookups from [known]; a playlist in [gone] reports 404.
class _Items extends Fake implements ItemsApi {
  final known = <String, Map<String, dynamic>>{
    'p1': {
      'Id': 'p1',
      'Name': 'Morning',
      'Type': 'Playlist',
      'ImageTags': {'Primary': 'tag1'},
    },
    'p2': {'Id': 'p2', 'Name': 'Evening', 'Type': 'Playlist'},
    'a': {
      'Id': 'a',
      'Name': 'Pilot',
      'Type': 'Episode',
      'SeriesName': 'Show',
      'RunTimeTicks': _tenMinutes,
      'ParentIndexNumber': 1,
      'IndexNumber': 2,
      'Overview': 'Where it all begins.',
      'Genres': ['Drama'],
      'ProductionYear': 2020,
      'BackdropImageTags': ['bt'],
    },
    'b': {'Id': 'b', 'Name': 'Film', 'Type': 'Movie'},
  };
  final gone = <String>{};
  final batches = <List<String>>[];
  final batchFields = <String?>[];
  var playlistChecks = 0;
  var singleLookups = 0;

  @override
  Future<Map<String, dynamic>> getItem(
    String itemId, {
    String? fields,
    String? mediaSourceId,
  }) async {
    singleLookups++;
    return known[itemId] ?? {'Id': itemId};
  }

  @override
  Future<Map<String, dynamic>> getPlaylistItems(
    String playlistId, {
    int? startIndex,
    int? limit,
    String? fields,
  }) async {
    playlistChecks++;
    if (gone.contains(playlistId)) {
      final request = RequestOptions(path: '/playlists/$playlistId');
      throw DioException(
        requestOptions: request,
        response: Response(requestOptions: request, statusCode: 404),
      );
    }
    return {'Items': const []};
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    // getItems has dozens of filters; only ids matter here.
    if (invocation.memberName == #getItems) {
      final ids = invocation.namedArguments[#ids] as List<String>?;
      batches.add([...?ids]);
      batchFields.add(invocation.namedArguments[#fields] as String?);
      return Future.value({
        'Items': [
          for (final id in ids ?? const <String>[])
            if (known[id] != null && !gone.contains(id)) known[id],
        ],
      });
    }
    return super.noSuchMethod(invocation);
  }
}

class _Images extends Fake implements ImageApi {
  @override
  String getPrimaryImageUrl(
    String itemId, {
    int? maxWidth,
    int? maxHeight,
    String? tag,
  }) => 'https://images.test/$itemId?tag=$tag';

  @override
  String getBackdropImageUrl(
    String itemId, {
    int? maxWidth,
    int? index,
    String? tag,
  }) => 'https://images.test/backdrop/$itemId?tag=$tag';
}

class _Client extends Fake implements MediaServerClient {
  @override
  final _Items itemsApi = _Items();
  @override
  final ImageApi imageApi = _Images();
  @override
  String? get userId => 'u';
}

class _Factory extends Fake implements MediaServerClientFactory {
  _Factory(this.client);
  MediaServerClient? client;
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

class _Catalog extends Fake implements OfflineCatalog {}

class _Offline extends Fake implements OfflineStreamResolver {}

class _Sessions extends PlaylistSessionPlayback {
  _Sessions(_Factory factory, PlaylistSessionStore store)
    : super(
        _Manager(),
        factory,
        PlaylistSessionCheckpoint(store),
        _Catalog(),
        _Offline(),
      );

  @override
  Future<
    ({Map<String, AggregatedItem> media, bool sourceUnavailable, bool offline})
  >
  resolve(PlaylistSession saved, bool Function() wanted) async => (
    media: {
      for (final id in saved.itemIds.toSet())
        id: AggregatedItem(id: id, serverId: 's', rawData: {'Id': id}),
    },
    sourceUnavailable: false,
    offline: false,
  );
}

PlaylistSession _session(
  String playlist,
  String name, {
  int current = 0,
  bool shuffled = true,
  String repeat = 'all',
}) => PlaylistSession(
  serverId: 's',
  userId: 'u',
  playlistId: playlist,
  playlistName: name,
  itemIds: ['a', 'b', 'a'],
  activeOrder: [2, 0, 1],
  originalOrder: [0, 1, 2],
  currentOccurrence: current,
  positionMs: 5000,
  shuffled: shuffled,
  repeat: repeat,
);

void main() {
  late _Client client;
  late _Factory factory;
  late PlaylistSessionStore store;
  late List<PlaylistSessionRestore> launched;
  var now = DateTime(2026, 12, 4, 9);

  Future<void> save(PlaylistSession session) async {
    now = now.add(const Duration(minutes: 1));
    await store.replace(session, isCurrent: () => true);
  }

  setUp(() async {
    client = _Client();
    factory = _Factory(client);
    now = DateTime(2026, 12, 4, 9);
    store = PlaylistSessionStore(NativeDatabase.memory(), clock: () => now);
    launched = [];
    debugSavedPlaylistStart = (context, plan, source) async {
      launched.add(plan);
      return true;
    };
    GetIt.instance
      ..registerSingleton<MediaServerClient>(client)
      ..registerSingleton<PlaylistSessionPlayback>(_Sessions(factory, store));
    await save(_session('p1', 'Morning'));
    await save(_session('p2', 'Evening', current: 1, shuffled: false));
  });

  tearDown(() async {
    debugSavedPlaylistStart = null;
    await GetIt.instance.reset();
    await store.close();
  });

  group('ContinuePlaylists', () {
    test('lists the most recently played first and describes them once', () async {
      final model = ContinuePlaylists();
      addTearDown(model.dispose);
      await model.refresh();
      expect(model.entries.map((e) => e.key.playlist), ['p2', 'p1']);
      expect(client.itemsApi.batches, hasLength(1));
      expect(
        client.itemsApi.batches.single.toSet(),
        {'p1', 'p2', 'a', 'b'},
        reason: 'one request for both playlists and their saved items',
      );

      final morning = model.entries.last;
      expect(morning.name, 'Morning');
      expect(morning.currentTitle, 'Show · Pilot');
      expect(morning.summary!.position, 2);
      expect(morning.summary!.total, 3);
      expect(morning.progress, closeTo(5000 / 600000, 1e-9));
      expect(morning.remaining, const Duration(minutes: 9, seconds: 55));
      expect(morning.sourceUnavailable, isFalse);

      final evening = model.entries.first;
      expect(evening.currentTitle, 'Film');
      expect(
        evening.progress,
        isNull,
        reason: 'no duration, so no progress is inferred',
      );

      await model.refresh();
      expect(client.itemsApi.batches, hasLength(1), reason: 'already known');
    });

    test('reads a playlist again only when its own artwork changed', () async {
      final model = ContinuePlaylists();
      addTearDown(model.dispose);
      await model.refresh();
      expect(client.itemsApi.batches, hasLength(1));

      artworkChanges.value = (itemIds: {'someone-else'}, followUp: false);
      await pumpEventQueue();
      expect(client.itemsApi.batches, hasLength(1), reason: 'not listed here');

      client.itemsApi.known['p1'] = {
        ...client.itemsApi.known['p1']!,
        'ImageTags': {'Primary': 'tag2'},
      };
      artworkChanges.value = (itemIds: {'p1'}, followUp: true);
      await pumpEventQueue();
      expect(client.itemsApi.batches, hasLength(2));
      expect(
        model.entries
            .singleWhere((e) => e.key.playlist == 'p1')
            .playlist!
            .primaryImageTag,
        'tag2',
      );
    });

    test('a playlist the server says is gone is marked unavailable', () async {
      client.itemsApi.gone.add('p1');
      final model = ContinuePlaylists();
      addTearDown(model.dispose);
      await model.refresh();
      final morning = model.entries.singleWhere(
        (e) => e.key.playlist == 'p1',
      );
      expect(morning.sourceUnavailable, isTrue);
      expect(morning.name, 'Morning', reason: 'the saved name still shows');
      expect(client.itemsApi.playlistChecks, 1);
      expect(
        model.entries.singleWhere((e) => e.key.playlist == 'p2').sourceUnavailable,
        isFalse,
      );
    });

    test('describes no more than its limit', () async {
      await save(_session('p3', 'Night'));
      final model = ContinuePlaylists(resolveLimit: 1);
      addTearDown(model.dispose);
      await model.refresh();
      expect(model.entries, hasLength(3));
      expect(client.itemsApi.batches.single.toSet(), {'p3', 'a'});
      final evening = model.entries.singleWhere((e) => e.key.playlist == 'p2');
      expect(evening.current, isNull, reason: 'past the limit');
      expect(evening.playlist, isNull);
    });

    test('follows saves, dismissals and the account', () async {
      final model = ContinuePlaylists();
      addTearDown(model.dispose);
      await model.refresh();
      expect(model.entries.first.key.playlist, 'p2');

      var notified = 0;
      model.addListener(() => notified++);
      await save(_session('p1', 'Morning', current: 1));
      await pumpEventQueue();
      expect(model.entries.first.key.playlist, 'p1');
      expect(notified, 1, reason: 'one rebuild per save');
      expect(model.entries.first.currentTitle, 'Film');

      await store.removeKey((server: 's', user: 'u', playlist: 'p2'));
      await pumpEventQueue();
      expect(model.entries.map((e) => e.key.playlist), ['p1']);

      // Another account signs in on the same server.
      factory.client = null;
      await model.refresh();
      expect(model.entries, isEmpty);
      expect(model.scoped, isFalse);
    });

    test('an unreadable session is listed so it can be dismissed', () async {
      final model = ContinuePlaylists();
      addTearDown(model.dispose);
      await store.customStatement(
        "UPDATE playlist_checkpoints SET payload='{', summary=NULL "
        "WHERE playlist_id='p1'",
      );
      await model.refresh();
      final broken = model.entries.singleWhere((e) => e.key.playlist == 'p1');
      expect(broken.readable, isFalse);
    });
  });

  Widget app(Widget child) => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: child),
  );

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('a card shows the session, not playlist completion', (
    tester,
  ) async {
    final model = ContinuePlaylists();
    addTearDown(model.dispose);
    await tester.runAsync(model.refresh);
    final morning = model.entries.singleWhere((e) => e.key.playlist == 'p1');
    await tester.pumpWidget(
      app(
        Center(
          child: SizedBox(
            width: 180,
            child: ContinuePlaylistCard(entry: morning, width: 180),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Morning'), findsOneWidget);
    expect(find.text('Show · Pilot'), findsOneWidget);
    expect(find.text('2 of 3 · 10m left'), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, closeTo(5000 / 600000, 1e-6));
    expect(find.byIcon(Icons.shuffle), findsOneWidget);
    expect(find.byIcon(Icons.repeat), findsOneWidget);
    expect(find.byTooltip('Shuffle'), findsOneWidget);
    expect(find.byTooltip('Repeat: all'), findsOneWidget);
  });

  group('Carousel panel', () {
    late UserPreferences prefs;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      final preferenceStore = PreferenceStore();
      await preferenceStore.init();
      prefs = UserPreferences(preferenceStore);
      PlatformDetection.setInterfaceLayout(InterfaceLayout.desktop);
    });

    tearDown(
      () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
    );

    Future<void> pumpPanel(
      WidgetTester tester,
      ContinuePlaylistEntry entry,
    ) async {
      tester.view
        ..physicalSize = const Size(1600, 900)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        app(
          Center(
            child: SizedBox(
              width: 1400,
              height: carouselPanelHeight(1),
              child: ContinuePlaylistPanel(
                entry: entry,
                desktopScale: 1,
                prefs: prefs,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    Finder inPanel(Finder finder) =>
        find.descendant(of: find.byType(CarouselPanel), matching: finder);

    Future<ContinuePlaylistEntry> morning(WidgetTester tester) async {
      final model = ContinuePlaylists();
      addTearDown(model.dispose);
      await tester.runAsync(model.refresh);
      return model.entries.singleWhere((e) => e.key.playlist == 'p1');
    }

    testWidgets('describes the session from the one batched request', (
      tester,
    ) async {
      final entry = await morning(tester);
      await pumpPanel(tester, entry);

      expect(inPanel(find.text('Morning')), findsOneWidget);
      expect(inPanel(find.text('Show · S1:E2 - Pilot')), findsOneWidget);
      expect(inPanel(find.text('2 of 3 · 10m left')), findsOneWidget);
      expect(inPanel(find.text('Shuffle')), findsOneWidget);
      expect(inPanel(find.text('Repeat: all')), findsOneWidget);
      expect(inPanel(find.text('2020')), findsOneWidget);
      expect(inPanel(find.text('Drama')), findsOneWidget);
      expect(inPanel(find.text('Where it all begins.')), findsOneWidget);
      final bar = tester.widget<LinearProgressIndicator>(
        inPanel(find.byType(LinearProgressIndicator)),
      );
      expect(bar.value, closeTo(5000 / 600000, 1e-6));
      final backdrop = tester.widget<BoundedNetworkImage>(
        inPanel(find.byType(BoundedNetworkImage)),
      );
      expect(backdrop.imageUrl, 'https://images.test/backdrop/a?tag=bt');

      // Everything came from the cards' one request; the panel asked for
      // nothing more.
      expect(client.itemsApi.batches, hasLength(1));
      expect(
        client.itemsApi.batchFields.single!.split(','),
        containsAll(<String>[
          'Overview',
          'Genres',
          'BackdropImageTags',
          'ParentBackdropImageTags',
        ]),
      );
      expect(client.itemsApi.singleLookups, 0);
      expect(client.itemsApi.playlistChecks, 0);
    });

    testWidgets('repeat one and an offline session show as pills', (
      tester,
    ) async {
      final entry = await morning(tester);
      final summary = entry.summary!;
      await pumpPanel(
        tester,
        ContinuePlaylistEntry(
          key: entry.key,
          updatedAt: entry.updatedAt,
          summary: PlaylistSessionSummary(
            playlistName: summary.playlistName,
            currentItemId: summary.currentItemId,
            position: summary.position,
            total: summary.total,
            positionMs: summary.positionMs,
            shuffled: false,
            repeat: 'one',
          ),
          playlist: entry.playlist,
          current: entry.current,
          offline: true,
        ),
      );
      expect(inPanel(find.text('Offline')), findsOneWidget);
      expect(inPanel(find.text('Repeat: one')), findsOneWidget);
      expect(inPanel(find.text('Shuffle')), findsNothing);
    });

    testWidgets('a deleted playlist shows only its saved name and place', (
      tester,
    ) async {
      client.itemsApi.gone.add('p1');
      final entry = await morning(tester);
      expect(entry.sourceUnavailable, isTrue);
      await pumpPanel(tester, entry);
      expect(inPanel(find.text('Morning')), findsOneWidget);
      expect(inPanel(find.text('Playlist unavailable')), findsOneWidget);
      // Its saved place still shows, as on its card.
      expect(inPanel(find.text('2 of 3 · 10m left')), findsOneWidget);
      expect(inPanel(find.byType(BoundedNetworkImage)), findsNothing);
      expect(inPanel(find.text('Where it all begins.')), findsNothing);
    });

    testWidgets('an unreadable session says so and nothing else', (
      tester,
    ) async {
      await pumpPanel(
        tester,
        ContinuePlaylistEntry(
          key: (server: 's', user: 'u', playlist: 'p9'),
          updatedAt: DateTime(2026, 12, 4),
          summary: null,
        ),
      );
      expect(inPanel(find.text('p9')), findsOneWidget);
      expect(inPanel(find.text('Unavailable')), findsOneWidget);
      expect(inPanel(find.byType(LinearProgressIndicator)), findsNothing);
      expect(inPanel(find.byType(BoundedNetworkImage)), findsNothing);
    });

    testWidgets('a session on another server gets no backdrop', (
      tester,
    ) async {
      final entry = await morning(tester);
      await pumpPanel(
        tester,
        ContinuePlaylistEntry(
          key: (server: 'other', user: 'u', playlist: 'p1'),
          updatedAt: entry.updatedAt,
          summary: entry.summary,
          current: entry.current,
        ),
      );
      expect(inPanel(find.text('Morning')), findsOneWidget);
      expect(inPanel(find.byType(BoundedNetworkImage)), findsNothing);
    });

    ContinuePlaylistEntry withDurations(
      ContinuePlaylistEntry entry,
      PlaylistSessionDurations? durations,
    ) {
      final summary = entry.summary!;
      return ContinuePlaylistEntry(
        key: entry.key,
        updatedAt: entry.updatedAt,
        summary: PlaylistSessionSummary(
          playlistName: summary.playlistName,
          currentItemId: summary.currentItemId,
          position: summary.position,
          total: summary.total,
          positionMs: summary.positionMs,
          shuffled: summary.shuffled,
          repeat: summary.repeat,
          durations: durations,
        ),
        playlist: entry.playlist,
        current: entry.current,
      );
    }

    testWidgets('shows the session and queue time it saved', (tester) async {
      final entry = await morning(tester);
      await pumpPanel(
        tester,
        withDurations(entry, (
          totalMs: const Duration(hours: 41, minutes: 20).inMilliseconds,
          remainingMs: const Duration(hours: 12, minutes: 5).inMilliseconds,
          unknown: 0,
        )),
      );
      expect(inPanel(find.text('Session 1d 17h · 12h 5m left')), findsOneWidget);

      // The compact card keeps its two lines without the durations.
      await tester.pumpWidget(
        app(
          Center(
            child: ContinuePlaylistCard(
              entry: withDurations(entry, (
                totalMs: 1000000,
                remainingMs: 500000,
                unknown: 1,
              )),
              width: 180,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('2 of 3 · 10m left'), findsOneWidget);
      expect(find.textContaining('Session'), findsNothing);

      await pumpPanel(
        tester,
        withDurations(entry, (
          totalMs: const Duration(minutes: 45).inMilliseconds,
          remainingMs: const Duration(minutes: 30).inMilliseconds,
          unknown: 3,
        )),
      );
      expect(inPanel(find.text('Session 45m · 30m left')), findsOneWidget);
      // On its own line, so an ellipsis never cuts the caveat off.
      expect(inPanel(find.text('3 items without a duration')), findsOneWidget);
    });

    testWidgets('a summary saved without durations shows no time line', (
      tester,
    ) async {
      final entry = await morning(tester);
      await pumpPanel(tester, withDurations(entry, null));
      expect(inPanel(find.textContaining('Session')), findsNothing);
      expect(inPanel(find.text('2 of 3 · 10m left')), findsOneWidget);
    });

    testWidgets('Hide Media Description hides the synopsis', (tester) async {
      await prefs.set(UserPreferences.hideHomeMediaDescription, true);
      final entry = await morning(tester);
      await pumpPanel(tester, entry);
      expect(inPanel(find.text('Show · S1:E2 - Pilot')), findsOneWidget);
      expect(inPanel(find.text('Where it all begins.')), findsNothing);
    });
  });

  testWidgets('long durations read in days, hours and minutes', (
    tester,
  ) async {
    await tester.pumpWidget(app(const SizedBox()));
    final l10n = AppLocalizations.of(
      tester.element(find.byType(SizedBox)),
    );
    String f(Duration d) => formatPlaylistDuration(l10n, d);
    expect(f(Duration.zero), '0m');
    expect(f(const Duration(seconds: 1)), '1m', reason: 'rounded up');
    expect(f(const Duration(minutes: 45)), '45m');
    expect(f(const Duration(hours: 4)), '4h');
    expect(f(const Duration(hours: 12, minutes: 5)), '12h 5m');
    expect(f(const Duration(hours: 23, minutes: 59, seconds: 30)), '1d');
    expect(f(const Duration(days: 3)), '3d');
    expect(f(const Duration(days: 2, hours: 5, minutes: 50)), '2d 6h');
    expect(f(const Duration(days: 1, minutes: 29)), '1d', reason: 'nearest');
    expect(f(const Duration(days: 1, minutes: 59)), '1d 1h');
    expect(f(const Duration(hours: 47, minutes: 45)), '2d');
    expect(f(const Duration(minutes: -5)), '0m');
  });

  testWidgets('the library section hides while there is nothing to continue', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await store.removeKey((server: 's', user: 'u', playlist: 'p1'));
      await store.removeKey((server: 's', user: 'u', playlist: 'p2'));
    });
    final node = FocusNode();
    addTearDown(node.dispose);
    await tester.pumpWidget(
      app(ContinuePlaylistsSection(focusNode: node, onUp: () {}, onDown: () {})),
    );
    await settle(tester);
    expect(find.text('Continue Playlists'), findsNothing);
    expect(tester.getSize(find.byType(ContinuePlaylistsSection)).height, 0);

    await tester.runAsync(() => save(_session('p1', 'Morning')));
    await settle(tester);
    expect(find.text('Continue Playlists'), findsOneWidget);
    expect(find.text('Morning'), findsOneWidget);
  });

  group('library section', () {
    late FocusNode node;
    var ups = 0;
    var downs = 0;

    Future<void> show(WidgetTester tester) async {
      node = FocusNode();
      addTearDown(node.dispose);
      ups = 0;
      downs = 0;
      await tester.pumpWidget(
        app(
          Column(
            children: [
              ContinuePlaylistsSection(
                focusNode: node,
                onUp: () => ups++,
                onDown: () => downs++,
              ),
            ],
          ),
        ),
      );
      await settle(tester);
    }

    testWidgets('choosing a card resumes it directly', (tester) async {
      await show(tester);
      expect(find.text('Continue Playlists'), findsOneWidget);
      await tester.tap(find.text('Morning'));
      await settle(tester);
      expect(find.byType(Dialog), findsNothing);
      expect(launched.single.saved.playlistId, 'p1');
      expect(launched.single.position, const Duration(milliseconds: 5000));
    });

    testWidgets('Select resumes the focused card; arrows leave the row', (
      tester,
    ) async {
      await show(tester);
      node.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle(tester);
      expect(launched.single.saved.playlistId, 'p2', reason: 'most recent');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      expect((ups, downs), (1, 1));
    });

    testWidgets('its options are Resume, Restart, Open Playlist and Dismiss', (
      tester,
    ) async {
      await show(tester);
      await tester.longPress(find.text('Morning'));
      await tester.pumpAndSettle();
      for (final label in ['Resume', 'Restart', 'Open Playlist', 'Dismiss']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      await tester.tap(find.text('Restart'));
      await settle(tester);
      expect(launched.single.position, Duration.zero);
    });

    testWidgets('the context menu key opens the options too', (tester) async {
      await show(tester);
      node.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      expect(find.text('Open Playlist'), findsOneWidget);
    });

    testWidgets('Dismiss removes only the saved checkpoint', (tester) async {
      await show(tester);
      await tester.longPress(find.text('Morning'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dismiss'));
      await settle(tester);
      expect(launched, isEmpty);
      final left = await tester.runAsync(() => store.keysFor('s', 'u'));
      expect(left?.map((k) => k.playlist), ['p2']);
      expect(find.text('Morning'), findsNothing);
      expect(client.itemsApi.playlistChecks, 0, reason: 'no server writes');
    });

    Future<UserPreferences> withSettings({required bool admin}) async {
      SharedPreferences.setMockInitialValues({});
      final preferenceStore = PreferenceStore();
      await preferenceStore.init();
      final prefs = UserPreferences(preferenceStore);
      final users = UserRepository()
        ..setCurrentUser(
          PrivateUser(
            id: 'u',
            name: 'Test',
            serverId: 's',
            accessToken: 'token',
            lastUsed: DateTime(2026),
            isAdministrator: admin,
          ),
        );
      GetIt.instance
        ..registerSingleton<UserPreferences>(prefs)
        ..registerSingleton<UserRepository>(users);
      return prefs;
    }

    testWidgets('anyone can pick the artwork shape; it only redraws the card', (
      tester,
    ) async {
      await tester.runAsync(() => withSettings(admin: false));
      await show(tester);
      ContinuePlaylistCard card(String name) => tester.widget(
        find.ancestor(
          of: find.text(name),
          matching: find.byType(ContinuePlaylistCard),
        ),
      );
      expect(card('Morning').aspectRatio, 1);
      await tester.longPress(find.text('Morning'));
      await tester.pumpAndSettle();
      expect(find.text('Change Artwork'), findsNothing, reason: 'admins only');
      await tester.tap(find.text('Artwork Format'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Portrait'));
      await settle(tester);
      expect(card('Morning').aspectRatio, 2 / 3);
      expect(card('Morning').width, closeTo(150 * 2 / 3, 0.01));
      expect(card('Evening').aspectRatio, 1, reason: 'only that playlist');
      expect(launched, isEmpty);
      expect(client.itemsApi.playlistChecks, 0, reason: 'no server writes');
    });

    testWidgets('an administrator also gets Change Artwork', (tester) async {
      await tester.runAsync(() => withSettings(admin: true));
      await show(tester);
      await tester.longPress(find.text('Morning'));
      await tester.pumpAndSettle();
      expect(find.text('Artwork Format'), findsOneWidget);
      expect(find.text('Change Artwork'), findsOneWidget);
    });

    testWidgets('a deleted playlist stays, without Open Playlist', (
      tester,
    ) async {
      client.itemsApi.gone.add('p1');
      await show(tester);
      expect(find.text('Playlist unavailable'), findsOneWidget);
      await tester.longPress(find.text('Morning'));
      await tester.pumpAndSettle();
      expect(find.text('Open Playlist'), findsNothing);
      expect(find.text('Artwork Format'), findsNothing);
      expect(find.text('Resume'), findsOneWidget);
    });
  });

  // The playlists screen puts the section ahead of the grid in the grid's own
  // scroll view. These tests build that arrangement from the real section, so
  // they cover its layout and state, not the screen's view model.
  group('as the first sliver of the grid', () {
    const rows = 60;
    const perLine = 4;
    const cell = 100.0;
    const gap = 10.0;
    const topPad = 20.0;
    var built = 0;

    Future<ScrollController> show(WidgetTester tester) async {
      final node = FocusNode();
      addTearDown(node.dispose);
      final controller = ScrollController();
      addTearDown(controller.dispose);
      built = 0;
      await tester.pumpWidget(
        app(
          CustomScrollView(
            controller: controller,
            slivers: [
              SliverToBoxAdapter(
                child: ContinuePlaylistsSection(
                  focusNode: node,
                  onUp: () {},
                  onDown: () {},
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, topPad, 16, 16),
                sliver: SliverGrid(
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: perLine,
                    mainAxisSpacing: gap,
                    crossAxisSpacing: gap,
                    childAspectRatio: 1,
                  ),
                  delegate: SliverChildBuilderDelegate((context, index) {
                    built++;
                    return SizedBox(
                      height: cell,
                      child: Text('cell $index'),
                    );
                  }, childCount: rows * perLine),
                ),
              ),
            ],
          ),
        ),
      );
      await settle(tester);
      return controller;
    }

    double sectionHeight(WidgetTester tester) =>
        tester.getSize(find.byType(ContinuePlaylistsSection, skipOffstage: false)).height;

    testWidgets('scrolls away with the grid and is the same section on return', (
      tester,
    ) async {
      final controller = await show(tester);
      final before = tester.state<ContinuePlaylistsSectionState>(
        find.byType(ContinuePlaylistsSection),
      );
      expect(find.text('Continue Playlists'), findsOneWidget);
      expect(tester.getTopLeft(find.text('cell 0')).dy, greaterThan(sectionHeight(tester)));

      controller.jumpTo(3000);
      await tester.pump();
      expect(find.text('Continue Playlists'), findsNothing, reason: 'off screen');
      controller.jumpTo(0);
      await tester.pump();

      expect(find.text('Continue Playlists'), findsOneWidget);
      expect(
        tester.state<ContinuePlaylistsSectionState>(
          find.byType(ContinuePlaylistsSection),
        ),
        same(before),
        reason: 'not rebuilt from nothing, so no second read of the sessions',
      );
      expect(client.itemsApi.batches, hasLength(1));
    });

    testWidgets('the grid below it still builds lazily', (tester) async {
      await show(tester);
      expect(built, lessThan(rows * perLine ~/ 4), reason: 'of ${rows * perLine}');
    });

    testWidgets('a line starts where gridLineStart says, section included', (
      tester,
    ) async {
      final controller = await show(tester);
      final section = sectionHeight(tester);
      expect(section, greaterThan(0));
      const geometry = (
        perLine: perLine,
        lineExtent: cell,
        lineSpacing: gap,
        leadingPad: topPad,
      );
      // The grid's cells here are square on a 4-column grid; read the real
      // line pitch off two cells instead of trusting the constants.
      final first = tester.getTopLeft(find.text('cell 0')).dy;
      final second = tester.getTopLeft(find.text('cell $perLine')).dy;
      final pitch = second - first;
      final geometryOfView = (
        perLine: perLine,
        lineExtent: pitch - gap,
        lineSpacing: gap,
        leadingPad: topPad,
      );
      expect(
        first + controller.offset,
        gridLineStart(geometryOfView, 0, leadingExtent: section),
      );
      expect(
        gridLineStart(geometry, 5 * perLine, leadingExtent: 0) + section,
        gridLineStart(geometry, 5 * perLine, leadingExtent: section),
      );
      expect(
        gridLineStart(geometry, 7),
        gridLineStart(geometry, 7, leadingExtent: 0),
        reason: 'no section means no offset',
      );
    });

    testWidgets('with nothing to continue the grid starts at its own padding', (
      tester,
    ) async {
      await tester.runAsync(() async {
        await store.removeKey((server: 's', user: 'u', playlist: 'p1'));
        await store.removeKey((server: 's', user: 'u', playlist: 'p2'));
      });
      await show(tester);
      expect(sectionHeight(tester), 0);
      expect(find.text('Continue Playlists'), findsNothing);
      expect(tester.getTopLeft(find.text('cell 0')).dy, topPad);
    });

    testWidgets('one session is enough for the section to take its place', (
      tester,
    ) async {
      await tester.runAsync(
        () => store.removeKey((server: 's', user: 'u', playlist: 'p2')),
      );
      await show(tester);
      expect(find.text('Morning'), findsOneWidget);
      expect(find.text('Evening'), findsNothing);
      expect(sectionHeight(tester), greaterThan(0));
    });

    testWidgets('a section that appears later pushes the grid down', (
      tester,
    ) async {
      await tester.runAsync(() async {
        await store.removeKey((server: 's', user: 'u', playlist: 'p1'));
        await store.removeKey((server: 's', user: 'u', playlist: 'p2'));
      });
      await show(tester);
      final empty = tester.getTopLeft(find.text('cell 0')).dy;
      await tester.runAsync(() => save(_session('p1', 'Morning')));
      await settle(tester);
      expect(
        tester.getTopLeft(find.text('cell 0')).dy,
        empty + sectionHeight(tester),
      );
    });
  });
}
