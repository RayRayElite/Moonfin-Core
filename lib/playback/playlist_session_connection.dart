import 'package:drift/drift.dart';

import 'playlist_session_connection_io.dart'
    if (dart.library.js_interop) 'playlist_session_connection_web.dart'
    as platform;

/// Opens the dedicated, local session database; no server transport is used.
QueryExecutor openPlaylistSessionConnection() => platform.openConnection();
