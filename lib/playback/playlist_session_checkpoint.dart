import 'dart:async';

import 'playlist_session_model.dart';
import 'playlist_session_store.dart';
import 'playlist_session_sync.dart';

/// Opaque process-local ownership, invalidated synchronously by newer intent.
class PlaylistCheckpointIntent {
  PlaylistCheckpointIntent._(this._key, this._isScopeActive, this._restored);
  final PlaylistSessionKey _key;
  final bool Function()? _isScopeActive;
  final bool _restored;
  PlaylistSessionLease? _committedLease;
  bool _startupSubmitted = false;
  bool _finishing = false;
}

typedef _PendingCheckpoint = ({
  PlaylistCheckpointIntent intent,
  PlaylistSession value,
  Completer<bool> result,
});

/// Use one coordinator per playback owner and route local dismissals through it.
/// Serializes local commits and fences stale intents. The playback integration
/// must call [started] only after an owned, successful playback startup and
/// must pass immutable captures, never read the live queue after an await.
class PlaylistSessionCheckpoint {
  PlaylistSessionCheckpoint(this.store, {this.sync});

  /// Playback owns scheduling and confirms the active occurrence on each tick.
  static const periodicInterval = Duration(seconds: 20);

  final PlaylistSessionStore store;

  /// Told about each committed local change, so it can follow them on
  /// Moonbase. It never decides what is saved here.
  PlaylistSessionSyncSink? sync;
  PlaylistCheckpointIntent? _intent;
  int _sequence = 0;
  Future<void> _tail = Future.value();
  _PendingCheckpoint? _pendingStartup;
  _PendingCheckpoint? _pending;
  Object? _drainTicket;

  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final result = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        result.complete(await operation());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  bool _isCurrent(PlaylistCheckpointIntent intent) =>
      identical(intent, _intent) && intent._isScopeActive?.call() != false;

  /// [restored] marks a Resume or Restart of a saved session rather than a
  /// fresh Play or Shuffle.
  PlaylistCheckpointIntent beginIntent(
    PlaylistSessionKey key, {
    bool Function()? isScopeActive,
    bool restored = false,
  }) {
    invalidate();
    final intent = PlaylistCheckpointIntent._(key, isScopeActive, restored);
    _intent = intent;
    _sequence = 0;
    return intent;
  }

  /// Reports whether the first checkpoint committed, not whether this intent
  /// still owns playback when the database acknowledges the commit.
  Future<bool> started(PlaylistCheckpointIntent intent, PlaylistSession value) {
    if (!_isCurrent(intent) ||
        intent._startupSubmitted ||
        intent._key != value.key) {
      return Future.value(false);
    }
    intent._startupSubmitted = true;
    final result = Completer<bool>();
    _pendingStartup = (intent: intent, value: value, result: result);
    // Queue only the intent token. Invalidation can release the entire capture
    // even if the database is waiting on another transaction.
    unawaited(_enqueue(() => _persistStartup(intent)));
    return result.future;
  }

  Future<void> _persistStartup(PlaylistCheckpointIntent intent) async {
    final pending = _pendingStartup;
    if (pending == null || !identical(pending.intent, intent)) return;
    _pendingStartup = null;
    bool isCurrent() => _isCurrent(intent);
    try {
      final lease = await store.replace(pending.value, isCurrent: isCurrent);
      intent._committedLease = lease;
      if (lease != null) {
        sync?.started(intent._key, pending.value, restored: intent._restored);
      }
      pending.result.complete(lease != null);
    } catch (error, stack) {
      pending.result.completeError(error, stack);
    }
  }

  Future<bool> checkpoint(
    PlaylistCheckpointIntent intent,
    PlaylistSession value,
  ) {
    if (!_isCurrent(intent) ||
        intent._finishing ||
        !intent._startupSubmitted ||
        intent._key != value.key) {
      return Future.value(false);
    }
    return _offer(intent, value);
  }

  /// Call with the departing capture before teardown, then await the result
  /// before starting a new playback intent. Later events cannot replace it.
  Future<bool> finish(
    PlaylistCheckpointIntent intent,
    PlaylistSession value,
  ) async {
    if (!_isCurrent(intent) ||
        intent._finishing ||
        !intent._startupSubmitted ||
        intent._key != value.key) {
      return false;
    }
    intent._finishing = true;
    try {
      return await _offer(intent, value);
    } finally {
      if (identical(intent, _intent)) invalidate();
    }
  }

  Future<bool> _offer(PlaylistCheckpointIntent intent, PlaylistSession value) {
    _pending?.result.complete(false);
    final result = Completer<bool>();
    _pending = (intent: intent, value: value, result: result);
    if (_drainTicket == null) {
      final ticket = _drainTicket = Object();
      unawaited(
        _enqueue(() async {
          if (!identical(_drainTicket, ticket)) return;
          _drainTicket = null;
          final pending = _pending;
          _pending = null;
          if (pending == null) return;
          bool isCurrent() => _isCurrent(pending.intent);
          final lease = pending.intent._committedLease;
          try {
            final saved =
                isCurrent() &&
                lease != null &&
                await store.save(
                  lease,
                  ++_sequence,
                  pending.value,
                  isCurrent: isCurrent,
                );
            if (saved) {
              // A departing save is the stop: it no longer plays here.
              sync?.checkpointed(
                pending.intent._key,
                pending.value,
                playing: !pending.intent._finishing,
              );
            }
            pending.result.complete(saved);
          } catch (error, stack) {
            pending.result.completeError(error, stack);
          }
        }),
      );
    }
    return result.future;
  }

  /// Fence subsequent writers immediately, then serialize the deletion after
  /// any already-running transaction. Deleted leases cannot be reused.
  Future<bool> remove(PlaylistCheckpointIntent intent) {
    if (!identical(intent, _intent)) return Future.value(false);
    final lease = intent._committedLease;
    final sequence = ++_sequence;
    final key = intent._key;
    invalidate();
    return _enqueue(() async {
      if (lease != null) return store.remove(lease, sequence);
      return store.removeKey(key);
    });
  }

  /// Explicit dismissal of a saved checkpoint, including after relaunch.
  /// A synced session is dismissed on Moonbase too, even one with nothing
  /// saved here; [takeover] confirms dismissing one another device is
  /// playing.
  Future<bool> dismiss(
    PlaylistSessionKey key, {
    bool Function()? isScopeActive,
    bool takeover = false,
  }) {
    if (isScopeActive?.call() == false) return Future.value(false);
    if (_intent?._key == key) invalidate();
    return _enqueue(() async {
      if (isScopeActive?.call() == false) return false;
      final removed = await store.removeKey(key);
      sync?.dismissed(key, takeover: takeover);
      return removed;
    });
  }

  /// Called only for natural completion of the queue, never Stop or Back.
  Future<bool> complete(
    PlaylistCheckpointIntent intent,
    PlaylistSession value,
  ) {
    if (!_isCurrent(intent) ||
        !intent._startupSubmitted ||
        intent._finishing ||
        value.key != intent._key ||
        value.repeat != 'none') {
      return Future.value(false);
    }
    intent._finishing = true;
    _dropPendingCheckpoint();
    final sequence = ++_sequence;
    return _enqueue(() async {
      try {
        // A failed or superseded startup never owns the previous checkpoint.
        // Only explicit dismissal may delete by key without a lease.
        final lease = intent._committedLease;
        final removed = lease != null && intent._isScopeActive?.call() != false &&
            await store.remove(lease, sequence);
        // Only genuine natural completion reaches here, and only a session
        // this launch started.
        if (removed) sync?.completed(intent._key);
        return removed;
      } finally {
        if (identical(intent, _intent)) invalidate();
      }
    });
  }

  void _dropPendingCheckpoint() {
    _pending?.result.complete(false);
    _pending = null;
    _drainTicket = null;
  }

  /// Stop local writes without deleting a successfully committed checkpoint.
  void invalidate() {
    _pendingStartup?.result.complete(false);
    _pendingStartup = null;
    _dropPendingCheckpoint();
    _intent = null;
  }
}
