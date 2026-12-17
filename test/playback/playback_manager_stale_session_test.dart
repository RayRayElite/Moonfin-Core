import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/services/carplay_service.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/playback/audio_handler.dart';
import 'package:moonfin/playback/media_browse_service.dart';
import 'package:moonfin/playback/last_playback_session_store.dart';
import 'package:moonfin/playback/local_first_media_stream_resolver.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';
import 'package:server_core/server_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';

class _TestBackend extends Fake implements PlayerBackend {
  final _errors = StreamController<Map<String, dynamic>>.broadcast();
  Completer<void>? playGate;
  Completer<void>? pauseGate;
  Completer<void>? pauseStarted;
  Completer<void>? resumeGate;
  Completer<void>? resumeStarted;
  bool applyCapturedAutoPlayAfterOpen = false;
  Completer<bool>? liveEdgeGate;
  int resumeLiveEdgeCalls = 0;
  final List<String> playedUrls = <String>[];
  final List<Duration> startPositions = <Duration>[];
  final List<Map<String, dynamic>> playedPayloads = <Map<String, dynamic>>[];
  int stopCalls = 0;
  int? gateStopAt;
  int? throwOnStopCount;
  Completer<void>? stopGate;
  Completer<void>? stopEntered;
  bool playing = false;
  Duration currentPosition = Duration.zero;
  void Function(int playCount)? onPlay;
  int? throwOnPlayCount;

  @override
  Future<void> pause() async {
    playing = false;
    pauseStarted?.complete();
    final gate = pauseGate;
    if (gate != null) {
      pauseGate = null;
      await gate.future;
    }
  }

  @override
  Future<void> resume() async {
    final gate = resumeGate;
    if (gate != null) {
      resumeGate = null;
      resumeStarted?.complete();
      await gate.future;
    }
    playing = true;
  }

  @override
  Duration get position => currentPosition;

  Duration mediaDuration = const Duration(minutes: 30);

  @override
  Duration get duration =>
      playing ? mediaDuration : Duration.zero;

  @override
  Duration get buffer => Duration.zero;

  @override
  Future<void> seekTo(Duration position) async => currentPosition = position;

  @override
  bool get isPlaying => playing;

  @override
  double get playbackSpeed => 1.0;

  @override
  bool get isBuffering => false;

  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();

  @override
  Stream<Duration> get durationStream => const Stream<Duration>.empty();

  @override
  Stream<Duration> get bufferStream => const Stream<Duration>.empty();

  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();

  @override
  Stream<bool> get bufferingStream => const Stream<bool>.empty();

  final _completed = StreamController<bool>.broadcast(sync: true);

  @override
  Stream<bool> get completedStream => _completed.stream;

  void emitCompleted([bool value = true]) => _completed.add(value);

  @override
  Stream<Map<String, dynamic>>? get errorStream => _errors.stream;

  void emitError(Map<String, dynamic> event) => _errors.add(event);

  @override
  bool get supportsRuntimeTrackSelection => false;

  @override
  bool get canRenderBitmapSubtitles => false;

  @override
  bool get requiresStartupMediaReadyCheck => false;

  @override
  bool get nativelyHandlesStartPosition => true;

  @override
  Map<String, dynamic> getDeviceProfile({
    bool useProgressiveTranscode = false,
  }) => <String, dynamic>{};

  @override
  Future<void> play(
    dynamic mediaItem, {
    Duration startPosition = Duration.zero,
  }) async {
    final payload = mediaItem as Map<String, dynamic>;
    playedUrls.add(payload['url'] as String);
    playedPayloads.add(Map<String, dynamic>.from(payload));
    onPlay?.call(playedUrls.length);
    if (throwOnPlayCount == playedUrls.length) {
      throw StateError('test backend play failure');
    }
    startPositions.add(startPosition);
    currentPosition = startPosition;
    playing = payload['autoPlay'] as bool? ?? true;
    // Holds the first play open so a test can land an error while the manager
    // is still waiting for media. Later plays run straight through.
    final gate = playGate;
    if (gate != null) {
      playGate = null;
      await gate.future;
      if (applyCapturedAutoPlayAfterOpen) {
        playing = payload['autoPlay'] as bool? ?? true;
      }
    }
  }

  // Runs inside stop(), standing in for a dying player's late events.
  void Function()? onStop;

  @override
  Future<void> stop() async {
    stopCalls++;
    playing = false;
    onStop?.call();
    if (stopGate != null && (gateStopAt == null || gateStopAt == stopCalls)) {
      final gate = stopGate!;
      stopGate = null;
      stopEntered?.complete();
      await gate.future;
    }
    if (throwOnStopCount == stopCalls) throw StateError('fixture cleanup failed');
  }

  @override
  Future<bool> resumeLiveEdge() async {
    resumeLiveEdgeCalls++;
    final gate = liveEdgeGate;
    if (gate != null) {
      liveEdgeGate = null;
      return gate.future;
    }
    return false;
  }

  @override
  Future<void> setSubtitleRendererMode(SubtitleRendererMode mode) async {}

  Future<void> setRepeatMode(RepeatMode mode) async {}

  @override
  Future<void> waitForTracksReady() async {}
  @override
  Future<void> setAudioTrack(int trackId) async {}
  @override
  Future<void> disableSubtitleTrack() async {}
  @override
  bool get supportsDirectPlayAudioSwitch => false;
  @override
  bool get demuxesEmbeddedSubtitles => true;

  @override
  void dispose() {
    _errors.close();
    _completed.close();
  }
}

class _SeekableTestBackend extends _TestBackend {
  @override
  Future<void> seekTo(Duration position) async {
    currentPosition = position;
  }
}

/// Media of a chosen length. [finish] ends it the way Media3 does with its
/// own repeat off: the clock reaches the duration, playback stops, then the
/// completion arrives.
class _ClipBackend extends _SeekableTestBackend {
  _ClipBackend(this.clip);

  final Duration clip;

  @override
  Duration get duration => clip;

  void finish({Duration? at}) {
    currentPosition = at ?? clip;
    playing = false;
    emitCompleted();
  }
}

class _TestResolver extends MediaStreamResolver {
  int calls = 0;
  Completer<void>? resolveGate;
  Completer<void>? resolveEntered;
  final List<String?> requestedMediaSourceIds = <String?>[];
  final List<int?> requestedStartTicks = <int?>[];
  final List<bool> requestedDirectPlay = <bool>[];
  final List<bool> requestedDirectStream = <bool>[];
  StreamPlayMethod playMethod = StreamPlayMethod.directStream;
  bool isLocalMedia = false;
  List<Map<String, dynamic>> mediaStreams = const [];

  @override
  Future<StreamResolutionResult> resolve(
    dynamic mediaItem, {
    Map<String, dynamic>? deviceProfile,
    int? maxStreamingBitrate,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    int? startTimeTicks,
    String? mediaSourceId,
    bool pinMediaSource = false,
    bool enableDirectPlay = true,
    bool enableDirectStream = true,
    bool enableTranscoding = true,
  }) async {
    calls++;
    if (resolveEntered?.isCompleted == false) resolveEntered!.complete();
    final gate = resolveGate;
    if (gate != null) {
      resolveGate = null;
      await gate.future;
    }
    requestedMediaSourceIds.add(mediaSourceId);
    requestedStartTicks.add(startTimeTicks);
    requestedDirectPlay.add(enableDirectPlay);
    requestedDirectStream.add(enableDirectStream);
    final type = mediaItem is Map ? mediaItem['Type'] : (mediaItem as AggregatedItem).type;
    final isLive = type == 'TvChannel' || type == 'LiveTvChannel';
    return StreamResolutionResult(
      streamUrl: 'https://example.test/session-$calls',
      mediaSourceId: 'source-$calls',
      liveStreamId: isLive ? 'live-$calls' : null,
      playSessionId: 'session-$calls',
      playMethod: playMethod,
      isLocalMedia: isLocalMedia,
      mediaStreams: mediaStreams,
    );
  }
}

class _ProgressRequest {
  _ProgressRequest(this.index, this.sessionId, this.events);

  final int index;
  final String? sessionId;
  final List<String> events;
  final Completer<void> completer = Completer<void>();

  Future<void> get future => completer.future.then((_) {
    events.add('progress:$sessionId:$index');
  });
}

class _BlockingAudioOwner extends AudioOwnable {
  final Completer<void> gate = Completer<void>();
  int calls = 0;

  @override
  AudioProducer get audioProducerId => AudioProducer.game;

  @override
  Future<void> onAudioRevoked(RevokeReason reason) async {
    calls++;
    if (calls == 2) await gate.future;
  }
}

class _TestService implements PlayerService {
  _TestService({this.stallProgress = false});

  final bool stallProgress;
  Duration? lastStopPosition;
  final List<String> events = <String>[];
  final List<_ProgressRequest> progressRequests = <_ProgressRequest>[];
  final reportedVolumes = <(int?, bool?)>[];
  final stoppedItemIds = <String>[];
  final List<StreamResolutionResult> stoppedResolutions =
      <StreamResolutionResult>[];
  final List<Duration> stoppedPositions = <Duration>[];
  final List<StreamResolutionResult> transcodingStops =
      <StreamResolutionResult>[];

  @override
  Future<void> onPlaybackStart(
    dynamic mediaItem,
    StreamResolutionResult resolution, {
    int? positionTicks,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
  }) async {
    events.add('start:${resolution.playSessionId}');
  }

  @override
  Future<void> onPlaybackProgress(
    dynamic mediaItem,
    StreamResolutionResult resolution,
    Duration position, {
    bool isPaused = false,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    int? volumeLevel,
    bool? isMuted,
  }) {
    reportedVolumes.add((volumeLevel, isMuted));
    if (!stallProgress) {
      events.add('progress:${resolution.playSessionId}:immediate');
      return Future<void>.value();
    }
    final request = _ProgressRequest(
      progressRequests.length,
      resolution.playSessionId,
      events,
    );
    progressRequests.add(request);
    return request.future;
  }

  @override
  Future<void> onPlaybackStop(
    dynamic mediaItem,
    StreamResolutionResult resolution,
    Duration position, {
    bool releaseLiveStream = true,
  }) async {
    events.add('stop:${resolution.playSessionId}');
    stoppedItemIds.add(mediaItem is Map ? mediaItem['Id'].toString() : mediaItem.toString());
    lastStopPosition = position;
    stoppedResolutions.add(resolution);
    stoppedPositions.add(position);
  }

  @override
  Future<void> closeLiveStream(String liveStreamId) async {}

  @override
  Future<void> stopTranscoding(StreamResolutionResult resolution) async {
    transcodingStops.add(resolution);
  }

  @override
  void dispose() {}
}

PlaybackManager _manager(
  _TestBackend backend,
  _TestResolver resolver,
  _TestService service,
) => PlaybackManager()
  ..setBackend(backend)
  ..setResolver(resolver)
  ..setPlayerService(service);

class _CallerClient extends Fake implements MediaServerClient {}
class _CallerFactory extends Fake implements MediaServerClientFactory {
  @override
  MediaServerClient? getClientIfExists(String serverId) => _CallerClient();
}
class _CallerBrowse extends Fake implements MediaBrowseService {
  @override
  List<String> dropRecents() => const [];
}
class _CallerStore extends Fake implements LastPlaybackSessionStore {
  @override
  Future<void> save(LastPlaybackSession session) async {}
}
class _CallerDownloads extends Fake implements OfflineStreamResolver {
  @override
  Future<OfflineStreamResult?> resolve(String itemId, {bool Function(String)? matchesServer}) async => OfflineStreamResult(
    url: '/fixture/$itemId.mp3', mediaSourceId: itemId,
    mediaStreams: const [{'Type': 'Audio', 'Index': 0, 'Codec': 'mp3'}],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('playlist checkpoints follow ready playback and ignore standalone starts', () async {
    final backend = _TestBackend();
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    final events = <(PlaylistPlaybackEvent, Duration)>[];
    manager.onPlaylistPlayback = (event, owner, position) async {
      events.add((event, position));
    };
    const origin = PlaylistQueueOrigin(playlistId: 'p', serverId: 's', userId: 'u');
    final item = {'Id': 'a', 'Type': 'Movie'};
    await manager.playItems([item], source: origin);
    backend.currentPosition = const Duration(seconds: 19);
    await manager.pause();
    await manager.stop();
    await manager.playItems([item]);
    await manager.stop();
    expect(events, [
      (PlaylistPlaybackEvent.ready, Duration.zero),
      (PlaylistPlaybackEvent.checkpoint, const Duration(seconds: 19)),
      (PlaylistPlaybackEvent.departing, const Duration(seconds: 19)),
    ]);
  });
  test('playlist launch plays the selected saved occurrence at its own time', () async {
    final backend = _TestBackend();
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    final duplicate = {'Id': 'a', 'Type': 'Movie'};
    final middle = {'Id': 'b', 'Type': 'Movie'};
    const origin = PlaylistQueueOrigin(playlistId: 'p', serverId: 's', userId: 'u');
    await manager.playItems(
      [duplicate, middle, duplicate],
      source: origin,
      startPosition: const Duration(seconds: 42),
      playlistOrder: PlaylistPlaybackOrder(
        active: [2, 0, 1],
        original: [1, 0, 2],
        occurrence: 0,
        shuffled: true,
        repeat: RepeatMode.repeatAll,
      ),
    );
    expect(backend.startPositions, [const Duration(seconds: 42)]);
    expect(manager.queueService.currentItem, same(duplicate));
    expect(manager.queueService.currentIndex, 1);
    expect(manager.queueService.repeatMode, RepeatMode.repeatAll);
    expect(manager.queueService.isShuffled, isTrue);
    manager.queueService.toggleShuffle();
    expect(manager.queueService.items, [middle, duplicate, duplicate]);
    expect(manager.queueService.currentIndex, 1);
  });
  group('playlist session events', () {
    const origin = PlaylistQueueOrigin(playlistId: 'p', serverId: 's', userId: 'u');
    PlaylistPlaybackOrder single(RepeatMode repeat) => PlaylistPlaybackOrder(
      active: const [0], original: const [0], occurrence: 0, shuffled: false, repeat: repeat);

    ({PlaybackManager manager, _TestBackend backend, List<(PlaylistPlaybackEvent, Object)> events})
        setUpManager() {
      final backend = _TestBackend();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      final events = <(PlaylistPlaybackEvent, Object)>[];
      manager.onPlaylistPlayback = (event, owner, position) async => events.add((event, owner));
      return (manager: manager, backend: backend, events: events);
    }

    test('a restored Repeat One session yields to Play Now during teardown', () async {
      final s = setUpManager();
      var now = DateTime.utc(2026, 12, 4);
      s.manager.clock = () => now;
      await s.manager.playItems([
        {'Id': 'saved', 'Type': 'Episode'},
      ], source: origin, playlistOrder: single(RepeatMode.repeatOne));
      s.events.clear();
      final gate = Completer<void>();
      s.backend
        ..stopGate = gate
        ..stopEntered = Completer<void>();
      now = now.add(const Duration(seconds: 10));
      s.backend.currentPosition = s.backend.mediaDuration;
      s.manager.state.setPosition(s.backend.currentPosition);
      s.backend.emitCompleted();
      await s.backend.stopEntered!.future;
      final incoming = {'Id': 'other', 'Type': 'Movie'};
      final replacement = s.manager.playItems([incoming]);
      gate.complete();
      await replacement;
      await pumpEventQueue();
      expect(s.events.map((e) => e.$1), [PlaylistPlaybackEvent.checkpoint]);
      expect(s.manager.queueService.origin, isNull);
      expect(s.manager.queueService.currentItem, same(incoming));
      expect(s.manager.queueService.repeatMode, RepeatMode.none);
      expect(s.manager.state.repeatMode, RepeatMode.none);
      expect(s.backend.playedUrls, hasLength(2));
    });

    for (final repeat in RepeatMode.values) {
      test('natural end of the last occurrence with ${repeat.name}', () async {
        final s = setUpManager();
        var now = DateTime.utc(2026, 12, 4);
        s.manager.clock = () => now;
        await s.manager.playItems([{'Id': 'a', 'Type': 'Episode'}], source: origin,
            playlistOrder: single(repeat));
        now = now.add(const Duration(seconds: 10));
        s.backend.currentPosition = const Duration(minutes: 30);
        s.manager.state.setPosition(const Duration(minutes: 30));
        s.backend.emitCompleted();
        await Future<void>.delayed(Duration.zero);
        final completions = s.events.where((e) => e.$1 == PlaylistPlaybackEvent.completed);
        expect(completions, hasLength(repeat == RepeatMode.none ? 1 : 0));
      });
    }

    for (final last in [true, false]) {
      test('an item ending with auto-advance off saves the playlist (last=$last)', () async {
        final s = setUpManager();
        var now = DateTime.utc(2026, 12, 4);
        s.manager.clock = () => now;
        await s.manager.playItems(
          [{'Id': 'a', 'Type': 'Episode'}, {'Id': 'b', 'Type': 'Episode'}],
          source: origin, startIndex: last ? 1 : 0);
        s.manager.autoAdvanceEnabled = false;
        s.events.clear();
        now = now.add(const Duration(seconds: 10));
        s.backend.currentPosition = const Duration(minutes: 30);
        s.manager.state.setPosition(const Duration(minutes: 30));
        s.backend.emitCompleted();
        await Future<void>.delayed(Duration.zero);
        expect(s.events.map((e) => e.$1), [
          last ? PlaylistPlaybackEvent.completed : PlaylistPlaybackEvent.checkpoint,
        ]);
      });
    }

    for (final early in [Duration.zero, const Duration(milliseconds: 100), const Duration(seconds: 10)]) {
      test('premature final EOF preserves the checkpoint with auto-advance off ($early)', () async {
        final s = setUpManager();
        var now = DateTime.utc(2026, 12, 4);
        s.manager.clock = () => now;
        await s.manager.playItems([{'Id': 'a', 'Type': 'Episode'}], source: origin);
        s.manager.autoAdvanceEnabled = false;
        s.events.clear();
        now = now.add(early);
        final position = early < const Duration(seconds: 5)
            ? const Duration(minutes: 30) : const Duration(minutes: 2);
        s.backend.currentPosition = position;
        s.manager.state.setPosition(position);
        s.backend.emitCompleted();
        await Future<void>.delayed(Duration.zero);
        expect(s.events.map((e) => e.$1), [PlaylistPlaybackEvent.checkpoint]);
      });
    }

    for (final autoAdvance in [false, true]) {
      test('a short finale can complete during startup (autoAdvance=$autoAdvance)', () async {
        final s = setUpManager();
        var now = DateTime.utc(2026, 12, 4);
        s.manager.clock = () => now;
        s.backend.mediaDuration = const Duration(seconds: 2);
        await s.manager.playItems([{'Id': 'a', 'Type': 'Movie'}], source: origin);
        s.manager.autoAdvanceEnabled = autoAdvance;
        s.events.clear();
        now = now.add(const Duration(seconds: 2));
        s.backend.currentPosition = const Duration(seconds: 2);
        s.manager.state.setPosition(const Duration(seconds: 2));
        s.backend.emitCompleted();
        await Future<void>.delayed(Duration.zero);
        expect(s.events.map((e) => e.$1), [PlaylistPlaybackEvent.completed]);
      });
    }

    test('opening time is not playback progress for a nearly finished resume', () async {
      final s = setUpManager();
      var now = DateTime.utc(2026, 12, 4);
      s.manager.clock = () => now;
      s.backend.mediaDuration = const Duration(seconds: 2);
      s.backend.onPlay = (_) => now = now.add(const Duration(seconds: 8));
      await s.manager.playItems([{'Id': 'a', 'Type': 'Movie'}], source: origin,
        startPosition: const Duration(milliseconds: 1900));
      s.manager.autoAdvanceEnabled = false;
      s.events.clear();
      s.backend.currentPosition = const Duration(seconds: 2);
      s.manager.state.setPosition(const Duration(seconds: 2));
      s.backend.emitCompleted();
      await Future<void>.delayed(Duration.zero);
      expect(s.events.map((e) => e.$1), [PlaylistPlaybackEvent.checkpoint]);
    });

    test('a playlist finale never fetches or plays the next season', () async {
      final s = setUpManager();
      var now = DateTime.utc(2026, 12, 4);
      s.manager.clock = () => now;
      var seasonRequests = 0;
      s.manager.setNextSeasonItemsProvider((_, _, _) async {
        seasonRequests++;
        return [{'Id': 'next', 'Type': 'Episode'}];
      });
      await s.manager.playItems([{'Id': 'finale', 'Type': 'Episode'}], source: origin);
      now = now.add(const Duration(seconds: 10));
      s.backend.currentPosition = const Duration(minutes: 30);
      s.manager.state.setPosition(const Duration(minutes: 30));
      s.backend.emitCompleted();
      await Future<void>.delayed(Duration.zero);
      expect(seasonRequests, 0);
      expect(s.backend.playedUrls, hasLength(1));
      expect(s.events.where((e) => e.$1 == PlaylistPlaybackEvent.completed), hasLength(1));
    });

    test('a stop that keeps the queue still saves the ready occurrence', () async {
      final s = setUpManager();
      final item = {'Id': 'a', 'Type': 'Movie'};
      await s.manager.playItems([item], source: origin);
      s.events.clear();
      s.backend.currentPosition = const Duration(seconds: 33);
      expect(await s.manager.stopForBackground(item), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(s.events.map((e) => e.$1), [PlaylistPlaybackEvent.checkpoint]);
      // Ownership is released, so a later capture has nothing to save.
      await s.manager.checkpointPlaylistPlayback();
      expect(s.events, hasLength(1));
    });

    for (final fresh in [true, false]) {
      test('a blocked occurrence elsewhere in the queue (fresh=$fresh)', () async {
        final s = setUpManager();
        s.manager.setContentRefusal(queueFilter: (item) => item['Id'] == 'blocked');
        final items = [
          {'Id': 'a', 'Type': 'Movie'},
          {'Id': 'blocked', 'Type': 'Movie'},
          {'Id': 'c', 'Type': 'Movie'},
        ];
        await s.manager.playItems(items, source: origin,
            playlistOrder: PlaylistPlaybackOrder(active: const [2, 1, 0],
                original: const [0, 1, 2], occurrence: 2, shuffled: true,
                repeat: RepeatMode.none, fresh: fresh));
        if (fresh) {
          // Dropped from both orders, as Play drops it.
          expect(s.manager.queueService.items, [items[2], items[0]]);
          s.manager.queueService.toggleShuffle();
          expect(s.manager.queueService.items, [items[0], items[2]]);
        } else {
          // A saved session is refused rather than silently losing an occurrence.
          expect(s.manager.queueService.length, 0);
        }
      });
    }

    test('fresh Shuffle keeps the viewer repeat mode', () {
      expect(PlaylistPlaybackOrder.freshShuffle(3, repeat: RepeatMode.repeatAll).repeat,
          RepeatMode.repeatAll);
    });

    test('the departing capture still sees the live queue', () async {
      final s = setUpManager();
      int? queued;
      s.manager.onPlaylistPlayback = (event, owner, position) async {
        if (event == PlaylistPlaybackEvent.departing) queued = s.manager.queueService.length;
      };
      await s.manager.playItems(
        [{'Id': 'a', 'Type': 'Movie'}, {'Id': 'b', 'Type': 'Movie'}], source: origin);
      await s.manager.stop(userInitiated: true);
      expect(queued, 2);
    });

    test('a failed start never raises ready, so it cannot replace a checkpoint', () async {
      final s = setUpManager();
      s.backend.onPlay = (_) => throw StateError('every open fails');
      try {
        await s.manager.playItems([{'Id': 'a', 'Type': 'Movie'}], source: origin);
      } catch (_) {}
      await s.manager.stop();
      expect(s.events, isEmpty);
    });

    test('each launch gets its own owner and a caller owner is passed through', () async {
      final s = setUpManager();
      final restore = Object();
      await s.manager.playItems([{'Id': 'a', 'Type': 'Movie'}], source: origin,
          playlistSessionOwner: restore);
      await s.manager.playItems([{'Id': 'a', 'Type': 'Movie'}], source: origin);
      final readies = [for (final e in s.events) if (e.$1 == PlaylistPlaybackEvent.ready) e.$2];
      expect(readies, hasLength(2));
      expect(readies.first, same(restore));
      expect(readies.last, isNot(same(restore)));
      // The departing capture of the first launch belongs to the first owner.
      final departing = [for (final e in s.events)
        if (e.$1 == PlaylistPlaybackEvent.departing) e.$2];
      expect(departing, [same(restore)]);
    });

    test('seek, mode toggles and queue edits checkpoint the owned playlist', () async {
      final s = setUpManager();
      await s.manager.playItems(
        [{'Id': 'a', 'Type': 'Movie'}, {'Id': 'b', 'Type': 'Movie'}, {'Id': 'c', 'Type': 'Movie'}],
        source: origin);
      s.events.clear();
      await s.manager.seekTo(const Duration(seconds: 30));
      s.manager.toggleRepeat();
      s.manager.toggleShuffle();
      final rows = s.manager.queueService.occurrences;
      final other = rows.firstWhere((row) =>
          !identical(row.identity, s.manager.queueService.currentOccurrenceIdentity));
      expect(s.manager.tryRemoveQueueOccurrence(other.identity,
          expectedRevision: s.manager.queueService.revision), isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(s.events.map((e) => e.$1),
          everyElement(PlaylistPlaybackEvent.checkpoint));
      expect(s.events, hasLength(4));
    });

    test('a queue without a playlist origin never checkpoints', () async {
      final s = setUpManager();
      await s.manager.playItems([{'Id': 'a', 'Type': 'Movie'}]);
      await s.manager.pause();
      await s.manager.seekTo(const Duration(seconds: 3));
      await s.manager.stop();
      expect(s.events, isEmpty);
    });
  });
  for (final boundary in ['failureCleanup', 'recoveryDecision']) {
    test('stale queue occurrence retires after awaited $boundary', () async {
      final backend = _TestBackend()..throwOnPlayCount = 1;
      final entered = Completer<void>();
      final stopGate = Completer<void>();
      final decision = Completer<PlaybackStartupRecoveryDecision>();
      final service = _TestService();
      final manager = _manager(backend, _TestResolver(), service);
      addTearDown(manager.dispose);
      if (boundary == 'failureCleanup') {
        backend.gateStopAt = 2;
        backend.stopGate = stopGate;
        backend.stopEntered = entered;
      } else {
        manager.setStartupRecoveryDecider((_) {
          entered.complete();
          return decision.future;
        });
      }
      final a = {'Id': 'a', 'Type': 'Movie'};
      final b = {'Id': 'b', 'Type': 'Movie'};
      final c = {'Id': 'c', 'Type': 'Movie'};
      manager.queueService.setQueue([a, b, c]);
      final pending = manager.tryPlayFromQueue(1);
      await entered.future;
      manager.queueService.removeAt(1);
      if (boundary == 'failureCleanup') {
        stopGate.complete();
      } else {
        decision.complete(PlaybackStartupRecoveryDecision.retryWithTranscode);
      }
      expect(await pending, isFalse);
      expect(service.stoppedItemIds, ['b']);
      expect(manager.bringupState.phase, PlaybackBringupPhase.idle);
      expect(await manager.tryPlayFromQueue(1), isTrue);
      expect(service.stoppedResolutions.where((r) => r.playSessionId == 'session-1'), hasLength(1));
    });
  }


  for (final recursion in ['clientTranscode', 'trackMatch']) {
    test('stale pre-binding $recursion resolution is retired before recursion', () async {
      final backend = _TestBackend();
      final resolver = _TestResolver()..resolveGate = Completer<void>()..resolveEntered = Completer<void>();
      final service = _TestService();
      final manager = _manager(backend, resolver, service);
      addTearDown(manager.dispose);
      if (recursion == 'clientTranscode') {
        manager.setTranscodeSelector((_) => 'fixture capability');
      } else {
        resolver.playMethod = StreamPlayMethod.transcode;
        resolver.mediaStreams = const [{'Type': 'Audio', 'Index': 1, 'Codec': 'aac'}];
        manager.audioTrackSelector = (_, _) => 1;
      }
      final a = {'Id': 'a', 'Type': 'Movie'};
      final b = {'Id': 'b', 'Type': 'Movie'};
      final c = {'Id': 'c', 'Type': 'Movie'};
      manager.queueService.setQueue([a, b, c]);
      final gate = resolver.resolveGate!;
      final pending = manager.tryPlayFromQueue(1);
      await resolver.resolveEntered!.future;
      manager.queueService.removeAt(1);
      gate.complete();
      expect(await pending, isFalse);
      expect(backend.playedUrls, isEmpty);
      expect(service.stoppedItemIds, ['b']);
      expect(service.stoppedResolutions, hasLength(1));
      expect(manager.bringupState.phase, PlaybackBringupPhase.idle);
      expect(await manager.tryPlayFromQueue(1), isTrue);
      expect(service.stoppedResolutions.where((r) => r.playSessionId == 'session-1'), hasLength(1));
    });
  }


  for (final caller in ['mediaSession', 'CarPlay']) {
    for (final type in ['Audio', 'Book']) {
      for (final downloaded in [false, true]) {
        test('$caller $type queue selection survives busy navigation downloaded=$downloaded', () async {
          debugDefaultTargetPlatformOverride = TargetPlatform.windows;
          final backend = _TestBackend()..stopGate = Completer<void>()
            ..stopEntered = Completer<void>()..gateStopAt = 1;
          final resolver = _TestResolver();
          final manager = _manager(backend, resolver, _TestService());
          if (downloaded) {
            manager.setResolver(LocalFirstMediaStreamResolver(inner: resolver, offline: _CallerDownloads()));
          }
          final items = [for (final id in ['a', 'b', 'c']) AggregatedItem(
            id: id, serverId: 'fixture', rawData: {'Id': id, 'Type': type, 'MediaType': 'Audio', 'Name': id})];
          manager.queueService.setQueue(items);
          MoonfinAudioHandler? audio;
          CarPlayService? car;
          const channel = MethodChannel('com.moonfin/carplay');
          const codec = StandardMethodCodec();
          final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          messenger.setMockMethodCallHandler(channel, (_) async => null);
          addTearDown(() async {
            car?.dispose();
            if (audio != null) await audio!.stop();
            messenger.setMockMethodCallHandler(channel, null);
            manager.dispose();
            debugDefaultTargetPlatformOverride = null;
          });
          Future<Object?> select() async {
            if (caller == 'mediaSession') {
              audio = MoonfinAudioHandler(manager, _CallerFactory(), _CallerBrowse(), _CallerStore());
              await audio!.skipToQueueItem(2);
              return null;
            }
            car = CarPlayService(browse: _CallerBrowse(), manager: manager)..start();
            ByteData? reply;
            await messenger.handlePlatformMessage(channel.name,
              codec.encodeMethodCall(const MethodCall('skipToQueueItem', {'index': 2})), (data) => reply = data);
            return codec.decodeEnvelope(reply!);
          }
          final gate = backend.stopGate!;
          final first = manager.tryPlayFromQueue(1);
          await backend.stopEntered!.future;
          var done = false;
          final selection = select().then((value) { done = true; return value; });
          await Future<void>.delayed(Duration.zero);
          try {
            expect(done, isFalse);
            expect(backend.stopCalls, 1);
            expect(await manager.tryPlayFromQueue(0), isFalse);
          } finally {
            gate.complete();
            await first;
            await selection;
          }
          if (caller == 'CarPlay') expect(await selection, {'ok': true});
          expect(manager.queueService.currentIndex, 2);
          expect(manager.queueService.currentItem, same(items[2]));
          expect(backend.playedUrls, hasLength(2));
          if (downloaded) {
            expect(resolver.calls, 0, reason: 'actual local-first path must not fall back to the server');
            expect(backend.playedUrls.last, '/fixture/c.mp3');
          }
        });
      }
    }
  }


  for (final mutation in ['append', 'remove', 'replaceSame', 'reorderSame', 'clear', 'cursorSame']) {
    for (final duringOpen in [false, true]) {
      test('owned queue lifecycle handles $mutation duringOpen=$duringOpen', () async {
        final backend = _TestBackend();
        final resolver = _TestResolver();
        final entered = Completer<void>();
        final gate = Completer<void>();
        if (duringOpen) {
          backend.playGate = gate;
          backend.onPlay = (_) { if (!entered.isCompleted) entered.complete(); };
        } else {
          resolver.resolveGate = gate;
          resolver.resolveEntered = entered;
        }
        final service = _TestService();
        final manager = _manager(backend, resolver, service);
        addTearDown(manager.dispose);
        final a = {'Id': 'a', 'Type': 'Movie'};
        final b = {'Id': 'b', 'Type': 'Movie'};
        final c = {'Id': 'c', 'Type': 'Movie'};
        final queue = manager.queueService..setQueue([a, b, a]);
        final pending = manager.tryPlayFromQueue(2);
        await entered.future;
        switch (mutation) {
          case 'append': queue.addItems([c]);
          case 'remove': queue.removeAt(2);
          case 'replaceSame': queue.setQueue([a, b, a], startIndex: 2);
          case 'reorderSame': queue.reorder(0, 3); queue.jumpTo(2);
          case 'clear': queue.clear();
          case 'cursorSame': queue.jumpTo(0);
        }
        gate.complete();
        expect(await pending, mutation == 'append');
        expect(backend.playing, mutation == 'append');
        expect(backend.playedUrls.length, duringOpen || mutation == 'append' ? 1 : 0);
        if (mutation != 'append') {
          expect(service.stoppedItemIds, ['a']);
          expect(service.stoppedResolutions, hasLength(1));
        }
      });
    }
  }

  test('superseded opening cannot stop newer playback or duplicate its old report', () async {
    final backend = _TestBackend()..playGate = Completer<void>();
    final gate = backend.playGate!;
    final opened = Completer<void>();
    backend.onPlay = (_) { if (!opened.isCompleted) opened.complete(); };
    final resolver = _TestResolver();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    addTearDown(manager.dispose);
    final a = {'Id': 'a', 'Type': 'Movie'};
    final b = {'Id': 'b', 'Type': 'Movie'};
    final c = {'Id': 'c', 'Type': 'Movie'};
    manager.queueService.setQueue([a, b]);
    final old = manager.tryPlayFromQueue(1);
    await opened.future;
    await manager.playItems([c]);
    final ready = manager.bringupState;
    final stops = backend.stopCalls;
    gate.complete();
    expect(await old, isFalse);
    expect(backend.playing, isTrue);
    expect(backend.stopCalls, stops);
    expect(manager.bringupState, same(ready));
    expect(manager.queueService.currentItem, same(c));
    expect(service.stoppedItemIds, ['b']);
    expect(service.stoppedResolutions.single.playSessionId, 'session-1');
  });

  for (final invalidation in ['cursor', 'replacement', 'seek', 'native-seek', 'background-stop', 'reset', 'backend']) {
    test('held completion cannot act after $invalidation', () async {
      final backend = _SeekableTestBackend();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      var now = DateTime.utc(2026, 12, 3);
      manager.clock = () => now;
      final a = {'Id': 'a', 'Type': 'Episode'};
      await manager.playItems([a, a]);
      now = now.add(const Duration(seconds: 10));
      backend.currentPosition = const Duration(minutes: 30);
      manager.state.setPosition(const Duration(minutes: 30));
      manager.suppressAutoNext = true;
      backend.emitCompleted();
      switch (invalidation) {
        case 'cursor': manager.queueService.jumpTo(1);
        case 'replacement': manager.queueService.setQueue([a, a]);
        case 'seek': await manager.seekTo(Duration.zero);
        case 'native-seek':
          backend.currentPosition = Duration.zero;
          await manager.notifyExternalSeek(Duration.zero);
        case 'background-stop': await manager.stopForBackground(a);
        case 'reset': backend._completed.add(false);
        case 'backend': manager.setBackend(_TestBackend());
      }
      var trackCallbacks = 0;
      manager.onSubtitleTrackChanged = (_, _) { trackCallbacks++; };
      final opens = backend.playedUrls.length;
      manager.releaseAutoNextSuppression();
      manager.releaseAutoNextSuppression();
      await Future<void>.delayed(Duration.zero);
      expect(trackCallbacks, 0);
      expect(backend.playedUrls, hasLength(opens));
    });
  }

  test('held completion keeps the original too-soon classification when released later', () async {
    final backend = _TestBackend();
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    var now = DateTime.utc(2026, 12, 3);
    manager.clock = () => now;
    await manager.playItems([{'Id': 'a'}, {'Id': 'b'}]);
    now = now.add(const Duration(seconds: 1));
    manager.state.setPosition(const Duration(minutes: 30));
    backend.currentPosition = const Duration(minutes: 30);
    manager.suppressAutoNext = true;
    backend.emitCompleted();
    now = now.add(const Duration(seconds: 10));
    manager.releaseAutoNextSuppression();
    await Future<void>.delayed(Duration.zero);
    expect(backend.playedUrls, hasLength(1));
  });

  for (final edited in [true, false]) {
    test('season prefetch validates the actual queue revision edited=$edited', () async {
      final backend = _TestBackend();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      final result = Completer<List<dynamic>>();
      manager.setNextSeasonItemsProvider((_, _, _) => result.future);
      await manager.playItems([{'Id': 'a'}, {'Id': 'b'}, {'Id': 'c'}], startIndex: 2);
      if (edited) {
        final rows = manager.queueService.occurrences;
        manager.queueService.moveOccurrence(rows[0].identity, before: rows[2].identity,
          expectedRevision: manager.queueService.revision);
      }
      result.complete([{'Id': 'd'}]);
      await Future<void>.delayed(Duration.zero);
      expect(manager.queueService.length, edited ? 3 : 4);
    });
  }

  test('strict live edits preserve progress source backend and exact duplicate occurrence', () async {
    final backend = _TestBackend();
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    final a = {'Id': 'a', 'Type': 'Movie'};
    final source = PlaylistQueueOrigin(playlistId: 'p', serverId: 's', userId: 'u');
    manager.queueService.setQueue([a, {'Id': 'b'}, a], source: source);
    await manager.startQueuedPlayback();
    backend.currentPosition = const Duration(seconds: 13);
    manager.state.setPosition(const Duration(seconds: 13));
    final current = manager.queueService.currentOccurrenceIdentity!;
    final other = manager.queueService.occurrences[2].identity;
    final stops = backend.stopCalls;
    expect(manager.tryMoveQueueOccurrence(other, before: current, expectedRevision: manager.queueService.revision), isTrue);
    expect(manager.queueService.currentIndex, 1);
    expect(manager.tryRemoveQueueOccurrence(current, expectedRevision: manager.queueService.revision), isFalse);
    expect(manager.tryRemoveQueueOccurrence(other, expectedRevision: manager.queueService.revision), isTrue);
    expect(manager.queueService.currentOccurrenceIdentity, same(current));
    expect(manager.queueService.source, same(source));
    expect(manager.state.position, const Duration(seconds: 13));
    expect(backend.playedUrls, hasLength(1));
    expect(backend.stopCalls, stops);
  });

  test('strict live edits reject opening stopping stale and raw offline requests', () async {
    final backend = _TestBackend()..playGate = Completer<void>();
    final openGate = backend.playGate!;
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    manager.queueService.setQueue([{'Id': 'a'}, {'Id': 'b'}]);
    final target = manager.queueService.occurrences.last.identity;
    final entered = Completer<void>();
    backend.onPlay = (_) { if (!entered.isCompleted) entered.complete(); };
    final starting = manager.startQueuedPlayback();
    await entered.future;
    expect(manager.tryRemoveQueueOccurrence(target, expectedRevision: manager.queueService.revision), isFalse);
    openGate.complete();
    await starting;
    final old = manager.queueService.revision;
    manager.queueService.addItems([{'Id': 'c'}]);
    expect(manager.tryRemoveQueueOccurrence(target, expectedRevision: old), isFalse);
    final gate = Completer<void>();
    backend..stopGate = gate..stopEntered = Completer<void>();
    final stopping = manager.stopForBackground(manager.queueService.currentItem);
    await backend.stopEntered!.future;
    expect(manager.tryRemoveQueueOccurrence(target, expectedRevision: manager.queueService.revision), isFalse);
    gate.complete(); await stopping;
    manager.queueService.setQueue(['file:///fixture/a', 'file:///fixture/b']);
    expect(manager.canEditQueue, isFalse);
  });

  test('Repeat One completion owns exactly one restart despite repeated completion pulses', () async {
    final backend = _TestBackend();
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    var now = DateTime.utc(2026, 12, 3);
    manager.clock = () => now;
    final a = {'Id': 'a', 'Type': 'Episode'};
    await manager.playItems([a, {'Id': 'b', 'Type': 'Episode'}]);
    manager.toggleRepeat();
    manager.toggleRepeat();
    final occurrence = manager.queueService.currentOccurrenceIdentity;
    now = now.add(const Duration(seconds: 10));
    backend.currentPosition = const Duration(minutes: 30);
    manager.state.setPosition(const Duration(minutes: 30));
    final stopped = backend.stopCalls;
    final gate = Completer<void>();
    backend..stopGate = gate..stopEntered = Completer<void>();
    final reopened = Completer<void>();
    backend.onPlay = (count) { if (count == 2) reopened.complete(); };
    backend.emitCompleted();
    backend.emitCompleted();
    await backend.stopEntered!.future;
    backend.emitCompleted();
    gate.complete();
    await reopened.future;
    await Future<void>.delayed(Duration.zero);
    backend.emitCompleted(); // Old late pulse is too soon for the new playback.
    await Future<void>.delayed(Duration.zero);
    expect(backend.playedUrls, hasLength(2));
    expect(backend.stopCalls, stopped + 1);
    expect(backend.startPositions.last, Duration.zero);
    expect(manager.queueService.currentIndex, 0);
    expect(manager.queueService.currentOccurrenceIdentity, same(occurrence));
    expect(manager.queueService.repeatMode, RepeatMode.repeatOne);
  });

  test('video queue modes preserve active backend progress and repeated occurrences', () async {
    final backend = _TestBackend();
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    final a = {'Id': 'a', 'Type': 'Movie'};
    final b = {'Id': 'b', 'Type': 'Movie'};
    final source = PlaylistQueueOrigin(playlistId: 'p', serverId: 's', userId: 'u');
    manager.queueService.setQueue([a, b, a], startIndex: 2, source: source);
    await manager.startQueuedPlayback();
    backend.currentPosition = const Duration(seconds: 13);
    manager.state.setPosition(const Duration(seconds: 13));
    final stops = backend.stopCalls;
    final opens = backend.playedUrls.length;
    expect(manager.tryToggleQueueShuffle(), isTrue);
    expect(manager.queueService.currentItem, same(a));
    expect(manager.tryToggleQueueShuffle(), isTrue);
    expect(manager.queueService.currentIndex, 2);
    for (final mode in [RepeatMode.repeatAll, RepeatMode.repeatOne, RepeatMode.none]) {
      expect(manager.tryToggleQueueRepeat(), isTrue);
      expect(manager.queueService.repeatMode, mode);
      expect(manager.state.repeatMode, mode);
    }
    expect(manager.queueService.source, same(source));
    expect(manager.state.position, const Duration(seconds: 13));
    expect(backend.stopCalls, stops);
    expect(backend.playedUrls, hasLength(opens));
  });

  test('video queue modes reject pending open stop and raw offline queue', () async {
    final backend = _TestBackend()..playGate = Completer<void>();
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    final gate = backend.playGate!;
    final opened = Completer<void>();
    backend.onPlay = (_) { if (!opened.isCompleted) opened.complete(); };
    final a = {'Id': 'a', 'Type': 'Movie'};
    manager.queueService.setQueue([a, {'Id': 'b', 'Type': 'Movie'}]);
    final starting = manager.startQueuedPlayback();
    await opened.future;
    expect(manager.tryToggleQueueShuffle(), isFalse);
    expect(manager.tryToggleQueueRepeat(), isFalse);
    gate.complete();
    await starting;
    final stopGate = Completer<void>();
    backend..stopGate = stopGate..stopEntered = Completer<void>();
    final stopping = manager.stopForBackground(a);
    await backend.stopEntered!.future;
    expect(manager.tryToggleQueueShuffle(), isFalse);
    expect(manager.tryToggleQueueRepeat(), isFalse);
    stopGate.complete();
    await stopping;
    manager.queueService.setQueue(['file:///fixture/a']);
    expect(manager.tryToggleQueueShuffle(), isFalse);
    expect(manager.tryToggleQueueRepeat(), isFalse);
    manager.queueService.setQueue([]);
    expect(manager.tryToggleQueueRepeat(), isFalse);
  });

  for (final retainQueue in [false, true]) {
    test('ordinary successful stop retains existing queue policy retain=$retainQueue', () async {
      final backend = _TestBackend();
      final service = _TestService();
      final manager = _manager(backend, _TestResolver(), service);
      addTearDown(manager.dispose);
      final a = {'Id': 'a', 'Type': 'Movie'};
      final b = {'Id': 'b', 'Type': 'Movie'};
      await manager.playItems([a, b]);
      if (retainQueue) {
        expect(await manager.stopForBackground(a), isTrue);
        expect(manager.queueService.items, [a, b]);
        expect(manager.queueService.currentItem, same(a));
      } else {
        await manager.stop();
        expect(manager.queueService.items, isEmpty);
        expect(manager.bringupState.phase, PlaybackBringupPhase.idle);
      }
      expect(backend.playing, isFalse);
      expect(service.stoppedItemIds, ['a']);
    });
  }

  test('older successful releasing stop preserves newer startup queue', () async {
    final backend = _TestBackend();
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    final a = {'Id': 'a', 'Type': 'Movie'};
    final b = {'Id': 'b', 'Type': 'Movie'};
    await manager.playItems([a, b]);
    final stopGate = Completer<void>();
    backend..stopGate = stopGate..stopEntered = Completer<void>();
    final stopping = manager.stop();
    await backend.stopEntered!.future;
    manager.queueService.jumpTo(1);
    final openGate = Completer<void>();
    final opened = Completer<void>();
    backend.playGate = openGate;
    backend.onPlay = (_) { if (!opened.isCompleted) opened.complete(); };
    final starting = manager.startQueuedPlayback();
    await opened.future;
    final opening = manager.bringupState;
    stopGate.complete();
    await stopping;
    final retainedItems = List<dynamic>.of(manager.queueService.items);
    final retainedCurrent = manager.queueService.currentItem;
    final retainedState = manager.bringupState;
    openGate.complete();
    await starting;
    expect(retainedItems, [a, b]);
    expect(retainedCurrent, same(b));
    expect(retainedState, same(opening));
    expect(manager.bringupState.phase, PlaybackBringupPhase.ready);
  });

  for (final newerReady in [false, true]) {
    test('older successful stop preserves newer startup completion guard ready=$newerReady', () async {
      final backend = _TestBackend();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      manager.clock = () => DateTime.utc(2026);
      final logs = <String>[];
      manager.setDiagnosticLogger(logs.add);
      final a = {'Id': 'a', 'Type': 'Movie'};
      final b = {'Id': 'b', 'Type': 'Movie'};
      await manager.playItems([a, b]);
      final stopGate = Completer<void>();
      backend..stopGate = stopGate..stopEntered = Completer<void>();
      final stopping = manager.stopForBackground(a);
      await backend.stopEntered!.future;
      manager.queueService.jumpTo(1);
      final openGate = Completer<void>();
      final opened = Completer<void>();
      backend.onPlay = (_) { if (!opened.isCompleted) opened.complete(); };
      if (!newerReady) backend.playGate = openGate;
      final starting = manager.startQueuedPlayback();
      await opened.future;
      if (newerReady) await starting;
      stopGate.complete();
      expect(await stopping, isTrue);
      logs.clear();
      backend.emitCompleted();
      final completion = logs.where((line) => line.startsWith('Track completed ->')).single;
      if (!newerReady) openGate.complete();
      await starting;
      expect(completion, contains(newerReady ? '-> too-soon:' : '-> suppressed:'));
      expect(manager.queueService.currentItem, same(b));
      expect(manager.bringupState.phase, PlaybackBringupPhase.ready);
    });
  }

  test('a newer ready session survives completion of stale cleanup stop', () async {
    final backend = _TestBackend()..playGate = Completer<void>()
      ..stopGate = Completer<void>()..stopEntered = Completer<void>()..gateStopAt = 2;
    final openGate = backend.playGate!;
    final stopGate = backend.stopGate!;
    final opened = Completer<void>();
    backend.onPlay = (_) { if (!opened.isCompleted) opened.complete(); };
    final manager = _manager(backend, _TestResolver(), _TestService());
    addTearDown(manager.dispose);
    final a = {'Id': 'a', 'Type': 'Movie'};
    final b = {'Id': 'b', 'Type': 'Movie'};
    final c = {'Id': 'c', 'Type': 'Movie'};
    manager.queueService.setQueue([a, b, c]);
    final old = manager.tryPlayFromQueue(1);
    await opened.future;
    manager.queueService.removeAt(1);
    openGate.complete();
    await backend.stopEntered!.future;
    await manager.startQueuedPlayback();
    final ready = manager.bringupState;
    stopGate.complete();
    expect(await old, isFalse);
    expect(backend.playing, isTrue);
    expect(manager.bringupState, same(ready));
    expect(manager.queueService.currentItem, same(c));
  });

  test('failed stale cleanup surfaces once and remains retryable', () async {
    final backend = _TestBackend()..playGate = Completer<void>()..throwOnStopCount = 2;
    final gate = backend.playGate!;
    final opened = Completer<void>();
    backend.onPlay = (_) { if (!opened.isCompleted) opened.complete(); };
    final service = _TestService();
    final manager = _manager(backend, _TestResolver(), service);
    addTearDown(manager.dispose);
    final a = {'Id': 'a', 'Type': 'Movie'};
    final b = {'Id': 'b', 'Type': 'Movie'};
    final c = {'Id': 'c', 'Type': 'Movie'};
    manager.queueService.setQueue([a, b, c]);
    final pending = manager.tryPlayFromQueue(1);
    await opened.future;
    manager.queueService.removeAt(1);
    final failed = expectLater(pending, throwsStateError);
    gate.complete();
    await failed;
    expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
    expect(manager.canNavigateQueue, isTrue);
    expect(service.stoppedItemIds, ['b']);
    backend.throwOnStopCount = null;
    expect(await manager.tryPlayFromQueue(1), isTrue);
    expect(service.stoppedItemIds, ['b']);
  });


  test('queue occurrence removed during opening stops captured media and reports once', () async {
    final backend = _TestBackend()..playGate = Completer<void>();
    final opened = Completer<void>();
    backend.onPlay = (_) { if (!opened.isCompleted) opened.complete(); };
    final resolver = _TestResolver();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    addTearDown(manager.dispose);
    final a = {'Id': 'a', 'Type': 'Movie'};
    final b = {'Id': 'b', 'Type': 'Movie'};
    final c = {'Id': 'c', 'Type': 'Movie'};
    manager.queueService.setQueue([a, b, c]);
    final gate = backend.playGate!;
    final pending = manager.tryPlayFromQueue(1);
    await opened.future;
    expect(backend.playing, isTrue);
    manager.queueService.removeAt(1);
    gate.complete();
    expect(await pending, isFalse);
    expect(backend.playing, isFalse);
    expect(manager.queueService.currentItem, same(c));
    expect(service.stoppedResolutions.where((r) => r.playSessionId == 'session-1'), hasLength(1));
    expect(await manager.tryPlayFromQueue(1), isTrue);
    expect(service.stoppedResolutions.where((r) => r.playSessionId == 'session-1'), hasLength(1));
  });

  test('queue pre-open stale cleanup retires its resolution before a later retry', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver()..resolveGate = Completer<void>()..resolveEntered = Completer<void>();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    addTearDown(manager.dispose);
    final a = {'Id': 'a', 'Type': 'Movie'};
    final b = {'Id': 'b', 'Type': 'Movie'};
    final c = {'Id': 'c', 'Type': 'Movie'};
    manager.queueService.setQueue([a, b, c]);
    final gate = resolver.resolveGate!;
    final pending = manager.tryPlayFromQueue(1);
    await resolver.resolveEntered!.future;
    manager.queueService.removeAt(1);
    gate.complete();
    expect(await pending, isFalse);
    expect(await manager.tryPlayFromQueue(1), isTrue);
    expect(service.stoppedResolutions.where((r) => r.playSessionId == 'session-1'), hasLength(1));
  });


  test('queue occurrence removed during resolution never opens media', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver()..resolveGate = Completer<void>()..resolveEntered = Completer<void>();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    addTearDown(manager.dispose);
    final a = {'Id': 'a', 'Type': 'Movie'};
    final b = {'Id': 'b', 'Type': 'Movie'};
    final c = {'Id': 'c', 'Type': 'Movie'};
    manager.queueService.setQueue([a, b, c]);
    final gate = resolver.resolveGate!;
    final pending = manager.tryPlayFromQueue(1);
    await resolver.resolveEntered!.future;
    manager.queueService.removeAt(1);
    gate.complete();
    expect(await pending, isFalse);
    expect(backend.playedUrls, isEmpty);
    expect(backend.playing, isFalse);
    expect(manager.queueService.currentItem, same(c));
  });


  for (final type in <String>['Movie', 'Episode']) {
    test(
      '$type background stop preserves queue and fresh-resolves position',
      () async {
        final backend = _TestBackend();
        final resolver = _TestResolver();
        final service = _TestService();
        final manager = _manager(backend, resolver, service);
        final item = <String, dynamic>{'Id': type, 'Type': type};

        try {
          await manager.playItems(<dynamic>[item]);
          backend.currentPosition = const Duration(seconds: 90);

          expect(await manager.stopForBackground(item), isTrue);
          expect(manager.queueService.currentItem, same(item));
          expect(service.stoppedResolutions, hasLength(1));
          expect(service.stoppedResolutions.single.playSessionId, 'session-1');

          await manager.startQueuedPlayback(
            startPosition: const Duration(seconds: 90),
            freshResolution: true,
          );

          expect(resolver.calls, 2);
          expect(resolver.requestedMediaSourceIds, <String?>[null, null]);
          expect(resolver.requestedStartTicks, <int?>[
            null,
            const Duration(seconds: 90).inMicroseconds * 10,
          ]);
          expect(backend.playedUrls, <String>[
            'https://example.test/session-1',
            'https://example.test/session-2',
          ]);
          expect(backend.startPositions.last, const Duration(seconds: 90));
        } finally {
          manager.dispose();
        }
      },
    );
  }

  test(
    'live TV cleanup targets old live/transcode ownership and starts fresh',
    () async {
      final backend = _TestBackend();
      final resolver = _TestResolver();
      final service = _TestService();
      final manager = _manager(backend, resolver, service);
      final item = <String, dynamic>{
        'Id': 'live-channel',
        'Type': 'LiveTvChannel',
      };

      try {
        await manager.playItems(<dynamic>[item]);
        backend.currentPosition = const Duration(minutes: 20);
        expect(await manager.stopForBackground(item), isTrue);

        expect(service.stoppedResolutions.single.liveStreamId, 'live-1');
        expect(service.transcodingStops.single.playSessionId, 'session-1');

        await manager.startQueuedPlayback(freshResolution: true);
        expect(backend.startPositions.last, Duration.zero);
        expect(backend.playedUrls.last, 'https://example.test/session-2');
        expect(service.events, contains('start:session-2'));
      } finally {
        manager.dispose();
      }
    },
  );

  test('background ownership check cannot stop a replacement item', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    final oldItem = <String, dynamic>{'Id': 'old', 'Type': 'Movie'};
    final replacement = <String, dynamic>{
      'Id': 'replacement',
      'Type': 'Episode',
    };

    try {
      await manager.playItems(<dynamic>[oldItem]);
      manager.queueService.setQueue(<dynamic>[replacement]);

      expect(await manager.stopForBackground(oldItem), isFalse);
      expect(manager.queueService.currentItem, same(replacement));
      expect(service.stoppedResolutions, isEmpty);
      expect(backend.stopCalls, isZero);
    } finally {
      manager.dispose();
    }
  });

  testWidgets(
    'pending progress is discarded on stop and late progress is followed by stop',
    (tester) async {
      final backend = _TestBackend();
      final resolver = _TestResolver();
      final service = _TestService(stallProgress: true);
      final manager = _manager(backend, resolver, service);
      final item = <String, dynamic>{'Id': 'overlap', 'Type': 'Movie'};

      await manager.playItems(<dynamic>[item]);
      await tester.pump(const Duration(seconds: 10));
      expect(service.progressRequests, hasLength(1));
      manager.reportVolumeState(
        volume: 60,
        isMuted: false,
        reportImmediately: true,
      );

      expect(await manager.stopForBackground(item), isTrue);
      expect(service.events.last, 'stop:session-1');

      service.progressRequests[0].completer.complete();
      await tester.pump();
      expect(service.events.takeLast(2), <String>[
        'progress:session-1:0',
        'stop:session-1',
      ]);

      await tester.pump(const Duration(seconds: 15));
      expect(service.progressRequests, hasLength(1));
      manager.dispose();
    },
  );

  testWidgets(
    'stalled progress cannot block teardown or fresh foreground resume',
    (tester) async {
      final backend = _TestBackend();
      final resolver = _TestResolver();
      final service = _TestService(stallProgress: true);
      final manager = _manager(backend, resolver, service);
      final item = <String, dynamic>{'Id': 'stalled', 'Type': 'Movie'};

      await manager.playItems(<dynamic>[item]);
      await tester.pump(const Duration(seconds: 10));
      expect(service.progressRequests, hasLength(1));

      await tester.runAsync(() async {
        expect(
          await manager
              .stopForBackground(item)
              .timeout(const Duration(milliseconds: 100)),
          isTrue,
          reason: 'teardown does not await progress',
        );

        await manager
            .startQueuedPlayback(
              startPosition: const Duration(seconds: 30),
              freshResolution: true,
            )
            .timeout(const Duration(milliseconds: 100));
      });
      expect(service.events, contains('start:session-2'));
      manager.reportVolumeState(
        volume: 60,
        isMuted: false,
        reportImmediately: true,
      );
      expect(service.progressRequests, hasLength(2));
      expect(service.progressRequests.last.sessionId, 'session-2');

      service.progressRequests[0].completer.complete();
      await tester.pump();
      expect(service.events.last, 'stop:session-1');
      expect(service.stoppedResolutions.last.playSessionId, isNot('session-2'));

      // The new session's request intentionally never completes. It neither
      // blocks local work nor produces a report requiring compensation.
      manager.dispose();
    },
  );

  testWidgets('only explicit volume changes request prompt reporting', (
    tester,
  ) async {
    final service = _TestService();
    final manager = _manager(_TestBackend(), _TestResolver(), service);
    manager.reportVolumeState(
      volume: 40,
      isMuted: false,
      reportImmediately: true,
    );
    expect(service.reportedVolumes, isEmpty);
    await manager.playItems(<dynamic>[
      {'Id': 'volume', 'Type': 'Movie'},
    ]);
    manager.reportVolumeState(volume: 41, isMuted: false);
    expect(service.reportedVolumes, isEmpty);
    manager.reportVolumeState(
      volume: 42,
      isMuted: false,
      reportImmediately: true,
    );
    expect(service.reportedVolumes, [(42, false)]);
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    expect(service.reportedVolumes, [(42, false), (42, false)]);
    manager.dispose();
  });

  testWidgets('a boosted level reaches the server as full volume', (
    tester,
  ) async {
    final service = _TestService();
    final manager = _manager(_TestBackend(), _TestResolver(), service);
    await manager.playItems(<dynamic>[
      {'Id': 'volume', 'Type': 'Movie'},
    ]);
    manager.reportVolumeState(
      volume: 150,
      isMuted: false,
      reportImmediately: true,
    );
    expect(manager.volume, 150);
    expect(service.reportedVolumes, [(100, false)]);
    manager.dispose();
  });

  for (final fail in [false, true]) {
    testWidgets(
      'volume reports coalesce behind ${fail ? 'failed' : 'delayed'} progress',
      (tester) async {
        final service = _TestService(stallProgress: true);
        final manager = _manager(_TestBackend(), _TestResolver(), service);
        await manager.playItems(<dynamic>[
          {'Id': 'volume', 'Type': 'Movie'},
        ]);
        manager.reportVolumeState(volume: 40, isMuted: false);
        await tester.pump(const Duration(seconds: 5));
        manager.reportVolumeState(
          volume: 50,
          isMuted: false,
          reportImmediately: true,
        );
        manager.reportVolumeState(
          volume: 60,
          isMuted: false,
          reportImmediately: true,
        );
        await tester.pump(const Duration(seconds: 5));
        expect(service.reportedVolumes, [(40, false)]);
        if (fail) {
          service.progressRequests.single.completer.completeError(
            StateError('offline'),
          );
        } else {
          service.progressRequests.single.completer.complete();
        }
        await tester.pump();
        expect(service.reportedVolumes, [(40, false), (60, false)]);
        manager.reportVolumeState(
          volume: 0,
          isMuted: true,
          reportImmediately: true,
        );
        service.progressRequests.last.completer.complete();
        await tester.pump();
        expect(service.reportedVolumes, [(40, false), (60, false), (0, true)]);
        service.progressRequests.last.completer.complete();
        await tester.pump();
        expect(service.progressRequests, hasLength(3));
        expect(tester.takeException(), isNull);
        manager.dispose();
      },
    );
  }

  testWidgets('disposal discards a queued volume report', (tester) async {
    final service = _TestService(stallProgress: true);
    final manager = _manager(_TestBackend(), _TestResolver(), service);
    await manager.playItems(<dynamic>[
      {'Id': 'volume', 'Type': 'Movie'},
    ]);
    manager.reportVolumeState(
      volume: 40,
      isMuted: false,
      reportImmediately: true,
    );
    manager.reportVolumeState(
      volume: 60,
      isMuted: false,
      reportImmediately: true,
    );
    manager.dispose();
    service.progressRequests.single.completer.complete();
    await tester.pump();
    expect(service.reportedVolumes, [(40, false)]);
    expect(tester.takeException(), isNull);
  });

  test('canonical user stop still clears queue and playback state', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    final item = <String, dynamic>{'Id': 'canonical', 'Type': 'Movie'};

    try {
      await manager.playItems(<dynamic>[item]);
      manager.state.setPosition(const Duration(seconds: 15));
      await manager.stop();

      expect(manager.queueService.currentItem, isNull);
      expect(manager.state.position, Duration.zero);
      expect(backend.stopCalls, 1);
      expect(service.stoppedResolutions.single.playSessionId, 'session-1');
    } finally {
      manager.dispose();
    }
  });

  test(
    'a second failure with nothing new to veto does not resolve again',
    () async {
      final backend = _TestBackend();
      final resolver = _TestResolver();
      final service = _TestService();
      final manager = _manager(backend, resolver, service);
      final item = <String, dynamic>{'Id': 'audio', 'Type': 'Movie'};

      try {
        await manager.playItems(<dynamic>[item]);
        // The recovery asks for a transcode, so that is what comes back.
        resolver.playMethod = StreamPlayMethod.transcode;
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'unsupported_audio',
        });
        await pumpEventQueue(times: 10);

        expect(resolver.calls, 2);
        expect(resolver.requestedDirectPlay, <bool>[true, false]);

        // No codec on the stream means nothing to veto, so there is no new
        // information a third resolve could act on.
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'unsupported_audio',
        });
        await pumpEventQueue(times: 10);

        expect(resolver.calls, 2);
      } finally {
        manager.dispose();
      }
    },
  );

  test('unsupported audio recovers when it lands during startup', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);

    final gate = Completer<void>();
    backend.playGate = gate;

    try {
      final started = manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'startup', 'Type': 'Movie'},
      ]);
      await pumpEventQueue(times: 5);

      // An audio failure can land before the first play returns, a format the
      // decoder turns down on sight for one, so the recovery has to fire in
      // this window rather than wait on a startup that never finishes.
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'unsupported_audio',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 2);
      expect(resolver.requestedDirectPlay, <bool>[true, false]);

      // Lets the preempted startup unwind so the handoff runs too.
      gate.complete();
      await started;
      await pumpEventQueue(times: 10);
    } finally {
      if (!gate.isCompleted) {
        gate.complete();
      }
      manager.dispose();
    }
  });

  test('a container error during startup recovers once', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);

    final gate = Completer<void>();
    backend.playGate = gate;

    try {
      final started = manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'padded', 'Type': 'Movie'},
      ]);
      await pumpEventQueue(times: 5);

      // A malformed container fails in the extractor, before the first play
      // has returned, so the recovery has to fire inside that window.
      resolver.playMethod = StreamPlayMethod.transcode;
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'unsupported_container',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 2);
      expect(resolver.requestedDirectPlay, <bool>[true, false]);

      // Already transcoding, so a repeat has nowhere further to go.
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'unsupported_container',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 2);

      gate.complete();
      await started;
      await pumpEventQueue(times: 10);
    } finally {
      if (!gate.isCompleted) {
        gate.complete();
      }
      manager.dispose();
    }
  });

  test('the veto chain runs after a transcode recovery', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver()
      ..mediaStreams = <Map<String, dynamic>>[
        <String, dynamic>{'Type': 'Audio', 'Codec': 'eac3', 'IsDefault': true},
      ];
    final service = _TestService();
    final manager = _manager(backend, resolver, service);

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'chain', 'Type': 'Movie'},
      ]);

      // The server answers the transcode request with a different codec the
      // device turns out not to decode either.
      resolver
        ..playMethod = StreamPlayMethod.transcode
        ..mediaStreams = <Map<String, dynamic>>[
          <String, dynamic>{'Type': 'Audio', 'Codec': 'ac3', 'IsDefault': true},
        ];
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'unsupported_audio',
      });
      await pumpEventQueue(times: 10);
      expect(resolver.calls, 2);
      expect(resolver.requestedDirectPlay, <bool>[true, false]);

      // A second codec vetoed is new information, so it earns one more
      // resolve rather than a dead stop.
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'unsupported_audio',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 3);
    } finally {
      manager.dispose();
    }
  });

  test('audio offload retry does not trigger server recovery', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    final item = <String, dynamic>{'Id': 'offload', 'Type': 'Movie'};

    try {
      await manager.playItems(<dynamic>[item]);
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'unsupported_audio',
        'audioOffloadRetryTriggered': true,
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 1);
      expect(manager.bringupState.phase, isNot(PlaybackBringupPhase.failed));
    } finally {
      manager.dispose();
    }
  });

  test('local media audio failure is surfaced without re-resolving', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver()..isLocalMedia = true;
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    final item = <String, dynamic>{'Id': 'local', 'Type': 'Movie'};

    try {
      await manager.playItems(<dynamic>[item]);
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'unsupported_audio',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 1);
      expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
    } finally {
      manager.dispose();
    }
  });

  test(
    'video decoder startup failure immediately forces one server transcode',
    () async {
      final backend = _TestBackend();
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());

      try {
        await manager.playItems(<dynamic>[
          <String, dynamic>{'Id': 'decoder-failure', 'Type': 'Movie'},
        ]);
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
          'decoderFailureEventId': 'initial-pair',
        });
        // The backend contract pairs the typed event with one generic event.
        backend.emitError(<String, dynamic>{
          'event': 'error',
          'decoderFailureEventId': 'initial-pair',
        });
        await pumpEventQueue(times: 10);

        expect(resolver.calls, 2);
        expect(resolver.requestedDirectPlay, <bool>[true, false]);
        expect(resolver.requestedDirectStream, <bool>[true, false]);
        expect(manager.bringupState.phase, isNot(PlaybackBringupPhase.failed));

        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
          'decoderFailureEventId': 'repeated-after-fallback',
        });
        backend.emitError(<String, dynamic>{
          'event': 'error',
          'decoderFailureEventId': 'repeated-after-fallback',
        });
        await pumpEventQueue(times: 10);

        expect(resolver.calls, 2);
        expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
      } finally {
        manager.dispose();
      }
    },
  );

  test('direct-played decoder failure goes straight to a transcode', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver()..playMethod = StreamPlayMethod.directPlay;
    final manager = _manager(backend, resolver, _TestService());

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'direct-decoder-failure', 'Type': 'Movie'},
      ]);
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'direct-pair',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 2);
      expect(resolver.requestedDirectPlay, <bool>[true, false]);
      expect(resolver.requestedDirectStream, <bool>[true, false]);
    } finally {
      manager.dispose();
    }
  });

  test('old player decoder failure during a re-resolve stop is dropped',
      () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final manager = _manager(backend, resolver, _TestService());

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'bitrate-switch', 'Type': 'Movie'},
      ]);
      backend.onStop = () {
        backend.onStop = null;
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
          'decoderFailureEventId': 'dying-player',
        });
      };
      await manager.changeBitrate(null);
      await pumpEventQueue(times: 10);

      // The bitrate change's own resolve only; no decoder fallback after it.
      expect(resolver.calls, 2);
      expect(resolver.requestedDirectPlay, <bool>[true, true]);
      expect(manager.bringupState.phase, isNot(PlaybackBringupPhase.failed));
    } finally {
      manager.dispose();
    }
  });

  test('decoder failure does not loop an existing transcode', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver()..playMethod = StreamPlayMethod.transcode;
    final manager = _manager(backend, resolver, _TestService());

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'already-transcoded', 'Type': 'Movie'},
      ]);
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'transcode-pair',
      });
      backend.emitError(<String, dynamic>{
        'event': 'error',
        'decoderFailureEventId': 'transcode-pair',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 1);
      expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
    } finally {
      manager.dispose();
    }
  });

  test('typed-only decoder event does not suppress a later generic error',
      () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final manager = _manager(backend, resolver, _TestService());

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'typed-only', 'Type': 'Movie'},
      ]);
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'typed-only-id',
      });
      await pumpEventQueue(times: 10);
      expect(resolver.calls, 2);

      backend.emitError(<String, dynamic>{
        'event': 'error',
        'decoderFailureEventId': 'unrelated-error-id',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 2);
      expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
    } finally {
      manager.dispose();
    }
  });

  test('replacement decoder failure is surfaced without a second fallback',
      () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final manager = _manager(backend, resolver, _TestService());
    final replacementPlayGate = Completer<void>();
    backend.onPlay = (playCount) {
      if (playCount != 2) return;
      backend.playGate = replacementPlayGate;
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'next-pair',
      });
      backend.emitError(<String, dynamic>{
        'event': 'error',
        'decoderFailureEventId': 'next-pair',
      });
    };

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'replacement-fails', 'Type': 'Movie'},
      ]);
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'replacement-initial-pair',
      });
      backend.emitError(<String, dynamic>{
        'event': 'error',
        'decoderFailureEventId': 'replacement-initial-pair',
      });
      await pumpEventQueue(times: 10);
      expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
      replacementPlayGate.complete();
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 2);
      expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
    } finally {
      if (!replacementPlayGate.isCompleted) replacementPlayGate.complete();
      manager.dispose();
    }
  });

  test('a failed replacement play does not recursively request another route',
      () async {
    final backend = _TestBackend()..throwOnPlayCount = 2;
    final resolver = _TestResolver();
    final manager = _manager(backend, resolver, _TestService());

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'replacement-play-throws', 'Type': 'Movie'},
      ]);
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'throwing-replacement-pair',
      });
      backend.emitError(<String, dynamic>{
        'event': 'error',
        'decoderFailureEventId': 'throwing-replacement-pair',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 2);
      expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
    } finally {
      manager.dispose();
    }
  });

  test('next item keeps its initial direct-play route after decoder fallback',
      () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final manager = _manager(backend, resolver, _TestService());

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'first', 'Type': 'Movie'},
        <String, dynamic>{'Id': 'healthy-next', 'Type': 'Movie'},
      ]);
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'replacement-pair',
      });
      backend.emitError(<String, dynamic>{
        'event': 'error',
        'decoderFailureEventId': 'replacement-pair',
      });
      await pumpEventQueue(times: 10);

      await manager.next();

      expect(resolver.calls, 3);
      expect(resolver.requestedDirectPlay, <bool>[true, false, true]);
      expect(resolver.requestedDirectStream, <bool>[true, false, true]);

      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'healthy-next-pair',
      });
      backend.emitError(<String, dynamic>{
        'event': 'error',
        'decoderFailureEventId': 'healthy-next-pair',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 4);
      expect(resolver.requestedDirectPlay, <bool>[true, false, true, false]);
      expect(resolver.requestedDirectStream, <bool>[true, false, true, false]);
    } finally {
      manager.dispose();
    }
  });

  test(
    'decoder failure on local media is surfaced without re-resolving',
    () async {
      final backend = _TestBackend();
      final resolver = _TestResolver()..isLocalMedia = true;
      final manager = _manager(backend, resolver, _TestService());

      try {
        await manager.playItems(<dynamic>[
          <String, dynamic>{'Id': 'local-decoder-failure', 'Type': 'Movie'},
        ]);
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
          'decoderFailureEventId': 'live-pair',
        });
        backend.emitError(<String, dynamic>{
          'event': 'error',
          'decoderFailureEventId': 'live-pair',
        });
        await pumpEventQueue(times: 10);

        expect(resolver.calls, 1);
        expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
      } finally {
        manager.dispose();
      }
    },
  );

  test(
    'decoder failure on offline media is surfaced without server resolve',
    () async {
      final backend = _TestBackend();
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());

      try {
        await manager.playOffline('file:///offline/movie.mkv');
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
        });
        backend.emitError(<String, dynamic>{'event': 'error'});
        await pumpEventQueue(times: 10);

        expect(resolver.calls, 0);
        expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
      } finally {
        manager.dispose();
      }
    },
  );

  test('source change while decoder fallback resolves cannot retune old item',
      () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final manager = _manager(backend, resolver, _TestService());
    final resolveGate = Completer<void>();

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'failed-source', 'Type': 'Movie'},
      ]);
      resolver.resolveGate = resolveGate;
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
      });
      await pumpEventQueue(times: 4);
      expect(resolver.calls, 2);

      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'new-source', 'Type': 'Movie'},
      ]);
      resolveGate.complete();
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 3);
      expect(backend.playedUrls, <String>[
        'https://example.test/session-1',
        'https://example.test/session-3',
      ]);
    } finally {
      if (!resolveGate.isCompleted) resolveGate.complete();
      manager.dispose();
    }
  });

  test('a start overtaken while resolving stops at its resume point', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    final resolveGate = Completer<void>();
    const resumeAt = Duration(minutes: 21, seconds: 30);

    try {
      resolver.resolveGate = resolveGate;
      final starting = manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'part-watched', 'Type': 'Episode'},
      ], startPosition: resumeAt);
      await pumpEventQueue(times: 4);
      expect(resolver.calls, 1);

      await manager.stop();
      resolveGate.complete();
      await starting;
      await pumpEventQueue(times: 10);

      expect(backend.playedUrls, isEmpty);
      expect(service.events, <String>['stop:session-1']);
      expect(service.stoppedPositions, <Duration>[resumeAt]);
    } finally {
      if (!resolveGate.isCompleted) resolveGate.complete();
      manager.dispose();
    }
  });

  test('a download overtaken while resolving reports no stop', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver()..isLocalMedia = true;
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    final resolveGate = Completer<void>();

    try {
      resolver.resolveGate = resolveGate;
      final starting = manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'downloaded', 'Type': 'Movie'},
      ], startPosition: const Duration(minutes: 92));
      await pumpEventQueue(times: 4);

      await manager.stop();
      resolveGate.complete();
      await starting;
      await pumpEventQueue(times: 10);

      expect(backend.playedUrls, isEmpty);
      expect(service.events, isEmpty);
    } finally {
      if (!resolveGate.isCompleted) resolveGate.complete();
      manager.dispose();
    }
  });

  test('a resumed download stopped before it plays stops at its resume point',
      () async {
    final backend = _TestBackend();
    final resolver = _TestResolver()..isLocalMedia = true;
    final service = _TestService();
    final manager = _manager(backend, resolver, service);
    final playGate = Completer<void>();
    const resumeAt = Duration(minutes: 30);

    try {
      backend.playGate = playGate;
      backend.onPlay = (_) => backend.currentPosition = Duration.zero;
      final starting = manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'downloaded', 'Type': 'Movie'},
      ], startPosition: resumeAt);
      await pumpEventQueue(times: 10);
      expect(backend.playedUrls, hasLength(1));
      backend.currentPosition = Duration.zero;

      await manager.stop();
      playGate.complete();
      await starting;
      await pumpEventQueue(times: 10);

      expect(service.stoppedPositions, <Duration>[resumeAt]);
    } finally {
      if (!playGate.isCompleted) playGate.complete();
      manager.dispose();
    }
  });

  test('queued decoder fallback is canceled when manual next advances source',
      () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final manager = _manager(backend, resolver, _TestService());
    final resolveGate = Completer<void>();

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'queued-fallback-source', 'Type': 'Movie'},
        <String, dynamic>{'Id': 'manual-next-source', 'Type': 'Movie'},
      ]);
      resolver.resolveGate = resolveGate;
      final existingReResolve = manager.changeBitrate(8);
      await pumpEventQueue(times: 4);
      expect(resolver.calls, 2);

      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'queued-decoder-pair',
      });
      backend.emitError(<String, dynamic>{
        'event': 'error',
        'decoderFailureEventId': 'queued-decoder-pair',
      });
      await pumpEventQueue(times: 4);

      await manager.nextInQueue();
      resolveGate.complete();
      await existingReResolve;
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 3);
      expect(backend.playedUrls, <String>[
        'https://example.test/session-1',
        'https://example.test/session-3',
      ]);
    } finally {
      if (!resolveGate.isCompleted) resolveGate.complete();
      manager.dispose();
    }
  });

  test('viewer pause during decoder fallback is preserved after resolve',
      () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final manager = _manager(backend, resolver, _TestService());
    final resolveGate = Completer<void>();

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'paused-source', 'Type': 'Movie'},
      ]);
      resolver.resolveGate = resolveGate;
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
      });
      await pumpEventQueue(times: 4);
      await manager.pause();
      resolveGate.complete();
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 2);
      expect(backend.playing, isFalse);
      expect(manager.viewerPaused, isTrue);
    } finally {
      if (!resolveGate.isCompleted) resolveGate.complete();
      manager.dispose();
    }
  });

  test(
    'paused initial start remains paused through pre-ready decoder recovery',
    () async {
      final backend = _TestBackend()..applyCapturedAutoPlayAfterOpen = true;
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());
      final initialOpenGate = Completer<void>();
      final replacementResolveGate = Completer<void>();
      final replacementOpenGate = Completer<void>();
      final initialPlayStarted = Completer<void>();
      final replacementPlayStarted = Completer<void>();
      backend.onPlay = (playCount) {
        if (playCount == 1) {
          backend.playGate = initialOpenGate;
          initialPlayStarted.complete();
        } else if (playCount == 2) {
          backend.playGate = replacementOpenGate;
          replacementPlayStarted.complete();
        }
      };

      try {
        final initialStart = manager.playItems(
          <dynamic>[<String, dynamic>{'Id': 'paused-start', 'Type': 'Movie'}],
          autoPlay: false,
        );
        await initialPlayStarted.future;

        resolver.resolveGate = replacementResolveGate;
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
        });
        await pumpEventQueue(times: 8);
        expect(resolver.calls, 2);

        // Let the retired initial open finish while replacement resolution is
        // still held, then release and hold the replacement backend open.
        initialOpenGate.complete();
        await initialStart;
        replacementResolveGate.complete();
        await replacementPlayStarted.future;
        expect(backend.playedPayloads.last['autoPlay'], isFalse);

        replacementOpenGate.complete();
        await pumpEventQueue(times: 12);

        expect(backend.playing, isFalse);
        expect(manager.viewerPaused, isTrue);
      } finally {
        if (!initialOpenGate.isCompleted) initialOpenGate.complete();
        if (!replacementResolveGate.isCompleted) {
          replacementResolveGate.complete();
        }
        if (!replacementOpenGate.isCompleted) replacementOpenGate.complete();
        await pumpEventQueue(times: 12);
        manager.dispose();
      }
    },
  );

  test(
    'viewer resume during paused initial recovery updates replacement intent',
    () async {
      final backend = _TestBackend()..applyCapturedAutoPlayAfterOpen = true;
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());
      final initialOpenGate = Completer<void>();
      final replacementResolveGate = Completer<void>();
      final replacementOpenGate = Completer<void>();
      final initialPlayStarted = Completer<void>();
      final replacementPlayStarted = Completer<void>();
      backend.onPlay = (playCount) {
        if (playCount == 1) {
          backend.playGate = initialOpenGate;
          initialPlayStarted.complete();
        } else if (playCount == 2) {
          backend.playGate = replacementOpenGate;
          replacementPlayStarted.complete();
        }
      };

      try {
        final initialStart = manager.playItems(
          <dynamic>[
            <String, dynamic>{'Id': 'resume-paused-start', 'Type': 'Movie'},
          ],
          autoPlay: false,
        );
        await initialPlayStarted.future;
        resolver.resolveGate = replacementResolveGate;
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
        });
        await pumpEventQueue(times: 8);
        expect(resolver.calls, 2);

        initialOpenGate.complete();
        await initialStart;
        await manager.resume();
        replacementResolveGate.complete();
        await replacementPlayStarted.future;
        expect(backend.playedPayloads.last['autoPlay'], isTrue);

        replacementOpenGate.complete();
        await pumpEventQueue(times: 12);

        expect(backend.playing, isTrue);
        expect(manager.viewerPaused, isFalse);
      } finally {
        if (!initialOpenGate.isCompleted) initialOpenGate.complete();
        if (!replacementResolveGate.isCompleted) {
          replacementResolveGate.complete();
        }
        if (!replacementOpenGate.isCompleted) replacementOpenGate.complete();
        await pumpEventQueue(times: 12);
        manager.dispose();
      }
    },
  );

  test(
    'pause after resuming paused initial recovery wins during replacement open',
    () async {
      final backend = _TestBackend()..applyCapturedAutoPlayAfterOpen = true;
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());
      final initialOpenGate = Completer<void>();
      final replacementResolveGate = Completer<void>();
      final replacementOpenGate = Completer<void>();
      final initialPlayStarted = Completer<void>();
      final replacementPlayStarted = Completer<void>();
      backend.onPlay = (playCount) {
        if (playCount == 1) {
          backend.playGate = initialOpenGate;
          initialPlayStarted.complete();
        } else if (playCount == 2) {
          backend.playGate = replacementOpenGate;
          replacementPlayStarted.complete();
        }
      };

      try {
        final initialStart = manager.playItems(
          <dynamic>[
            <String, dynamic>{'Id': 'resume-pause-start', 'Type': 'Movie'},
          ],
          autoPlay: false,
        );
        await initialPlayStarted.future;
        resolver.resolveGate = replacementResolveGate;
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
        });
        await pumpEventQueue(times: 8);
        expect(resolver.calls, 2);

        initialOpenGate.complete();
        await initialStart;
        await manager.resume();
        replacementResolveGate.complete();
        await replacementPlayStarted.future;
        expect(backend.playedPayloads.last['autoPlay'], isTrue);

        await manager.pause();
        replacementOpenGate.complete();
        await pumpEventQueue(times: 12);

        expect(backend.playing, isFalse);
        expect(manager.viewerPaused, isTrue);
      } finally {
        if (!initialOpenGate.isCompleted) initialOpenGate.complete();
        if (!replacementResolveGate.isCompleted) {
          replacementResolveGate.complete();
        }
        if (!replacementOpenGate.isCompleted) replacementOpenGate.complete();
        await pumpEventQueue(times: 12);
        manager.dispose();
      }
    },
  );

  test(
    'viewer pause during replacement opening is reconciled after open',
    () async {
      final backend = _TestBackend()..applyCapturedAutoPlayAfterOpen = true;
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());
      final openGate = Completer<void>();
      backend.onPlay = (playCount) {
        if (playCount == 2) backend.playGate = openGate;
      };

      try {
        await manager.playItems(<dynamic>[
          <String, dynamic>{'Id': 'pause-while-opening', 'Type': 'Movie'},
        ]);
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
        });
        await pumpEventQueue(times: 8);
        expect(backend.playedPayloads, hasLength(2));

        await manager.pause();
        expect(manager.viewerPaused, isTrue);
        openGate.complete();
        await pumpEventQueue(times: 12);

        expect(backend.playing, isFalse);
        expect(manager.viewerPaused, isTrue);
      } finally {
        if (!openGate.isCompleted) openGate.complete();
        manager.dispose();
      }
    },
  );

  test(
    'resume during paused decoder replacement survives captured autoplay',
    () async {
      final backend = _TestBackend()..applyCapturedAutoPlayAfterOpen = true;
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());
      final openGate = Completer<void>();
      backend.onPlay = (playCount) {
        if (playCount == 2) backend.playGate = openGate;
      };

      try {
        await manager.playItems(<dynamic>[
          <String, dynamic>{'Id': 'resume-while-opening', 'Type': 'Movie'},
        ]);
        await manager.pause();
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
        });
        await pumpEventQueue(times: 8);
        expect(backend.playedPayloads.last['autoPlay'], isFalse);

        await manager.resume();
        expect(manager.viewerPaused, isFalse);
        openGate.complete();
        await pumpEventQueue(times: 12);

        expect(backend.playing, isTrue);
        expect(manager.viewerPaused, isFalse);
      } finally {
        if (!openGate.isCompleted) openGate.complete();
        manager.dispose();
      }
    },
  );

  test(
    'pause during awaited resume reconciliation remains the final intent',
    () async {
      final backend = _TestBackend()..applyCapturedAutoPlayAfterOpen = true;
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());
      final openGate = Completer<void>();
      final resumeGate = Completer<void>();
      final resumeStarted = Completer<void>();
      backend.onPlay = (playCount) {
        if (playCount == 2) backend.playGate = openGate;
      };

      try {
        await manager.playItems(<dynamic>[
          <String, dynamic>{'Id': 'pause-during-reconcile', 'Type': 'Movie'},
        ]);
        await manager.pause();
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
        });
        await pumpEventQueue(times: 8);
        await manager.resume();
        backend
          ..resumeGate = resumeGate
          ..resumeStarted = resumeStarted;
        openGate.complete();
        await resumeStarted.future;

        await manager.pause();
        resumeGate.complete();
        await pumpEventQueue(times: 12);

        expect(backend.playing, isFalse);
        expect(manager.viewerPaused, isTrue);
      } finally {
        if (!openGate.isCompleted) openGate.complete();
        if (!resumeGate.isCompleted) resumeGate.complete();
        manager.dispose();
      }
    },
  );

  test(
    'source replacement during intent reconciliation retires old startup',
    () async {
      final backend = _TestBackend()..applyCapturedAutoPlayAfterOpen = true;
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());
      final openGate = Completer<void>();
      final reconcileGate = Completer<void>();
      final reconcileStarted = Completer<void>();
      backend.onPlay = (playCount) {
        if (playCount == 2) backend.playGate = openGate;
      };

      try {
        await manager.playItems(<dynamic>[
          <String, dynamic>{'Id': 'replaced-during-reconcile', 'Type': 'Movie'},
        ]);
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
        });
        await pumpEventQueue(times: 8);
        await manager.pause();

        backend
          ..pauseGate = reconcileGate
          ..pauseStarted = reconcileStarted;
        openGate.complete();
        await pumpEventQueue(times: 8);
        expect(reconcileStarted.isCompleted, isTrue);
        await reconcileStarted.future;

        final replacement = manager.playItems(<dynamic>[
          <String, dynamic>{'Id': 'replacement-source', 'Type': 'Movie'},
        ]);
        reconcileGate.complete();
        await replacement;
        await pumpEventQueue(times: 10);

        expect(
          backend.playedPayloads.last['url'],
          'https://example.test/session-3',
        );
        expect(manager.viewerPaused, isFalse);
        expect(backend.playing, isTrue);
      } finally {
        if (!openGate.isCompleted) openGate.complete();
        if (!reconcileGate.isCompleted) reconcileGate.complete();
        manager.dispose();
      }
    },
  );

  test('pause during audio ownership wait reaches the new backend payload',
      () async {
    final backend = _TestBackend();
    final resolver = _TestResolver();
    final manager = _manager(backend, resolver, _TestService());
    final arbiter = PlaybackArbiter();
    final blocker = _BlockingAudioOwner();
    manager.setAudioArbiter(arbiter);
    arbiter.register(blocker);

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'arbiter-pause', 'Type': 'Movie'},
      ]);
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'video_decoder_failure',
        'decoderFailureEventId': 'arbiter-pair',
      });
      backend.emitError(<String, dynamic>{
        'event': 'error',
        'decoderFailureEventId': 'arbiter-pair',
      });
      await pumpEventQueue(times: 5);
      expect(blocker.calls, 2);

      await manager.pause();
      blocker.gate.complete();
      await pumpEventQueue(times: 10);

      expect(backend.playedPayloads.last['autoPlay'], isFalse);
      expect(backend.playing, isFalse);
      expect(manager.viewerPaused, isTrue);
    } finally {
      if (!blocker.gate.isCompleted) blocker.gate.complete();
      manager.dispose();
    }
  });

  test(
    'typed decoder failure retires an in-flight generic live resume',
    () async {
      final backend = _TestBackend();
      final resumeGate = Completer<bool>();
      backend.liveEdgeGate = resumeGate;
      final resolver = _TestResolver();
      final manager = _manager(backend, resolver, _TestService());

      try {
        await manager.playItems(<dynamic>[
          <String, dynamic>{'Id': 'live-decoder-failure', 'Type': 'TvChannel'},
        ]);
        backend.emitError(<String, dynamic>{'event': 'error'});
        await pumpEventQueue(times: 3);
        expect(backend.resumeLiveEdgeCalls, 1);

        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'video_decoder_failure',
        });
        backend.emitError(<String, dynamic>{'event': 'error'});
        await pumpEventQueue(times: 10);
        resumeGate.complete(true);
        await pumpEventQueue(times: 10);

        expect(resolver.calls, 2);
        expect(resolver.requestedDirectPlay, <bool>[true, false]);
        expect(backend.resumeLiveEdgeCalls, 1);
      } finally {
        if (!resumeGate.isCompleted) resumeGate.complete(false);
        manager.dispose();
      }
    },
  );

  test('a transcode that can\'t show the video stops', () async {
    final backend = _TestBackend();
    final resolver = _TestResolver()..playMethod = StreamPlayMethod.transcode;
    final service = _TestService();
    final manager = _manager(backend, resolver, service);

    try {
      await manager.playItems(<dynamic>[
        <String, dynamic>{'Id': 'vc1', 'Type': 'Movie'},
      ]);
      final stopsBefore = backend.stopCalls;
      backend.emitError(<String, dynamic>{
        'event': 'playerError',
        'recoverable': true,
        'kind': 'unsupported_video',
        'message': 'The stream has no video track the player can read',
      });
      await pumpEventQueue(times: 10);

      expect(resolver.calls, 1);
      expect(backend.stopCalls, greaterThan(stopsBefore));
      expect(manager.bringupState.phase, PlaybackBringupPhase.failed);
      expect(manager.bringupState.error, unsupportedVideoError);
    } finally {
      manager.dispose();
    }
  });

  test(
    'already-transcoded audio is retried after vetoing its selected codec',
    () async {
      final backend = _TestBackend();
      final resolver = _TestResolver()
        ..playMethod = StreamPlayMethod.transcode
        ..mediaStreams = <Map<String, dynamic>>[
          <String, dynamic>{
            'Type': 'Audio',
            'Codec': 'eac3',
            'IsDefault': true,
          },
        ];
      final service = _TestService();
      final manager = _manager(backend, resolver, service);
      final item = <String, dynamic>{'Id': 'transcoded', 'Type': 'Movie'};

      try {
        await manager.playItems(<dynamic>[item]);
        backend.emitError(<String, dynamic>{
          'event': 'playerError',
          'recoverable': true,
          'kind': 'unsupported_audio',
        });
        await pumpEventQueue(times: 10);

        expect(resolver.calls, 2);
        expect(resolver.requestedDirectPlay, <bool>[true, false]);
      } finally {
        manager.dispose();
      }
    },
  );

  group('completion shortly after playback starts', () {
    Future<(PlaybackManager, _ClipBackend, List<void>)> start(
      Duration clip,
      RepeatMode repeat, {
      int startIndex = 0,
      Duration startedAgo = const Duration(seconds: 4),
      _TestService? service,
    }) async {
      final backend = _ClipBackend(clip);
      final manager = _manager(
        backend,
        _TestResolver(),
        service ?? _TestService(),
      );
      addTearDown(manager.dispose);
      var now = DateTime.utc(2026, 12, 9);
      manager.clock = () => now;
      await manager.playItems([
        {'Id': 'a', 'Type': 'Episode'},
        {'Id': 'b', 'Type': 'Episode'},
      ], startIndex: startIndex);
      while (manager.queueService.repeatMode != repeat) {
        manager.toggleRepeat();
      }
      manager.autoAdvanceEnabled = false;
      final ended = <void>[];
      final subscription = manager.sessionEndedStream.listen(ended.add);
      addTearDown(subscription.cancel);
      manager.state.setDuration(clip);
      now = now.add(startedAgo);
      return (manager, backend, ended);
    }

    const short = Duration(seconds: 4);

    test(
      'the real end of a short video restarts it under repeat one',
      () async {
        final (manager, backend, ended) = await start(
          short,
          RepeatMode.repeatOne,
        );
        final occurrence = manager.queueService.currentOccurrenceIdentity;

        backend.finish();
        await pumpEventQueue();

        expect(backend.playedUrls, hasLength(2));
        expect(backend.startPositions.last, Duration.zero);
        expect(
          manager.queueService.currentOccurrenceIdentity,
          same(occurrence),
        );
        expect(ended, isEmpty);
      },
    );

    for (final (from, to) in [(0, 1), (1, 0)]) {
      test(
        'the real end of a short video moves repeat all $from to $to',
        () async {
          final (manager, backend, ended) = await start(
            short,
            RepeatMode.repeatAll,
            startIndex: from,
          );

          backend.finish();
          await pumpEventQueue();

          expect(backend.playedUrls, hasLength(2));
          expect(manager.queueService.currentIndex, to);
          expect(ended, isEmpty);
        },
      );
    }

    for (final mode in [RepeatMode.none, RepeatMode.repeatOne]) {
      test('held startup pulse cannot become EOF on release ($mode)', () async {
        final (manager, backend, ended) = await start(short, mode);
        final stops = backend.stopCalls;
        final cleared = <String>[];
        manager.onSubtitleTrackChanged = (id, index) {
          if (index == null) cleared.add(id);
        };
        manager.suppressAutoNext = true;
        backend.finish(at: const Duration(seconds: 1));
        // The playhead moves, but the backend hasn't sent another completion.
        backend.currentPosition = short;
        manager.state.setPosition(short);
        final held = manager.hasHeldPlaybackEnd;
        manager.releaseAutoNextSuppression();
        await pumpEventQueue();

        expect(backend.stopCalls, stops);
        expect(backend.playedUrls, hasLength(1));
        expect(ended, isEmpty);
        expect(held, isFalse);
        expect(cleared, isEmpty);

        // A new, genuine completion still works, even on this short clip.
        manager.suppressAutoNext = true;
        backend.finish();
        expect(manager.hasHeldPlaybackEnd, isTrue);
        manager.releaseAutoNextSuppression();
        await pumpEventQueue();
        expect(cleared, ['a']);
        expect(backend.playedUrls, hasLength(mode == RepeatMode.none ? 1 : 2));
        expect(ended, hasLength(mode == RepeatMode.none ? 1 : 0));
      });
    }

    for (final held in [false, true]) {
      test(
        'video repeat trusts EOF ahead of the position stream (held=$held)',
        () async {
          const length = Duration(minutes: 30);
          final service = _TestService();
          final (manager, backend, ended) = await start(
            length,
            RepeatMode.repeatAll,
            startedAgo: const Duration(seconds: 10),
            service: service,
          );
          manager.state.setPosition(length - const Duration(seconds: 10));
          manager.suppressAutoNext = held;
          backend.finish();
          if (held) {
            expect(manager.hasHeldPlaybackEnd, isTrue);
            expect(backend.playedUrls, hasLength(1));
            // The player clock can reset while the card is still up.
            backend.currentPosition = Duration.zero;
            manager.releaseAutoNextSuppression();
            manager.releaseAutoNextSuppression();
          }
          await pumpEventQueue();
          expect(backend.playedUrls, hasLength(2));
          expect(service.lastStopPosition, length);
          expect(manager.queueService.currentIndex, 1);
          expect(backend.startPositions.last, Duration.zero);
          expect(ended, isEmpty);
        },
      );
    }

    test('the real end of a short video closes it under repeat off', () async {
      final (manager, backend, ended) = await start(short, RepeatMode.none);

      backend.finish();
      await pumpEventQueue();

      expect(backend.playedUrls, hasLength(1));
      expect(manager.queueService.currentIndex, 0);
      expect(ended, hasLength(1));
    });

    // Within the startup window a completion counts only with at most one
    // second left and more played than left. The second rule decides for clips
    // under two seconds, where one second is most of the clip.
    for (final (clipMs, atMs, accepted) in [
      (4000, 3000, true),
      (4000, 2999, false),
      (1500, 751, true),
      (1500, 750, false),
      (800, 800, true),
      (800, 0, false),
    ]) {
      test('a ${clipMs}ms clip completing at ${atMs}ms is '
          '${accepted ? 'its end' : 'premature'}', () async {
        final (_, backend, _) = await start(
          Duration(milliseconds: clipMs),
          RepeatMode.repeatOne,
        );

        backend.finish(at: Duration(milliseconds: atMs));
        await pumpEventQueue();

        expect(backend.playedUrls, hasLength(accepted ? 2 : 1));
      });
    }

    for (final (name, clip, at) in [
      ('a long video', Duration(minutes: 30), Duration(seconds: 2)),
      ('a short video at zero', short, Duration.zero),
      ('a short video part way', short, Duration(seconds: 2)),
      (
        'a one second video barely begun',
        Duration(seconds: 1),
        Duration(milliseconds: 100),
      ),
      ('a video of unknown length', Duration.zero, Duration.zero),
    ]) {
      for (final repeat in [RepeatMode.repeatOne, RepeatMode.repeatAll]) {
        test('a premature completion of $name is ignored ($repeat)', () async {
          final (manager, backend, ended) = await start(clip, repeat);
          final stops = backend.stopCalls;

          backend.finish(at: at);
          await pumpEventQueue();

          expect(backend.playedUrls, hasLength(1));
          expect(backend.stopCalls, stops);
          expect(manager.queueService.currentIndex, 0);
          expect(ended, isEmpty);
        });
      }
    }

    test(
      'after the startup window the five second margin still applies',
      () async {
        const clip = Duration(minutes: 30);
        final (manager, backend, ended) = await start(
          clip,
          RepeatMode.repeatAll,
          startedAgo: const Duration(seconds: 10),
        );
        final position = clip - const Duration(seconds: 3);
        manager.state.setPosition(position);

        backend.finish(at: position);
        await pumpEventQueue();

        expect(backend.playedUrls, hasLength(2));
        expect(manager.queueService.currentIndex, 1);
        expect(ended, isEmpty);
      },
    );
  });

  group('video queue modes and held completion', () {
    test('queue modes keep backend progress and repeated occurrences', () async {
      final backend = _TestBackend();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      final a = {'Id': 'a', 'Type': 'Movie'};
      final b = {'Id': 'b', 'Type': 'Movie'};
      manager.queueService.setQueue([a, b, a], startIndex: 2);
      await manager.startQueuedPlayback();
      backend.currentPosition = const Duration(seconds: 13);
      manager.state.setPosition(const Duration(seconds: 13));
      final stops = backend.stopCalls;
      final opens = backend.playedUrls.length;
      final occurrence = manager.queueService.currentOccurrenceIdentity;
      expect(manager.tryToggleQueueShuffle(), isTrue);
      expect(manager.queueService.currentItem, same(a));
      expect(manager.queueService.currentOccurrenceIdentity, same(occurrence));
      expect(manager.tryToggleQueueShuffle(), isTrue);
      expect(manager.queueService.currentIndex, 2);
      for (final mode in [
        RepeatMode.repeatAll,
        RepeatMode.repeatOne,
        RepeatMode.none,
      ]) {
        expect(manager.tryToggleQueueRepeat(), isTrue);
        expect(manager.queueService.repeatMode, mode);
        expect(manager.state.repeatMode, mode);
      }
      expect(manager.state.position, const Duration(seconds: 13));
      expect(backend.stopCalls, stops);
      expect(backend.playedUrls, hasLength(opens));
    });

    test('queue modes are refused while a start or a stop owns the queue', () async {
      final backend = _TestBackend()..playGate = Completer<void>();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      final gate = backend.playGate!;
      final opened = Completer<void>();
      backend.onPlay = (_) {
        if (!opened.isCompleted) opened.complete();
      };
      final a = {'Id': 'a', 'Type': 'Movie'};
      manager.queueService.setQueue([a, {'Id': 'b', 'Type': 'Movie'}]);
      final starting = manager.startQueuedPlayback();
      await opened.future;
      expect(manager.tryToggleQueueShuffle(), isFalse);
      expect(manager.tryToggleQueueRepeat(), isFalse);
      gate.complete();
      await starting;
      final stopGate = Completer<void>();
      backend
        ..stopGate = stopGate
        ..stopEntered = Completer<void>();
      final stopping = manager.stopForBackground(a);
      await backend.stopEntered!.future;
      expect(manager.tryToggleQueueShuffle(), isFalse);
      expect(manager.tryToggleQueueRepeat(), isFalse);
      stopGate.complete();
      await stopping;
      manager.queueService.setQueue([]);
      expect(manager.tryToggleQueueRepeat(), isFalse);
      manager.queueService.setQueue([a]);
      expect(manager.tryToggleQueueShuffle(), isFalse);
    });

    test('a populated queue without a selection cannot toggle modes', () {
      final manager = _manager(_TestBackend(), _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      manager.queueService.addItems(['a', 'b']);
      expect(manager.queueService.currentOccurrenceIdentity, isNull);
      expect(manager.tryToggleQueueShuffle(), isFalse);
      expect(manager.tryToggleQueueRepeat(), isFalse);
      expect(manager.queueService.isShuffled, isFalse);
    });

    test(
      'mode changes are refused while next-season lookup is pending',
      () async {
        final backend = _TestBackend();
        final manager = _manager(backend, _TestResolver(), _TestService());
        addTearDown(manager.dispose);
        var now = DateTime.utc(2026, 12, 3);
        manager.clock = () => now;
        await manager.playItems([
          {'Id': 'e1', 'Type': 'Episode'},
          {'Id': 'e2', 'Type': 'Episode'},
        ], startIndex: 1);
        final next = {'Id': 'next-season', 'Type': 'Episode'};
        final entered = Completer<void>();
        final result = Completer<List<dynamic>>();
        manager.setNextSeasonItemsProvider((_, _, _) {
          entered.complete();
          return result.future;
        });
        now = now.add(const Duration(seconds: 10));
        backend.currentPosition = const Duration(minutes: 30);
        manager.state.setPosition(const Duration(minutes: 30));
        backend.emitCompleted();
        await entered.future.timeout(const Duration(seconds: 3));
        final shuffleChanged = manager.tryToggleQueueShuffle();
        final repeatChanged = manager.tryToggleQueueRepeat();
        result.complete([next]);
        await pumpEventQueue();
        expect(shuffleChanged, isFalse);
        expect(repeatChanged, isFalse);
        expect(manager.queueService.currentItem, same(next));
        expect(backend.playedUrls, hasLength(2));
      },
    );

    test(
      'a completion held for a preview is handled once when released',
      () async {
        final backend = _TestBackend();
        final manager = _manager(backend, _TestResolver(), _TestService());
        addTearDown(manager.dispose);
        var now = DateTime.utc(2026, 12, 3);
        manager.clock = () => now;
        await manager.playItems([
          {'Id': 'a', 'Type': 'Episode'},
          {'Id': 'b', 'Type': 'Episode'},
        ]);
        now = now.add(const Duration(seconds: 10));
        backend.currentPosition = const Duration(minutes: 30);
        manager.state.setPosition(const Duration(minutes: 30));
        manager.suppressAutoNext = true;
        backend.emitCompleted();
        await Future<void>.delayed(Duration.zero);
        expect(backend.playedUrls, hasLength(1));
        // A mode change while held leaves the entry itself unchanged.
        expect(manager.tryToggleQueueRepeat(), isTrue);
        manager.releaseAutoNextSuppression();
        manager.releaseAutoNextSuppression();
        await Future<void>.delayed(Duration.zero);
        expect(backend.playedUrls, hasLength(2));
        expect(manager.queueService.currentIndex, 1);
        manager.toggleShuffle();
        manager.releaseAutoNextSuppression();
        await pumpEventQueue();
        expect(backend.playedUrls, hasLength(2));
      },
    );

    test('a held completion keeps its too-soon classification after a late duplicate', () async {
      final backend = _TestBackend();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      var now = DateTime.utc(2026, 12, 3);
      manager.clock = () => now;
      await manager.playItems([
        {'Id': 'a'},
        {'Id': 'b'},
      ]);
      now = now.add(const Duration(seconds: 1));
      // Near enough the end to advance once the startup window has passed, but
      // not at it, so only the first event's time keeps it too soon.
      const position = Duration(minutes: 29, seconds: 57);
      manager.state.setPosition(position);
      backend.currentPosition = position;
      manager.suppressAutoNext = true;
      backend.emitCompleted();
      now = now.add(const Duration(seconds: 10));
      backend.emitCompleted();
      manager.releaseAutoNextSuppression();
      await Future<void>.delayed(Duration.zero);
      expect(backend.playedUrls, hasLength(1));
    });

    for (final invalidation in [
      'none', // positive control: nothing invalidated, so it must replay
      'cursor',
      'replacement',
      'seek',
      'native-seek',
      'reset',
      'backend',
    ]) {
      test('a held completion cannot act after $invalidation', () async {
        final backend = _SeekableTestBackend();
        final manager = _manager(backend, _TestResolver(), _TestService());
        addTearDown(manager.dispose);
        var now = DateTime.utc(2026, 12, 3);
        manager.clock = () => now;
        final a = {'Id': 'a', 'Type': 'Episode'};
        await manager.playItems([a, a]);
        now = now.add(const Duration(seconds: 10));
        backend.currentPosition = const Duration(minutes: 30);
        manager.state.setPosition(const Duration(minutes: 30));
        manager.suppressAutoNext = true;
        backend.emitCompleted();
        final newBackend = _TestBackend();
        int opens() => backend.playedUrls.length + newBackend.playedUrls.length;
        final before = opens();
        switch (invalidation) {
          case 'none':
            break;
          case 'cursor':
            manager.queueService.jumpTo(1);
          case 'replacement':
            manager.queueService.setQueue([a, a]);
          case 'seek':
            await manager.seekTo(Duration.zero);
          case 'native-seek':
            backend.currentPosition = Duration.zero;
            await manager.notifyExternalSeek(Duration.zero);
          case 'reset':
            backend.emitCompleted(false);
          case 'backend':
            manager.setBackend(newBackend);
        }
        expect(opens(), before, reason: 'invalidation itself must not reopen');
        manager.releaseAutoNextSuppression();
        manager.releaseAutoNextSuppression();
        if (invalidation != 'none') {
          expect(
            opens(),
            before,
            reason: 'releasing an invalid hold must not reopen',
          );
        }
        // Let any follow-up work run to completion before judging.
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(opens(), invalidation == 'none' ? before + 1 : before);
      });
    }

    for (final edit in [
      'insert',
      'reorder',
      'remove',
      'replace',
      'duplicate',
      'supersede',
    ]) {
      test(
        'queue selection keeps occurrence ownership during stop ($edit)',
        () async {
          final backend = _TestBackend();
          final manager = _manager(backend, _TestResolver(), _TestService());
          addTearDown(manager.dispose);
          final a = {'Id': 'a', 'Type': 'Episode'};
          final b = {'Id': 'b', 'Type': 'Episode'};
          final c = {'Id': 'c', 'Type': 'Episode'};
          final x = {'Id': 'x', 'Type': 'Episode'};
          await manager.playItems([a, b, if (edit == 'duplicate') b else c]);
          var ended = 0;
          final subscription = manager.sessionEndedStream.listen(
            (_) => ended++,
          );
          addTearDown(subscription.cancel);
          final queue = manager.queueService;
          final expected = queue.occurrenceIdentityAt(
            edit == 'duplicate' ? 2 : 1,
          );
          final gate = Completer<void>();
          backend
            ..stopGate = gate
            ..stopEntered = Completer<void>();
          final old = manager.playFromQueue(edit == 'duplicate' ? 2 : 1);
          await backend.stopEntered!.future;
          Future<void>? newer;
          switch (edit) {
            case 'insert':
              queue.insertNext(x);
            case 'reorder':
              queue.reorder(2, 1);
            case 'remove':
              queue.removeAt(1);
            case 'replace':
              queue.setQueue([a, b, c]);
            case 'duplicate':
              queue.reorder(2, 1);
            case 'supersede':
              newer = manager.playFromQueue(2);
          }
          gate.complete();
          await old;
          if (newer != null) await newer;
          await pumpEventQueue();
          final abandoned = edit == 'remove' || edit == 'replace';
          expect(backend.playedUrls, hasLength(abandoned ? 1 : 2));
          expect(ended, abandoned ? 1 : 0);
          if (edit == 'supersede') {
            expect(queue.currentItem, same(c));
          } else if (abandoned) {
            expect(queue.currentItem, same(a));
          } else {
            expect(queue.currentOccurrenceIdentity, same(expected));
          }
        },
      );
    }

    for (final edit in [
      'none',
      'insert',
      'reorder',
      'remove',
      'supersede',
      'seek',
      'pause',
    ]) {
      test(
        'finished advance validates its preview after stop ($edit)',
        () async {
          final backend = _SeekableTestBackend();
          final manager = _manager(backend, _TestResolver(), _TestService());
          addTearDown(manager.dispose);
          final a = {'Id': 'a', 'Type': 'Episode'};
          final b = {'Id': 'b', 'Type': 'Episode'};
          final c = {'Id': 'c', 'Type': 'Episode'};
          await manager.playItems([a, b, c]);
          var ended = 0;
          final subscription = manager.sessionEndedStream.listen((_) => ended++);
          addTearDown(subscription.cancel);
          final queue = manager.queueService;
          final gate = Completer<void>();
          backend
            ..stopGate = gate
            ..stopEntered = Completer<void>();
          final advance = manager.nextInQueueAsFinished(
            expectedSuccessor: queue.occurrenceIdentityAt(1),
          );
          await backend.stopEntered!.future;
          Future<void>? selection;
          switch (edit) {
            case 'insert':
              // The incoming remote Play Next handler uses this same mutation.
              queue.insertNext({'Id': 'x', 'Type': 'Episode'});
            case 'reorder':
              queue.reorder(2, 1);
            case 'remove':
              queue.removeAt(1);
            case 'supersede':
              selection = manager.playFromQueue(2);
            case 'seek':
              await manager.seekTo(Duration.zero);
            case 'pause':
              await manager.pause();
          }
          gate.complete();
          await advance;
          if (selection != null) await selection;
          await pumpEventQueue();
          final replaced = edit == 'none' || edit == 'supersede';
          expect(queue.currentItem, same(edit == 'none' ? b : replaced ? c : a));
          expect(backend.playedUrls, hasLength(replaced ? 2 : 1));
          expect(ended, replaced ? 0 : 1);
        },
      );
    }

    test(
      'an invalid queue selection does not stop or reopen playback',
      () async {
        final backend = _TestBackend();
        final manager = _manager(backend, _TestResolver(), _TestService());
        addTearDown(manager.dispose);
        await manager.playItems([
          {'Id': 'a', 'Type': 'Episode'},
        ]);
        final stops = backend.stopCalls;
        await manager.playFromQueue(-1);
        await manager.playFromQueue(1);
        expect(backend.stopCalls, stops);
        expect(backend.playedUrls, hasLength(1));
      },
    );

    test('repeat all advances and wraps with autoplay disabled', () async {
      final backend = _TestBackend();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      var now = DateTime.utc(2026, 12, 3);
      manager.clock = () => now;
      final first = {'Id': 'e1', 'Type': 'Episode'};
      final second = {'Id': 'e2', 'Type': 'Episode'};
      await manager.playItems([first, second]);
      manager.autoAdvanceEnabled = false;
      manager.toggleRepeat();
      for (final expected in [second, first]) {
        now = now.add(const Duration(seconds: 10));
        backend.currentPosition = const Duration(minutes: 30);
        manager.state.setPosition(const Duration(minutes: 30));
        backend.emitCompleted();
        await pumpEventQueue();
        expect(manager.queueService.currentItem, same(expected));
        expect(manager.queueService.repeatMode, RepeatMode.repeatAll);
        expect(backend.startPositions.last, Duration.zero);
      }
      expect(backend.playedUrls, hasLength(3));
    });

    for (final command in ['veto', 'replace', 'stop']) {
      test('pending start keeps ownership across a veto: $command', () async {
        final backend = _TestBackend();
        final manager = _manager(backend, _TestResolver(), _TestService());
        addTearDown(manager.dispose);
        final a = {'Id': 'a', 'Type': 'Episode'};
        final b = {'Id': 'b', 'Type': 'Episode'};
        final c = {'Id': 'c', 'Type': 'Episode'};
        final blocked = {'Id': 'blocked', 'Type': 'Episode'};
        manager.setContentRefusal(
          queueFilter: (item) => identical(item, blocked),
        );
        await manager.playItems([a]);
        final gate = Completer<void>();
        backend
          ..stopGate = gate
          ..stopEntered = Completer<void>();
        final starting = manager.playItems([b, blocked]);
        await backend.stopEntered!.future;
        final source = manager.playbackIntent.source;
        final entry = manager.queueService.currentOccurrenceIdentity;
        await manager.playItems([blocked], autoPlay: false);
        final retained =
            manager.playbackIntent.source == source &&
            identical(manager.queueService.currentOccurrenceIdentity, entry) &&
            !manager.viewerPaused;
        final later = switch (command) {
          'replace' => manager.playItems([c]),
          'stop' => manager.stop(userInitiated: false),
          _ => Future<void>.value(),
        };
        gate.complete();
        await Future.wait([starting, later]);
        expect(retained, isTrue);
        expect(manager.pendingStop, isNull);
        final stopped = command == 'stop';
        expect(backend.playedUrls, hasLength(stopped ? 1 : 2));
        expect(backend.isPlaying, !stopped);
        expect(manager.queueService.items, [
          if (!stopped) command == 'replace' ? c : b,
        ]);
      });
    }

    for (final (boundary, command) in [
      ('resolve', 'pause'),
      ('open', 'pause'),
      ('movie', 'pause'),
      ('resolve', 'resume'),
      ('resolve', 'stop'),
      ('resolve', 'replace'),
    ]) {
      test('unattended replay during $boundary honors $command', () async {
        final backend = _TestBackend()..applyCapturedAutoPlayAfterOpen = true;
        final resolver = _TestResolver();
        final manager = _manager(backend, resolver, _TestService());
        addTearDown(manager.dispose);
        final episode = {
          'Id': 'a',
          'Type': boundary == 'movie' ? 'Movie' : 'Episode',
        };
        final other = {'Id': 'b', 'Type': 'Episode'};
        await manager.playItems([episode]);
        manager.toggleRepeat();
        manager.toggleRepeat();
        final entry = manager.queueService.currentOccurrenceIdentity;
        final gate = Completer<void>();
        if (boundary == 'resolve') {
          resolver.resolveGate = gate;
        } else {
          backend.playGate = gate;
        }
        final replay = manager.nextInQueueAsFinished(unattended: true);
        await pumpEventQueue();
        expect(resolver.resolveGate, isNull);
        expect(backend.playGate, isNull);
        await manager.pause();
        if (command == 'resume') await manager.resume();
        if (command == 'stop') await manager.stop(userInitiated: false);
        if (command == 'replace') await manager.playItems([other]);
        gate.complete();
        await replay;
        expect(backend.playedUrls, hasLength(command == 'stop' ? 1 : 2));
        expect(backend.isPlaying, command == 'resume' || command == 'replace');
        expect(manager.bringupState.unattendedEpisodeTransition, isFalse);
        if (command == 'stop') {
          expect(manager.queueService.items, isEmpty);
        } else if (command == 'replace') {
          expect(manager.queueService.currentItem, same(other));
        } else {
          expect(manager.queueService.currentOccurrenceIdentity, same(entry));
          expect(manager.viewerPaused, command == 'pause');
          if (command == 'pause') {
            await manager.resume();
            expect(backend.isPlaying, isTrue);
            expect(manager.viewerPaused, isFalse);
            expect(backend.playedUrls, hasLength(2));
          }
        }
      });
    }

    for (final offline in [false, true]) {
      test(
        'Stop cancels a replacement waiting on teardown (offline=$offline)',
        () async {
          final backend = _TestBackend();
          final manager = _manager(backend, _TestResolver(), _TestService());
          addTearDown(manager.dispose);
          await manager.playItems([
            {'Id': 'a', 'Type': 'Episode'},
          ]);
          final gate = Completer<void>();
          backend
            ..stopGate = gate
            ..stopEntered = Completer<void>();
          final starting = offline
              ? manager.playOffline('file:///offline/b')
              : manager.playItems([
                  {'Id': 'b', 'Type': 'Episode'},
                ]);
          await backend.stopEntered!.future;
          final stop = manager.stop(userInitiated: false);
          gate.complete();
          await Future.wait([starting, stop]);
          expect(backend.playedUrls, hasLength(1));
          expect(backend.isPlaying, isFalse);
          expect(manager.queueService.items, isEmpty);
          expect(manager.isOfflinePlayback, isFalse);
          expect(manager.pendingStop, isNull);
        },
      );
    }

    for (final (throws, replace) in [
      (false, true),
      (true, false),
      (true, true),
    ]) {
      test(
        'joined offline Stop settles cleanup (throws=$throws, replace=$replace)',
        () async {
          final backend = _SeekableTestBackend();
          final manager = _manager(backend, _TestResolver(), _TestService());
          addTearDown(manager.dispose);
          var now = DateTime.utc(2026, 12, 3);
          manager.clock = () => now;
          final callbackEntered = Completer<void>();
          final callbackGate = Completer<void>();
          var cleanupCalls = 0;
          var offlineAdvances = 0;
          final failure = StateError('offline cleanup failed');
          await manager.playOffline(
            'file:///offline/a',
            queueUrls: ['file:///offline/a', 'file:///offline/b'],
            itemDuration: const Duration(minutes: 30),
            onStop: () async {
              if (++cleanupCalls == 1) callbackEntered.complete();
              await callbackGate.future;
              if (throws) throw failure;
            },
            onAutoNext: (_) async {
              offlineAdvances++;
            },
          );
          final backendGate = Completer<void>();
          backend
            ..stopGate = backendGate
            ..stopEntered = Completer<void>();
          now = now.add(const Duration(seconds: 10));
          backend.currentPosition = const Duration(minutes: 30);
          manager.state.setPosition(backend.currentPosition);
          backend.emitCompleted();
          await backend.stopEntered!.future;
          final stop = manager.stop(userInitiated: false);
          final error = stop.then<Object?>(
            (_) => null,
            onError: (Object e) => e,
          );
          backendGate.complete();
          await callbackEntered.future;
          final pending = manager.pendingStop;
          final replacement = {'Id': 'replacement', 'Type': 'Episode'};
          final start = replace ? manager.playItems([replacement]) : null;
          await pumpEventQueue();
          final callsDuringCleanup = cleanupCalls;
          final opensDuringCleanup = backend.playedUrls.length;
          callbackGate.complete();
          expect(await error, throws ? same(failure) : isNull);
          expect(pending, isNotNull);
          expect(callsDuringCleanup, 1);
          expect(opensDuringCleanup, 1);
          expect(cleanupCalls, 1);
          expect(offlineAdvances, 0);
          if (start == null) {
            expect(manager.queueService.currentItem, isNull);
            expect(backend.isPlaying, isFalse);
            return;
          }
          await start;
          expect(manager.queueService.currentItem, same(replacement));
          expect(backend.isPlaying, isTrue);
          expect(manager.viewerPaused, isFalse);
          expect(manager.isOfflinePlayback, isFalse);
          expect(backend.playedUrls, hasLength(2));
        },
      );
    }

    for (final (naturalEof, command) in [
      for (final eof in [false, true])
        for (final action in ['Stop', 'Pause', 'Seek']) (eof, action),
    ]) {
      test(
        '$command owns a blocked final Repeat One restart (EOF: $naturalEof)',
        () async {
          final backend = _SeekableTestBackend();
          final manager = _manager(backend, _TestResolver(), _TestService());
          addTearDown(manager.dispose);
          var now = DateTime.utc(2026, 12, 3);
          manager.clock = () => now;
          await manager.playItems([
            {'Id': 'a', 'Type': 'Episode'},
            {'Id': 'b', 'Type': 'Episode'},
          ], startIndex: 1);
          manager.toggleRepeat();
          manager.toggleRepeat();
          now = now.add(const Duration(seconds: 10));
          final gate = Completer<void>();
          backend
            ..stopGate = gate
            ..stopEntered = Completer<void>();
          Future<void>? restart;
          if (naturalEof) {
            backend.currentPosition = const Duration(minutes: 30);
            manager.state.setPosition(backend.currentPosition);
            backend.emitCompleted();
          } else {
            restart = manager.nextInQueueAsFinished();
          }
          await backend.stopEntered!.future;
          final action = switch (command) {
            'Stop' => manager.stop(),
            'Pause' => manager.pause(),
            _ => manager.seekTo(Duration.zero),
          };
          await pumpEventQueue();
          gate.complete();
          await action;
          await restart;
          await pumpEventQueue();
          expect(backend.playedUrls, hasLength(1));
          expect(backend.isPlaying, isFalse);
          if (command == 'Stop') expect(manager.queueService.items, isEmpty);
        },
      );
    }

    for (final cancel in ['seek', 'disconnect']) {
      test('coordinated Next holds EOF until $cancel', () async {
        final backend = _SeekableTestBackend();
        final manager = _manager(backend, _TestResolver(), _TestService());
        addTearDown(manager.dispose);
        await manager.playItems([
          {'Id': 'a', 'Type': 'Episode'},
          {'Id': 'b', 'Type': 'Episode'},
        ]);
        final actions = <TransportAction>[];
        manager.setTransportInterceptor((action, {position}) async {
          actions.add(action);
          return true;
        });
        manager.suppressAutoNext = true;
        await manager.nextInQueueAsFinished(
          expectedSuccessor: manager.queueService.occurrenceIdentityAt(1),
        );
        backend.currentPosition = const Duration(minutes: 30);
        manager.state.setPosition(backend.currentPosition);
        backend.emitCompleted();
        await pumpEventQueue();
        expect(actions, [TransportAction.nextAsFinished]);
        expect(manager.hasHeldPlaybackEnd, isTrue);
        if (cancel == 'disconnect') {
          manager.setTransportInterceptor(null);
        } else {
          await manager.seekTo(const Duration(minutes: 5));
        }
        expect(manager.suppressAutoNext, isFalse);
        expect(manager.hasHeldPlaybackEnd, isFalse);
        expect(backend.playedUrls, hasLength(1));
      });
    }

    for (final fromQueue in [false, true]) {
      test(
        '${fromQueue ? 'Queue pick' : 'Play Now'} supersedes a pending autoplay-off exit',
        () async {
          final backend = _SeekableTestBackend();
          final manager = _manager(backend, _TestResolver(), _TestService());
          addTearDown(manager.dispose);
          manager.autoAdvanceEnabled = false;
          final incoming = {'Id': 'b', 'Type': 'Episode'};
          await manager.playItems([
            {'Id': 'a', 'Type': 'Episode'},
            if (fromQueue) incoming,
          ]);
          var exits = 0;
          final sub = manager.sessionEndedStream.listen((_) => exits++);
          addTearDown(sub.cancel);
          final gate = Completer<void>();
          backend
            ..stopGate = gate
            ..stopEntered = Completer<void>();
          backend.currentPosition = const Duration(minutes: 30);
          manager.state.setPosition(backend.currentPosition);
          backend.emitCompleted();
          await backend.stopEntered!.future;
          final start = fromQueue
              ? manager.playFromQueue(1)
              : manager.playItems([incoming]);
          gate.complete();
          await start;
          await pumpEventQueue();
          expect(manager.queueService.currentItem, same(incoming));
          expect(exits, 0);
          expect(backend.isPlaying, isTrue);
          expect(manager.canChangeQueueModes, isTrue);
          backend.currentPosition = const Duration(minutes: 30);
          manager.state.setPosition(backend.currentPosition);
          backend.emitCompleted();
          await pumpEventQueue();
          expect(
            exits,
            1,
            reason: 'the newly selected item must still handle EOF',
          );
        },
      );
    }

    test('Pause while Play Now joins a repeat stop survives open', () async {
      final backend = _TestBackend();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      await manager.playItems([
        {'Id': 'a', 'Type': 'Episode'},
      ]);
      manager.toggleRepeat();
      manager.toggleRepeat();
      final gate = Completer<void>();
      backend
        ..stopGate = gate
        ..stopEntered = Completer<void>();
      final replay = manager.nextInQueueAsFinished();
      await backend.stopEntered!.future;
      final incoming = {'Id': 'b', 'Type': 'Episode'};
      final start = manager.playItems([incoming]);
      await manager.pause();
      gate.complete();
      await replay;
      await start;
      expect(manager.queueService.currentItem, same(incoming));
      expect(backend.isPlaying, isFalse);
      expect(manager.viewerPaused, isTrue);
      expect(manager.bringupState.unattendedEpisodeTransition, isFalse);
    });

    for (final overlap in [false, true]) {
      test('Play Now resets queue modes (joining repeat: $overlap)', () async {
        final backend = _SeekableTestBackend();
        final manager = _manager(backend, _TestResolver(), _TestService());
        addTearDown(manager.dispose);
        var now = DateTime.utc(2026, 12, 17);
        manager.clock = () => now;
        manager.autoAdvanceEnabled = false;
        await manager.playItems([
          {'Id': 'a', 'Type': 'Episode'},
          {'Id': 'b', 'Type': 'Episode'},
        ]);
        manager.toggleShuffle();
        manager.toggleRepeat();
        manager.toggleRepeat();
        final gate = Completer<void>();
        if (overlap) {
          backend
            ..stopGate = gate
            ..stopEntered = Completer<void>();
          now = now.add(const Duration(seconds: 10));
          backend.currentPosition = const Duration(minutes: 30);
          manager.state.setPosition(backend.currentPosition);
          backend.emitCompleted();
          await backend.stopEntered!.future;
        }
        final incoming = {'Id': 'new', 'Type': 'Episode'};
        final start = manager.playItems([incoming]);
        gate.complete();
        await start;
        expect(manager.queueService.currentItem, same(incoming));
        expect(manager.queueService.repeatMode, RepeatMode.none);
        expect(manager.queueService.isShuffled, isFalse);
        expect(manager.state.repeatMode, RepeatMode.none);
        expect(manager.state.isShuffled, isFalse);
        now = now.add(const Duration(seconds: 10));
        backend.currentPosition = const Duration(minutes: 30);
        manager.state.setPosition(backend.currentPosition);
        backend.emitCompleted();
        await pumpEventQueue();
        expect(backend.playedUrls, hasLength(2));
        expect(backend.isPlaying, isFalse);
      });
    }

    for (final (preview, boundary, command) in [
      for (final nextUp in [false, true])
        for (final phase in ['resolve', 'open']) (nextUp, phase, 'pause'),
      (true, 'resolve', 'play'),
      (false, 'resolve', 'stop'),
      (true, 'resolve', 'replace'),
      (true, 'open', 'none'),
    ]) {
      test('manual finished start (Next Up: $preview) during $boundary '
          'honors $command', () async {
        final backend = _TestBackend()..applyCapturedAutoPlayAfterOpen = true;
        final resolver = _TestResolver();
        final manager = _manager(backend, resolver, _TestService());
        addTearDown(manager.dispose);
        final a = {'Id': 'a', 'Type': 'Episode'};
        final b = {'Id': 'b', 'Type': 'Episode'};
        final c = {'Id': 'c', 'Type': 'Episode'};
        await manager.playItems([a, if (preview) b]);
        if (!preview) {
          manager.toggleRepeat();
          manager.toggleRepeat();
        }
        final gate = Completer<void>();
        if (boundary == 'resolve') {
          resolver.resolveGate = gate;
        } else {
          backend.playGate = gate;
        }
        final start = manager.nextInQueueAsFinished(
          expectedSuccessor: manager.queueService.occurrenceIdentityAt(1),
        );
        await pumpEventQueue();
        expect(resolver.resolveGate, isNull);
        expect(backend.playGate, isNull);
        if (command != 'none') await manager.pause();
        if (command == 'play') await manager.resume();
        if (command == 'stop') await manager.stop(userInitiated: false);
        if (command == 'replace') await manager.playItems([c]);
        gate.complete();
        await start;
        expect(manager.bringupState.unattendedEpisodeTransition, isFalse);
        expect(backend.playedUrls, hasLength(command == 'stop' ? 1 : 2));
        if (command == 'stop') {
          expect(manager.queueService.items, isEmpty);
          return;
        }
        final expected = command == 'replace' ? c : (preview ? b : a);
        expect(manager.queueService.currentItem, same(expected));
        expect(backend.isPlaying, command != 'pause');
        expect(manager.viewerPaused, command == 'pause');
        if (command == 'pause') {
          await manager.resume();
          expect(backend.isPlaying, isTrue);
        }
      });
    }

    test('repeat one restarts the same entry with autoplay disabled', () async {
      final backend = _TestBackend();
      final manager = _manager(backend, _TestResolver(), _TestService());
      addTearDown(manager.dispose);
      var now = DateTime.utc(2026, 12, 3);
      manager.clock = () => now;
      await manager.playItems([
        {'Id': 'a', 'Type': 'Episode'},
        {'Id': 'b', 'Type': 'Episode'},
      ]);
      manager.toggleRepeat();
      manager.toggleRepeat();
      manager.autoAdvanceEnabled = false;
      final occurrence = manager.queueService.currentOccurrenceIdentity;
      now = now.add(const Duration(seconds: 10));
      backend.currentPosition = const Duration(minutes: 30);
      manager.state.setPosition(const Duration(minutes: 30));
      backend.emitCompleted();
      await pumpEventQueue();
      expect(backend.playedUrls, hasLength(2));
      expect(backend.startPositions.last, Duration.zero);
      expect(manager.queueService.currentIndex, 0);
      expect(manager.queueService.currentOccurrenceIdentity, same(occurrence));
      expect(manager.queueService.repeatMode, RepeatMode.repeatOne);
    });

    test(
      'finished advance on the last entry restarts it under repeat one '
      'with autoplay disabled',
      () async {
        final backend = _SeekableTestBackend();
        final manager = _manager(backend, _TestResolver(), _TestService());
        addTearDown(manager.dispose);
        var now = DateTime.utc(2026, 12, 3);
        manager.clock = () => now;
        await manager.playItems([
          {'Id': 'a', 'Type': 'Episode'},
          {'Id': 'b', 'Type': 'Episode'},
        ], startIndex: 1);
        manager.toggleRepeat();
        manager.toggleRepeat();
        manager.autoAdvanceEnabled = false;
        final occurrence = manager.queueService.currentOccurrenceIdentity;
        var ended = 0;
        final subscription = manager.sessionEndedStream.listen((_) => ended++);
        addTearDown(subscription.cancel);
        const duration = Duration(minutes: 30);
        manager.state.setDuration(duration);
        manager.state.setPosition(const Duration(minutes: 28));
        now = now.add(const Duration(seconds: 10));

        // The terminal outro asks for a finished advance, which restarts the
        // entry itself rather than waiting for the player to report an end.
        await manager.nextInQueueAsFinished();
        await pumpEventQueue();

        expect(ended, 0);
        expect(backend.playedUrls, hasLength(2));
        expect(backend.startPositions.last, Duration.zero);
        expect(manager.queueService.currentIndex, 1);
        expect(manager.queueService.currentOccurrenceIdentity, same(occurrence));
        expect(manager.queueService.repeatMode, RepeatMode.repeatOne);
      },
    );

    for (final repeatAll in [true, false]) {
      test('one-episode EOF without autoplay, repeat all=$repeatAll', () async {
        final backend = _TestBackend();
        final manager = _manager(backend, _TestResolver(), _TestService());
        addTearDown(manager.dispose);
        var now = DateTime.utc(2026, 12, 3);
        manager.clock = () => now;
        await manager.playItems([{'Id': 'a', 'Type': 'Episode'}]);
        final occurrence = manager.queueService.currentOccurrenceIdentity;
        manager.autoAdvanceEnabled = false;
        if (repeatAll) manager.toggleRepeat();
        var ended = 0;
        final sub = manager.sessionEndedStream.listen((_) => ended++);
        addTearDown(sub.cancel);
        now = now.add(const Duration(seconds: 10));
        backend.currentPosition = const Duration(minutes: 30);
        manager.state.setPosition(backend.currentPosition);
        backend.emitCompleted();
        await pumpEventQueue();
        expect(ended, repeatAll ? 0 : 1);
        expect(backend.playedUrls, hasLength(repeatAll ? 2 : 1));
        expect(manager.queueService.currentOccurrenceIdentity, same(occurrence));
      });
    }
  });
}

extension<T> on Iterable<T> {
  Iterable<T> takeLast(int count) => skip(length - count);
}
