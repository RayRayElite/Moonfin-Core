import 'package:drift/drift.dart';
import 'package:drift/wasm.dart';

QueryExecutor openConnection() => LazyDatabase(() async {
  final result = await WasmDatabase.open(
    databaseName: 'moonfin_playlist_sessions',
    sqlite3Uri: Uri.parse('sqlite3.wasm'),
    driftWorkerUri: Uri.parse('drift_worker.js'),
  );
  if (result.chosenImplementation == WasmStorageImplementation.inMemory ||
      result.chosenImplementation ==
          WasmStorageImplementation.unsafeIndexedDb) {
    await result.resolvedExecutor.close();
    throw UnsupportedError(
      'Safe persistent playlist storage is unavailable in this browser',
    );
  }
  return result.resolvedExecutor;
});
