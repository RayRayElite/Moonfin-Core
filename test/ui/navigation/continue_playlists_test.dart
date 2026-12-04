import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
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
import 'package:moonfin/ui/navigation/saved_playlist_playback.dart';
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
    },
    'b': {'Id': 'b', 'Name': 'Film', 'Type': 'Movie'},
  };
  final gone = <String>{};
  final batches = <List<String>>[];
  var playlistChecks = 0;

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

    testWidgets('a deleted playlist stays, without Open Playlist', (
      tester,
    ) async {
      client.itemsApi.gone.add('p1');
      await show(tester);
      expect(find.text('Playlist unavailable'), findsOneWidget);
      await tester.longPress(find.text('Morning'));
      await tester.pumpAndSettle();
      expect(find.text('Open Playlist'), findsNothing);
      expect(find.text('Resume'), findsOneWidget);
    });
  });
}
