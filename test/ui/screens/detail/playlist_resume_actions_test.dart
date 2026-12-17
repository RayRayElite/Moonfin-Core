import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/offline/offline_catalog.dart';
import 'package:moonfin/data/repositories/offline_repository.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/data/viewmodels/item_detail_view_model.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_playback.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:moonfin/preference/seerr_preferences.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/detail/item_detail_screen.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ViewModel extends Mock implements ItemDetailViewModel {}

class _Sync extends Mock implements PluginSyncService {}

class _SeerrPrefs extends Mock implements SeerrPreferences {}

class _Users extends Mock implements UserRepository {}

class _OfflineRepo extends Mock implements OfflineRepository {}

class _Playback extends Mock implements PlaybackManager {}

class _Queue extends Mock implements QueueService {}

class _Client extends Fake implements MediaServerClient {
  @override
  String? get userId => 'u';
  @override
  ServerType get serverType => ServerType.jellyfin;
}

class _Factory extends Fake implements MediaServerClientFactory {
  _Factory(this.client);
  final MediaServerClient client;
  @override
  MediaServerClient? getClientIfExists(String serverId) =>
      serverId == 's' ? client : null;
  @override
  String serverIdOf(MediaServerClient client) => 's';
  @override
  MediaServerClient clientForServerOrActive(String? serverId) => client;
}

class _Catalog extends Fake implements OfflineCatalog {}

class _Offline extends Fake implements OfflineStreamResolver {}

PlaylistSession _session() => PlaylistSession(
  serverId: 's',
  userId: 'u',
  playlistId: 'p1',
  playlistName: 'Morning',
  itemIds: ['a', 'b'],
  activeOrder: [0, 1],
  originalOrder: [0, 1],
  currentOccurrence: 1,
  positionMs: 5000,
  shuffled: false,
  repeat: 'none',
);

// A playlist page resumes its own saved session directly; the button is only
// there while one exists, and its options hold Restart and Dismiss.
void main() {
  late PlaylistSessionStore store;

  setUp(() async {
    await GetIt.instance.reset();
    SharedPreferences.setMockInitialValues({});
    final prefs = PreferenceStore();
    await prefs.init();
    final di = GetIt.instance;
    di.registerSingleton<UserPreferences>(UserPreferences(prefs));

    final sync = _Sync();
    when(() => sync.seerrAvailable).thenReturn(false);
    di.registerSingleton<PluginSyncService>(sync);
    final seerrPrefs = _SeerrPrefs();
    when(() => seerrPrefs.showRequestStatus).thenReturn(false);
    di.registerSingleton<SeerrPreferences>(seerrPrefs);
    final users = _Users();
    when(() => users.currentUserStream).thenAnswer((_) => const Stream.empty());
    di.registerSingleton<UserRepository>(users);
    final offline = _OfflineRepo();
    when(() => offline.getItem(any())).thenAnswer((_) async => null);
    di.registerSingleton<OfflineRepository>(offline);
    final playback = _Playback();
    when(() => playback.queueService).thenReturn(_Queue());
    di.registerSingleton<PlaybackManager>(playback);

    final client = _Client();
    final factory = _Factory(client);
    store = PlaylistSessionStore(NativeDatabase.memory());
    di.registerSingleton<MediaServerClient>(client);
    di.registerSingleton<MediaServerClientFactory>(factory);
    di.registerSingleton<PlaylistSessionPlayback>(
      PlaylistSessionPlayback(
        playback,
        factory,
        PlaylistSessionCheckpoint(store),
        _Catalog(),
        _Offline(),
      ),
    );
  });

  tearDown(() async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic);
    await GetIt.instance.reset();
    await store.close();
  });

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpAndSettle();
  }

  Future<void> pumpButtons(WidgetTester tester) async {
    PlatformDetection.setInterfaceLayout(InterfaceLayout.desktop);
    final vm = _ViewModel();
    when(() => vm.item).thenReturn(
      AggregatedItem(
        id: 'p1',
        serverId: 's',
        rawData: const {'Id': 'p1', 'Type': 'Playlist', 'Name': 'Morning'},
      ),
    );
    when(() => vm.isSeerrOnly).thenReturn(false);
    when(() => vm.supportsPersonalRating).thenReturn(false);
    when(() => vm.actionsSettled).thenReturn(true);
    when(() => vm.searchesYouTubeForTrailer).thenReturn(false);
    when(() => vm.features).thenReturn(const []);
    when(() => vm.tracks).thenReturn(const []);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: Scaffold(
          body: SingleChildScrollView(
            child: DetailActionButtons(
              viewModel: vm,
              itemId: 'p1',
              onSelectedMediaSourceChanged: (_) {},
              modernStyle: true,
              labelsUnderCircles: true,
            ),
          ),
        ),
      ),
    );
    await settle(tester);
  }

  final resume = find.byIcon(Icons.history);
  final shuffle = find.byIcon(Icons.shuffle_rounded);

  testWidgets('no Resume without a saved session', (tester) async {
    await pumpButtons(tester);
    expect(shuffle, findsOneWidget);
    expect(resume, findsNothing);
  });

  testWidgets('Resume sits between Play and Shuffle and follows the session', (
    tester,
  ) async {
    await tester.runAsync(
      () => store.replace(_session(), isCurrent: () => true),
    );
    await pumpButtons(tester);
    expect(resume, findsOneWidget);
    final play = tester.getCenter(find.byIcon(Icons.play_arrow)).dx;
    final resumeAt = tester.getCenter(resume).dx;
    expect(play, lessThan(resumeAt));
    expect(resumeAt, lessThan(tester.getCenter(shuffle).dx));

    await tester.runAsync(
      () => store.removeKey((server: 's', user: 'u', playlist: 'p1')),
    );
    await settle(tester);
    expect(resume, findsNothing);
  });

  testWidgets('Resume options hold Restart and Dismiss', (tester) async {
    await tester.runAsync(
      () => store.replace(_session(), isCurrent: () => true),
    );
    await pumpButtons(tester);
    await tester.longPress(resume);
    await tester.pumpAndSettle();
    expect(find.text('Restart'), findsOneWidget);
    await tester.tap(find.text('Dismiss'));
    await settle(tester);
    expect(resume, findsNothing);
    expect(await tester.runAsync(() => store.keysFor('s', 'u')), isEmpty);
  });
}
