import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin/data/offline/offline_catalog.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_playback.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:moonfin/ui/navigation/saved_playlist_playback.dart';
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

PlaylistSession _session(String playlist, String name) => PlaylistSession(
  serverId: 's',
  userId: 'u',
  playlistId: playlist,
  playlistName: name,
  itemIds: ['a', 'a'],
  activeOrder: [1, 0],
  originalOrder: [0, 1],
  currentOccurrence: 1,
  positionMs: 5000,
  shuffled: true,
  repeat: 'none',
);

void main() {
  late PlaylistSessionStore store;

  setUp(() async {
    final client = _Client();
    store = PlaylistSessionStore(NativeDatabase.memory());
    final di = GetIt.instance;
    di.registerSingleton<MediaServerClient>(client);
    di.registerSingleton<PlaylistSessionPlayback>(
      PlaylistSessionPlayback(
        _Manager(),
        _Factory(client),
        PlaylistSessionCheckpoint(store),
        _Catalog(),
        _Offline(),
      ),
    );
    for (final (id, name) in [('p1', 'Morning'), ('p2', 'Evening')]) {
      await store.replace(_session(id, name), isCurrent: () => true);
    }
  });
  tearDown(() async {
    await GetIt.instance.reset();
    await store.close();
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showSavedPlaylistPlayback(context),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('lists each saved playlist of this account', (tester) async {
    await open(tester);
    expect(find.text('Morning'), findsOneWidget);
    expect(find.text('Evening'), findsOneWidget);
  });

  testWidgets('Dismiss removes only that saved session', (tester) async {
    await open(tester);
    await tester.tap(find.text('Morning'));
    await tester.pumpAndSettle();
    expect(find.text('Resume'), findsOneWidget);
    expect(find.text('Restart'), findsOneWidget);
    await tester.tap(find.text('Dismiss'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
    final remaining = await tester.runAsync(() => store.keysFor('s', 'u'));
    expect(remaining?.map((key) => key.playlist), ['p2']);
  });
}
