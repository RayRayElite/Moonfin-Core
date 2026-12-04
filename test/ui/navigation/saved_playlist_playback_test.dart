import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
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
import 'package:moonfin/ui/navigation/saved_playlist_playback.dart';
import 'package:moonfin/ui/screens/detail/detail_buttons.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

class _Client extends Fake implements MediaServerClient {
  @override
  String? get userId => 'u';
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

class _Catalog extends Fake implements OfflineCatalog {}

class _Offline extends Fake implements OfflineStreamResolver {}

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

  @override
  Future<
    ({Map<String, AggregatedItem> media, bool sourceUnavailable, bool offline})
  >
  resolve(PlaylistSession saved, bool Function() wanted) async {
    resolves++;
    await gate;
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

    for (final cancel in [false, true]) {
      testWidgets(
        'a slow load shows its progress${cancel ? ', and Cancel stops it' : ''}',
        (tester) async {
          final gate = Completer<void>();
          sessions.gate = gate.future;
          await host(tester, (context) {
            ScaffoldMessenger.of(context)
                .showSnackBar(const SnackBar(content: Text('earlier note')));
            resumeSavedPlaylist(context, _p1);
          });
          await tester.tap(find.text('open'));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          // The earlier note gives way, then the progress shows.
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pump(const Duration(seconds: 1));
          expect(find.text('Morning'), findsOneWidget);
          if (cancel) {
            await tester.tap(find.text('Cancel'));
            await tester.pump(const Duration(seconds: 1));
          }
          gate.complete();
          await settle(tester);
          expect(find.text('Morning'), findsNothing);
          expect(launched, hasLength(cancel ? 0 : 1));
        },
      );
    }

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
}
