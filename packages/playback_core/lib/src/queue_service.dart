import 'dart:async';
import 'dart:collection' show UnmodifiableListView;
import 'dart:math';

enum RepeatMode { none, repeatOne, repeatAll }

/// Explicit launch classification, not membership of any queued media item.
enum QueueSourceKind { playlist }

/// Minimal live source context. Richer metadata may extend this value without
/// creating a second, independently mutable playlist-session flag.
class QueueSource {
  const QueueSource.playlist() : kind = QueueSourceKind.playlist;

  final QueueSourceKind kind;
}

/// The explicitly selected playlist from which a live queue was started.
///
/// Source provenance only: queue edits, shuffle and item progress do not change
/// this identity or imply the live queue still matches the saved playlist.
/// Identifiers are scoped to the existing server connection and signed-in user;
/// no credentials, endpoints or durable session state belong here.
class PlaylistQueueOrigin extends QueueSource {
  const PlaylistQueueOrigin({
    required this.playlistId,
    required this.serverId,
    required this.userId,
    this.name,
  }) : super.playlist();

  final String playlistId;
  final String serverId;
  final String userId;
  final String? name;
}

/// Explicit playlist launch order, indexed by occurrence rather than media ID.
class PlaylistPlaybackOrder {
  PlaylistPlaybackOrder({
    required List<int> active,
    required List<int> original,
    required this.occurrence,
    required this.shuffled,
    required this.repeat,
    this.fresh = false,
  }) : active = List.unmodifiable(active),
       original = List.unmodifiable(original);

  /// A new shuffled launch of the playlist's current order, keeping the
  /// viewer's repeat mode as an ordinary queue launch does.
  factory PlaylistPlaybackOrder.freshShuffle(
    int length, {
    RepeatMode repeat = RepeatMode.none,
  }) {
    final original = List.generate(length, (index) => index);
    final active = List<int>.of(original)..shuffle();
    return PlaylistPlaybackOrder(
      active: active,
      original: original,
      occurrence: active.first,
      shuffled: true,
      repeat: repeat,
      fresh: true,
    );
  }

  final List<int> active;
  final List<int> original;
  final int occurrence;
  final bool shuffled;
  final RepeatMode repeat;

  /// A new launch rather than a saved session: blocked content is handled as
  /// for any queue launch instead of refusing to drop a saved occurrence.
  final bool fresh;

  /// This order without the occurrences [kept] marks false. The current
  /// occurrence must be kept.
  PlaylistPlaybackOrder keeping(List<bool> kept) {
    final remap = <int, int>{};
    for (var i = 0; i < kept.length; i++) {
      if (kept[i]) remap[i] = remap.length;
    }
    List<int> translate(List<int> order) => [
      for (final id in order) ?remap[id],
    ];
    return PlaylistPlaybackOrder(
      active: translate(active),
      original: translate(original),
      occurrence: remap[occurrence]!,
      shuffled: shuffled,
      repeat: repeat,
      fresh: fresh,
    );
  }

  bool isValidFor(int length) =>
      _validSessionOrder(length, active, original, occurrence);
}

bool _validSessionOrder(
  int length, List<int> active, List<int> original, int occurrence,
) {
  bool isPermutation(List<int> order) => order.length == length &&
      order.every((id) => id >= 0 && id < length) &&
      order.toSet().length == length;
  return occurrence >= 0 && occurrence < length &&
      isPermutation(active) && isPermutation(original);
}

// An active occurrence is not its payload: the same media object may appear
// more than once. Keep this identity private; public APIs still return items.
class _QueueOccurrence {
  _QueueOccurrence(this.item);
  final dynamic item;
}

class QueueService {
  final List<_QueueOccurrence> _items = [];
  final List<_QueueOccurrence> _originalOrder = [];
  int _currentIndex = -1;
  RepeatMode _repeatMode = RepeatMode.none;
  bool _shuffled = false;
  QueueSource? _source;
  int _revision = 0;
  int _occurrenceRevision = 0;

  /// Synchronous structural revision; cursor changes are checked separately.
  int get revision => _revision;

  /// Changes when existing occurrences may be replaced or shifted. Tail
  /// appends preserve it; cursor changes must still be checked separately.
  int get occurrenceRevision => _occurrenceRevision;

  void _structureChanged({bool tailAppend = false}) {
    _revision++;
    if (!tailAppend) _occurrenceRevision++;
    _queueChangedController.add(null);
  }

  QueueSource? get source => _source;

  /// Rich context is derived from the same value used for queue visibility.
  PlaylistQueueOrigin? get origin =>
      _source is PlaylistQueueOrigin ? _source as PlaylistQueueOrigin : null;

  final _queueChangedController = StreamController<void>.broadcast();

  Stream<void> get queueChangedStream => _queueChangedController.stream;

  List<dynamic> get items => List<dynamic>.unmodifiable(
    _items.map((entry) => entry.item),
  );

  _QueueOccurrence? get _currentOccurrence =>
      (_currentIndex >= 0 && _currentIndex < _items.length)
          ? _items[_currentIndex]
          : null;

  dynamic get currentItem => _currentOccurrence?.item;

  /// Immutable live row snapshot. Opaque identities are never serialized.
  List<({Object identity, dynamic item})> get occurrences => _snapshot(_items);

  /// A copy of [entries] that cannot be modified. Built from a list literal
  /// and wrapped, not through `List.unmodifiable(iterable)`: that checks every
  /// element against the record element type at run time, which cost about
  /// 2 ms per entry (0.2 s for 98, many seconds for a 5,599-entry queue) and
  /// ran on every repeat/shuffle change and every panel rebuild.
  static List<({Object identity, dynamic item})> _snapshot(
    List<_QueueOccurrence> entries,
  ) => UnmodifiableListView([
    for (final e in entries) (identity: e as Object, item: e.item),
  ]);

  /// Captures both orders together. Identities are live-only and must be
  /// translated to snapshot-local identifiers before persistence.
  ({List<({Object identity, dynamic item})> active,
    List<({Object identity, dynamic item})> original,
    Object? current, QueueSource? source, RepeatMode repeat, bool shuffled})
  sessionSnapshot() {
    return (active: _snapshot(_items), original: _snapshot(_originalOrder),
        current: _currentOccurrence, source: _source,
        repeat: _repeatMode, shuffled: _shuffled);
  }

  /// B edits use an exact snapshot and an occurrence anchor, never clamped
  /// indices. Legacy [reorder] intentionally retains its existing contract.
  bool moveOccurrence(Object identity, {Object? before, required int expectedRevision}) {
    if (expectedRevision != _revision) return false;
    final from = _items.indexWhere((entry) => identical(entry, identity));
    final anchor = before == null ? _items.length
        : _items.indexWhere((entry) => identical(entry, before));
    if (from < 0 || anchor < 0 || from == anchor) return false;
    final to = anchor > from ? anchor - 1 : anchor;
    if (from == to) return false;
    final current = _currentOccurrence;
    final moved = _items.removeAt(from);
    _items.insert(to, moved);
    if (current != null) _currentIndex = _items.indexOf(current);
    if (!_shuffled) {
      _originalOrder..clear()..addAll(_items);
    }
    _structureChanged();
    return true;
  }

  /// Opaque, in-memory identity of the selected occurrence, not its payload or
  /// index. Stable through mode changes; never serialize this token.
  Object? get currentOccurrenceIdentity => _currentOccurrence;

  /// Opaque identity of the entry at [index], or null if it no longer exists.
  Object? occurrenceIdentityAt(int index) =>
      index >= 0 && index < _items.length ? _items[index] : null;

  /// Current position of an occurrence, or -1 after removal or replacement.
  int indexOfOccurrence(Object identity) =>
      identity is _QueueOccurrence ? _items.indexOf(identity) : -1;

  bool removeOccurrence(Object identity, {required int expectedRevision}) {
    if (expectedRevision != _revision || identical(identity, _currentOccurrence)) return false;
    final index = _items.indexWhere((entry) => identical(entry, identity));
    if (index < 0) return false;
    removeAt(index);
    return true;
  }

  int get currentIndex => _currentIndex;
  int get length => _items.length;
  RepeatMode get repeatMode => _repeatMode;
  bool get isShuffled => _shuffled;

  bool get hasNext {
    if (_repeatMode == RepeatMode.repeatAll) return _items.isNotEmpty;
    return _currentIndex < _items.length - 1;
  }

  bool get hasPrevious {
    if (_repeatMode == RepeatMode.repeatAll) return _items.isNotEmpty;
    return _currentIndex > 0;
  }

  dynamic get peekNext {
    if (_currentIndex < _items.length - 1) return _items[_currentIndex + 1].item;
    if (_repeatMode == RepeatMode.repeatAll && _items.isNotEmpty) return _items[0].item;
    return null;
  }

  void setQueue(List<dynamic> items, {int startIndex = 0, QueueSource? source}) {
    _source = items.isEmpty ? null : source;
    _items
      ..clear()
      ..addAll(items.map(_QueueOccurrence.new));
    _originalOrder
      ..clear()
      ..addAll(_items);
    _shuffled = false;
    _currentIndex = items.isEmpty ? -1 : startIndex.clamp(0, _items.length - 1);
    _structureChanged();
  }

  /// Installs both orders atomically. Each index identifies an occurrence in
  /// [items], not a media ID; duplicate payloads still get separate identities.
  void restoreSessionQueue(
    List<dynamic> items, {
    required List<int> activeOrder,
    required List<int> originalOrder,
    required int currentOccurrence,
    required bool shuffled,
    required RepeatMode repeat,
    required PlaylistQueueOrigin source,
  }) {
    if (!_validSessionOrder(
      items.length, activeOrder, originalOrder, currentOccurrence,
    )) {
      throw ArgumentError('Invalid session occurrence order');
    }
    final currentIndex = activeOrder.indexOf(currentOccurrence);
    final entries = items.map(_QueueOccurrence.new).toList();
    _items..clear()..addAll(activeOrder.map((id) => entries[id]));
    _originalOrder..clear()..addAll(originalOrder.map((id) => entries[id]));
    _source = source;
    _currentIndex = currentIndex;
    _shuffled = shuffled;
    _repeatMode = repeat;
    _structureChanged();
  }

  void addItems(List<dynamic> items) {
    final entries = items.map(_QueueOccurrence.new).toList();
    _items.addAll(entries);
    _originalOrder.addAll(entries);
    _structureChanged(tailAppend: true);
  }

  void insertNext(dynamic item) {
    final insertAt = _currentIndex + 1;
    final entry = _QueueOccurrence(item);
    _items.insert(insertAt.clamp(0, _items.length), entry);
    final current = _currentOccurrence;
    _originalOrder.insert(current == null ? 0 : _originalOrder.indexOf(current) + 1, entry);
    _structureChanged();
  }

  void addToQueue(dynamic item) {
    final entry = _QueueOccurrence(item);
    _items.add(entry);
    _originalOrder.add(entry);
    _structureChanged(tailAppend: true);
  }

  bool next() {
    if (_items.isEmpty) return false;
    if (_repeatMode == RepeatMode.repeatOne) return true;
    if (_currentIndex < _items.length - 1) {
      _currentIndex++;
      _queueChangedController.add(null);
      return true;
    }
    if (_repeatMode == RepeatMode.repeatAll) {
      _currentIndex = 0;
      _queueChangedController.add(null);
      return true;
    }
    return false;
  }

  bool previous() {
    if (_items.isEmpty) return false;
    if (_currentIndex > 0) {
      _currentIndex--;
      _queueChangedController.add(null);
      return true;
    }
    if (_repeatMode == RepeatMode.repeatAll) {
      _currentIndex = _items.length - 1;
      _queueChangedController.add(null);
      return true;
    }
    return false;
  }

  void jumpTo(int index) {
    if (index >= 0 && index < _items.length) {
      _currentIndex = index;
      _queueChangedController.add(null);
    }
  }

  /// Moves the item at [oldIndex] to [newIndex], keeping [currentIndex]
  /// pointing at the same item. Indices are clamped to the queue bounds.
  void reorder(int oldIndex, int newIndex) {
    if (_items.isEmpty) return;
    final from = oldIndex.clamp(0, _items.length - 1);
    var to = newIndex.clamp(0, _items.length);
    if (to > from) to -= 1;
    if (from == to) return;

    final current = _currentOccurrence;
    final moved = _items.removeAt(from);
    _items.insert(to.clamp(0, _items.length), moved);

    if (current != null) {
      final idx = _items.indexOf(current);
      if (idx >= 0) _currentIndex = idx;
    }
    _structureChanged();
  }

  void removeAt(int index) {
    if (index < 0 || index >= _items.length) return;
    final removedItem = _items.removeAt(index);
    _originalOrder.remove(removedItem);
    if (_items.isEmpty) {
      _source = null;
      _currentIndex = -1;
    } else if (index < _currentIndex) {
      _currentIndex--;
    } else if (index == _currentIndex) {
      _currentIndex = _currentIndex.clamp(0, _items.length - 1);
    }
    _structureChanged();
  }

  void toggleRepeat() {
    switch (_repeatMode) {
      case RepeatMode.none:
        _repeatMode = RepeatMode.repeatAll;
      case RepeatMode.repeatAll:
        _repeatMode = RepeatMode.repeatOne;
      case RepeatMode.repeatOne:
        _repeatMode = RepeatMode.none;
    }
    _queueChangedController.add(null);
  }

  void toggleShuffle() {
    if (_shuffled) {
      _unshuffle();
    } else {
      _shuffle();
    }
    _structureChanged();
  }

  void _shuffle() {
    if (_items.length <= 1) return;
    final current = _currentOccurrence;
    if (current == null) return;
    final rest = List<_QueueOccurrence>.from(_items)..removeAt(_currentIndex);
    rest.shuffle(Random());
    _items
      ..clear()
      ..add(current)
      ..addAll(rest);
    _currentIndex = 0;
    _shuffled = true;
  }

  void _unshuffle() {
    final current = _currentOccurrence;
    _items
      ..clear()
      ..addAll(_originalOrder);
    final idx = current == null ? -1 : _items.indexOf(current);
    _currentIndex = idx >= 0 ? idx : 0;
    _shuffled = false;
  }

  void clear() {
    _source = null;
    _items.clear();
    _originalOrder.clear();
    _currentIndex = -1;
    _shuffled = false;
    _repeatMode = RepeatMode.none;
    _structureChanged();
  }

  void dispose() {
    _source = null;
    _queueChangedController.close();
  }
}
