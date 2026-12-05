import 'dart:io';

import 'package:drift/drift.dart' show DatabaseConnection;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/database/offline_database.dart';
import 'package:moonfin/data/repositories/offline_repository.dart';
import 'package:moonfin/playback/offline_stream_resolver.dart';

DownloadedItem _row(String server, String path) => DownloadedItem(
  itemId: '42',
  serverId: server,
  type: 'Movie',
  name: 'Movie',
  localFilePath: path,
  metadataJson: '{}',
  downloadStatus: 2,
  downloadProgress: 1,
  fileSizeBytes: 3,
  playbackPositionTicks: 0,
  progressSynced: true,
  qualityPreset: 'original',
  downloadSource: 'server',
);

class _Repo extends Fake implements OfflineRepository {
  _Repo(this.rows);
  final List<DownloadedItem> rows;

  @override
  Future<List<DownloadedItem>> getItemsWithId(String itemId) async => rows;
}

void main() {
  late Directory directory;
  setUp(
    () async =>
        directory = await Directory.systemTemp.createTemp('offline_server'),
  );
  tearDown(() => directory.delete(recursive: true));

  test('only the matching server download is played', () async {
    final file = await File('${directory.path}/b.mp4').writeAsBytes([1, 2, 3]);
    final repo = _Repo([
      _row('a', '${directory.path}/a.mp4'),
      _row('b', file.path),
    ]);
    final result = await OfflineStreamResolver(repo)
        .resolve('42', matchesServer: (server) => server == 'b');
    expect(result?.url, contains('b.mp4'));
    expect(
      await OfflineStreamResolver(repo)
          .resolve('42', matchesServer: (_) => false),
      isNull,
    );
  });

  test(
    'a missing file only marks the resolved server row with a shared id',
    () async {
      final db = OfflineDatabase(DatabaseConnection(NativeDatabase.memory()));
      addTearDown(db.close);
      final repo = OfflineRepository(db);
      final missing = '${directory.path}/gone.mp4';
      await db.into(db.downloadedItems).insert(_row('a', missing));
      await db.into(db.downloadedItems).insert(_row('b', missing));
      expect(
        await OfflineStreamResolver(repo)
            .resolve('42', matchesServer: (server) => server == 'a'),
        isNull,
      );
      expect(
        {for (final row in await repo.getItemsWithId('42'))
          row.serverId: row.downloadStatus},
        {'a': 3, 'b': 2},
      );
    },
  );
}
