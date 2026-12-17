import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/data/offline/offline_catalog.dart';
import 'package:moonfin/data/services/media_server_client_factory.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/l10n/app_localizations_en.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';
import 'package:moonfin/playback/playlist_session_checkpoint.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_session_playback.dart';
import 'package:moonfin/playback/playlist_session_restore.dart';
import 'package:moonfin/playback/playlist_session_store.dart';
import 'package:moonfin/playback/playlist_session_sync.dart';
import 'package:moonfin/playback/playlist_sync_protocol.dart';
import 'package:moonfin/ui/navigation/continue_playlists.dart';
import 'package:moonfin/ui/navigation/playlist_sync_ui.dart';
import 'package:moonfin/ui/navigation/saved_playlist_playback.dart';
import 'package:moonfin/util/platform_detection.dart';
import 'package:playback_core/playback_core.dart';
import 'package:server_core/server_core.dart';

class _Items extends Fake implements ItemsApi {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #getItems) return Future.value({'Items': const []});
    if (invocation.memberName == #getPlaylistItems) return Future.value({'Items': const []});
    return super.noSuchMethod(invocation);
  }
}

class _Client extends Fake implements MediaServerClient {
  @override
  String? userId = 'u';
  @override
  final ItemsApi itemsApi = _Items();
}

class _Factory extends Fake implements MediaServerClientFactory {
  _Factory(this.client);
  final MediaServerClient client;
  @override
  MediaServerClient? getClientIfExists(String serverId) => serverId == 's' ? client : null;
  @override
  String serverIdOf(MediaServerClient client) => 's';
}

class _Manager extends Fake implements PlaybackManager {
  @override
  final QueueService queueService = QueueService();
}

class _Catalog extends Fake implements OfflineCatalog {}

class _Offline extends Fake implements OfflineStreamResolver {}

class _Sessions extends PlaylistSessionPlayback {
  _Sessions(MediaServerClient client, PlaylistSessionCheckpoint checkpoints)
    : super(_Manager(), _Factory(client), checkpoints, _Catalog(), _Offline());

  @override
  Future<({Map<String, AggregatedItem> media, bool sourceUnavailable, bool offline})> resolve(
    PlaylistSession saved,
    bool Function() wanted,
  ) async => (
    media: {
      for (final id in saved.itemIds.toSet()) id: AggregatedItem(id: id, serverId: 's', rawData: {'Id': id}),
    },
    sourceUnavailable: false,
    offline: false,
  );
}

/// Scripted sync state; nothing goes over the network.
class _Sync extends PlaylistSessionSync {
  _Sync(PlaylistSessionStore store) : super(store, transportFor: (_, _) => null, deviceName: 'Here');

  final status = <String, PlaylistSyncStatus>{};
  final remote = <String, PlaylistSyncView>{};
  final plans = <PlaylistResumePlan>[];
  final calls = <String>[];

  /// Playlists whose Resume was prepared as a takeover, and the outcomes the
  /// engine reports for them.
  final armed = <String>{};
  final notices = StreamController<PlaylistTakeoverNotice>.broadcast();
  @override
  Stream<PlaylistTakeoverNotice> get takeoverNotices => notices.stream;
  @override
  bool takeoverArmed(PlaylistSessionKey key) => armed.contains(key.playlist);
  var enabled = false;

  @override
  PlaylistSyncStatus statusOf(PlaylistSessionKey key) => status[key.playlist] ?? PlaylistSyncStatus.off;
  @override
  PlaylistSyncView? remoteOf(PlaylistSessionKey key) => remote[key.playlist];
  @override
  bool showsRemote(PlaylistSessionKey key) =>
      statusOf(key) == PlaylistSyncStatus.remote || statusOf(key) == PlaylistSyncStatus.playingElsewhere;
  @override
  List<PlaylistSyncView> remoteOnly(String server, String user, Set<String> local) => [
    for (final v in remote.values)
      if (!local.contains(v.playlistId) && v.isActive) v,
  ];
  @override
  Future<void> refresh(String server, String user) async => calls.add('refresh');
  @override
  Future<PlaylistResumePlan> prepareResume(
    PlaylistSessionKey key, {
    required PlaylistSession? local,
    required bool Function() wanted,
    bool takeover = false,
  }) async {
    calls.add('prepare${takeover ? '+takeover' : ''}');
    return plans.isEmpty ? const ResumeLocal() : plans.removeAt(0);
  }

  @override
  void keepLocalOnResume(PlaylistSessionKey key, PlaylistSyncView view) => calls.add('keepLocal');
  @override
  void dismissed(PlaylistSessionKey key, {bool takeover = false}) =>
      calls.add('dismissed${takeover ? '+takeover' : ''}');
  DateTime? lastAt;
  var waitingCount = 0;
  var refused = false;
  var reachable = true;

  /// This Moonbase no longer offers sync.
  var unsupported = false;

  @override
  DateTime? lastSynced(String server, String user) => lastAt;
  @override
  int waiting(String server, String user) => waitingCount;
  @override
  bool signInRefused(String server, String user) => refused;
  @override
  bool enabledFor(String server, String user) => enabled;
  @override
  Future<PlaylistSyncAvailability> availability(String server, String user) async => unsupported
      ? PlaylistSyncAvailability.unsupported
      : enabled
      ? PlaylistSyncAvailability.on
      : PlaylistSyncAvailability.off;
  @override
  Future<PlaylistSyncAvailability> setEnabled(String server, String user, bool on) async {
    calls.add('enabled=$on');
    if (!reachable) return PlaylistSyncAvailability.unavailable;
    enabled = on;
    return on ? PlaylistSyncAvailability.on : PlaylistSyncAvailability.off;
  }
}

PlaylistSession _session(String playlist, String name, {int current = 0, int ms = 5000}) => PlaylistSession(
  serverId: 's',
  userId: 'u',
  playlistId: playlist,
  playlistName: name,
  itemIds: ['a', 'b', 'a'],
  activeOrder: [2, 0, 1],
  originalOrder: [0, 1, 2],
  currentOccurrence: current,
  positionMs: ms,
  shuffled: true,
  repeat: 'none',
);

PlaylistSyncView _view(String playlist, String name, {String device = 'Fire TV', bool playing = false, int position = 3}) =>
    PlaylistSyncView.parse({
      'playlistId': playlist,
      'state': 'active',
      'epoch': 1,
      'revision': 4,
      'fence': 2,
      'owner': {'id': 'dev-other', 'name': device},
      'active': playing,
      'structure': 'abc',
      'name': name,
      'occurrences': 3,
      'shuffled': true,
      'position': position,
      'currentItemId': 'b',
      'cursor': {'occurrence': 1, 'positionMs': 42000, 'repeat': 'none', 'playing': playing},
      'updatedAt': DateTime(2026, 12, 5, 8).millisecondsSinceEpoch,
    })!;

const _p1 = PlaylistQueueOrigin(serverId: 's', userId: 'u', playlistId: 'p1');

void main() {
  late PlaylistSessionStore store;
  late _Sync sync;
  late List<PlaylistSessionRestore> launched;

  setUp(() async {
    final client = _Client();
    store = PlaylistSessionStore(NativeDatabase.memory());
    sync = _Sync(store);
    launched = [];
    debugSavedPlaylistStart = (context, plan, source) async {
      launched.add(plan);
      return true;
    };
    GetIt.instance
      ..registerSingleton<MediaServerClient>(client)
      ..registerSingleton<PlaylistSessionPlayback>(_Sessions(client, PlaylistSessionCheckpoint(store, sync: sync)));
    await store.replace(_session('p1', 'Morning'), isCurrent: () => true);
  });

  tearDown(() async {
    debugSavedPlaylistStart = null;
    await GetIt.instance.reset();
    await store.close();
  });

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
  }

  Widget app(Widget child) => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: child),
  );

  Future<void> press(WidgetTester tester, void Function(BuildContext) onTap) async {
    await tester.pumpWidget(
      app(Builder(builder: (context) => TextButton(onPressed: () => onTap(context), child: const Text('open')))),
    );
    await tester.tap(find.text('open'));
    await settle(tester);
  }

  group('Continue Playlists', () {
    testWidgets('shows a session saved only on another device, and newer progress from one', (tester) async {
      await tester.runAsync(() => store.replace(_session('p2', 'Evening'), isCurrent: () => true));
      sync.remote['p9'] = _view('p9', 'Road trip');
      sync.remote['p2'] = _view('p2', 'Evening', device: 'Phone');
      sync.status
        ..['p1'] = PlaylistSyncStatus.synced
        ..['p2'] = PlaylistSyncStatus.remote
        ..['p9'] = PlaylistSyncStatus.remote;
      final model = ContinuePlaylists();
      await tester.runAsync(model.refresh);
      final byId = {for (final e in model.entries) e.key.playlist: e};
      expect(byId.keys, containsAll(['p1', 'p2', 'p9']));
      expect(byId['p9']!.summary!.positionMs, 42000);
      expect(byId['p9']!.name, 'Road trip');
      expect(byId['p2']!.summary!.positionMs, 42000, reason: 'the newer progress from the phone');
      expect(byId['p1']!.summary!.positionMs, 5000, reason: 'in step: this device');
      expect(byId['p2']!.syncDevice, 'Phone');
      expect(sync.calls, contains('refresh'));
      model.dispose();
    });

    testWidgets('a sync badge keeps the card the same size', (tester) async {
      for (final scale in [1.0, 2.0]) {
        for (final status in PlaylistSyncStatus.values) {
          final entry = ContinuePlaylistEntry(
            key: (server: 's', user: 'u', playlist: 'p1'),
            updatedAt: DateTime(2026),
            summary: _view('p1', 'A playlist with a rather long name', device: 'Living room Fire TV').summary,
            sync: status,
            syncDevice: 'Living room Fire TV',
          );
          late double expected;
          await tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: app(
                Center(
                  child: Builder(
                    builder: (context) {
                      expected = ContinuePlaylistCard.layoutHeight(context, 150);
                      return SizedBox(width: 150, child: ContinuePlaylistCard(entry: entry, width: 150));
                    },
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull, reason: '$status at $scale');
          expect(
            tester.getSize(find.byType(ContinuePlaylistCard)).height,
            moreOrLessEquals(expected, epsilon: 0.5),
            reason: '$status at $scale',
          );
          final labels = {
            PlaylistSyncStatus.synced: 'Synced',
            PlaylistSyncStatus.pending: 'Waiting to sync',
            PlaylistSyncStatus.localOnly: 'On this device only',
            PlaylistSyncStatus.remote: 'Continued on Living room Fire TV',
            PlaylistSyncStatus.playingElsewhere: 'Playing on Living room Fire TV',
            PlaylistSyncStatus.conflict: 'Different progress on Living room Fire TV',
            PlaylistSyncStatus.ended: 'Finished or dismissed on Living room Fire TV',
            PlaylistSyncStatus.tooLarge: 'Too large to sync; kept on this device',
          };
          if (labels[status] case final label?) {
            expect(find.byTooltip(label), findsOneWidget, reason: '$status');
          } else {
            expect(find.byType(Tooltip), findsNWidgets(1), reason: 'only shuffle when off');
          }
        }
      }
    });
  });

  group('Resume', () {
    testWidgets('newer progress from another device resumes without asking', (tester) async {
      sync.plans.add(ResumeRemote(_session('p1', 'Morning', current: 1, ms: 42000), _view('p1', 'Morning')));
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.byType(Dialog), findsNothing);
      expect(launched.single.saved.positionMs, 42000);
    });

    testWidgets('taking over from a playing device asks first', (tester) async {
      sync.plans.add(ResumePlayingElsewhere(_view('p1', 'Morning', playing: true)));
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.text('Playing on Fire TV'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await settle(tester);
      expect(launched, isEmpty);
      expect(sync.calls.where((c) => c.startsWith('prepare')), ['prepare']);

      sync.plans
        ..add(ResumePlayingElsewhere(_view('p1', 'Morning', playing: true)))
        ..add(ResumeRemote(_session('p1', 'Morning', current: 1, ms: 42000), _view('p1', 'Morning')));
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      await tester.tap(find.text('Continue here'));
      await settle(tester);
      expect(sync.calls.where((c) => c.startsWith('prepare')), ['prepare', 'prepare', 'prepare+takeover']);
      expect(launched.single.saved.positionMs, 42000);
    });

    testWidgets('different progress on both devices lets the user choose', (tester) async {
      final mine = _session('p1', 'Morning');
      final theirs = _session('p1', 'Morning', current: 1, ms: 42000);
      sync.plans.add(ResumeConflict(theirs, _view('p1', 'Morning'), mine));
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.text('Which progress?'), findsOneWidget);
      expect(find.text('Continue from Fire TV'), findsOneWidget);
      await tester.tap(find.text("Keep this device's progress"));
      await settle(tester);
      expect(sync.calls, contains('keepLocal'));
      expect(launched.single.saved.positionMs, 5000);

      sync.plans.add(ResumeConflict(theirs, _view('p1', 'Morning'), mine));
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      await tester.tap(find.text('Continue from Fire TV'));
      await settle(tester);
      expect(launched.last.saved.positionMs, 42000);
    });

    testWidgets('ended elsewhere: resume this device\'s progress or remove it', (tester) async {
      final ended = PlaylistSyncView.parse({..._view('p1', 'Morning').toJson(), 'state': 'dismissed'})!;
      sync.plans.add(ResumeEnded(ended, _session('p1', 'Morning')));
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(find.text('Ended on Fire TV'), findsOneWidget);
      await tester.tap(find.text('Remove from this device'));
      await settle(tester);
      expect(launched, isEmpty);
      expect(await tester.runAsync(() => store.keysFor('s', 'u')), isEmpty);
    });
  });

  group('Takeover notice watch', () {
    const refused = PlaylistTakeoverNotice(
      (server: 's', user: 'u', playlist: 'p1'),
      PlaylistTakeoverFailure.elsewhere,
      'Fire TV',
    );
    const other = PlaylistTakeoverNotice(
      (server: 's', user: 'u', playlist: 'p2'),
      PlaylistTakeoverFailure.elsewhere,
      'Fire TV',
    );
    final toast = find.textContaining('this device only');

    Future<void> emit(WidgetTester tester, PlaylistTakeoverNotice n) async {
      sync.notices.add(n);
      await tester.pump();
      await tester.pump();
    }

    /// Lets any toast still showing run out its 8 seconds.
    Future<void> drain(WidgetTester tester) => tester.pump(const Duration(seconds: 9));

    NavigatorState rootOf(WidgetTester tester) => tester.state<NavigatorState>(find.byType(Navigator));

    testWidgets('a takeover Resume tells the user over the player when the takeover is refused', (tester) async {
      sync.armed.add('p1');
      sync.plans.add(ResumeRemote(_session('p1', 'Morning', current: 1, ms: 42000), _view('p1', 'Morning')));
      debugSavedPlaylistStart = (context, plan, source) async {
        launched.add(plan);
        return true;
      };
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(sync.notices.hasListener, isTrue, reason: 'watching while the takeover is in flight');
      await emit(tester, other);
      expect(toast, findsNothing, reason: 'another playlist\'s outcome is not this one\'s');
      await emit(tester, refused);
      expect(toast, findsOneWidget);
      expect(find.textContaining('Fire TV'), findsOneWidget);
      await drain(tester);
      expect(toast, findsNothing);
    });

    testWidgets('a Resume that is not a takeover creates no watch and shows nothing', (tester) async {
      sync.plans.add(ResumeRemote(_session('p1', 'Morning', current: 1, ms: 42000), _view('p1', 'Morning')));
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(sync.armed, isEmpty);
      expect(sync.notices.hasListener, isFalse);
      await emit(tester, refused);
      expect(toast, findsNothing);
    });

    testWidgets('a start that does not open the player stops watching', (tester) async {
      sync.armed.add('p1');
      sync.plans.add(ResumeRemote(_session('p1', 'Morning', current: 1, ms: 42000), _view('p1', 'Morning')));
      debugSavedPlaylistStart = (context, plan, source) async => false;
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(sync.notices.hasListener, isFalse);
      await emit(tester, refused);
      expect(toast, findsNothing);
      await drain(tester);
    });

    testWidgets('a start that throws stops watching', (tester) async {
      sync.armed.add('p1');
      sync.plans.add(ResumeRemote(_session('p1', 'Morning', current: 1, ms: 42000), _view('p1', 'Morning')));
      debugSavedPlaylistStart = (context, plan, source) async => throw StateError('player failed');
      await press(tester, (context) => resumeSavedPlaylist(context, _p1));
      expect(sync.notices.hasListener, isFalse);
      await emit(tester, refused);
      expect(toast, findsNothing);
      await drain(tester);
    });

    testWidgets('a newer takeover of the same session replaces the older watch', (tester) async {
      await tester.pumpWidget(app(const SizedBox.expand()));
      final l10n = AppLocalizationsEn();
      final first = watchPlaylistTakeover(rootOf(tester), sync, refused.key, l10n)!;
      final second = watchPlaylistTakeover(rootOf(tester), sync, refused.key, l10n)!;
      expect(identical(first, second), isFalse);
      await emit(tester, refused);
      expect(toast, findsOneWidget, reason: 'one outcome, one message, never one per watch');
      await drain(tester);
      first.cancel();
      second.cancel();
    });

    testWidgets('cancelling a replaced watch does not end the current one', (tester) async {
      await tester.pumpWidget(app(const SizedBox.expand()));
      final l10n = AppLocalizationsEn();
      final first = watchPlaylistTakeover(rootOf(tester), sync, refused.key, l10n)!;
      watchPlaylistTakeover(rootOf(tester), sync, refused.key, l10n);
      first.cancel();
      await emit(tester, refused);
      expect(toast, findsOneWidget);
      await drain(tester);
    });

    testWidgets('only the first outcome is reported; the watch ends with it', (tester) async {
      await tester.pumpWidget(app(const SizedBox.expand()));
      watchPlaylistTakeover(rootOf(tester), sync, refused.key, AppLocalizationsEn());
      await emit(tester, refused);
      expect(toast, findsOneWidget);
      await drain(tester);
      expect(sync.notices.hasListener, isFalse);
      await emit(tester, refused);
      expect(toast, findsNothing);
    });

    testWidgets('cancelling the watch stops it reporting', (tester) async {
      await tester.pumpWidget(app(const SizedBox.expand()));
      final watch = watchPlaylistTakeover(rootOf(tester), sync, refused.key, AppLocalizationsEn())!;
      watch.cancel();
      expect(sync.notices.hasListener, isFalse);
      await emit(tester, refused);
      expect(toast, findsNothing);
    });

    testWidgets('watches of different playlists are independent', (tester) async {
      await tester.pumpWidget(app(const SizedBox.expand()));
      final l10n = AppLocalizationsEn();
      watchPlaylistTakeover(rootOf(tester), sync, refused.key, l10n);
      watchPlaylistTakeover(rootOf(tester), sync, other.key, l10n);
      await emit(tester, refused);
      expect(toast, findsOneWidget);
      await drain(tester);
      await emit(tester, other);
      expect(toast, findsOneWidget);
      await drain(tester);
    });

    testWidgets('there is nothing to watch without a navigator or a sync engine', (tester) async {
      await tester.pumpWidget(app(const SizedBox.expand()));
      expect(watchPlaylistTakeover(null, sync, refused.key, AppLocalizationsEn()), isNull);
      expect(watchPlaylistTakeover(rootOf(tester), null, refused.key, AppLocalizationsEn()), isNull);
    });

    test('the production window is six minutes', () {
      expect(playlistTakeoverWatch, const Duration(minutes: 6));
    });

    group('expiry, on an injected clock', () {
      var clock = DateTime(2026, 12, 6, 12);
      DateTime now() => clock;
      setUp(() => clock = DateTime(2026, 12, 6, 12));

      Future<void> startAndFinishAfter(WidgetTester tester, Duration after, {bool expectShown = true}) async {
        await tester.pumpWidget(app(const SizedBox.expand()));
        watchPlaylistTakeover(rootOf(tester), sync, refused.key, AppLocalizationsEn(), now: now);
        clock = clock.add(after);
        await emit(tester, refused);
        expect(toast, expectShown ? findsOneWidget : findsNothing);
        await drain(tester);
      }

      testWidgets('an outcome just inside the window is reported', (tester) async {
        await startAndFinishAfter(tester, const Duration(minutes: 5, seconds: 59, milliseconds: 999));
      });

      testWidgets('an outcome exactly at six minutes is still reported', (tester) async {
        await startAndFinishAfter(tester, const Duration(minutes: 6));
      });

      testWidgets('an outcome a microsecond past six minutes is not reported', (tester) async {
        await startAndFinishAfter(tester, const Duration(minutes: 6, microseconds: 1), expectShown: false);
      });

      testWidgets('an expired watch ends with its late outcome and reports nothing after', (tester) async {
        await startAndFinishAfter(tester, const Duration(minutes: 7), expectShown: false);
        expect(sync.notices.hasListener, isFalse);
        clock = clock.subtract(const Duration(minutes: 6));
        await emit(tester, refused);
        expect(toast, findsNothing);
      });

      testWidgets('a replacement watch has its own window from when it started', (tester) async {
        await tester.pumpWidget(app(const SizedBox.expand()));
        final l10n = AppLocalizationsEn();
        watchPlaylistTakeover(rootOf(tester), sync, refused.key, l10n, now: now);
        clock = clock.add(const Duration(minutes: 5));
        watchPlaylistTakeover(rootOf(tester), sync, refused.key, l10n, now: now);
        clock = clock.add(const Duration(minutes: 5)); // 10 min after the first, 5 after the second
        await emit(tester, refused);
        expect(toast, findsOneWidget);
        await drain(tester);
      });

      testWidgets('a replacement does not extend the window of a different playlist', (tester) async {
        await tester.pumpWidget(app(const SizedBox.expand()));
        final l10n = AppLocalizationsEn();
        watchPlaylistTakeover(rootOf(tester), sync, other.key, l10n, now: now);
        clock = clock.add(const Duration(minutes: 5));
        watchPlaylistTakeover(rootOf(tester), sync, refused.key, l10n, now: now);
        clock = clock.add(const Duration(minutes: 2)); // 7 min for the first, 2 for the second
        await emit(tester, other);
        expect(toast, findsNothing);
        await emit(tester, refused);
        expect(toast, findsOneWidget);
        await drain(tester);
      });
    });
  });

  group('Playback started here while another device holds the session', () {
    const held = PlaylistTakeoverNotice(
      (server: 's', user: 'u', playlist: 'p1'),
      PlaylistTakeoverFailure.held,
      'Fire TV',
    );
    const heldUnknown = PlaylistTakeoverNotice(
      (server: 's', user: 'u', playlist: 'p1'),
      PlaylistTakeoverFailure.held,
      '',
    );
    const refused = PlaylistTakeoverNotice(
      (server: 's', user: 'u', playlist: 'p1'),
      PlaylistTakeoverFailure.elsewhere,
      'Fire TV',
    );
    final toast = find.textContaining('this device only');

    Future<NavigatorState> mount(WidgetTester tester) async {
      await tester.pumpWidget(app(const SizedBox.expand()));
      return tester.state<NavigatorState>(find.byType(Navigator));
    }

    Future<void> emit(WidgetTester tester, PlaylistTakeoverNotice n) async {
      sync.notices.add(n);
      await tester.pump();
      await tester.pump();
    }

    Future<void> drain(WidgetTester tester) => tester.pump(const Duration(seconds: 9));

    test('the message names the device that keeps the session and asks nothing', () {
      final l10n = AppLocalizationsEn();
      final named = playlistTakeoverMessage(l10n, held);
      expect(named, contains('Fire TV'));
      expect(named, contains('this device only'));
      expect(named, contains('stays synced there'));
      expect(named, isNot(contains('take over')), reason: 'no takeover was attempted');
      expect(named, isNot(contains('?')));
      final unknown = playlistTakeoverMessage(l10n, heldUnknown);
      expect(unknown, contains('this device only'));
      expect(unknown, isNot(contains('take over')));
    });

    testWidgets('a refused fresh start is shown once over the screen it is on', (tester) async {
      final navigator = await mount(tester);
      final sub = watchPlaylistHeld(() => navigator, sync, () => AppLocalizationsEn());
      await emit(tester, held);
      expect(toast, findsOneWidget);
      expect(find.textContaining('Fire TV'), findsOneWidget);
      await drain(tester);
      expect(toast, findsNothing);
      unawaited(sub!.cancel());
    });

    testWidgets('takeover outcomes are not this listener\'s to show', (tester) async {
      final navigator = await mount(tester);
      final sub = watchPlaylistHeld(() => navigator, sync, () => AppLocalizationsEn());
      await emit(tester, refused);
      expect(toast, findsNothing);
      unawaited(sub!.cancel());
    });

    testWidgets('a takeover watch does not also show a held notice: one message in all', (tester) async {
      final navigator = await mount(tester);
      final sub = watchPlaylistHeld(() => navigator, sync, () => AppLocalizationsEn());
      watchPlaylistTakeover(navigator, sync, held.key, AppLocalizationsEn());
      await emit(tester, held);
      expect(toast, findsOneWidget);
      await drain(tester);
      unawaited(sub!.cancel());
    });

    testWidgets('without a screen to show it on, nothing happens and nothing throws', (tester) async {
      final sub = watchPlaylistHeld(() => null, sync, () => null);
      await emit(tester, held);
      unawaited(sub!.cancel());
    });

    testWidgets('a cancelled listener shows nothing', (tester) async {
      final navigator = await mount(tester);
      final sub = watchPlaylistHeld(() => navigator, sync, () => AppLocalizationsEn());
      unawaited(sub!.cancel());
      await emit(tester, held);
      expect(toast, findsNothing);
    });

    test('there is no listener without a sync engine', () {
      expect(watchPlaylistHeld(() => null, null, () => null), isNull);
    });
  });

  testWidgets('dismissing a session another device is playing asks, then dismisses it everywhere', (tester) async {
    sync.status['p1'] = PlaylistSyncStatus.playingElsewhere;
    sync.remote['p1'] = _view('p1', 'Morning', playing: true);
    await press(tester, (context) => showSavedPlaylistActions(context, _p1));
    await tester.tap(find.text('Dismiss'));
    await settle(tester);
    expect(find.text('Fire TV is playing this now. Dismiss it on every device?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Dismiss'));
    await settle(tester);
    expect(sync.calls, contains('dismissed+takeover'));
  });

  testWidgets('the saved list labels sync state and opens the sync setting', (tester) async {
    sync.status['p1'] = PlaylistSyncStatus.pending;
    sync.remote['p9'] = _view('p9', 'Road trip');
    sync.status['p9'] = PlaylistSyncStatus.remote;
    await press(tester, showSavedPlaylistPlayback);
    expect(find.text('Road trip'), findsOneWidget);
    expect(find.text('3 of 3 · Continued on Fire TV'), findsOneWidget);
    expect(find.textContaining('Waiting to sync'), findsOneWidget);
    await tester.tap(find.text('Sync playlist sessions'));
    await settle(tester);
    await tester.tap(find.byType(Switch));
    await settle(tester);
    expect(sync.calls, contains('enabled=true'));
    expect(find.text("Add this device's sessions"), findsOneWidget);
  });

  group('Sync setting (Settings > Plugin and See All)', () {
    testWidgets('is offered for the signed-in account and says when it last synced', (tester) async {
      expect(playlistSyncOffered(), isTrue);
      sync
        ..enabled = true
        ..lastAt = DateTime.now()
        ..waitingCount = 2;
      await press(tester, openPlaylistSyncSettings);
      expect(find.textContaining('Last synced '), findsOneWidget);
      expect(find.textContaining('2 changes waiting to sync'), findsOneWidget);
      expect(find.textContaining("didn't accept this sign-in"), findsNothing);
    });

    testWidgets('healthy and never synced: no warnings, just the state', (tester) async {
      sync.enabled = true;
      await press(tester, openPlaylistSyncSettings);
      expect(find.text('Not synced yet'), findsOneWidget);
      expect(find.textContaining('waiting'), findsNothing);
      expect(find.textContaining("couldn't be reached"), findsNothing);
    });

    testWidgets('an unreachable Moonbase and a refused sign-in are explained', (tester) async {
      sync.reachable = false;
      await press(tester, openPlaylistSyncSettings);
      await tester.tap(find.byType(Switch));
      await settle(tester);
      expect(find.textContaining("couldn't be reached"), findsOneWidget);
      expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
      expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNotNull, reason: 'can try again');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      sync
        ..reachable = true
        ..enabled = true
        ..refused = true;
      await tester.tap(find.text('open'));
      await settle(tester);
      expect(find.textContaining("didn't accept this sign-in"), findsOneWidget);
    });

    testWidgets('keyboard and D-pad: the switch takes focus, arrows move, Back closes', (tester) async {
      PlatformDetection.setInterfaceLayout(InterfaceLayout.tv);
      addTearDown(() => PlatformDetection.setInterfaceLayout(InterfaceLayout.automatic));
      sync.enabled = true;
      await press(tester, openPlaylistSyncSettings);
      final switchTile = find.byType(SwitchListTile);
      bool focusedIn(Finder f) {
        final focus = FocusManager.instance.primaryFocus?.context;
        if (focus == null) return false;
        final tile = f.evaluate().single;
        var inside = false;
        focus.visitAncestorElements((e) => !(inside = identical(e, tile)));
        return inside;
      }
      expect(focusedIn(switchTile), isTrue, reason: 'the switch is focused first');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(focusedIn(switchTile), isFalse, reason: 'arrow down moves on');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await settle(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('sync saved as on can be turned off after Moonbase stops offering it', (tester) async {
      sync
        ..enabled = true
        ..unsupported = true;
      await press(tester, openPlaylistSyncSettings);
      expect(find.textContaining("can't sync"), findsOneWidget);
      final toggle = tester.widget<Switch>(find.byType(Switch));
      expect(toggle.value, isTrue, reason: 'shows the saved setting');
      expect(toggle.onChanged, isNotNull, reason: 'can still be turned off');
      await tester.tap(find.byType(Switch));
      await settle(tester);
      expect(sync.calls, contains('enabled=false'));
      expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
    });

    testWidgets('the open setting follows sync as it changes', (tester) async {
      sync.enabled = true;
      await press(tester, openPlaylistSyncSettings);
      expect(find.textContaining('waiting'), findsNothing);
      sync
        ..waitingCount = 3
        ..refused = true;
      sync.changes.value++;
      await tester.pump();
      expect(find.textContaining('3 changes waiting to sync'), findsOneWidget);
      expect(find.textContaining("didn't accept this sign-in"), findsOneWidget);
    });

    testWidgets('after an account switch the open setting changes nothing', (tester) async {
      sync.enabled = true;
      await press(tester, openPlaylistSyncSettings);
      GetIt.instance
        ..unregister<MediaServerClient>()
        ..registerSingleton<MediaServerClient>(_Client());
      await tester.tap(find.byType(Switch));
      await settle(tester);
      expect(sync.calls, isNot(contains('enabled=false')), reason: 'not acted on for the previous account');
    });
  });
}
