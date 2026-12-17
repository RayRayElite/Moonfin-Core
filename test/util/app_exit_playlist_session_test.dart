import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:moonfin/playback/playlist_session_playback.dart';
import 'package:moonfin/util/app_exit.dart';
import 'package:playback_core/playback_core.dart';

final _calls = <String>[];

class _Manager extends Fake implements PlaybackManager {
  @override
  Future<void> checkpointPlaylistPlayback() async {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    _calls.add('checkpoint saved');
  }
}

class _Sessions extends Fake implements PlaylistSessionPlayback {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'exit saves the playlist checkpoint before closing its database',
    () async {
      final di = GetIt.instance;
      addTearDown(di.reset);
      di.registerSingleton<PlaybackManager>(_Manager());
      di.registerLazySingleton<PlaylistSessionPlayback>(
        _Sessions.new,
        dispose: (_) => _calls.add('session database closed'),
      );
      di<PlaylistSessionPlayback>(); // opened during this run
      await AppExit.prepareForExit();
      expect(_calls, ['checkpoint saved', 'session database closed']);
    },
  );
}
