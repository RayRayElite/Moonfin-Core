import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:mocktail/mocktail.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/repositories/mdblist_repository.dart';
import 'package:moonfin/data/repositories/offline_repository.dart';
import 'package:moonfin/data/repositories/tmdb_repository.dart';
import 'package:moonfin/data/services/background_service.dart';
import 'package:moonfin/data/services/blocked_content_gate.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/data/services/plugin_sync_service.dart';
import 'package:moonfin/data/services/row_data_source.dart';
import 'package:moonfin/data/services/theme_music_service.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/preference/preference_constants.dart' hide AppTheme;
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/detail/item_detail_screen.dart';
import 'package:moonfin/ui/theme/app_theme.dart';
import 'package:moonfin/ui/widgets/offline_aware_image.dart';
import 'package:moonfin/util/artwork_changes.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:moonfin/util/playlist_artwork.dart';
import 'package:moonfin_design/moonfin_design.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

import '../../widgets/bottom_nav/bottom_nav_fakes.dart';

class _Client extends Mock implements MediaServerClient {}

class _UserLibraryApi extends Mock implements UserLibraryApi {}

class _OfflineRepository extends Mock implements OfflineRepository {}

class _PlaybackManager extends Mock implements PlaybackManager {}

class _ClientFactory extends Mock implements MediaServerClientFactory {}

class _PluginSync extends Mock implements PluginSyncService {}

/// The playlist's own reads wait on the test; its entries come back empty.
class _ItemsApi extends Mock implements ItemsApi {
  final reads = <Completer<Map<String, dynamic>>>[];

  @override
  Future<Map<String, dynamic>> getItem(
    String itemId, {
    String? fields,
    String? mediaSourceId,
  }) {
    final read = Completer<Map<String, dynamic>>();
    reads.add(read);
    return read.future;
  }

  @override
  Future<Map<String, dynamic>> getPlaylistItems(
    String playlistId, {
    int? startIndex,
    int? limit,
    String? fields,
    bool? enableUserData,
    bool? enableImages,
  }) async => {'Items': const [], 'TotalRecordCount': 0};
}

/// Each artwork URL names the item and its image tag. A tag of [_files]
/// is served from that real image file instead.
class _ImageApi extends Fake implements ImageApi {
  @override
  String getPrimaryImageUrl(
    String itemId, {
    int? maxWidth,
    int? maxHeight,
    String? tag,
  }) => _files[tag] ?? 'http://test-server/$itemId/$tag';

  @override
  dynamic noSuchMethod(Invocation invocation) => 'http://test-server/image';
}

class _BackgroundService extends Fake implements BackgroundService {
  @override
  Stream<String?> get backgroundStream => const Stream.empty();

  @override
  List<String> backdropUrlsFor(AggregatedItem item) => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _ThemeMusic extends Fake implements ThemeMusicService {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;

  @override
  Future<void> playForItem(AggregatedItem item) async {}
}

/// Real image files by tag, written once for the bounds tests.
final _files = <String, String>{};

Future<String> _writeImage(Directory dir, String name, int w, int h) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawRect(
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..color = const Color(0xFF3366CC),
  );
  final image = await recorder.endRecording().toImage(w, h);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  final file = File('${dir.path}/$name.png');
  await file.writeAsBytes(png!.buffer.asUint8List());
  return file.path;
}

Map<String, dynamic> _playlist(String tag) => {
  'Id': 'pl-1',
  'Name': 'One Chicago',
  'Type': 'Playlist',
  'ChildCount': 0,
  'ImageTags': {'Primary': tag},
};

void main() {
  late _ItemsApi itemsApi;
  late UserPreferences prefs;
  const target = (server: 'srv1', user: 'u1', playlist: 'pl-1');

  setUp(() async {
    prefs = (await setUpBottomNav()).prefs;
    debugPlaylistArtworkTarget = (item) =>
        item.type == 'Playlist' && item.id == 'pl-1' ? target : null;
    final client = _Client();
    itemsApi = _ItemsApi();
    final userLibrary = _UserLibraryApi();
    when(() => userLibrary.supportsNumericUserRatings).thenReturn(false);
    when(() => client.itemsApi).thenReturn(itemsApi);
    when(() => client.userLibraryApi).thenReturn(userLibrary);
    when(() => client.imageApi).thenReturn(_ImageApi());
    when(() => client.baseUrl).thenReturn('http://test-server');
    when(() => client.serverType).thenReturn(ServerType.jellyfin);
    final offline = _OfflineRepository();
    when(() => offline.getItem(any())).thenAnswer((_) async => null);
    final playback = _PlaybackManager();
    when(() => playback.state).thenReturn(PlayerState());
    when(() => playback.queueService).thenReturn(QueueService());
    final factory = _ClientFactory();
    when(() => factory.clientForServerOrActive(any())).thenReturn(client);
    final plugin = _PluginSync();
    when(() => plugin.seerrAvailable).thenReturn(false);
    when(() => plugin.pluginAvailable).thenReturn(false);
    when(() => plugin.calendarAvailable).thenReturn(false);
    final tmdb = TmdbRepository(client);
    GetIt.instance
      ..unregister<PlaybackManager>()
      ..registerSingleton<PlaybackManager>(playback)
      ..unregister<MediaServerClientFactory>()
      ..registerSingleton<MediaServerClientFactory>(factory)
      ..unregister<PluginSyncService>()
      ..registerSingleton<PluginSyncService>(plugin)
      ..registerSingleton<MediaServerClient>(client)
      ..registerSingleton<TmdbRepository>(tmdb)
      ..registerSingleton<MdbListRepository>(MdbListRepository(client, tmdb))
      ..registerSingleton<RowDataSource>(RowDataSource(client))
      ..registerSingleton<OfflineRepository>(offline)
      ..registerSingleton<BackgroundService>(_BackgroundService())
      ..registerSingleton<ThemeMusicService>(_ThemeMusic())
      ..registerSingleton<BlockedContentGate>(
        BlockedContentGate(client, prefs),
      );
  });

  tearDown(() async {
    debugPlaylistArtworkTarget = null;
    await tearDownBottomNav();
  });

  Future<void> pumpPlaylist(
    WidgetTester tester, {
    InterfaceLayout layout = InterfaceLayout.tv,
    DetailScreenStyle style = DetailScreenStyle.classic,
    String tag = 'old',
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1920, 1080);
    addTearDown(tester.view.reset);
    PlatformDetection.setInterfaceLayout(layout);
    addTearDown(
      () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
    );
    await prefs.set(UserPreferences.detailScreenStyle, style);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.buildTheme(ThemeRegistry.active),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const ItemDetailScreen(itemId: 'pl-1', serverId: 'srv1'),
      ),
    );
    itemsApi.reads.removeAt(0).complete(_playlist(tag));
    await tester.pump();
    await tester.pump();
  }

  Finder artwork() => find.byWidgetPredicate(
    (widget) =>
        widget is OfflineAwareImage &&
        (widget.imageUrl.startsWith('http://test-server/pl-1/') ||
            _files.values.contains(widget.imageUrl)),
  );

  /// The frame the header draws the playlist's artwork in.
  Size frame(WidgetTester tester) => tester.getSize(
    find.ancestor(of: artwork(), matching: find.byType(ColoredBox)).first,
  );

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  }

  testWidgets('the header frame is a real square, then a real 2:3 portrait '
      'as soon as the playlist is switched, and the artwork shows whole', (
    tester,
  ) async {
    await pumpPlaylist(tester);
    expect(artwork(), findsOneWidget);
    final square = frame(tester);
    expect(square.width / square.height, closeTo(1, 0.001));
    final box = tester.widget<ColoredBox>(
      find.ancestor(of: artwork(), matching: find.byType(ColoredBox)).first,
    );
    // The frame is drawn, so a square image in a portrait frame still shows
    // the frame's shape.
    expect(box.color.a, greaterThan(0));
    expect(tester.widget<OfflineAwareImage>(artwork()).fit, BoxFit.contain);

    await setPlaylistArtworkChoice(
      prefs,
      target,
      PlaylistArtworkChoice.portrait,
    );
    await tester.pump();
    final portrait = frame(tester);
    expect(portrait.width / portrait.height, closeTo(2 / 3, 0.001));
    expect(portrait.height, closeTo(square.height, 0.001));

    // Back to the library default, which is now portrait for everyone.
    await prefs.set(
      UserPreferences.playlistArtworkFormat,
      PlaylistArtworkFormat.portrait,
    );
    await setPlaylistArtworkChoice(
      prefs,
      target,
      PlaylistArtworkChoice.inherit,
    );
    await tester.pump();
    final inherited = frame(tester);
    expect(inherited.width / inherited.height, closeTo(2 / 3, 0.001));

    await unmount(tester);
  });

  testWidgets('a changed artwork shows on the open page once the server has '
      'applied it, which Plex does a moment after answering', (tester) async {
    await pumpPlaylist(tester);
    expect(
      tester.widget<OfflineAwareImage>(artwork()).imageUrl,
      'http://test-server/pl-1/old',
    );

    noteArtworkChanged({'pl-1'});
    await tester.pump();
    // The page's own Change Artwork reloads it straight away, so the first
    // announcement asks nothing more of the server.
    expect(itemsApi.reads, isEmpty);

    // Its follow-up read brings the new image, without leaving the page.
    await tester.pump(artworkFollowUpDelay);
    expect(itemsApi.reads, hasLength(1));
    itemsApi.reads.removeAt(0).complete(_playlist('new'));
    await tester.pump();
    await tester.pump();
    expect(
      tester.widget<OfflineAwareImage>(artwork()).imageUrl,
      'http://test-server/pl-1/new',
    );

    // Another item's change costs this page nothing.
    noteArtworkChanged({'someone-else'});
    await tester.pump(artworkFollowUpDelay);
    expect(itemsApi.reads, isEmpty);

    await unmount(tester);
  });

  group('on the desktop playlist page', () {
    late Directory dir;

    setUpAll(() async {
      dir = await Directory.systemTemp.createTemp('playlist_artwork_');
      _files['portrait-art'] = await _writeImage(dir, 'portrait', 200, 300);
      _files['square-art'] = await _writeImage(dir, 'square', 300, 300);
    });

    tearDownAll(() async {
      _files.clear();
      await dir.delete(recursive: true);
    });

    /// The rounded frame the page draws the playlist's artwork in.
    Rect frameRect(WidgetTester tester) => tester.getRect(
      find.ancestor(of: artwork(), matching: find.byType(ClipRRect)).first,
    );

    /// Where the decoded artwork is actually painted, in global coordinates.
    Future<Rect> paintedRect(WidgetTester tester) async {
      final raw = find.descendant(
        of: artwork(),
        matching: find.byType(RawImage),
      );
      for (var i = 0; i < 20; i++) {
        if (raw.evaluate().isNotEmpty &&
            tester.renderObject<RenderImage>(raw).image != null) {
          break;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      final render = tester.renderObject<RenderImage>(raw);
      final image = render.image!;
      final box = tester.getRect(raw);
      final fitted = applyBoxFit(
        render.fit ?? BoxFit.scaleDown,
        Size(image.width.toDouble(), image.height.toDouble()),
        box.size,
      );
      return render.alignment
          .resolve(render.textDirection)
          .inscribe(fitted.destination, box);
    }

    void expectRect(Rect actual, Rect expected) {
      expect(actual.left, closeTo(expected.left, 0.5));
      expect(actual.top, closeTo(expected.top, 0.5));
      expect(actual.width, closeTo(expected.width, 0.5));
      expect(actual.height, closeTo(expected.height, 0.5));
    }

    // Classic draws its own header; every other style hands a playlist to
    // Modern's page, which is what the owner's desktop showed.
    for (final style in [
      DetailScreenStyle.classic,
      DetailScreenStyle.modern,
      DetailScreenStyle.spotlight,
      DetailScreenStyle.nouveau,
      DetailScreenStyle.stage,
      DetailScreenStyle.premiere,
      DetailScreenStyle.frost,
    ]) {
      testWidgets('${style.name}: a portrait poster fills a real 2:3 frame '
          'and sits whole in a real square one, switching at once', (
        tester,
      ) async {
        await pumpPlaylist(
          tester,
          layout: InterfaceLayout.desktop,
          style: style,
          tag: 'portrait-art',
        );
        expect(tester.takeException(), isNull);
        expect(artwork(), findsOneWidget);

        // The library default, square.
        final square = frameRect(tester);
        expect(square.width / square.height, closeTo(1, 0.001));
        var painted = await paintedRect(tester);
        // Whole and unstretched: full height, two thirds of the width,
        // centred, nothing outside the frame.
        expect(painted.height, closeTo(square.height, 0.5));
        expect(painted.width / painted.height, closeTo(2 / 3, 0.01));
        expect(painted.center.dx, closeTo(square.center.dx, 0.5));

        // Its own choice, portrait: the frame takes the poster's shape and
        // the poster fills it exactly.
        await setPlaylistArtworkChoice(
          prefs,
          target,
          PlaylistArtworkChoice.portrait,
        );
        await tester.pump();
        final portrait = frameRect(tester);
        expect(portrait.width / portrait.height, closeTo(2 / 3, 0.001));
        expect(portrait.height, closeTo(square.height, 0.5));
        expect(portrait.left, closeTo(square.left, 0.5));
        expectRect(await paintedRect(tester), portrait);

        // Back to the library default, now portrait for everyone.
        await setPlaylistArtworkChoice(
          prefs,
          target,
          PlaylistArtworkChoice.inherit,
        );
        await tester.pump();
        expect(frameRect(tester).width, closeTo(square.width, 0.5));
        await prefs.set(
          UserPreferences.playlistArtworkFormat,
          PlaylistArtworkFormat.portrait,
        );
        await tester.pump();
        expectRect(frameRect(tester), portrait);

        // The title sits beside the artwork, clear of it.
        final title = tester.getRect(find.text('One Chicago').first);
        expect(title.left, greaterThan(portrait.right));

        await unmount(tester);
      });

      testWidgets('${style.name}: a square poster fills a real square frame '
          'and sits whole in a portrait one', (tester) async {
        await pumpPlaylist(
          tester,
          layout: InterfaceLayout.desktop,
          style: style,
          tag: 'square-art',
        );
        final square = frameRect(tester);
        expect(square.width / square.height, closeTo(1, 0.001));
        expectRect(await paintedRect(tester), square);

        await setPlaylistArtworkChoice(
          prefs,
          target,
          PlaylistArtworkChoice.portrait,
        );
        await tester.pump();
        final portrait = frameRect(tester);
        expect(portrait.width / portrait.height, closeTo(2 / 3, 0.001));
        final painted = await paintedRect(tester);
        expect(painted.width, closeTo(portrait.width, 0.5));
        expect(painted.height, closeTo(portrait.width, 0.5));
        expect(painted.center.dy, closeTo(portrait.center.dy, 0.5));

        await unmount(tester);
      });
    }
  });
}
