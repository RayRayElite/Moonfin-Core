import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:moonfin/data/repositories/mdblist_repository.dart';
import 'package:moonfin/data/viewmodels/library_browse_view_model.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:server_core/server_core.dart';
import 'package:server_plex/src/api/plex_items_api.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Client extends Fake implements MediaServerClient {
  _Client(this.itemsApi);
  @override
  final ItemsApi itemsApi;
  @override
  String get baseUrl => 'http://fixture.invalid';
  @override
  String? get userId => 'fixture';
  @override
  ServerType get serverType => ServerType.plex;
}

class _Mdb extends Fake implements MdbListRepository {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'Plex synthetic metadata activates existing shared playlist browser',
    () async {
      SharedPreferences.setMockInitialValues({});
      final store = PreferenceStore();
      await store.init();
      final requests = <RequestOptions>[];
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (o, h) {
              requests.add(o);
              expect(o.path, isIn(['/playlists', '/playlists/11/items']));
              h.resolve(
                Response(
                  requestOptions: o,
                  data: {
                    'MediaContainer': {
                      'totalSize': 1,
                      'Metadata': o.path == '/playlists'
                          ? [
                              {
                                'ratingKey': '11',
                                'title': 'Fixture playlist',
                                'type': 'playlist',
                                'playlistType': 'video',
                              },
                            ]
                          : [
                              {
                                'ratingKey': '21',
                                'title': 'Fixture movie',
                                'type': 'movie',
                              },
                              {
                                'ratingKey': '22',
                                'title': 'Fixture episode',
                                'type': 'episode',
                              },
                            ],
                    },
                  },
                ),
              );
            },
          ),
        );
      final vm = LibraryBrowseViewModel(
        libraryId: 'plex-playlists',
        client: _Client(PlexItemsApi(dio)),
        prefs: UserPreferences(store),
        mdbListRepository: _Mdb(),
      );
      addTearDown(vm.dispose);
      await vm.load();
      expect(vm.isPlaylistBrowse, isTrue);
      expect(vm.items.map((i) => i.type), ['Playlist']);
      expect(vm.items.single.name, 'Fixture playlist');
      expect(requests, isNotEmpty);
      expect(requests.map((r) => r.path), [
        '/playlists',
        '/playlists/11/items',
      ]);
      expect(vm.categoryForPlaylist(vm.items.single), 'Video');
    },
  );

  test('a playlist whose artwork changed takes its new image in place', () async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    final paths = <String>[];
    var thumb = '/library/metadata/11/thumb/1';
    Map<String, dynamic> playlist(String title) => {
      'ratingKey': '11',
      'title': title,
      'type': 'playlist',
      'playlistType': 'video',
      'thumb': thumb,
    };
    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (o, h) {
            paths.add(o.path);
            h.resolve(
              Response(
                requestOptions: o,
                data: {
                  'MediaContainer': {
                    'totalSize': 1,
                    'Metadata': switch (o.path) {
                      '/playlists' => [playlist('Listed')],
                      '/library/metadata/11' => [playlist('Read again')],
                      _ => const [],
                    },
                  },
                },
              ),
            );
          },
        ),
      );
    final vm = LibraryBrowseViewModel(
      libraryId: 'plex-playlists',
      client: _Client(PlexItemsApi(dio)),
      prefs: UserPreferences(store),
      mdbListRepository: _Mdb(),
    );
    addTearDown(vm.dispose);
    await vm.load();
    final before = vm.items.single;
    expect(before.primaryImageTag, '/library/metadata/11/thumb/1');

    // Nothing listed changed: no request.
    paths.clear();
    await vm.refreshArtwork({'99'});
    expect(paths, isEmpty);

    // The server still has the old image: the card is left as it was.
    await vm.refreshArtwork({'11'});
    expect(paths, ['/library/metadata/11']);
    expect(identical(vm.items.single, before), isTrue);

    thumb = '/library/metadata/11/thumb/2';
    var notified = 0;
    vm.addListener(() => notified++);
    await vm.refreshArtwork({'11'});
    expect(vm.items.single.primaryImageTag, '/library/metadata/11/thumb/2');
    // Only the image moves; the card keeps everything else it showed.
    expect(vm.items.single.name, 'Listed');
    expect(notified, 1);
  });
}
