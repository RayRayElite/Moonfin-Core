import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/models/home_row.dart';
import 'package:moonfin/data/offline/offline_catalog.dart';
import 'package:moonfin/data/repositories/multi_server_repository.dart';
import 'package:moonfin/data/services/home_row_cache_store.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/data/services/row_data_source.dart';
import 'package:moonfin/data/viewmodels/media_bar_view_model.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_playback.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:moonfin/preference/home_section_config.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/seerr_preferences.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/home/home_view_model.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Client extends Mock implements MediaServerClient {}

class _DataSource extends Mock implements RowDataSource {}

class _MediaBar extends Mock implements MediaBarViewModel {}

class _MultiServer extends Mock implements MultiServerRepository {}

class _PluginSync extends Mock implements PluginSyncService {}

class _SeerrPrefs extends Mock implements SeerrPreferences {}

class _Cache extends Fake implements HomeRowCacheStore {
  final written = <List<HomeRow>>[];

  @override
  Future<List<HomeRow>?> read(String cacheKey) async => null;

  @override
  Future<void> write(String cacheKey, List<HomeRow> rows) async =>
      written.add(rows);
}

/// Describes nothing, as a server that answers with no items would.
class _Items extends Fake implements ItemsApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #getItems
      ? Future.value(<String, dynamic>{'Items': const []})
      : super.noSuchMethod(invocation);

  @override
  Future<Map<String, dynamic>> getPlaylistItems(
    String playlistId, {
    int? startIndex,
    int? limit,
    String? fields,
  }) async => {'Items': const []};
}

class _ServerClient extends Fake implements MediaServerClient {
  @override
  final ItemsApi itemsApi = _Items();
  @override
  String? get userId => 'u';
}

class _Factory extends Fake implements MediaServerClientFactory {
  final client = _ServerClient();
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

PlaylistSession _session(String playlist) => PlaylistSession(
  serverId: 's',
  userId: 'u',
  playlistId: playlist,
  playlistName: playlist.toUpperCase(),
  itemIds: ['a', 'b'],
  activeOrder: [0, 1],
  originalOrder: [0, 1],
  currentOccurrence: 1,
  positionMs: 1000,
  shuffled: false,
  repeat: 'none',
);

HomeRow populated(String id, HomeRowType type) => HomeRow(
  id: id,
  title: id,
  rowType: type,
  items: [AggregatedItem(id: '$id-item', serverId: 'server', rawData: {})],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late UserPreferences prefs;
  late _DataSource source;
  late PlaylistSessionStore store;
  late _Cache cache;
  late _Client client;
  var now = DateTime(2026, 12, 4, 9);

  Future<void> save(String playlist) async {
    now = now.add(const Duration(minutes: 1));
    await store.replace(_session(playlist), isCurrent: () => true);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final preferenceStore = PreferenceStore();
    await preferenceStore.init();
    prefs = UserPreferences(preferenceStore);
    await prefs.setHomeSectionsConfig([
      for (final cfg in HomeSectionConfig.defaults())
        cfg.copyWith(
          enabled: const {
            HomeSectionType.resume,
            HomeSectionType.continuePlaylists,
            HomeSectionType.nextUp,
          }.contains(cfg.type),
        ),
    ]);
    await prefs.set(UserPreferences.mergeContinueWatchingNextUp, false);
    await prefs.set(UserPreferences.enableMultiServerLibraries, false);
    await prefs.set(
      UserPreferences.lastExternalRowsRefreshTime,
      DateTime.now().millisecondsSinceEpoch,
    );

    final pluginSync = _PluginSync();
    when(() => pluginSync.seerrAvailable).thenReturn(false);
    when(() => pluginSync.pluginAvailable).thenReturn(false);
    client = _Client();
    when(() => client.userId).thenReturn('u');
    when(() => client.baseUrl).thenReturn('http://server');
    now = DateTime(2026, 12, 4, 9);
    store = PlaylistSessionStore(NativeDatabase.memory(), clock: () => now);
    GetIt.instance
      ..registerSingleton<PluginSyncService>(pluginSync)
      ..registerSingleton<SeerrPreferences>(_SeerrPrefs())
      ..registerSingleton<MediaServerClient>(client)
      ..registerSingleton<PlaylistSessionPlayback>(
        PlaylistSessionPlayback(
          _Manager(),
          _Factory(),
          PlaylistSessionCheckpoint(store),
          _Catalog(),
          _Offline(),
        ),
      );

    source = _DataSource();
    when(() => source.loadResume('http://server')).thenAnswer(
      (_) async => populated('resume', HomeRowType.resume),
    );
    when(() => source.loadNextUp('http://server')).thenAnswer(
      (_) async => populated('nextUp', HomeRowType.nextUp),
    );
  });

  tearDown(() async {
    await GetIt.instance.reset();
    await store.close();
  });

  HomeViewModel model() {
    final mediaBar = _MediaBar();
    when(
      () => mediaBar.load(force: any(named: 'force')),
    ).thenAnswer((_) async {});
    cache = _Cache();
    final vm = HomeViewModel(
      dataSource: source,
      prefs: prefs,
      client: client,
      mediaBarViewModel: mediaBar,
      multiServerRepo: _MultiServer(),
      cacheStore: cache,
    );
    addTearDown(vm.dispose);
    return vm;
  }

  List<String> ids(HomeViewModel vm) => vm.rows.map((row) => row.id).toList();

  test('sits below Continue Watching, most recently played first', () async {
    await save('p1');
    await save('p2');
    final vm = model();
    await vm.load();
    expect(ids(vm), ['resume', 'continuePlaylists', 'nextUp']);
    expect(vm.continuePlaylistEntries.map((e) => e.key.playlist), [
      'p2',
      'p1',
    ]);
    final row = vm.rows[1];
    expect(row.items, hasLength(2));
    expect(row.rowType, HomeRowType.continuePlaylists);
  });

  test('stays hidden while empty and appears in place once a session '
      'is saved', () async {
    final vm = model();
    await vm.load();
    expect(ids(vm), ['resume', 'nextUp']);

    await save('p1');
    await pumpEventQueue();
    expect(ids(vm), ['resume', 'continuePlaylists', 'nextUp']);

    await store.removeKey((server: 's', user: 'u', playlist: 'p1'));
    await pumpEventQueue();
    expect(ids(vm), ['resume', 'nextUp']);
  });

  test('is never written to the row cache', () async {
    await save('p1');
    final vm = model();
    await vm.load();
    await pumpEventQueue();
    expect(cache.written, isNotEmpty);
    for (final rows in cache.written) {
      expect(
        rows.where((r) => r.rowType == HomeRowType.continuePlaylists),
        isEmpty,
      );
    }
  });

  test('turned off, it does not load at all', () async {
    await save('p1');
    await prefs.setHomeSectionsConfig([
      for (final cfg in prefs.homeSectionsConfig)
        cfg.type == HomeSectionType.continuePlaylists
            ? cfg.copyWith(enabled: false)
            : cfg,
    ]);
    final vm = model();
    await vm.load();
    expect(ids(vm), ['resume', 'nextUp']);
    expect(vm.continuePlaylistEntries, isEmpty);
  });
}
