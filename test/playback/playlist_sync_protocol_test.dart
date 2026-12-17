import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/playback/playlist_session_model.dart';
import 'package:moonfin/playback/playlist_sync_protocol.dart';
import 'package:moonfin/playback/playlist_sync_transport.dart';

PlaylistSession _session() => PlaylistSession(
  serverId: 's',
  userId: 'u',
  playlistId: 'p1',
  playlistName: 'Mix',
  itemIds: ['a', 'b', 'a', 'c'],
  activeOrder: [2, 0, 3, 1],
  originalOrder: [0, 1, 2, 3],
  currentOccurrence: 2,
  positionMs: 1000,
  shuffled: true,
  repeat: 'none',
);

Map<String, Object?> _head({required String digest, int occurrences = 4, int updatedAt = 0}) => {
  'playlistId': 'p1',
  'state': 'active',
  'epoch': 1,
  'revision': 3,
  'fence': 1,
  'owner': {'id': 'dev-x', 'name': 'TV'},
  'active': false,
  'structure': digest,
  'occurrences': occurrences,
  'shuffled': true,
  'position': 1,
  'currentItemId': 'a',
  'cursor': {'occurrence': 2, 'positionMs': 1000, 'repeat': 'none', 'playing': false},
  'updatedAt': updatedAt,
};

void main() {
  final queue = utf8.encode(jsonEncode(playlistSyncStructure(_session())));
  final digest = sha256.convert(queue).toString();

  test('a head with a time past what a date can hold is skipped, not an error', () {
    expect(PlaylistSyncView.parse(_head(digest: digest, updatedAt: 8640000000000001)), isNull);
    expect(PlaylistSyncView.parse(_head(digest: digest, updatedAt: -8640000000000001)), isNull);
    expect(PlaylistSyncView.parse(_head(digest: digest, updatedAt: 1764900000000)), isNotNull);
  });

  test('a queue whose size differs from its head is refused', () {
    final fits = PlaylistSyncView.parse(_head(digest: digest))!;
    expect(playlistSyncSession(serverId: 's', userId: 'u', view: fits, structureBytes: queue).itemIds, hasLength(4));
    final smaller = PlaylistSyncView.parse(_head(digest: digest, occurrences: 3))!;
    expect(
      () => playlistSyncSession(serverId: 's', userId: 'u', view: smaller, structureBytes: queue),
      throwsFormatException,
    );
  });

  group('reply size limit', () {
    ResponseBody body(Stream<Uint8List> stream, {int? length}) => ResponseBody(
      stream,
      200,
      headers: {
        if (length != null) Headers.contentLengthHeader: ['$length'],
      },
    );

    test('a reply within the limit is read whole', () async {
      final bytes = await readPlaylistSyncReply(
        body(Stream.fromIterable([Uint8List.fromList([1, 2]), Uint8List.fromList([3])])),
        3,
        CancelToken(),
      );
      expect(bytes, [1, 2, 3]);
    });

    test('an endless reply stops at the limit instead of filling memory', () async {
      var sent = 0;
      var cancelled = false;
      late StreamController<Uint8List> source;
      source = StreamController<Uint8List>(
        onListen: () {
          void more() {
            if (cancelled) return;
            sent += 1024;
            source.add(Uint8List(1024));
            scheduleMicrotask(more);
          }

          more();
        },
        onCancel: () => cancelled = true,
      );
      final cancel = CancelToken();
      await expectLater(
        readPlaylistSyncReply(body(source.stream), 64 * 1024, cancel),
        throwsA(isA<PlaylistSyncUnreachable>()),
      );
      expect(cancelled, isTrue, reason: 'stopped reading');
      expect(cancel.isCancelled, isTrue, reason: 'request ended');
      expect(sent, lessThanOrEqualTo(66 * 1024));
    });

    test('a connection lost part-way through a reply is an unknown outcome', () async {
      Stream<Uint8List> broken() async* {
        yield Uint8List(8);
        throw const SocketException('Connection reset');
      }

      await expectLater(
        readPlaylistSyncReply(body(broken()), 1024, CancelToken()),
        throwsA(isA<PlaylistSyncUnreachable>()),
      );
    });

    test('a reply declared too large is refused before it is read', () async {
      var listened = false;
      final stream = StreamController<Uint8List>(onListen: () => listened = true);
      await expectLater(
        readPlaylistSyncReply(body(stream.stream, length: 5 << 20), 4 << 20, CancelToken()),
        throwsA(isA<PlaylistSyncUnreachable>()),
      );
      expect(listened, isFalse);
    });
  });
}
