import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:server_core/server_core.dart';

import '../data/services/moonbase_endpoint.dart';
import '../data/services/plugin_sync_service.dart' show pluginRequestOptions;
import 'playlist_sync_protocol.dart';

/// One reply from Moonbase's playlist session routes.
class PlaylistSyncReply {
  const PlaylistSyncReply(this.status, this.bytes, {this.etag});
  final int status;
  final List<int> bytes;
  final String? etag;

  Object? get json {
    if (bytes.isEmpty) return null;
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
  }

  String? get code {
    final j = json;
    return j is Map && j['code'] is String ? j['code'] as String : null;
  }
}

/// The request never reached Moonbase or its answer was lost. Its outcome is
/// unknown, so an operation is retried with the same bytes.
class PlaylistSyncUnreachable implements Exception {
  const PlaylistSyncUnreachable([this.retryAfter]);
  final Duration? retryAfter;
}

/// How the sync talks to one account's Moonbase. Tests use fakes.
abstract class PlaylistSyncTransport {
  /// The limits Moonbase offers, or null when it doesn't sync playlist
  /// sessions (or isn't there).
  Future<PlaylistSyncLimits?> capability();

  Future<PlaylistSyncReply> get(String path, {String? ifNoneMatch});

  Future<PlaylistSyncReply> post(String path, List<int> body);
}

const _base = '/Moonfin/PlaylistSessions/v1';

String playlistSyncPath(String playlistId) =>
    '$_base/Sessions/${Uri.encodeComponent(playlistId)}';

const playlistSyncStatePath = _base;
const playlistSyncListPath = '$_base/Sessions';
const playlistSyncClearPath = '$_base/Clear';

/// The transport over the signed-in client's Moonbase endpoint and token.
///
/// [isCurrent] says whether [client] is still signed in as the account this
/// transport was made for. It is checked before and after every request, so
/// work queued for one account is never sent with another's token, and an
/// answer that arrives after a switch is dropped.
class DioPlaylistSyncTransport implements PlaylistSyncTransport {
  DioPlaylistSyncTransport(
    this.client, {
    required this.isCurrent,
    Dio? dio,
    this.maxReplyBytes = 4 << 20,
  }) : _dio = dio ?? Dio(pluginRequestOptions());

  final MediaServerClient client;
  final bool Function() isCurrent;
  final Dio _dio;
  final int maxReplyBytes;

  Future<MoonbaseEndpoint> _endpoint() async {
    // Checked first: an account no longer signed in here must not even
    // trigger the endpoint lookup's own requests.
    if (!isCurrent()) throw const PlaylistSyncUnreachable();
    final ep = await moonbaseEndpoint(client, _dio);
    if (ep == null) throw const PlaylistSyncUnreachable();
    return ep;
  }

  @override
  Future<PlaylistSyncLimits?> capability() async {
    if (!isCurrent()) throw const PlaylistSyncUnreachable();
    final ep = await moonbaseEndpoint(client, _dio);
    if (ep == null) return null;
    final reply = await _send('GET', ep, '/Moonfin/Ping', null);
    if (reply.status != 200) return null;
    return PlaylistSyncLimits.fromPing(reply.json);
  }

  @override
  Future<PlaylistSyncReply> get(String path, {String? ifNoneMatch}) async =>
      _send('GET', await _endpoint(), path, null, ifNoneMatch: ifNoneMatch);

  @override
  Future<PlaylistSyncReply> post(String path, List<int> body) async =>
      _send('POST', await _endpoint(), path, body);

  Future<PlaylistSyncReply> _send(
    String method,
    MoonbaseEndpoint ep,
    String path,
    List<int>? body, {
    String? ifNoneMatch,
  }) async {
    if (!isCurrent()) throw const PlaylistSyncUnreachable();
    final cancel = CancelToken();
    try {
      final response = await _dio.request<ResponseBody>(
        '${ep.base}$path',
        data: body == null ? null : Stream.value(body),
        options: Options(
          method: method,
          headers: {
            ...ep.headers,
            if (body != null) 'Content-Type': 'application/json',
            if (body != null) 'Content-Length': body.length,
            'If-None-Match': ?ifNoneMatch,
          },
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (_) => true,
          sendTimeout: const Duration(seconds: 20),
          receiveTimeout: const Duration(seconds: 30),
        ),
        cancelToken: cancel,
      );
      final bytes = await readPlaylistSyncReply(response.data, maxReplyBytes, cancel);
      if (!isCurrent()) throw const PlaylistSyncUnreachable();
      final status = response.statusCode ?? 0;
      if (status == 429 || status == 502 || status == 503 || status == 504) {
        // 503 with a code is Moonbase's own answer, not an outage.
        final reply = PlaylistSyncReply(status, bytes);
        if (status != 503 || reply.code == null) {
          throw PlaylistSyncUnreachable(_retryAfter(response.headers));
        }
        return reply;
      }
      return PlaylistSyncReply(
        status,
        bytes,
        etag: response.headers.value('etag'),
      );
    } on DioException catch (_) {
      throw const PlaylistSyncUnreachable();
    }
  }

  static Duration? _retryAfter(Headers headers) {
    final v = int.tryParse(headers.value('retry-after') ?? '');
    return v == null || v < 0 ? null : Duration(seconds: v.clamp(0, 3600));
  }
}

/// Reads a reply body, stopping as soon as it grows past [max] bytes rather
/// than holding all of it first. Too large is treated like no answer.
@visibleForTesting
Future<List<int>> readPlaylistSyncReply(ResponseBody? body, int max, CancelToken cancel) async {
  if (body == null) return const <int>[];
  final declared = int.tryParse(body.headers[Headers.contentLengthHeader]?.first ?? '');
  if (declared != null && declared > max) {
    cancel.cancel();
    throw const PlaylistSyncUnreachable();
  }
  final out = BytesBuilder(copy: false);
  try {
    await for (final chunk in body.stream) {
      if (out.length + chunk.length > max) {
        // Leaving the loop cancels the subscription; the token ends the request.
        cancel.cancel();
        throw const PlaylistSyncUnreachable();
      }
      out.add(chunk);
    }
  } on PlaylistSyncUnreachable {
    rethrow;
  } catch (_) {
    // The connection failed part-way through the answer: its outcome is
    // unknown, like any other lost reply.
    cancel.cancel();
    throw const PlaylistSyncUnreachable();
  }
  return out.takeBytes();
}
