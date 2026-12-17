import 'dart:ffi';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/open.dart';

import '../util/platform_detection.dart';

QueryExecutor openConnection() => LazyDatabase(() async {
  if (PlatformDetection.isAppleTV) {
    // tvOS only offers purgeable storage for large files. A cache database
    // would falsely acknowledge checkpoints as durable.
    throw UnsupportedError(
      'Durable playlist checkpoints are unavailable on tvOS',
    );
  }
  final root = await getApplicationSupportDirectory();
  await root.create(recursive: true);
  final file = File(path.join(root.path, 'playlist_sessions.sqlite'));

  if (PlatformDetection.isLinux) {
    return NativeDatabase.createInBackground(
      file,
      isolateSetup: _useSystemSqlite,
    );
  }
  return NativeDatabase.createInBackground(file);
});

Future<void> _useSystemSqlite() async => open.overrideForAll(_systemSqlite);

DynamicLibrary _systemSqlite() {
  for (final name in const ['libsqlite3.so.0', 'libsqlite3.so']) {
    try {
      return DynamicLibrary.open(name);
    } catch (_) {}
  }
  return DynamicLibrary.process();
}
