import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';

class _TestBackend extends Fake implements PlayerBackend {
  _TestBackend({this.hevcFromFileOnly = false});

  final bool hevcFromFileOnly;
  bool failNextStop = false;
  bool failNextPlay = false;
  Completer<void>? stopGate;

  @override
  bool get decodesHevcOnlyFromOriginalFile => hevcFromFileOnly;
  @override
  Duration get position => Duration.zero;
  @override
  Duration get duration => const Duration(minutes: 30);
  @override
  Duration get buffer => Duration.zero;
  @override
  bool get isPlaying => false;
  @override
  bool get isBuffering => false;
  @override
  double get playbackSpeed => 1.0;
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
  @override
  Stream<bool> get completedStream => const Stream<bool>.empty();
  @override
  Stream<Map<String, dynamic>>? get errorStream => null;
  @override
  bool get supportsRuntimeTrackSelection => true;
  @override
  bool get canRenderBitmapSubtitles => true;
  @override
  bool get requiresStartupMediaReadyCheck => false;
  @override
  bool get nativelyHandlesStartPosition => true;
  @override
  bool get demuxesEmbeddedSubtitles => true;

  @override
  Map<String, dynamic> getDeviceProfile({
    bool useProgressiveTranscode = false,
  }) => <String, dynamic>{};

  @override
  Future<void> play(
    dynamic mediaItem, {
    Duration startPosition = Duration.zero,
  }) async {
    if (failNextPlay) {
      failNextPlay = false;
      throw StateError('fixture play failure');
    }
  }

  @override
  Future<void> stop() async {
    await stopGate?.future;
    if (failNextStop) {
      failNextStop = false;
      throw StateError('fixture stop failure');
    }
  }

  @override
  Future<void> setSubtitleTrack(
    int trackId, {
    bool isBitmapSubtitle = false,
    String? subtitleCodec,
    bool isExternalSubtitle = false,
    String? externalSubtitleUrl,
  }) async {}
  @override
  Future<void> disableSubtitleTrack() async {}
  @override
  Future<void> waitForTracksReady() async {}
  @override
  Future<void> waitForEmbeddedSubtitleCount(int count) async {}
  @override
  Future<void> setAudioTrack(int trackId) async {}
  @override
  Future<void> addExternalSubtitle(
    String url, {
    String? title,
    String? language,
    String? codec,
  }) async {}
  @override
  Future<void> setSubtitleRendererMode(SubtitleRendererMode mode) async {}
  @override
  void dispose() {}
}

/// Records which version each resolve names and whether it pins it. It
/// answers with the version asked for, or `default`. HEVC copied into HLS
/// (the default) makes the player ask again for the original file.
class _TestResolver extends MediaStreamResolver {
  _TestResolver({this.hevcCopy = true});

  final bool hevcCopy;
  final List<(String?, bool)> asks = <(String?, bool)>[];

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
    asks.add((mediaSourceId, pinMediaSource));
    final transcode = hevcCopy && enableTranscoding && enableDirectStream;
    return StreamResolutionResult(
      streamUrl: 'https://example.test/stream-${asks.length}',
      mediaSourceId: mediaSourceId ?? 'default',
      playSessionId: 'session-${asks.length}',
      playMethod: transcode
          ? StreamPlayMethod.transcode
          : StreamPlayMethod.directStream,
      transcodingReasons: transcode
          ? const ['AudioCodecNotSupported']
          : const [],
      mediaStreams: <Map<String, dynamic>>[
        <String, dynamic>{
          'Type': 'Video',
          'Index': 0,
          'Codec': hevcCopy ? 'hevc' : 'h264',
        },
      ],
    );
  }
}

const _movie = <String, dynamic>{'Id': 'movie-1', 'Type': 'Movie'};
const _preroll = <String, dynamic>{'Id': 'preroll-1', 'Type': 'Trailer'};
const _next = <String, dynamic>{'Id': 'movie-2', 'Type': 'Movie'};

void main() {
  late _TestResolver resolver;
  late PlaybackManager manager;
  late _TestBackend backend;

  void start({bool hevcCopy = true}) {
    resolver = _TestResolver(hevcCopy: hevcCopy);
    manager = PlaybackManager()
      ..setBackend(backend = _TestBackend(hevcFromFileOnly: true))
      ..setResolver(resolver);
  }

  tearDown(() => manager.dispose());

  for (final action in ['next', 'previous', 'select']) {
    test(
      '$action clears both version and pin before the next occurrence',
      () async {
        start(hevcCopy: false);
        await manager.playItems(
          [_movie, _next],
          startIndex: action == 'previous' ? 1 : 0,
          mediaSourceId: 'default',
          pinMediaSource: true,
        );
        resolver.asks.clear();
        final accepted = switch (action) {
          'next' => await manager.tryNextInQueue(),
          'previous' => await manager.tryPreviousInQueue(),
          _ => await manager.tryPlayFromQueue(1),
        };
        expect(accepted, isTrue);
        expect(resolver.asks.first, (null, false));
        resolver.asks.clear();
        await manager.changeAudioTrack(1);
        expect(resolver.asks, [('default', false)]);
      },
    );
  }

  test(
    'failed queue stop retains the active version pin; retry drops it',
    () async {
      start(hevcCopy: false);
      await manager.playItems(
        [_movie, _next],
        mediaSourceId: 'picked',
        pinMediaSource: true,
      );
      backend.failNextStop = true;
      resolver.asks.clear();
      await expectLater(manager.tryNextInQueue(), throwsStateError);
      expect(manager.queueService.currentIndex, 0);
      expect(manager.pendingMediaSourceId, 'picked');
      expect(manager.pendingMediaSourcePinned, isTrue);
      expect(resolver.asks, isEmpty);
      expect(await manager.tryNextInQueue(), isTrue);
      expect(resolver.asks.first, (null, false));
      expect(manager.pendingMediaSourcePinned, isFalse);
    },
  );

  test(
    'preempted generic advance cannot resolve or unpin the newer launch',
    () async {
      start(hevcCopy: false);
      await manager.playItems(
        [_movie, _next],
        mediaSourceId: 'old',
        pinMediaSource: true,
      );
      resolver.asks.clear();
      backend.stopGate = Completer<void>();
      final oldAdvance = manager.next();
      await Future<void>.delayed(Duration.zero);
      final newer = manager.playItems(
        [_movie],
        mediaSourceId: 'new',
        pinMediaSource: true,
      );
      backend.stopGate!.complete();
      await Future.wait([oldAdvance, newer]);
      expect(resolver.asks, [('new', true)]);
      expect(manager.pendingMediaSourceId, 'new');
      expect(manager.pendingMediaSourcePinned, isTrue);
    },
  );

  for (final pendingPick in [false, true]) {
    test(
      'failed preroll clears its source while retaining pending pick=$pendingPick',
      () async {
        start(hevcCopy: false);
        backend.failNextPlay = true;
        final playing = manager.playItems([
          {'Id': 'intro', 'Type': 'Movie', '__moonfinIsPreroll': true},
          _movie,
        ]);
        if (pendingPick) {
          manager.setPendingItemOverrides(
            itemId: 'movie-1',
            mediaSourceId: 'picked',
            pinMediaSource: true,
          );
        }
        await playing;
        expect(resolver.asks, [
          (null, false),
          pendingPick ? ('picked', true) : (null, false),
        ]);
        expect(manager.queueService.currentIndex, 1);
      },
    );
  }

  test('a picked version stays pinned when asked again', () async {
    start();
    await manager.playItems(
      <dynamic>[_movie],
      mediaSourceId: 'version-1',
      pinMediaSource: true,
    );
    expect(resolver.asks, [('version-1', true), ('version-1', true)]);
  });

  test('a version named without a pick is not pinned', () async {
    start();
    await manager.playItems(<dynamic>[_movie], mediaSourceId: 'version-1');
    expect(resolver.asks, [('version-1', false), ('version-1', false)]);
  });

  test('an empty version is not pinned', () async {
    start();
    await manager.playItems(
      <dynamic>[_movie],
      mediaSourceId: '',
      pinMediaSource: true,
    );
    expect(resolver.asks, isNotEmpty);
    expect(resolver.asks.map((ask) => ask.$2), everyElement(isFalse));
  });

  test('a pick held back for a preroll pins its item', () async {
    start();
    final playing = manager.playItems(<dynamic>[_preroll, _movie]);
    manager.setPendingItemOverrides(
      itemId: 'movie-1',
      mediaSourceId: 'version-1',
      pinMediaSource: true,
    );
    await playing;
    resolver.asks.clear();
    await manager.nextInQueue();
    expect(resolver.asks.first, ('version-1', true));
  });

  test(
    'coming back to an item through the queue does not pin it again',
    () async {
      // The default version picked, so the server hands back that same id when
      // the item plays again unpinned.
      start(hevcCopy: false);
      await manager.playItems(
        <dynamic>[_movie, _next],
        mediaSourceId: 'default',
        pinMediaSource: true,
      );
      await manager.nextInQueue();
      await manager.playFromQueue(0);
      resolver.asks.clear();
      await manager.changeAudioTrack(1);
      expect(resolver.asks, [('default', false)]);
    },
  );

  test('forgetting the version drops it and its pin', () async {
    // The external player moves the queue itself and resolves with these.
    start();
    await manager.playItems(
      <dynamic>[_movie, _next],
      mediaSourceId: 'version-1',
      pinMediaSource: true,
    );
    manager.forgetMediaSource();
    expect(manager.pendingMediaSourceId, isNull);
    expect(manager.pendingMediaSourcePinned, isFalse);
  });
}
