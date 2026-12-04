import 'dart:io';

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
  final marked = <String>[];

  @override
  Future<List<DownloadedItem>> getItemsWithId(String itemId) async => rows;

  @override
  Future<void> updateDownloadStatus(
    String itemId,
    int status, {
    double? progress,
    String? error,
  }) async => marked.add(itemId);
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
    'a missing file is still marked unless another server shares the id',
    () async {
      final missing = '${directory.path}/gone.mp4';
      final own = _Repo([_row('a', missing)]);
      expect(
        await OfflineStreamResolver(own)
            .resolve('42', matchesServer: (server) => server == 'a'),
        isNull,
      );
      expect(own.marked, ['42']);

      final shared = _Repo([_row('a', missing), _row('b', missing)]);
      expect(
        await OfflineStreamResolver(shared)
            .resolve('42', matchesServer: (server) => server == 'a'),
        isNull,
      );
      expect(
        shared.marked,
        isEmpty,
        reason: "the update would also hit server b's row",
      );
    },
  );
}
