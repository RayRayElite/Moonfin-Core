import 'dart:async';

import 'package:custom_tv_text_field/custom_tv_text_field.dart';
import 'package:flutter/gestures.dart';
import 'package:moonfin/ui/screens/playback/osd_buttons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:jellyfin_preference/jellyfin_preference.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:moonfin/auth/models/user.dart';
import 'package:moonfin/auth/repositories/user_repository.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/services/cast/cast_service.dart';
import 'package:moonfin/data/services/cast/cast_target.dart';
import 'package:moonfin/data/services/cast/native_airplay_channel.dart';
import 'package:moonfin/data/services/cast/native_cast_channel.dart';
import 'package:moonfin/data/services/cast/native_dlna_channel.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/data/services/theme_music_service.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/platform/pip_service.dart';
import 'package:moonfin/playback/playback_lifecycle_handler.dart';
import 'package:moonfin/preference/preference_constants.dart';
import 'package:moonfin/preference/user_preferences.dart';
import 'package:moonfin/ui/screens/playback/video_player_screen.dart';
import 'package:moonfin/ui/screens/playback/video_queue_panel.dart';
import 'package:moonfin/ui/screens/playback/player_media_row.dart';
import 'package:moonfin/ui/widgets/offline_aware_image.dart';
import 'package:moonfin/ui/screensaver/screensaver_controller.dart';
import 'package:moonfin/ui/widgets/marquee_text.dart';
import 'package:moonfin/ui/widgets/playback/next_up_overlay.dart';
import 'package:moonfin/ui/widgets/playback/skip_segment_overlay.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:moonfin/watch_party/silo_watch_party_manager.dart';

import '../util/media_segment_fakes.dart';

class _Images extends Fake implements ImageApi {
  @override
  String getBackdropImageUrl(String itemId, {int? index, int? maxWidth, int? maxHeight, String? tag}) =>
      'https://server/$itemId/backdrop?tag=$tag';
  @override
  String getChapterImageUrl(
    String itemId, {
    required int index,
    int? maxWidth,
    String? tag,
  }) => 'https://server/$itemId/chapter/$index?tag=$tag';
}

class _UserLibrary implements UserLibraryApi {
  final markedPlayed = <String>[];

  @override
  Future<void> markPlayed(String itemId) async => markedPlayed.add(itemId);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client extends Fake implements MediaServerClient {
  @override
  String get baseUrl => 'https://server';
  final items = FakeItemsApi();
  final userLibrary = _UserLibrary();

  @override
  ServerType get serverType => ServerType.jellyfin;

  @override
  ItemsApi get itemsApi => items;

  @override
  ImageApi get imageApi => _Images();

  @override
  UserLibraryApi get userLibraryApi => userLibrary;

  @override
  TrickplayApi? get trickplayApi => null;
}

class _Factory extends Fake implements MediaServerClientFactory {
  @override
  MediaServerClient? getClientIfExists(String id) => null;
}

class _Cast extends Fake implements CastService {
  final calls = <String>[];
  @override
  final activeKindNotifier = ValueNotifier<CastTargetKind?>(null);
  @override
  final castItemNotifier = ValueNotifier<AggregatedItem?>(null);
  @override
  final remoteStateNotifier = ValueNotifier<String?>(null);
  @override
  final remotePositionNotifier = ValueNotifier<int>(0);
  @override
  CastTargetKind? get activeKind => activeKindNotifier.value;

  @override
  Stream<CastTarget> discoverTargetsStreamed(AggregatedItem item) =>
      Stream.value(
        const CastTarget(
          id: 'tv',
          kind: CastTargetKind.googleCast,
          title: 'Living Room',
        ),
      );

  @override
  Future<void> playToTarget(
    CastTarget target, {
    required AggregatedItem item,
    List<AggregatedItem>? queueItems,
    int? startPositionTicks,
    String? mediaSourceId,
    bool pinMediaSource = false,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
  }) async {
    castItemNotifier.value = item;
    activeKindNotifier.value = target.kind;
    remotePositionNotifier.value = startPositionTicks ?? 0;
  }

  @override
  Future<void> play(CastTargetKind kind) async => calls.add('play');

  @override
  Future<void> pause(CastTargetKind kind) async => calls.add('pause');

  @override
  Future<void> seek(CastTargetKind kind, {required int positionTicks}) async =>
      calls.add('seek ${positionTicks ~/ 10000000}s');
}

class _ThemeMusic extends Fake implements ThemeMusicService {
  @override
  void setExternalAudioActive(bool active) {}
}

class _Screensaver extends Fake implements ScreensaverController {
  @override
  void setPlaybackActive(bool active) {}
}

class _Lifecycle extends Fake implements PlaybackLifecycleHandler {}

class _InParty extends SiloWatchPartyManager {
  _InParty(super.playbackManager);

  @override
  bool get controlsPlayback => true;
}

class _Users extends Fake implements UserRepository {
  @override
  User? get currentUser => null;
}

class _GatedQueueBackend extends PlayerBackend {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  bool get supportsRuntimeTrackSelection => false;
  @override
  bool get canRenderBitmapSubtitles => false;
  @override
  Future<void> setVolume(double value) async {}
  @override
  Future<void> setAudioDelay(double value) async {}
  @override
  Future<void> setSubtitleDelay(double value) async {}
  @override
  Future<void> setSubtitleRendererMode(SubtitleRendererMode mode) async {}
  @override
  Future<void> configureSubtitleStyle({int? textColor, int? backgroundColor,
    int? strokeColor, double? fontSize, int? fontWeight, double? verticalOffset,
    double? strokeScale, int? shadowColor, double? shadowOffset,
    double? shadowBlur, String? fontFamily}) async {}

  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> stop() async { entered.complete(); await release.future; }
  @override
  Duration get position => Duration.zero;
  @override
  Duration get duration => const Duration(minutes: 30);
  @override
  Duration get buffer => Duration.zero;
  @override
  bool get isPlaying => true;
  @override
  bool get isBuffering => false;
  @override
  double get playbackSpeed => 1;
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration> get durationStream => const Stream.empty();
  @override
  Stream<Duration> get bufferStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Stream<bool> get bufferingStream => const Stream.empty();
  @override
  Stream<bool> get completedStream => const Stream.empty();
  @override
  Stream<Map<String, dynamic>>? get errorStream => null;
  @override
  void dispose() {}
}

class _CompletionBackend extends _GatedQueueBackend {
  final completed = StreamController<bool>.broadcast(sync: true);
  int opens = 0;
  bool playing = false;
  Duration at = Duration.zero;
  @override
  Stream<bool> get completedStream => completed.stream;
  @override
  bool get isPlaying => playing;
  @override
  Duration get position => at;
  @override
  Duration get duration => const Duration(seconds: 10);
  @override
  Map<String, dynamic> getDeviceProfile({bool useProgressiveTranscode = false}) => {};
  @override
  Future<void> play(dynamic item, {Duration startPosition = Duration.zero}) async {
    opens++;
    at = startPosition;
    playing = true;
  }
  @override
  Future<void> stop() async { playing = false; }
  @override
  Future<void> resume() async { playing = true; }
  @override
  Future<void> pause() async { playing = false; }
  @override
  Future<void> seekTo(Duration position) async { at = position; }
  @override
  void dispose() { completed.close(); }
}

class _CompletionResolver extends MediaStreamResolver {
  @override
  Future<StreamResolutionResult> resolve(dynamic item, {
    Map<String, dynamic>? deviceProfile, int? maxStreamingBitrate,
    int? audioStreamIndex, int? subtitleStreamIndex, int? startTimeTicks,
    String? mediaSourceId, bool pinMediaSource = false,
    bool enableDirectPlay = true, bool enableDirectStream = true,
    bool enableTranscoding = true,
  }) async => StreamResolutionResult(streamUrl: 'https://example.test/episode',
    mediaSourceId: 'source', playSessionId: 'session', playMethod: StreamPlayMethod.directStream);
}

class _Manager extends PlaybackManager {
  int? testSubtitleIndex;
  final subtitleSelections = <int>[];
  @override
  int? get subtitleStreamIndex => testSubtitleIndex;
  @override
  Future<void> disableSubtitles() async { testSubtitleIndex = -1; }
  @override
  Future<void> changeSubtitleTrack(int index, {bool userInitiated = true, bool refreshStreams = false}) async {
    subtitleSelections.add(index);
    testSubtitleIndex = index;
  }

  final selectedQueueIndices = <int>[];
  @override
  Future<bool> tryPlayFromQueue(int index) async {
    await playFromQueue(index);
    return true;
  }
  @override
  Future<bool> tryNextInQueue() async {
    await nextInQueue();
    return true;
  }
  @override
  Future<bool> tryPreviousInQueue() async {
    return queueService.previous();
  }
  @override
  Future<void> playFromQueue(int index) async {
    selectedQueueIndices.add(index);
    queueService.jumpTo(index);
  }
  final transport = <String>[];
  final seeks = <Duration>[];
  final speeds = <double>[];
  int stopCalls = 0;
  int finishedStopCalls = 0;
  int nextInQueueCalls = 0;
  int finishedNextInQueueCalls = 0;
  bool blockNextAdvance = false;
  PlaybackBringupState bringup = const PlaybackBringupState.idle();
  StreamResolutionResult? resolution;

  @override
  PlaybackBringupState get bringupState => bringup;

  @override
  StreamResolutionResult? get currentResolution => resolution;

  // The real calls run too, since they record the viewer's pause.
  @override
  Future<void> pause() async {
    transport.add('pause');
    await super.pause();
  }

  @override
  Future<void> resume() async {
    transport.add('resume');
    await super.resume();
  }

  @override
  Future<void> seekTo(Duration position) async {
    seeks.add(position);
    await super.seekTo(position);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    speeds.add(speed);
    state.setPlaybackSpeed(speed);
  }

  @override
  Future<void> stop({bool userInitiated = true}) async {
    stopCalls++;
  }

  @override
  Future<void> stopAsFinished() async {
    finishedStopCalls++;
  }

  @override
  Future<void> nextInQueue() async {
    nextInQueueCalls++;
    queueService.next();
  }

  @override
  Future<void> nextInQueueAsFinished() async {
    finishedNextInQueueCalls++;
    if (blockNextAdvance) return;
    notifyFinishedItemStop(queueService.currentItem);
    queueService.next();
  }
}

void main() {
  late _Manager manager;
  late _Client client;
  late PipService pip;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final store = PreferenceStore();
    await store.init();
    manager = _Manager();
    GetIt.instance.registerSingleton<PlaybackManager>(manager);
    GetIt.instance.registerSingleton<UserPreferences>(UserPreferences(store));
    client = _Client();
    GetIt.instance.registerSingleton<MediaServerClient>(client);
    GetIt.instance.registerSingleton<MediaServerClientFactory>(_Factory());
    GetIt.instance.registerSingleton<CastService>(_Cast());
    GetIt.instance.registerSingleton<NativeCastChannel>(NativeCastChannel());
    GetIt.instance.registerSingleton<NativeDlnaChannel>(NativeDlnaChannel());
    GetIt.instance.registerSingleton<NativeAirPlayChannel>(
      NativeAirPlayChannel(),
    );
    pip = PipService();
    GetIt.instance.registerSingleton<PipService>(pip);
    GetIt.instance.registerSingleton<PlaybackLifecycleHandler>(_Lifecycle());
    GetIt.instance.registerSingleton<ThemeMusicService>(_ThemeMusic());
    GetIt.instance.registerSingleton<ScreensaverController>(_Screensaver());
    GetIt.instance.registerSingleton<UserRepository>(_Users());
  });

  tearDown(() async {
    manager.dispose();
    pip.dispose();
    await GetIt.instance.reset();
  });

  Future<void> mountPlayer(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Mounts the player over a home route, so leaving it goes back there.
  Future<void> mountRoutedPlayer(WidgetTester tester) async {
    // Leaving playback resets the orientations, which waits on this channel.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (_) async => null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final router = GoRouter(
      initialLocation: '/home',
      routes: [
        GoRoute(path: '/home', builder: (_, _) => const SizedBox()),
        GoRoute(path: '/play', builder: (_, _) => const VideoPlayerScreen()),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
      ),
    );
    router.push('/play');
    await tester.pumpAndSettle();
  }

  testWidgets(
    'video queue control uses existing queue navigation and closes on clear',
    (tester) async {
      await GetIt.instance<UserPreferences>().set(UserPreferences.playerQueueScope, PlayerQueueScope.always);
      final repeated = AggregatedItem(
        id: 'a',
        serverId: 'server',
        rawData: {'Id': 'a', 'Name': 'Repeated', 'Type': 'Movie', 'BackdropImageTags': ['wide']},
      );
      final original = [
        repeated,
        AggregatedItem(
          id: 'e',
          serverId: 'server',
          rawData: {'Id': 'e', 'Name': 'Episode', 'Type': 'Episode'},
        ),
        repeated,
      ];
      manager.queueService.setQueue(original);
      manager.state.setDuration(const Duration(minutes: 20));
      manager.state.setPosition(const Duration(minutes: 2));
      manager.setChapterStarts([Duration.zero, const Duration(minutes: 5)]);
      await mountPlayer(tester);
      expect(find.byIcon(Icons.playlist_play_rounded), findsOneWidget);
      await tester.tap(find.byIcon(Icons.playlist_play_rounded));
      await tester.pumpAndSettle();
      expect(find.byType(VideoQueuePanel), findsOneWidget);
      expect(DefaultTextStyle.of(tester.element(find.text('Episode'))).style.color, Colors.white);
      final row = find.byKey(const ValueKey('queue-item-0'));
      expect(tester.widget<PlayerMediaRow>(row).imageUrl, 'https://server/a/backdrop?tag=wide');
      final image = find.descendant(of: row, matching: find.byType(OfflineAwareImage));
      expect(tester.widget<OfflineAwareImage>(image).imageUrl, 'https://server/a/backdrop?tag=wide');
      final positionBeforeModes = manager.state.position;
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.byKey(const ValueKey('queue-shuffle')));
        await tester.pumpAndSettle();
      }
      expect(manager.queueService.items, orderedEquals(original));
      expect(manager.queueService.currentIndex, 0);
      expect(manager.state.position, positionBeforeModes);
      for (final label in ['Repeat: all', 'Repeat: one', 'Repeat: off']) {
        await tester.tap(find.byKey(const ValueKey('queue-repeat')));
        await tester.pumpAndSettle();
        expect(find.byTooltip(label), findsOneWidget);
      }
      await tester.tap(find.byTooltip('Next queue item'));
      await tester.pumpAndSettle();
      expect(manager.nextInQueueCalls, 1);
      expect(manager.seeks, isEmpty);
      expect(manager.queueService.currentIndex, 1);
      expect(find.byType(VideoQueuePanel), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('queue-item-2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('queue-item-2')));
      await tester.pumpAndSettle();
      expect(manager.selectedQueueIndices, [2]);
      expect(manager.queueService.items, orderedEquals(original));
      manager.queueService.clear();
      await tester.pumpAndSettle();
      expect(find.byType(VideoQueuePanel), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('queue visibility follows playlist-only default and live scope/master changes', (tester) async {
    final prefs = GetIt.instance<UserPreferences>();
    final item = const AggregatedItem(id: 'movie', serverId: 'fixture', rawData: {'Id': 'movie', 'Type': 'Movie'});
    manager.queueService.setQueue([item]);
    await mountPlayer(tester);
    expect(find.byIcon(Icons.playlist_play_rounded), findsNothing);
    manager.queueService.setQueue([item], source: const QueueSource.playlist());
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.playlist_play_rounded), findsOneWidget);
    await tester.tap(find.byIcon(Icons.playlist_play_rounded));
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsOneWidget);
    await prefs.set(osdButtonLayout.hiddenPreference, 'queue');
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsNothing);
    expect(manager.stopCalls, 0);
    await prefs.set(UserPreferences.playerQueueScope, PlayerQueueScope.always);
    manager.queueService.setQueue([item]);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.playlist_play_rounded), findsNothing);
    await prefs.set(osdButtonLayout.hiddenPreference, '');
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.playlist_play_rounded), findsOneWidget);
    await prefs.set(UserPreferences.playerQueueScope, PlayerQueueScope.playlistOnly);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.playlist_play_rounded), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final refill in [false, true]) {
    testWidgets('pending queue opening cancels on clear before builder refill=$refill', (tester) async {
      const item = AggregatedItem(id: 'a', serverId: 'fixture', rawData: {'Id': 'a', 'Type': 'Movie'});
      manager.queueService.setQueue([item], source: const QueueSource.playlist());
      await mountPlayer(tester);
      await tester.tap(find.byIcon(Icons.playlist_play_rounded));
      manager.queueService.clear();
      if (refill) manager.queueService.setQueue([item], source: const QueueSource.playlist());
      await tester.pumpAndSettle();
      expect(find.byType(VideoQueuePanel), findsNothing);
      expect(manager.stopCalls, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('disposing player while queue opening leaves no orphan route', (tester) async {
    const item = AggregatedItem(id: 'a', serverId: 'fixture', rawData: {'Id': 'a', 'Type': 'Movie'});
    manager.queueService.setQueue([item], source: const QueueSource.playlist());
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: const [Locale('en')],
      home: ValueListenableBuilder<bool>(valueListenable: visible,
        builder: (_, show, _) => show ? const VideoPlayerScreen() : const SizedBox()),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.playlist_play_rounded));
    visible.value = false;
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  for (final mode in ['shuffle', 'repeat']) {
    testWidgets('quick subtitle restore survives queue $mode controls', (tester) async {
      const a = AggregatedItem(id: 'a', serverId: 'server', rawData: {'Id': 'a', 'Type': 'Movie'});
      const b = AggregatedItem(id: 'b', serverId: 'server', rawData: {'Id': 'b', 'Type': 'Movie'});
      manager.queueService.setQueue([a, b, a], startIndex: 2, source: const QueueSource.playlist());
      manager.testSubtitleIndex = 2;
      await mountPlayer(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pumpAndSettle();
      expect(manager.testSubtitleIndex, -1);
      await tester.tap(find.byIcon(Icons.playlist_play_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('queue-$mode')));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pumpAndSettle();
      expect(manager.subtitleSelections, [2]);
      expect(manager.testSubtitleIndex, 2);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('quick subtitle restore never follows another duplicate occurrence', (tester) async {
    const a = AggregatedItem(id: 'a', serverId: 'server', rawData: {'Id': 'a', 'Type': 'Movie'});
    manager.queueService.setQueue([a, a], source: const QueueSource.playlist());
    manager.testSubtitleIndex = 2;
    await mountPlayer(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.pumpAndSettle();
    expect(manager.testSubtitleIndex, -1);
    manager.queueService.jumpTo(1);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.pumpAndSettle();
    expect(manager.subtitleSelections, isEmpty);
    expect(manager.testSubtitleIndex, -1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('queue modes react to stop ownership without queue or bringup events', (tester) async {
    const a = AggregatedItem(id: 'a', serverId: 'server', rawData: {'Id': 'a', 'Type': 'Movie'});
    const b = AggregatedItem(id: 'b', serverId: 'server', rawData: {'Id': 'b', 'Type': 'Movie'});
    final backend = _GatedQueueBackend();
    manager.setBackend(backend);
    manager.queueService.setQueue([a, b], source: const QueueSource.playlist());
    await mountPlayer(tester);
    await tester.tap(find.byIcon(Icons.playlist_play_rounded));
    await tester.pumpAndSettle();
    final revision = manager.queueService.revision;
    final bringup = manager.bringupState;
    var bringupEvents = 0;
    var queueEvents = 0;
    final bringupSub = manager.bringupStateStream.listen((_) => bringupEvents++);
    final queueSub = manager.queueService.queueChangedStream.listen((_) => queueEvents++);
    addTearDown(bringupSub.cancel);
    addTearDown(queueSub.cancel);
    IconButton control(String key) => tester.widget<IconButton>(find.byKey(ValueKey(key)));
    expect(control('queue-shuffle').onPressed, isNotNull);
    expect(control('queue-repeat').onPressed, isNotNull);
    final stopping = manager.stopForBackground(a);
    await tester.pump();
    await tester.pump();
    expect(backend.entered.isCompleted, isTrue);
    final shuffleDisabled = control('queue-shuffle').onPressed == null;
    final repeatDisabled = control('queue-repeat').onPressed == null;
    backend.release.complete();
    await tester.pump();
    await stopping;
    await tester.pump();
    expect(shuffleDisabled, isTrue);
    expect(repeatDisabled, isTrue);
    expect(control('queue-shuffle').onPressed, isNotNull);
    expect(control('queue-repeat').onPressed, isNotNull);
    expect(manager.queueService.revision, revision);
    expect(manager.bringupState, same(bringup));
    expect(bringupEvents, 0);
    expect(queueEvents, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('coordinated queue explains read-only modes through the real player host', (tester) async {
    manager.queueService.setQueue([
      const AggregatedItem(id: 'a', serverId: 'server', rawData: {'Id': 'a', 'Type': 'Movie'}),
      const AggregatedItem(id: 'b', serverId: 'server', rawData: {'Id': 'b', 'Type': 'Movie'}),
    ], source: const QueueSource.playlist());
    GetIt.instance.registerSingleton<SiloWatchPartyManager>(_InParty(manager));
    await mountPlayer(tester);
    await tester.tap(find.byIcon(Icons.playlist_play_rounded));
    await tester.pumpAndSettle();
    expect(find.textContaining('Group playback controls this queue'), findsOneWidget);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-shuffle'))).onPressed, isNull);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-repeat'))).onPressed, isNull);
    expect(tester.widget<IconButton>(find.byKey(const ValueKey('queue-jump-current'))).onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('queue-item-1')));
    expect(manager.selectedQueueIndices, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('queue edits survive a subsequent player dialog rebuild', (tester) async {
    await GetIt.instance<UserPreferences>().set(UserPreferences.playerQueueScope, PlayerQueueScope.always);
    manager.queueService.setQueue([
      for (final id in ['a', 'b', 'c'])
        AggregatedItem(id: id, serverId: 'server', rawData: {'Id': id, 'Name': id, 'Type': 'Movie'}),
    ]);
    await mountPlayer(tester);
    await tester.tap(find.byIcon(Icons.playlist_play_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    final target = manager.queueService.occurrences[1].identity;
    await tester.ensureVisible(find.byKey(ValueKey<Object>(target)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(target)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move Up'));
    await tester.pumpAndSettle();
    expect(manager.queueService.occurrences.first.identity, same(target));
    expect(find.byType(VideoQueuePanel), findsOneWidget);
    CustomTVTextField.isKeyboardVisibleNotifier.value = true;
    addTearDown(() => CustomTVTextField.isKeyboardVisibleNotifier.value = false);
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsOneWidget);
    expect(find.byType(ReorderableListView), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('clearing the queue also closes its open row menu', (tester) async {
    await GetIt.instance<UserPreferences>().set(UserPreferences.playerQueueScope, PlayerQueueScope.always);
    manager.queueService.setQueue([
      for (final id in ['a', 'b', 'c'])
        AggregatedItem(id: id, serverId: 'server', rawData: {'Id': id, 'Name': id, 'Type': 'Movie'}),
    ]);
    await mountPlayer(tester);
    await tester.tap(find.byIcon(Icons.playlist_play_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('queue-edit')));
    await tester.pumpAndSettle();
    final target = manager.queueService.occurrences[1].identity;
    await tester.ensureVisible(find.byKey(ValueKey<Object>(target)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<Object>(target)));
    await tester.pumpAndSettle();
    expect(find.text('Move Up'), findsOneWidget);
    manager.queueService.clear();
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsNothing);
    expect(find.text('Move Up'), findsNothing);
    expect(find.byType(VideoPlayerScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('video queue dialog fits a narrow touch viewport with docked transport', (tester) async {
    await GetIt.instance<UserPreferences>().set(UserPreferences.playerQueueScope, PlayerQueueScope.always);
    // Isolate modal geometry from the existing centered transport's minimum width.
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.playerTransportPosition, PlayerTransportPosition.docked,
    );
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    manager.queueService.setQueue([
      const AggregatedItem(id: 'movie', serverId: 'server', rawData: {'Id': 'movie', 'Name': 'Movie', 'Type': 'Movie'}),
    ]);
    await mountPlayer(tester);
    await tester.tap(find.byIcon(Icons.playlist_play_rounded));
    await tester.pumpAndSettle();
    final panel = find.byWidgetPredicate((w) => w is Container && w.constraints?.maxWidth == 760);
    final rect = tester.getRect(panel);
    expect(rect.left, greaterThanOrEqualTo(0));
    expect(rect.right, lessThanOrEqualTo(360));
    expect(rect.height, lessThan(500));
    expect(find.text('Playback queue'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
    final search = find.byKey(const ValueKey('queue-search'));
    final jump = find.byKey(const ValueKey('queue-jump-position'));
    await tester.ensureVisible(search);
    await tester.pumpAndSettle();
    expect(search.hitTestable(), findsOneWidget);
    expect(jump.hitTestable(), findsOneWidget);
    final row = tester.getRect(find.byKey(const ValueKey('queue-item-0')));
    expect(tester.getRect(search).left, row.left);
    expect(tester.getRect(jump).right, row.right);
    expect(row.top - tester.getRect(search).bottom, greaterThanOrEqualTo(8));
    expect(tester.takeException(), isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsNothing);
    expect(manager.stopCalls, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('video queue Back dismisses only the queue dialog', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(UserPreferences.playerQueueScope, PlayerQueueScope.always);
    manager.queueService.setQueue([
      const AggregatedItem(
        id: 'movie',
        serverId: 'server',
        rawData: {'Id': 'movie', 'Name': 'Movie', 'Type': 'Movie'},
      ),
    ]);
    await mountPlayer(tester);
    await tester.tap(find.byIcon(Icons.playlist_play_rounded));
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(VideoQueuePanel), findsNothing);
    expect(find.byType(VideoPlayerScreen), findsOneWidget);
    expect(manager.stopCalls, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('desktop Escape and Cinema Skip dismiss keys', (tester) async {
    var fullscreen = true;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async {
        if (call.method == 'isFullScreen') return fullscreen;
        if (call.method == 'setFullScreen') {
          fullscreen = (call.arguments as Map)['isFullScreen'] as bool;
        }
        if (call.method == 'isVisible') return true;
        return call.method.startsWith('is') ? false : null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('window_manager'), null));
    await GetIt.instance<UserPreferences>()
        .set(UserPreferences.cinemaModeSkipEnabled, true);
    manager.queueService.setQueue([
      {'Id': 'trailer', '__moonfinIsPreroll': true, 'RunTimeTicks': 900000000},
    ]);
    await mountPlayer(tester);
    final skip = find.byType(SkipSegmentOverlay);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(fullscreen, isFalse);
    expect(skip, findsOneWidget);

    for (final key in [
      LogicalKeyboardKey.backspace,
      LogicalKeyboardKey.delete,
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(skip, findsNothing);
      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(manager.stopCalls, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(skip, findsOneWidget);
    }
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('moving the mouse after the X keeps Cinema Skip hidden', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async {
        if (call.method == 'isVisible') return true;
        return call.method.startsWith('is') ? false : null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('window_manager'), null));
    await GetIt.instance<UserPreferences>()
        .set(UserPreferences.cinemaModeSkipEnabled, true);
    manager.queueService.setQueue([
      {'Id': 'trailer', '__moonfinIsPreroll': true, 'RunTimeTicks': 900000000},
    ]);
    await mountPlayer(tester);
    final skip = find.byType(SkipSegmentOverlay);

    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump();
    expect(skip, findsNothing);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(100, 300));
    await tester.pump(const Duration(seconds: 2));
    await mouse.moveTo(const Offset(300, 300));
    await tester.pump();
    expect(skip, findsNothing);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('with Cinema Skip off, Escape in a pre-roll still exits', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async {
        if (call.method == 'isFullScreen' || call.method == 'isVisible') {
          return true;
        }
        return call.method.startsWith('is') ? false : null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('window_manager'), null));
    // Leaving playback resets the orientations, which waits on this channel.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (_) async => null,
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    manager.queueService.setQueue([
      {'Id': 'trailer', '__moonfinIsPreroll': true, 'RunTimeTicks': 900000000},
    ]);
    final router = GoRouter(
      initialLocation: '/home',
      routes: [
        GoRoute(path: '/home', builder: (_, _) => const SizedBox()),
        GoRoute(path: '/play', builder: (_, _) => const VideoPlayerScreen()),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
      ),
    );
    router.push('/play');
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(manager.stopCalls, 1);
    expect(find.byType(VideoPlayerScreen), findsNothing);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Back hides, Right reveals, Select and Fast Forward advance', (
    tester,
  ) async {
    PlatformDetection.setTvMode(true);
    addTearDown(() => PlatformDetection.setTvMode(false));
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.cinemaModeSkipEnabled,
      true,
    );
    manager.queueService.setQueue([
      {'Id': 'first', '__moonfinIsPreroll': true, 'RunTimeTicks': 900000000},
      {'Id': 'second', '__moonfinIsPreroll': true, 'RunTimeTicks': 450000000},
      {'Id': 'short', '__moonfinIsPreroll': true, 'RunTimeTicks': 50000000},
    ]);
    await mountPlayer(tester);
    final button = find.byType(SkipSegmentOverlay);
    expect(
      tester.widget<SkipSegmentOverlay>(button).focusNode!.hasPrimaryFocus,
      isTrue,
    );
    await tester.sendKeyEvent(
      LogicalKeyboardKey.goBack,
      physicalKey: PhysicalKeyboardKey.escape,
    );
    await tester.pumpAndSettle();
    expect(button, findsNothing);
    expect(manager.queueService.currentIndex, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(button, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(manager.queueService.currentIndex, 1);
    expect(tester.widget<SkipSegmentOverlay>(button).segment.itemId, 'second');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.sendKeyEvent(LogicalKeyboardKey.mediaFastForward);
    await tester.pump();
    expect(manager.queueService.currentIndex, 2);
    await tester.pumpWidget(const SizedBox());
  });

  // Issue #1886: on TV, Up from the seek bar never reached the skip button
  // sitting just above it.
  testWidgets('on TV, Up from the seek bar reaches the skip button', (
    tester,
  ) async {
    PlatformDetection.setTvMode(true);
    addTearDown(() => PlatformDetection.setTvMode(false));
    client.items.segments = [
      segmentJson(id: 'intro', type: 'Intro', startMs: 0, endMs: 90000),
    ];
    manager.queueService.setQueue([
      AggregatedItem(
        id: 'ep1',
        serverId: 'server',
        rawData: const {'Id': 'ep1', 'Type': 'Episode'},
      ),
    ]);
    await mountPlayer(tester);
    manager.state.setPosition(const Duration(seconds: 5));
    await tester.pump();
    await tester.pump();
    final skip = tester
        .widget<SkipSegmentOverlay>(find.byType(SkipSegmentOverlay))
        .focusNode!;

    // Focus moves wait for a frame and retry a moment later, so this keeps
    // frames coming the way playing video does.
    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      for (var i = 0; i < 3; i++) {
        tester.binding.scheduleFrame();
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    expect(skip.hasPrimaryFocus, isTrue);
    await press(LogicalKeyboardKey.arrowDown);
    await press(LogicalKeyboardKey.arrowLeft);
    expect(skip.hasPrimaryFocus, isFalse);
    await press(LogicalKeyboardKey.arrowDown);
    await press(LogicalKeyboardKey.arrowUp);
    expect(skip.hasPrimaryFocus, isFalse, reason: 'the seek bar comes first');
    await press(LogicalKeyboardKey.arrowUp);
    expect(skip.hasPrimaryFocus, isTrue);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('holding Space plays at 2x until it is let go', (tester) async {
    await mountPlayer(tester);
    manager.state.setPlaying(true);
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.pump(const Duration(milliseconds: 500));
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(manager.speeds, [2.0, 1.0]);
    expect(manager.transport, isEmpty, reason: 'a hold never toggles');

    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(manager.transport, ['pause'], reason: 'a tap still toggles');

    // A dialog that opens mid-hold gets the key-up instead, so opening it ends
    // the hold.
    manager.state.setPlaying(true);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.pump(const Duration(milliseconds: 500));
    final player = tester.element(find.byType(VideoPlayerScreen));
    showDialog<void>(context: player, builder: (_) => const SizedBox());
    await tester.pump();
    expect(manager.speeds, [2.0, 1.0, 2.0, 1.0]);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);

    await tester.pumpWidget(const SizedBox());
  });

  group('holding Left or Right on TV', () {
    Future<void> playOnTv(WidgetTester tester) async {
      PlatformDetection.setTvMode(true);
      addTearDown(() => PlatformDetection.setTvMode(false));
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.skipForwardLength,
        10000,
      );
      await mountPlayer(tester);
      manager.state.setDuration(const Duration(hours: 10));
      manager.state.setPlaying(true);
      await tester.pump();
      // Lets the controls hide.
      await tester.pump(const Duration(seconds: 10));
    }

    // Focus moves wait for a frame and retry, so frames keep coming the way
    // playing video does.
    Future<void> advance(WidgetTester tester, int milliseconds) async {
      for (var t = 0; t < milliseconds; t += 10) {
        tester.binding.scheduleFrame();
        await tester.pump(const Duration(milliseconds: 10));
      }
    }

    Future<void> pausedWithControlsUp(WidgetTester tester) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.appleTvClickpadSeekMode,
        AppleTvClickpadSeekMode.pausedOnly,
      );
      await playOnTv(tester);
      manager.state.setPlaying(false);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await advance(tester, 300);
    }

    // The seek bar retries its focus for a few frames after the controls come
    // up. A quick second Down used to be pulled back to it, and Right seeked.
    group('on the TV layout', () {
      setUp(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.tv));
      tearDown(
        () => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic),
      );

      testWidgets('a quick Down to the buttons stays there', (tester) async {
        String? focused() => FocusManager.instance.primaryFocus?.debugLabel;
        await playOnTv(tester);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await advance(tester, 30);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await advance(tester, 20);
        expect(focused(), 'video_player_primary_play');
        await advance(tester, 600);
        expect(focused(), 'video_player_primary_play', reason: 'kept');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await advance(tester, 100);
        expect(focused(), isNot('video_player_primary_play'));
        expect(focused(), isNot('video_player_tv_seekbar'));
        expect(manager.seeks, isEmpty, reason: 'Right moved along the buttons');

        await tester.pumpWidget(const SizedBox());
      });
    });

    test('grows from the set step to 30, 60 and 180 seconds', () {
      expect(
        [
          for (var count = 1; count <= 18; count++)
            heldSeekStepMs(10000, count) ~/ 1000,
        ],
        [10, 10, 10, 30, 30, 30, 30, 30, 60, 60, 60, 60, 60, 60, 60, 60, 180, 180],
      );
      expect(heldSeekStepMs(60000, 5), 60000, reason: 'never below the set step');
    });

    testWidgets('steps on a timer, not on key repeats', (tester) async {
      await playOnTv(tester);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      expect(manager.seeks, [const Duration(seconds: 10)]);
      manager.state.setPosition(const Duration(seconds: 10));
      await advance(tester, 200);
      for (var i = 0; i < 5; i++) {
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      }
      // Steps land at 350 ms, then every 110 ms, through the eighth.
      await advance(tester, 850);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(manager.seeks, [
        const Duration(seconds: 10),
        const Duration(seconds: 10 + 10 + 10 + 5 * 30),
      ]);

      await advance(tester, 1000);
      expect(manager.seeks, hasLength(2), reason: 'release stops the hold');

      // A tap on the seek bar moves one set step.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(manager.seeks.last, const Duration(seconds: 190));
      await advance(tester, 1000);
      expect(manager.seeks, hasLength(3));

      // Lets the last commit stop waiting for the player to land.
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('set to seek with the controls up, a press first shows them', (
      tester,
    ) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.appleTvClickpadSeekMode,
        AppleTvClickpadSeekMode.controlsVisible,
      );
      await playOnTv(tester);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await advance(tester, 500);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      await advance(tester, 500);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(manager.seeks, isEmpty, reason: 'held, it stays blocked');

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(manager.seeks, [const Duration(seconds: 10)]);

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('set to seek only while paused, playback never seeks', (
      tester,
    ) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.appleTvClickpadSeekMode,
        AppleTvClickpadSeekMode.pausedOnly,
      );
      await playOnTv(tester);

      for (var i = 0; i < 2; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await advance(tester, 300);
      }
      expect(manager.seeks, isEmpty);

      // A stalled stream isn't a pause.
      manager.state
        ..setPlayWhenReady(true)
        ..setPlaying(false);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(manager.seeks, isEmpty);

      manager.state.setPlayWhenReady(false);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(manager.seeks, [const Duration(seconds: 10)]);

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('set to seek only while paused, resuming drops a hold', (
      tester,
    ) async {
      await pausedWithControlsUp(tester);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await advance(tester, 200);
      manager.state.setPlaying(true);
      await advance(tester, 600);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(manager.seeks, isEmpty);

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a hold ended before its first step stays ended', (
      tester,
    ) async {
      await pausedWithControlsUp(tester);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      manager.state.setPlaying(true);
      await advance(tester, 400);
      manager.state.setPlaying(false);
      await advance(tester, 600);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await advance(tester, 600);
      expect(manager.seeks, isEmpty);

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('stops by itself when the release never comes', (
      tester,
    ) async {
      await playOnTv(tester);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      manager.state.setPosition(const Duration(seconds: 10));
      await advance(tester, 1000);
      await tester.pump(const Duration(seconds: 11));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      // From 10 s, ten seconds of steps: 10, 10, five of 30, eight of 60 and
      // 73 of 180.
      expect(
        manager.seeks.last,
        const Duration(seconds: 10 + 10 + 10 + 5 * 30 + 8 * 60 + 73 * 180),
      );

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('short Cinema pre-roll blocks ordinary intro/outro actions', (
    tester,
  ) async {
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.cinemaModeSkipEnabled, true);
    await prefs.set(UserPreferences.mediaSegmentActions, 'intro:skip,outro:skip');
    (GetIt.instance<MediaServerClient>() as _Client).items.segments = [
      segmentJson(id: 'intro', type: 'Intro', startMs: 1000, endMs: 2000),
      segmentJson(id: 'outro', type: 'Outro', startMs: 3000, endMs: 4000),
    ];
    manager.queueService.setQueue([
      const AggregatedItem(
        id: 'short',
        serverId: 'server',
        rawData: {
          'Id': 'short',
          '__moonfinIsPreroll': true,
          'RunTimeTicks': 50000000,
          'Chapters': [{'StartPositionTicks': 0}],
        },
      ),
    ]);
    await mountPlayer(tester);
    expect(find.byType(SkipSegmentOverlay), findsNothing);
    manager.state.setPosition(const Duration(milliseconds: 1500));
    await tester.pump();
    manager.state.setPosition(const Duration(milliseconds: 3500));
    await tester.pump();
    expect(manager.seeks, isEmpty);
    expect(manager.stopCalls, 0);
    await prefs.set(UserPreferences.cinemaModeSkipEnabled, false);
    manager.state.setPosition(const Duration(milliseconds: 1500));
    await tester.pump();
    expect(manager.seeks, [const Duration(seconds: 2)]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an automatic credits skip leaves the last episode finished', (
    tester,
  ) async {
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.mediaSegmentActions, 'outro:skip');
    client.items.segments = [
      segmentJson(id: 'outro', type: 'Outro', startMs: 3000, endMs: 4000),
    ];
    final raw = <String, dynamic>{'Id': 'ep1', 'Type': 'Episode'};
    manager.queueService.setQueue([
      AggregatedItem(id: 'ep1', serverId: 'server', rawData: raw),
    ]);
    await mountRoutedPlayer(tester);
    // The credits run to the end.
    manager.state.setDuration(const Duration(seconds: 4));
    manager.state.setPosition(const Duration(milliseconds: 3500));
    await tester.pumpAndSettle();

    // Nothing follows it, so the player leaves rather than seeking past, and
    // the stop it sends says the episode was played to the end.
    expect(manager.seeks, isEmpty);
    expect(manager.finishedStopCalls, 1);
    expect(manager.stopCalls, 0);
    expect(client.userLibrary.markedPlayed, ['ep1']);
    expect((raw['UserData'] as Map)['Played'], isTrue);
    expect(find.byType(VideoPlayerScreen), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Skip on the credits of the last episode leaves it finished', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async {
        if (call.method == 'isFullScreen' || call.method == 'isVisible') {
          return true;
        }
        return call.method.startsWith('is') ? false : null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        null,
      ),
    );
    // Long enough to be offered: shorter credits play on without asking.
    client.items.segments = [
      segmentJson(id: 'outro', type: 'Outro', startMs: 3000, endMs: 7000),
    ];
    final raw = <String, dynamic>{'Id': 'ep1', 'Type': 'Episode'};
    manager.queueService.setQueue([
      AggregatedItem(id: 'ep1', serverId: 'server', rawData: raw),
    ]);
    await mountRoutedPlayer(tester);
    manager.state.setDuration(const Duration(seconds: 7));
    manager.state.setPosition(const Duration(milliseconds: 3500));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Skip'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.pumpAndSettle();
    expect(manager.seeks, isEmpty);
    expect(manager.finishedStopCalls, 1);
    expect(manager.stopCalls, 0);
    expect(client.userLibrary.markedPlayed, ['ep1']);
    expect((raw['UserData'] as Map)['Played'], isTrue);
    expect(find.byType(VideoPlayerScreen), findsNothing);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  for (final repeatOne in [true, false]) {
    testWidgets('automatic Next Up respects repeat mode one=$repeatOne', (tester) async {
      final prefs = GetIt.instance<UserPreferences>();
      await prefs.set(UserPreferences.nextUpBehavior, NextUpBehavior.extended);
      await prefs.set(UserPreferences.nextUpTimeout, 2000);
      const a = AggregatedItem(id: 'ep1', serverId: 'server', rawData: {'Id': 'ep1', 'Type': 'Episode', 'SeriesId': 'series', 'Name': 'Episode 1'});
      const b = AggregatedItem(id: 'ep2', serverId: 'server', rawData: {'Id': 'ep2', 'Type': 'Episode', 'SeriesId': 'series', 'Name': 'Episode 2'});
      manager.queueService.setQueue([a, b]);
      manager.toggleRepeat();
      if (repeatOne) manager.toggleRepeat();
      await mountPlayer(tester);
      manager.state.setDuration(const Duration(seconds: 10));
      manager.state.setPosition(const Duration(milliseconds: 9500));
      await tester.pump();
      await tester.pump();
      final visible = find.byType(NextUpOverlay).evaluate().isNotEmpty;
      final suppressed = manager.suppressAutoNext;
      await tester.pumpWidget(const SizedBox());
      expect(visible, !repeatOne);
      expect(suppressed, !repeatOne);
    });
  }

  for (final changeAfterCallback in [false, true]) {
    testWidgets('stale Next Up countdown cannot restart after Repeat One change after=$changeAfterCallback', (tester) async {
      final prefs = GetIt.instance<UserPreferences>();
      await prefs.set(UserPreferences.nextUpBehavior, NextUpBehavior.extended);
      await prefs.set(UserPreferences.nextUpTimeout, 2000);
      await prefs.set(UserPreferences.autoplayNextEpisode, true);
      const a = AggregatedItem(id: 'ep1', serverId: 'server', rawData: {'Id': 'ep1', 'Type': 'Episode', 'SeriesId': 'series'});
      const b = AggregatedItem(id: 'ep2', serverId: 'server', rawData: {'Id': 'ep2', 'Type': 'Episode', 'SeriesId': 'series'});
      manager.queueService.setQueue([a, b]);
      manager.toggleRepeat();
      await mountPlayer(tester);
      manager.state.setDuration(const Duration(seconds: 10));
      manager.state.setPosition(const Duration(milliseconds: 9500));
      await tester.pump();
      await tester.pump();
      final old = tester.widget<NextUpOverlay>(find.byType(NextUpOverlay));
      if (!changeAfterCallback) manager.toggleRepeat();
      old.onTimeout!();
      if (changeAfterCallback) manager.toggleRepeat();
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      final calls = manager.finishedNextInQueueCalls;
      await tester.pumpWidget(const SizedBox());
      expect(calls, 0);
      expect(manager.queueService.currentIndex, 0);
      expect(manager.suppressAutoNext, isFalse);
    });
  }

  testWidgets('removing the upcoming item during a countdown invalidates it and previews the new next item', (tester) async {
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.nextUpBehavior, NextUpBehavior.extended);
    await prefs.set(UserPreferences.nextUpTimeout, 2000);
    await prefs.set(UserPreferences.autoplayNextEpisode, true);
    const a = AggregatedItem(id: 'ep1', serverId: 'server', rawData: {'Id': 'ep1', 'Type': 'Episode', 'SeriesId': 'series'});
    const b = AggregatedItem(id: 'ep2', serverId: 'server', rawData: {'Id': 'ep2', 'Type': 'Episode', 'SeriesId': 'series'});
    const c = AggregatedItem(id: 'ep3', serverId: 'server', rawData: {'Id': 'ep3', 'Type': 'Episode', 'SeriesId': 'series'});
    manager.queueService.setQueue([a, b, c]);
    await mountPlayer(tester);
    manager.state.setDuration(const Duration(seconds: 10));
    manager.state.setPosition(const Duration(milliseconds: 9500));
    await tester.pump();
    await tester.pump();
    final old = tester.widget<NextUpOverlay>(find.byType(NextUpOverlay));
    expect(old.nextItem?.id, 'ep2');
    final current = manager.queueService.currentOccurrenceIdentity;
    final upcoming = manager.queueService.occurrences[1].identity;
    expect(manager.queueService.removeOccurrence(upcoming, expectedRevision: manager.queueService.revision), isTrue);
    old.onTimeout!();
    await tester.pump();
    expect(manager.finishedNextInQueueCalls, 0);
    expect(manager.queueService.currentIndex, 0);
    expect(identical(manager.queueService.currentOccurrenceIdentity, current), isTrue);
    manager.state.setPosition(const Duration(milliseconds: 9600));
    await tester.pump();
    await tester.pump();
    final fresh = tester.widget<NextUpOverlay>(find.byType(NextUpOverlay));
    expect(fresh.nextItem?.id, 'ep3');
    fresh.onTimeout!();
    await tester.pump();
    final calls = manager.finishedNextInQueueCalls;
    await tester.pumpWidget(const SizedBox());
    expect(calls, 1);
  });

  testWidgets('mode changes invalidate old previews and start a fresh Repeat All countdown', (tester) async {
    final prefs = GetIt.instance<UserPreferences>();
    await prefs.set(UserPreferences.nextUpBehavior, NextUpBehavior.extended);
    await prefs.set(UserPreferences.nextUpTimeout, 2000);
    await prefs.set(UserPreferences.autoplayNextEpisode, true);
    const a = AggregatedItem(id: 'ep1', serverId: 'server', rawData: {'Id': 'ep1', 'Type': 'Episode', 'SeriesId': 'series'});
    const b = AggregatedItem(id: 'ep2', serverId: 'server', rawData: {'Id': 'ep2', 'Type': 'Episode', 'SeriesId': 'series'});
    manager.queueService.setQueue([a, b]);
    manager.toggleRepeat();
    await mountPlayer(tester);
    manager.state.setDuration(const Duration(seconds: 10));
    manager.state.setPosition(const Duration(milliseconds: 9500));
    await tester.pump();
    await tester.pump();
    final old = tester.widget<NextUpOverlay>(find.byType(NextUpOverlay));
    await tester.pump(const Duration(milliseconds: 500));
    manager.toggleRepeat();
    await tester.pump();
    expect(find.byType(NextUpOverlay), findsNothing);
    manager.toggleRepeat();
    manager.toggleRepeat();
    await tester.pump();
    manager.state.setPosition(const Duration(milliseconds: 9600));
    await tester.pump();
    await tester.pump();
    final fresh = tester.widget<NextUpOverlay>(find.byType(NextUpOverlay));
    expect(fresh.key, isNot(old.key));
    old.onTimeout!();
    old.onDismiss();
    await tester.pump();
    expect(manager.finishedNextInQueueCalls, 0);
    expect(find.byType(NextUpOverlay), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1700));
    expect(manager.finishedNextInQueueCalls, 0);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(manager.finishedNextInQueueCalls, 1);
    expect(manager.queueService.currentIndex, 1);
    await tester.pumpWidget(const SizedBox());
  });

  for (final completeBeforeMode in [true, false]) {
    for (final modeSteps in [1, 2, 3]) {
      testWidgets('countdown mode release handles EOF exactly once before=$completeBeforeMode steps=$modeSteps', (tester) async {
        final actual = PlaybackManager();
        final backend = _CompletionBackend();
        actual.setBackend(backend);
        actual.setResolver(_CompletionResolver());
        addTearDown(actual.dispose);
        await GetIt.instance.unregister<PlaybackManager>();
        GetIt.instance.registerSingleton<PlaybackManager>(actual);
        var now = DateTime.utc(2026, 12, 3);
        actual.clock = () => now;
        final prefs = GetIt.instance<UserPreferences>();
        await prefs.set(UserPreferences.nextUpBehavior, NextUpBehavior.extended);
        await prefs.set(UserPreferences.nextUpTimeout, 2000);
        await prefs.set(UserPreferences.autoplayNextEpisode, true);
        const a = AggregatedItem(id: 'ep1', serverId: 'server', rawData: {'Id': 'ep1', 'Type': 'Episode', 'SeriesId': 'series'});
        const b = AggregatedItem(id: 'ep2', serverId: 'server', rawData: {'Id': 'ep2', 'Type': 'Episode', 'SeriesId': 'series'});
        actual.queueService.setQueue([a, b]);
        await actual.startQueuedPlayback();
        actual.toggleRepeat();
        await mountPlayer(tester);
        now = now.add(const Duration(seconds: 10));
        actual.state.setDuration(const Duration(seconds: 10));
        actual.state.setPosition(const Duration(milliseconds: 9500));
        await tester.pump();
        await tester.pump();
        final old = tester.widget<NextUpOverlay>(find.byType(NextUpOverlay));
        expect(actual.suppressAutoNext, isTrue);
        void finish() {
          backend..at = const Duration(seconds: 10)..playing = false;
          actual.state.setPosition(const Duration(seconds: 10));
          backend.completed.add(true);
        }
        if (completeBeforeMode) finish();
        for (var i = 0; i < modeSteps; i++) { actual.toggleRepeat(); }
        await tester.pump();
        await tester.pump();
        if (!completeBeforeMode) finish();
        old.onTimeout!();
        for (var i = 0; i < 8; i++) { await tester.pump(); }
        await tester.pump(const Duration(seconds: 3));
        final opens = backend.opens;
        final playing = backend.playing;
        final index = actual.queueService.currentIndex;
        await tester.pumpWidget(const SizedBox());
        expect(opens, 2);
        expect(playing, isTrue);
        expect(index, modeSteps == 1 ? 0 : 1);
      });
    }
  }

  group('TV Next Up during outro', () {
    setUp(() {
      PlatformDetection.setTvMode(true);
      PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
    });

    tearDown(() {
      PlatformDetection.setTvMode(false);
      PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic);
    });

    testWidgets(
      'closing Next Up during outro on TV marks the episode watched and exits finished',
      (tester) async {
        final prefs = GetIt.instance<UserPreferences>();
        await prefs.set(UserPreferences.replaceSkipOutroWithNextUp, true);
        await prefs.set(UserPreferences.nextUpTimeout, 0);
        client.items.segments = [
          segmentJson(id: 'outro', type: 'Outro', startMs: 3000, endMs: 10000),
        ];
        final ep1Raw = <String, dynamic>{
          'Id': 'ep1',
          'Type': 'Episode',
          'SeriesId': 'series1',
          'Name': 'Episode 1',
        };
        final ep2Raw = <String, dynamic>{
          'Id': 'ep2',
          'Type': 'Episode',
          'SeriesId': 'series1',
          'Name': 'Episode 2',
          'IndexNumber': 2,
          'ParentIndexNumber': 1,
        };
        manager.queueService.setQueue([
          AggregatedItem(id: 'ep1', serverId: 'server', rawData: ep1Raw),
          AggregatedItem(id: 'ep2', serverId: 'server', rawData: ep2Raw),
        ]);
        await mountRoutedPlayer(tester);
        manager.state.setDuration(const Duration(seconds: 10));
        manager.state.setPosition(const Duration(milliseconds: 3500));
        await tester.pump();
        await tester.pump();

        expect(find.byType(NextUpOverlay), findsOneWidget);

        await tester.tap(
          find.descendant(
            of: find.byType(NextUpOverlay),
            matching: find.byIcon(Icons.close_rounded),
          ),
        );
        await tester.pumpAndSettle();

        expect(manager.finishedStopCalls, 1);
        expect(manager.stopCalls, 0);
        expect(client.userLibrary.markedPlayed, ['ep1']);
        expect((ep1Raw['UserData'] as Map)['Played'], isTrue);
        expect((ep1Raw['UserData'] as Map)['PlaybackPositionTicks'], 0);
        expect(find.byType(VideoPlayerScreen), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'playing next from Next Up during outro marks the episode watched and advances finished',
      (tester) async {
        final prefs = GetIt.instance<UserPreferences>();
        await prefs.set(UserPreferences.replaceSkipOutroWithNextUp, true);
        await prefs.set(UserPreferences.nextUpTimeout, 0);
        client.items.segments = [
          segmentJson(id: 'outro', type: 'Outro', startMs: 3000, endMs: 10000),
        ];
        final ep1Raw = <String, dynamic>{
          'Id': 'ep1',
          'Type': 'Episode',
          'SeriesId': 'series1',
          'Name': 'Episode 1',
        };
        final ep2Raw = <String, dynamic>{
          'Id': 'ep2',
          'Type': 'Episode',
          'SeriesId': 'series1',
          'Name': 'Episode 2',
          'IndexNumber': 2,
          'ParentIndexNumber': 1,
        };
        manager.queueService.setQueue([
          AggregatedItem(id: 'ep1', serverId: 'server', rawData: ep1Raw),
          AggregatedItem(id: 'ep2', serverId: 'server', rawData: ep2Raw),
        ]);
        await mountRoutedPlayer(tester);
        manager.state.setDuration(const Duration(seconds: 10));
        manager.state.setPosition(const Duration(milliseconds: 3500));
        await tester.pump();
        await tester.pump();

        expect(find.byType(NextUpOverlay), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pumpAndSettle();

        expect(manager.finishedNextInQueueCalls, 1);
        expect(client.userLibrary.markedPlayed, ['ep1']);
        expect((ep1Raw['UserData'] as Map)['Played'], isTrue);
        await tester.pumpWidget(const SizedBox());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'intercepted Next Up play during outro does not mark the episode watched until committed',
      (tester) async {
        final prefs = GetIt.instance<UserPreferences>();
        await prefs.set(UserPreferences.replaceSkipOutroWithNextUp, true);
        await prefs.set(UserPreferences.nextUpTimeout, 0);
        client.items.segments = [
          segmentJson(id: 'outro', type: 'Outro', startMs: 3000, endMs: 10000),
        ];
        final ep1Raw = <String, dynamic>{
          'Id': 'ep1',
          'Type': 'Episode',
          'SeriesId': 'series1',
          'Name': 'Episode 1',
        };
        final ep2Raw = <String, dynamic>{
          'Id': 'ep2',
          'Type': 'Episode',
          'SeriesId': 'series1',
          'Name': 'Episode 2',
          'IndexNumber': 2,
          'ParentIndexNumber': 1,
        };
        manager.blockNextAdvance = true;
        manager.queueService.setQueue([
          AggregatedItem(id: 'ep1', serverId: 'server', rawData: ep1Raw),
          AggregatedItem(id: 'ep2', serverId: 'server', rawData: ep2Raw),
        ]);
        await mountRoutedPlayer(tester);
        manager.state.setDuration(const Duration(seconds: 10));
        manager.state.setPosition(const Duration(milliseconds: 3500));
        await tester.pump();
        await tester.pump();

        expect(find.byType(NextUpOverlay), findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pumpAndSettle();

        expect(manager.finishedNextInQueueCalls, 1);
        expect(client.userLibrary.markedPlayed, isEmpty);
        expect(ep1Raw['UserData'], isNull);
        await tester.pumpWidget(const SizedBox());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });

  // Issue #1688: a resume that takes longer than the hide delay to start
  // playing left the controls up until a key was pressed.
  testWidgets('controls hide after a start slower than the hide delay', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    await tester.pump();
    expect(find.byType(Slider), findsOneWidget);

    await tester.pump(const Duration(seconds: 10));
    expect(
      find.byType(Slider),
      findsOneWidget,
      reason: 'nothing is playing yet, so the controls stay',
    );

    manager.state.setPlaying(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(find.byType(Slider), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('controls stay up while a dialog covers the player', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    await tester.pump();
    manager.state.setPlaying(true);
    await tester.pump();

    final player = tester.element(find.byType(VideoPlayerScreen));
    showDialog<void>(context: player, builder: (_) => const SizedBox());
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(find.byType(Slider), findsOneWidget);

    Navigator.of(player).pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(find.byType(Slider), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('chapters open as a row on the one playing, and seek', (
    tester,
  ) async {
    manager.queueService.setQueue([
      const AggregatedItem(
        id: 'movie',
        serverId: 'server',
        rawData: {
          'Id': 'movie',
          'RunTimeTicks': 6000000000,
          'Chapters': [
            {'Name': 'Opening', 'StartPositionTicks': 0},
            {
              'Name': 'Heist',
              'StartPositionTicks': 1200000000,
              'ImageTag': 'abc',
            },
            {
              'Name': 'Escape through the asteroid field with the cruiser behind',
              'StartPositionTicks': 3600000000,
            },
          ],
        },
      ),
    ]);
    await mountPlayer(tester);
    manager.state.setPosition(const Duration(minutes: 3));
    await tester.tap(find.byIcon(Icons.bookmark_outline_rounded));
    await tester.pumpAndSettle();

    final row = tester.widget<ListView>(
      find.descendant(of: find.byType(Dialog), matching: find.byType(ListView)),
    );
    expect(row.scrollDirection, Axis.horizontal);
    expect(Focus.of(tester.element(find.text('Heist'))).hasFocus, isTrue);
    expect(tester.widget<MarqueeText>(find.byType(MarqueeText)).text, 'Heist');
    expect(find.text('2:00'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is Image &&
            w.image is NetworkImage &&
            (w.image as NetworkImage).url ==
                'https://server/movie/chapter/1?tag=abc',
      ),
      findsOneWidget,
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      tester.widget<MarqueeText>(find.byType(MarqueeText)).text,
      startsWith('Escape'),
      reason: 'only the focused card scrolls its name',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(manager.seeks.last, const Duration(minutes: 6));

    await tester.pumpWidget(const SizedBox());
  });

  Future<void> playWithHideDelay(WidgetTester tester, int milliseconds) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.controlsHideDelay,
      milliseconds,
    );
    await mountPlayer(tester);
    manager.state.setPlaying(true);
    await tester.pump();
  }

  testWidgets('the controls stay up for the delay set in settings', (
    tester,
  ) async {
    await playWithHideDelay(tester, 3000);

    await tester.pump(const Duration(milliseconds: 2500));
    expect(find.byType(Slider), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(Slider), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a short hide delay clears the controls sooner', (tester) async {
    await playWithHideDelay(tester, 1000);

    await tester.pump(const Duration(milliseconds: 1500));
    expect(find.byType(Slider), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  group('OSD lock', () {
    final unlockPill = find.text('Long press to unlock');

    setUp(
      () => GetIt.instance<UserPreferences>().set(
        UserPreferences.osdLockEnabled,
        true,
      ),
    );

    // Issue #2378: the controls hiding on their own locked the player.
    testWidgets('the controls hide without locking', (tester) async {
      await playWithHideDelay(tester, 1000);

      await tester.pump(const Duration(milliseconds: 1500));
      expect(find.byType(Slider), findsNothing);
      expect(unlockPill, findsNothing);

      await tester.tapAt(const Offset(400, 300));
      await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
      expect(find.byType(Slider), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the lock button locks and one long press unlocks', (
      tester,
    ) async {
      await playWithHideDelay(tester, 1000);

      await tester.tap(find.byIcon(Icons.lock_outline));
      await tester.pump();
      expect(find.byType(Slider), findsNothing);
      expect(unlockPill, findsOneWidget);

      await tester.tapAt(const Offset(400, 300));
      await tester.pump(const Duration(seconds: 3));
      expect(find.byType(Slider), findsNothing, reason: 'a tap stays blocked');
      expect(unlockPill, findsOneWidget);

      await tester.longPress(unlockPill);
      await tester.pump();
      expect(find.byType(Slider), findsOneWidget);
      expect(unlockPill, findsNothing);

      await tester.pumpWidget(const SizedBox());
    });
  });

  group('dimming the controls in HDR', () {
    Future<ColorFilter?> controlsFilter(
      WidgetTester tester, {
      required int dimming,
      String range = 'HDR10',
      StreamPlayMethod method = StreamPlayMethod.directPlay,
    }) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.hdrControlsDimming,
        dimming,
      );
      manager.resolution = StreamResolutionResult(
        streamUrl: 'http://server/stream',
        mediaSourceId: 'source',
        playMethod: method,
        videoRangeType: range,
      );
      await mountPlayer(tester);
      final filters = find.ancestor(
        of: find.byType(Slider),
        matching: find.byType(ColorFiltered),
      );
      final filter = filters.evaluate().isEmpty
          ? null
          : tester.widget<ColorFiltered>(filters.first).colorFilter;
      await tester.pumpWidget(const SizedBox());
      return filter;
    }

    testWidgets('HDR dims the controls by the set amount', (tester) async {
      expect(
        await controlsFilter(tester, dimming: 50),
        const ColorFilter.mode(
          Color.fromARGB(255, 128, 128, 128),
          BlendMode.modulate,
        ),
      );
    });

    testWidgets('SDR leaves the controls alone', (tester) async {
      expect(await controlsFilter(tester, dimming: 50, range: 'SDR'), isNull);
    });

    testWidgets('nothing dims with the setting off', (tester) async {
      expect(await controlsFilter(tester, dimming: 0), isNull);
    });

    testWidgets('a transcode reaches the screen as SDR, so nothing dims', (
      tester,
    ) async {
      expect(
        await controlsFilter(
          tester,
          dimming: 50,
          method: StreamPlayMethod.transcode,
        ),
        isNull,
      );
    });
  });

  testWidgets('the clock tick rebuilds the seek bar, not the whole player', (
    tester,
  ) async {
    await mountPlayer(tester);
    manager.state.setDuration(const Duration(minutes: 10));
    await tester.pump();

    final rebuilt = <Type>[];
    debugOnRebuildDirtyWidget = (element, _) {
      rebuilt.add(element.widget.runtimeType);
    };
    try {
      await tester.pump(const Duration(seconds: 3));
    } finally {
      debugOnRebuildDirtyWidget = null;
    }

    expect(rebuilt, isNot(contains(VideoPlayerScreen)));
    expect(rebuilt, contains(ValueListenableBuilder<int>));

    await tester.pumpWidget(const SizedBox());
  });

  // Issue #1751: the unlock prompt sits at the end of the top bar, where the
  // lock button was, instead of over the middle of the picture.
  for (final direction in TextDirection.values) {
    testWidgets('locking puts the unlock prompt at the top end in $direction', (
      tester,
    ) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.osdLockEnabled,
        true,
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: const [Locale('en')],
          builder: (context, child) =>
              Directionality(textDirection: direction, child: child!),
          home: const VideoPlayerScreen(),
        ),
      );
      await tester.pump();

      // The player holds a single tap until its double-tap timeout runs out.
      await tester.tap(find.byIcon(Icons.lock_outline));
      await tester.pump(const Duration(milliseconds: 500));

      final prompt = tester.getRect(find.text('Long press to unlock'));
      final screen = tester.getRect(find.byType(VideoPlayerScreen));
      expect(prompt.top, lessThan(screen.height / 4));
      if (direction == TextDirection.ltr) {
        expect(prompt.left, greaterThan(screen.width / 2));
      } else {
        expect(prompt.right, lessThan(screen.width / 2));
      }

      await tester.pumpWidget(const SizedBox());
    });
  }

  // Issue #1804: the double-tap skip held every OSD button back until its
  // timeout ran out.
  testWidgets('a mobile OSD button answers its tap at once', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    await tester.pump();

    await tester.tap(find.byIcon(Icons.audiotrack_outlined));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Audio Track'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('keeps the audio button in a Watch Party', (tester) async {
    GetIt.instance.registerSingleton<SiloWatchPartyManager>(_InParty(manager));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    await tester.pump();

    expect(find.byIcon(Icons.audiotrack_outlined), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a mobile surface tap still waits out a double-tap skip', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    await tester.pump();
    expect(find.byType(Slider), findsOneWidget);

    await tester.tapAt(const Offset(100, 300));
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      find.byType(Slider),
      findsOneWidget,
      reason: 'a second tap could still make it a skip',
    );
    await tester.pump(kDoubleTapTimeout);
    expect(find.byType(Slider), findsNothing);

    await tester.tapAt(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(const Offset(700, 300));
    await tester.pump();
    expect(find.text('30 seconds'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.byType(Slider),
      findsNothing,
      reason: 'a double tap leaves the controls as they were',
    );

    await tester.pumpWidget(const SizedBox());
  });

  group('an iOS player left in the background', () {
    Future<void> background(WidgetTester tester) async {
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
    }

    Future<void> foreground(WidgetTester tester) async {
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      // Coming back through hidden asks for picture in picture again, which
      // waits a moment before giving up.
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> playing(WidgetTester tester, {required bool paused}) async {
      await mountRoutedPlayer(tester);
      manager.state.setDuration(const Duration(minutes: 40));
      manager.state.setPosition(const Duration(minutes: 12));
      manager.state.setPlaying(!paused);
      await tester.pump();
    }

    testWidgets('closes once it has sat paused for a while', (tester) async {
      await playing(tester, paused: true);
      await background(tester);

      await tester.pump(const Duration(seconds: 14));
      expect(manager.stopCalls, 0, reason: 'a quick app switch keeps it');
      await tester.pump(const Duration(seconds: 2));
      expect(manager.stopCalls, 1);

      await foreground(tester);
      await tester.pumpAndSettle();
      expect(find.byType(VideoPlayerScreen), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('leaves playing video alone', (tester) async {
      await playing(tester, paused: false);
      await background(tester);

      await tester.pump(const Duration(seconds: 20));
      expect(manager.stopCalls, 0);
      await foreground(tester);
      await tester.pumpWidget(const SizedBox());
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
  });

  testWidgets('direct seek cache cannot cross duplicate queue occurrences', (tester) async {
    const repeated = AggregatedItem(id: 'same', serverId: 'fixture', rawData: {'Id': 'same', 'Type': 'Movie'});
    manager.queueService.setQueue([repeated, repeated]);
    await mountPlayer(tester);
    manager.state.setDuration(const Duration(hours: 2));
    manager.state.setPosition(const Duration(minutes: 30));
    manager.state.setPlaying(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 100));
    expect(manager.seeks.last, const Duration(minutes: 30, seconds: 30));
    manager.queueService.jumpTo(1);
    manager.state.setPosition(Duration.zero);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(manager.seeks.last, const Duration(seconds: 30));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('same-occurrence session edits preserve an in-flight direct seek base', (tester) async {
    const a = AggregatedItem(id: 'a', serverId: 'server', rawData: {'Id': 'a', 'Type': 'Movie'});
    const b = AggregatedItem(id: 'b', serverId: 'server', rawData: {'Id': 'b', 'Type': 'Movie'});
    manager.queueService.setQueue([a, b]);
    await mountPlayer(tester);
    manager.state.setDuration(const Duration(hours: 2));
    manager.state.setPosition(const Duration(minutes: 30));
    manager.state.setPlaying(true);
    await tester.pump(); await tester.pump(const Duration(seconds: 10));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 100));
    final rows = manager.queueService.occurrences;
    manager.queueService.moveOccurrence(rows[1].identity, before: rows[0].identity,
      expectedRevision: manager.queueService.revision);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(manager.seeks.last, const Duration(minutes: 31));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('quick skips each move a full step', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    manager.state.setDuration(const Duration(hours: 2));
    manager.state.setPosition(const Duration(minutes: 30));
    manager.state.setPlaying(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));

    // The fake player never reports where a seek landed, like a real one in
    // the moment after it.
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect(manager.seeks, const [
      Duration(minutes: 30, seconds: 30),
      Duration(minutes: 31),
      Duration(minutes: 31, seconds: 30),
    ]);

    manager.state.setPosition(const Duration(minutes: 31, seconds: 30));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(manager.seeks.last, const Duration(minutes: 31, seconds: 20));

    // A seek that never lands stops counting after a moment.
    await tester.pump(const Duration(seconds: 3));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(manager.seeks.last, const Duration(minutes: 32));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a sideways swipe seeks only with the controls hidden', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    manager.state.setDuration(const Duration(hours: 2));
    manager.state.setPosition(const Duration(minutes: 30));
    manager.state.setPlaying(true);
    await tester.pump();

    expect(find.byType(Slider), findsOneWidget);
    await tester.timedDragFrom(
      const Offset(200, 300),
      const Offset(240, 0),
      const Duration(milliseconds: 300),
    );
    await tester.pump();
    expect(manager.seeks, isEmpty, reason: 'the seek bar is up');

    await tester.pump(const Duration(seconds: 10));
    expect(find.byType(Slider), findsNothing);

    final finger = await tester.startGesture(const Offset(200, 300));
    await finger.moveBy(const Offset(40, 0));
    await tester.pump();
    // A sweep across the 800 wide screen covers a twelfth of two hours.
    await finger.moveBy(const Offset(200, 0));
    await tester.pump();
    expect(find.text('32:30 / 2:00:00   +2:30'), findsOneWidget);
    expect(manager.seeks, isEmpty, reason: 'the seek waits for the release');

    await finger.moveBy(const Offset(-300, 0));
    await tester.pump();
    expect(find.text('28:45 / 2:00:00   -1:15'), findsOneWidget);

    await finger.up();
    await tester.pump();
    expect(manager.seeks, [const Duration(minutes: 28, seconds: 45)]);
    expect(find.textContaining('2:00:00'), findsNothing);
    expect(find.byType(Slider), findsNothing);

    // Lets the commit stop waiting for the player to land.
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(const SizedBox());
  });

  // Issue #1804: the button also waited out the debounce meant for a
  // buffering blip after a pause the viewer asked for.
  testWidgets('a pause the viewer asked for shows play at once', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    await tester.pump();
    // The playing stream delivers after the first frame, so the rebuild
    // lands on the second.
    Future<void> setPlaying(bool playing) async {
      manager.state.setPlaying(playing);
      await tester.pump();
      await tester.pump();
    }

    await setPlaying(true);
    expect(find.byIcon(Icons.pause_rounded), findsOneWidget);

    await setPlaying(false);
    expect(
      find.byIcon(Icons.pause_rounded),
      findsOneWidget,
      reason: 'a drop nobody asked for waits in case it is a blip',
    );
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byIcon(Icons.pause_rounded), findsNothing);

    await setPlaying(true);
    await manager.pause();
    await setPlaying(false);
    expect(find.byIcon(Icons.pause_rounded), findsNothing);
    expect(find.byIcon(Icons.play_arrow_rounded), findsWidgets);

    // An engine that reports its own intent is believed over the manager.
    await manager.resume();
    await setPlaying(true);
    manager.state.setPlayWhenReady(false);
    await setPlaying(false);
    expect(find.byIcon(Icons.pause_rounded), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  // Issue #1869: after a cast took over, the player's controls still drove
  // the paused copy on the phone.
  testWidgets('once cast, the controls drive the receiver', (tester) async {
    final cast = GetIt.instance<CastService>() as _Cast;
    manager.queueService.setQueue([
      const AggregatedItem(
        id: 'movie',
        serverId: 'server',
        rawData: {'Id': 'movie', 'Type': 'Movie'},
      ),
    ]);
    await mountPlayer(tester);
    manager.state.setDuration(const Duration(minutes: 10));
    manager.state.setPosition(const Duration(seconds: 20));
    manager.state.setPlaying(true);
    await tester.pump();

    await tester.tap(find.byIcon(Icons.cast));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Living Room'));
    await tester.pump();
    expect(manager.transport, ['pause'], reason: 'the phone hands off');
    manager.state.setPlaying(false);
    await tester.pumpAndSettle();
    expect(find.text('Casting to Google Cast'), findsOneWidget);

    cast.remoteStateNotifier.value = 'playing';
    cast.remotePositionNotifier.value = 60 * 10000000;
    await tester.pump();
    await tester.tap(find.byIcon(Icons.pause_rounded));
    await tester.pump();
    expect(cast.calls, ['pause']);

    cast.remoteStateNotifier.value = 'paused';
    await tester.pump();
    await tester.tap(find.byIcon(Icons.play_arrow_rounded).first);
    await tester.pump();
    expect(cast.calls, ['pause', 'play']);

    await tester.tapAt(const Offset(700, 300));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(const Offset(700, 300));
    await tester.pump();
    expect(cast.calls.last, 'seek 90s', reason: 'skips start from the cast');

    cast.activeKindNotifier.value = null;
    await tester.pumpAndSettle();
    expect(find.text('Casting to Google Cast'), findsNothing);
    expect(manager.hasTransportInterceptor, isFalse);

    await tester.pumpWidget(const SizedBox());
  });

  // Issue #985: a click plays or pauses at once and a double-click toggles
  // fullscreen, putting back what its first click did to playback.
  testWidgets('desktop click pauses and double-click toggles fullscreen', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (call) async {
        calls.add(call);
        if (call.method == 'isVisible') return true;
        return call.method.startsWith('is') ? false : null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        null,
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    manager.state.setPlaying(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(find.byType(Slider), findsNothing);

    await tester.tapAt(const Offset(100, 300));
    await tester.pump();
    expect(manager.transport, ['pause']);
    expect(find.byType(Slider), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(calls.where((c) => c.method == 'setFullScreen'), isEmpty);

    manager.transport.clear();
    await tester.tapAt(const Offset(100, 300));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(const Offset(100, 300));
    await tester.pumpAndSettle();
    expect(manager.transport, ['pause', 'resume']);
    expect(
      calls.where((c) => c.method == 'setFullScreen').map((c) => c.arguments),
      [
        {'isFullScreen': true},
      ],
    );

    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  // Issue #1305: off TV the transport sits where the paused description card
  // goes, so the card waits for the controls, which still hide while paused.
  group('play buttons', () {
    double playButtonY(WidgetTester tester) =>
        tester.getCenter(find.byIcon(Icons.play_arrow_rounded)).dy;

    testWidgets('sit in the middle of the video by default', (tester) async {
      await mountPlayer(tester);
      final height = tester.view.physicalSize.height / tester.view.devicePixelRatio;
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
      expect(playButtonY(tester), closeTo(height / 2, height * 0.1));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('dock into the bottom bar when set to', (tester) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.playerTransportPosition,
        PlayerTransportPosition.docked,
      );
      await mountPlayer(tester);
      final height = tester.view.physicalSize.height / tester.view.devicePixelRatio;
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
      expect(playButtonY(tester), greaterThan(height * 0.75));
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('paused description card', () {
    Future<void> pumpPlayer(WidgetTester tester) async {
      await GetIt.instance<UserPreferences>().set(
        UserPreferences.showDescriptionOnPause,
        true,
      );
      manager.queueService.setQueue([
        {'Name': 'Movie', 'Overview': 'A quiet story.'},
      ]);
      manager.bringup = const PlaybackBringupState(
        phase: PlaybackBringupPhase.ready,
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: const [Locale('en')],
          home: const VideoPlayerScreen(),
        ),
      );
      await tester.pump();
    }

    double cardOpacity(WidgetTester tester) => tester
        .widget<AnimatedOpacity>(
          find
              .ancestor(
                of: find.text('A quiet story.'),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        )
        .opacity;

    testWidgets('waits for the controls to hide', (tester) async {
      await pumpPlayer(tester);
      expect(find.byType(Slider), findsOneWidget);
      expect(cardOpacity(tester), 0);

      await tester.pump(const Duration(seconds: 10));
      expect(find.byType(Slider), findsNothing);
      expect(cardOpacity(tester), 1);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('waits for the controls to hide on a TV too', (tester) async {
      PlatformDetection.setTvMode(true);
      addTearDown(() => PlatformDetection.setTvMode(false));
      await pumpPlayer(tester);
      expect(cardOpacity(tester), 0);

      await tester.pump(const Duration(seconds: 10));
      expect(cardOpacity(tester), 1);
      expect(find.text('PAUSED'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('keeps its size whatever the text scale', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpPlayer(tester);
      await tester.pump(const Duration(seconds: 10));

      final paused = tester.widget<RichText>(
        find.descendant(
          of: find.text('PAUSED'),
          matching: find.byType(RichText),
        ),
      );
      expect(paused.textScaler, TextScaler.noScaling);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('shows as soon as playback pauses', (tester) async {
      await pumpPlayer(tester);
      manager.state.setPlaying(true);
      await tester.pump();
      await tester.pump();
      expect(find.byType(Slider), findsOneWidget);

      // A drop the viewer didn't ask for reads as a pause after 200 ms.
      manager.state.setPlaying(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(Slider), findsNothing);
      expect(cardOpacity(tester), 1);

      await tester.pumpWidget(const SizedBox());
    });
  });

  // Issue #1305: with the controls hidden, a keyboard seek only shows how far
  // it went.
  testWidgets('arrow keys seek without bringing the controls up', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: const [Locale('en')],
        home: const VideoPlayerScreen(),
      ),
    );
    manager.state.setPlaying(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(find.byType(Slider), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(find.byType(Slider), findsNothing);
    expect(find.text('30 seconds'), findsOneWidget);

    await tester.pump(const Duration(seconds: 1));
    expect(find.text('30 seconds'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  // Issue #2111: the remote's own subtitle and audio buttons open those menus,
  // and a second press closes them.
  group('remote subtitle and audio buttons', () {
    setUp(() => PlatformDetection.setTvMode(true));
    tearDown(() => PlatformDetection.setTvMode(false));

    Future<void> mountEpisode(
      WidgetTester tester,
      List<Map<String, Object>> streams,
    ) async {
      manager.queueService.setQueue([
        AggregatedItem(
          id: 'ep1',
          serverId: 'server',
          rawData: {'Id': 'ep1', 'Type': 'Episode', 'MediaStreams': streams},
        ),
      ]);
      await mountPlayer(tester);
    }

    testWidgets('open their menus and close them again', (tester) async {
      await mountEpisode(tester, [
        {'Type': 'Audio', 'Index': 1},
        {'Type': 'Subtitle', 'Index': 2},
      ]);

      await tester.sendKeyEvent(LogicalKeyboardKey.closedCaptionToggle);
      await tester.pumpAndSettle();
      expect(find.text('Subtitle Track'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.closedCaptionToggle);
      await tester.pumpAndSettle();
      expect(find.text('Subtitle Track'), findsNothing);

      // The test keyboard has no physical key for it, so any stands in.
      await tester.sendKeyEvent(
        LogicalKeyboardKey.mediaAudioTrack,
        physicalKey: PhysicalKeyboardKey.f12,
      );
      await tester.pumpAndSettle();
      expect(find.text('Audio Track'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the subtitle one does nothing with no subtitles', (
      tester,
    ) async {
      await mountEpisode(tester, [
        {'Type': 'Audio', 'Index': 1},
      ]);

      await tester.sendKeyEvent(LogicalKeyboardKey.closedCaptionToggle);
      await tester.pumpAndSettle();
      expect(find.text('Subtitle Track'), findsNothing);

      await tester.pumpWidget(const SizedBox());
    });
  });

  // Issue #1335: S, or Enter while the skip button shows, skips the intro.
  for (final key in [LogicalKeyboardKey.keyS, LogicalKeyboardKey.enter]) {
    testWidgets('${key.keyLabel} skips the intro on offer', (tester) async {
      client.items.segments = [
        segmentJson(id: 'intro', type: 'Intro', startMs: 0, endMs: 90000),
      ];
      manager.queueService.setQueue([
        AggregatedItem(
          id: 'ep1',
          serverId: 'server',
          rawData: const {'Id': 'ep1', 'Type': 'Episode'},
        ),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: const [Locale('en')],
          home: const VideoPlayerScreen(),
        ),
      );
      manager.state.setPlaying(true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 10));
      expect(find.byType(Slider), findsNothing);

      manager.state.setPosition(const Duration(seconds: 5));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Skip'), findsOneWidget);

      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(manager.seeks, [const Duration(seconds: 90)]);
      expect(manager.transport, isEmpty);

      await tester.pumpWidget(const SizedBox());
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }

  // With nothing queued after it, skipping the credits closed the player even
  // when they end well before the file does, so a scene after them was never
  // shown.
  testWidgets('an automatic credits skip plays what follows the credits', (
    tester,
  ) async {
    await GetIt.instance<UserPreferences>().set(
      UserPreferences.mediaSegmentActions,
      'outro:skip',
    );
    client.items.segments = [
      segmentJson(id: 'credits', type: 'Outro', startMs: 3000, endMs: 4000),
      segmentJson(id: 'end', type: 'Outro', startMs: 12000, endMs: 15000),
    ];
    manager.queueService.setQueue([
      AggregatedItem(
        id: 'ep1',
        serverId: 'server',
        rawData: <String, dynamic>{'Id': 'ep1', 'Type': 'Episode'},
      ),
    ]);
    await mountRoutedPlayer(tester);
    manager.state.setDuration(const Duration(seconds: 20));

    manager.state.setPosition(const Duration(milliseconds: 3500));
    await tester.pump();
    expect(manager.seeks, [const Duration(seconds: 4)]);
    expect(manager.stopCalls, 0);
    expect(find.byType(VideoPlayerScreen), findsOneWidget);

    // Credits that end 5 seconds before the end still close the player.
    manager.state.setPosition(const Duration(milliseconds: 12500));
    await tester.pumpAndSettle();
    expect(manager.seeks, [const Duration(seconds: 4)]);
    expect(find.byType(VideoPlayerScreen), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Skip on the credits plays what follows them', (tester) async {
    PlatformDetection.setTvMode(true);
    addTearDown(() => PlatformDetection.setTvMode(false));
    client.items.segments = [
      segmentJson(id: 'credits', type: 'Outro', startMs: 3000, endMs: 6000),
    ];
    manager.queueService.setQueue([
      AggregatedItem(
        id: 'ep1',
        serverId: 'server',
        rawData: <String, dynamic>{'Id': 'ep1', 'Type': 'Episode'},
      ),
    ]);
    await mountRoutedPlayer(tester);
    manager.state.setDuration(const Duration(seconds: 12));

    manager.state.setPosition(const Duration(milliseconds: 3500));
    await tester.pump();
    await tester.pump();
    expect(find.byType(SkipSegmentOverlay), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(manager.seeks, [const Duration(seconds: 6)]);
    expect(manager.stopCalls, 0);
    expect(find.byType(VideoPlayerScreen), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
