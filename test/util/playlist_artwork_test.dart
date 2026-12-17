import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:mocktail/mocktail.dart';
import 'package:server_core/server_core.dart' hide ImageType;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/models/home_row.dart';
import 'package:moonfin/data/repositories/item_mutation_repository.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/home/home_row_card_image.dart';
import 'package:moonfin/ui/widgets/focus/context_action.dart';
import 'package:moonfin/ui/widgets/playlist_artwork_format_dialog.dart';
import 'package:moonfin/util/playlist_artwork.dart';

class _MockClient extends Mock implements MediaServerClient {}

class _MockMutations extends Mock implements ItemMutationRepository {}

AggregatedItem _item(String id, {String type = 'Playlist', String server = 's1'}) =>
    AggregatedItem(
      id: id,
      serverId: server,
      rawData: {'Id': id, 'Type': type, 'Name': 'Item $id'},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late UserPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    prefs = UserPreferences(store);
    // The signed-in user differs per server, as it does across accounts.
    debugPlaylistArtworkTarget = (playlist) => playlist.type == 'Playlist'
        ? (
            server: playlist.serverId,
            user: playlist.serverId == 's1' ? 'u1' : 'u2',
            playlist: playlist.id,
          )
        : null;
  });

  tearDown(() async {
    debugPlaylistArtworkTarget = null;
    await GetIt.instance.reset();
  });

  group('shape', () {
    test('playlists are square until someone chooses otherwise', () {
      expect(playlistArtworkAspectOf(prefs, _item('p')), 1);
      expect(playlistArtworkAspectOf(prefs, _item('m', type: 'Movie')), isNull);
    });

    test('the library-wide default reaches every playlist', () async {
      await prefs.set(
        UserPreferences.playlistArtworkFormat,
        PlaylistArtworkFormat.portrait,
      );
      expect(playlistArtworkAspectOf(prefs, _item('p')), 2 / 3);
      expect(playlistArtworkAspectOf(prefs, _item('q', server: 's2')), 2 / 3);
    });

    test('one playlist keeps its own shape and can go back to the default',
        () async {
      final target = playlistArtworkTargetOf(_item('p'))!;
      final before = playlistArtworkRevision.value;
      await setPlaylistArtworkChoice(
        prefs,
        target,
        PlaylistArtworkChoice.portrait,
      );
      expect(playlistArtworkRevision.value, before + 1);
      expect(playlistArtworkAspectOf(prefs, _item('p')), 2 / 3);
      expect(playlistArtworkAspectOf(prefs, _item('other')), 1);

      await prefs.set(
        UserPreferences.playlistArtworkFormat,
        PlaylistArtworkFormat.portrait,
      );
      await setPlaylistArtworkChoice(prefs, target, PlaylistArtworkChoice.square);
      expect(playlistArtworkAspectOf(prefs, _item('p')), 1);

      await setPlaylistArtworkChoice(prefs, target, PlaylistArtworkChoice.inherit);
      expect(playlistArtworkChoiceFor(prefs, target), PlaylistArtworkChoice.inherit);
      expect(playlistArtworkAspectOf(prefs, _item('p')), 2 / 3);
    });

    test('a choice stays with its server, account and playlist', () async {
      await setPlaylistArtworkChoice(
        prefs,
        playlistArtworkTargetOf(_item('p'))!,
        PlaylistArtworkChoice.portrait,
      );
      // The same playlist id on another server, or for another account.
      expect(playlistArtworkAspectOf(prefs, _item('p', server: 's2')), 1);
      expect(
        playlistArtworkChoiceFor(prefs, (server: 's1', user: 'u9', playlist: 'p')),
        PlaylistArtworkChoice.inherit,
      );
    });

    test('a playlist whose server is not signed in follows the default', () {
      debugPlaylistArtworkTarget = (_) => null;
      expect(playlistArtworkAspectOf(prefs, _item('p')), 1);
    });

    test('the library-wide default is kept per account', () async {
      // Stored under the active account's scope once one is signed in.
      expect(
        UserPreferences.playlistArtworkFormat.key,
        'pref_playlist_artwork_format',
      );
      await prefs.set(
        UserPreferences.playlistArtworkFormat,
        PlaylistArtworkFormat.portrait,
      );
      expect(
        prefs.get(UserPreferences.playlistArtworkFormat),
        PlaylistArtworkFormat.portrait,
      );
    });
  });

  group('Home cards', () {
    const playlists = HomeRow(
      id: 'playlists',
      title: '',
      rowType: HomeRowType.playlists,
    );
    const audio = HomeRow(
      id: 'audioPlaylists',
      title: '',
      rowType: HomeRowType.audioPlaylists,
      isAudio: true,
    );

    test('a playlist card takes its shape in Classic and Modern rows',
        () async {
      await setPlaylistArtworkChoice(
        prefs,
        playlistArtworkTargetOf(_item('tall'))!,
        PlaylistArtworkChoice.portrait,
      );
      for (final row in [playlists, audio]) {
        for (final type in [ImageType.poster, ImageType.thumb]) {
          expect(
            aspectRatioForRowItem(_item('tall'), row, type, prefs: prefs),
            2 / 3,
          );
          expect(
            aspectRatioForRowItem(_item('flat'), row, type, prefs: prefs),
            1,
          );
        }
        expect(modernRowCardAspect(row, _item('tall'), prefs), 2 / 3);
        expect(modernRowCardAspect(row, _item('flat'), prefs), 1);
      }
      // A playlist in any other Modern row keeps that row's shape.
      const favorites = HomeRow(
        id: 'favorites',
        title: '',
        rowType: HomeRowType.favorites,
      );
      expect(modernRowCardAspect(favorites, _item('flat'), prefs), 2 / 3);
      // Anything else keeps its row's shape.
      expect(modernRowCardAspect(playlists, _item('m', type: 'Movie'), prefs), 2 / 3);
      expect(modernRowCardAspect(audio, _item('a', type: 'Audio'), prefs), 1);
      // Without settings the old square stays.
      expect(
        aspectRatioForRowItem(_item('tall'), playlists, ImageType.poster),
        1,
      );
    });
  });

  group('menus', () {
    late UserRepository users;

    setUp(() {
      final client = _MockClient();
      when(() => client.serverType).thenReturn(ServerType.jellyfin);
      when(() => client.baseUrl).thenReturn('http://one');
      users = UserRepository();
      GetIt.instance.registerSingleton<MediaServerClient>(client);
      GetIt.instance.registerSingleton<UserRepository>(users);
      GetIt.instance.registerSingleton<UserPreferences>(prefs);
      GetIt.instance.registerSingleton<ItemMutationRepository>(_MockMutations());
    });

    void signIn({required bool admin}) => users.setCurrentUser(
      PrivateUser(
        id: 'u1',
        name: 'Test',
        serverId: 's1',
        accessToken: 'token',
        lastUsed: DateTime(2026),
        isAdministrator: admin,
      ),
    );

    Future<List<String>> labels(WidgetTester tester, AggregatedItem item) async {
      late List<ItemContextAction> actions;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              actions = contextActionsFor(context, item);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      return [for (final action in actions) action.label];
    }

    testWidgets('anyone can pick a playlist shape; only admins change art',
        (tester) async {
      signIn(admin: false);
      expect(await labels(tester, _item('p')), contains('Artwork Format'));
      expect(await labels(tester, _item('p')), isNot(contains('Change Artwork')));

      signIn(admin: true);
      expect(await labels(tester, _item('p')), contains('Artwork Format'));
      expect(await labels(tester, _item('p')), contains('Change Artwork'));
      // Change Artwork works on the active server only.
      expect(
        await labels(tester, _item('p', server: 's2')),
        isNot(contains('Change Artwork')),
      );

      expect(
        await labels(tester, _item('m', type: 'Movie')),
        isNot(contains('Artwork Format')),
      );
    });

    testWidgets('the shape dialog saves the choice for that playlist only',
        (tester) async {
      final target = playlistArtworkTargetOf(_item('p'))!;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showPlaylistArtworkFormatDialog(
                context,
                target: target,
                title: 'Mix',
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('Library Default (Square)'), findsOneWidget);
      await tester.tap(find.text('Portrait'));
      await tester.pumpAndSettle();
      expect(playlistArtworkChoiceFor(prefs, target), PlaylistArtworkChoice.portrait);
      expect(playlistArtworkAspectOf(prefs, _item('q')), 1);

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Library Default (Square)'));
      await tester.pumpAndSettle();
      expect(playlistArtworkChoiceFor(prefs, target), PlaylistArtworkChoice.inherit);
    });
  });

  test('Plex says it cannot remove artwork; Jellyfin and Emby can', () {
    expect(ServerType.plex.features.supportsArtworkRemoval, isFalse);
    expect(ServerType.jellyfin.features.supportsArtworkRemoval, isTrue);
    expect(ServerType.emby.features.supportsArtworkRemoval, isTrue);
  });
}
