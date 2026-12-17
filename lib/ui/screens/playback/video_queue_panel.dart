import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter/services.dart';
import 'package:playback_core/playback_core.dart';

import '../../../data/models/aggregated_item.dart';
import 'package:moonfin_design/moonfin_design.dart';

import '../../../l10n/app_localizations.dart';
import '../../../util/focus/dpad_keys.dart';
import '../../../util/platform_detection.dart';
import '../../widgets/local_search_field.dart';
import '../../widgets/overlay_sheet.dart';
import 'player_media_row.dart';
import 'queue_artwork.dart';

AggregatedItem queueItem(dynamic raw) => raw is AggregatedItem
    ? raw
    : AggregatedItem(
        id: raw is Map ? raw['Id']?.toString() ?? '' : '',
        serverId: '',
        rawData: raw is Map<String, dynamic> ? raw : const {},
      );

String queueItemLine(AppLocalizations l10n, AggregatedItem item) {
  final episode = item.type == 'Episode';
  return [
    if (episode && item.seriesName?.isNotEmpty == true) item.seriesName!,
    if (episode && item.parentIndexNumber != null && item.indexNumber != null)
      l10n.seasonEpisodeLabel(item.parentIndexNumber!, item.indexNumber!)
    else if (episode && item.indexNumber != null)
      l10n.episodeNumber(item.indexNumber!)
    else if (item.type == 'Movie')
      l10n.movie,
    if (!episode && item.productionYear != null) '${item.productionYear}',
    if (item.officialRating?.isNotEmpty == true) item.officialRating!,
  ].join(' · ');
}

/// A view of the live playback queue, not a second queue or playlist editor.
class VideoQueuePanel extends StatefulWidget {
  const VideoQueuePanel({
    super.key,
    required this.queue,
    required this.onSelect,
    required this.onNext,
    required this.onPrevious,
    this.canNavigate,
    this.canChangeModes,
    this.canEdit,
    this.onMove,
    this.onRemove,
    this.onShuffle,
    this.onRepeat,
    this.readOnlyReason,
    this.onError,
    this.navigationChanges,
    this.imageUrlForItem,
    this.showOverview = true,
  });
  final QueueService queue;
  final String? Function(dynamic)? imageUrlForItem;
  final bool showOverview;
  final Listenable? navigationChanges;
  final bool Function()? canNavigate;
  final bool Function()? canChangeModes;
  final bool Function()? canEdit;
  final bool Function(Object identity, Object? before, int revision)? onMove;
  final bool Function(Object identity, int revision)? onRemove;
  final Future<bool> Function()? onShuffle;
  final Future<bool> Function()? onRepeat;
  final String? Function()? readOnlyReason;
  final Future<bool> Function(int) onSelect;
  final Future<bool> Function() onNext;
  final Future<bool> Function() onPrevious;
  /// Already sanitized action/type context, never raw exception text or URLs.
  final void Function(String message)? onError;

  @override
  State<VideoQueuePanel> createState() => _VideoQueuePanelState();
}

enum _QueueEditAction { up, down, remove }

// MenuAnchor does not call onClose when a lazy row is disposed.
class _QueueMenuLifetime extends StatefulWidget {
  const _QueueMenuLifetime({required this.onDispose, required this.child});
  final VoidCallback onDispose;
  final Widget child;

  @override
  State<_QueueMenuLifetime> createState() => _QueueMenuLifetimeState();
}

class _QueueMenuLifetimeState extends State<_QueueMenuLifetime> {
  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _VideoQueuePanelState extends State<VideoQueuePanel> {
  static const _rowExtent = 130.0;
  final _search = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: 'Queue search');
  final _clearSearchFocus = FocusNode(debugLabel: 'Clear queue search');
  final _jumpPositionFocus = FocusNode(debugLabel: 'Jump to queue position');
  // The toolbar controls, in order: edit, shuffle, repeat, previous, next,
  // jump to current. Left from any queue row lands on the first of these that
  // can take focus, so reaching them costs one key press however long the
  // queue is, instead of one per entry.
  final _controlFocus = [
    for (final name in const ['edit', 'shuffle', 'repeat', 'previous', 'next', 'jump to current'])
      FocusNode(debugLabel: 'Queue control $name'),
  ];
  // The occurrence the user last had focus on, so coming back from the
  // controls (Down from the search row) returns there, not to whatever row
  // happens to be nearest.
  Object? _lastRowFocused;
  String _query = '';
  int _searchRevision = -1;
  final _searchText = <Object, String>{};
  QueueService? _cachedQueue;
  int _cachedRevision = -1;
  String? _cachedQuery;
  List<int>? _cachedPositions;
  final _rowFocus = <Object, FocusNode>{};
  final _menus = <Object, MenuController>{};
  Object? _initialOccurrence;
  Object? _openMenuOccurrence;
  ({QueueService queue, int revision, Object identity})? _drag;
  DialogRoute<({int index, Object identity, int revision})>? _positionPicker;
  bool _editing = false;
  bool _initialFocusClaimed = false;
  bool get _hasEditPermission => _hasModePermission && (widget.canEdit?.call() ?? true) &&
      widget.onMove != null && widget.onRemove != null;
  bool get _canEdit => !_busy && _hasEditPermission;
  bool get _isEditing => _editing && _hasEditPermission;
  late final int _initialIndex;
  late final ScrollController _scroll;
  StreamSubscription<void>? _queueChanges;
  Object? _failedOccurrence;
  bool get _failedCurrent => _failedOccurrence != null &&
      identical(_failedOccurrence, widget.queue.currentOccurrenceIdentity);
  @override
  void initState() {
    super.initState();
    _initialIndex = widget.queue.currentIndex;
    _initialOccurrence = widget.queue.currentOccurrenceIdentity;
    widget.navigationChanges?.addListener(_onNavigationChanged);
    _listenToQueue();
    WidgetsBinding.instance.addPostFrameCallback((_) => _initialFocusClaimed = true);
    _scroll = ScrollController(
      initialScrollOffset: _initialIndex < 0 ? 0 : _initialIndex * _rowExtent,
    )..addListener(_closeMenus);
  }

  void _listenToQueue() {
    final queue = widget.queue;
    _queueChanges = queue.queueChangedStream.listen((_) {
      if (!mounted || !identical(queue, widget.queue)) return;
      _closeMenus();
      setState(() {
        final failed = _failedOccurrence;
        if (failed != null && queue.indexOfOccurrence(failed) < 0) {
          _failedOccurrence = null;
          _failed = false;
        }
        if (!_hasEditPermission) {
          _drag = null;
          _editing = false;
        }
      });
      _pruneRowFocus();
    });
  }

  void _pruneRowFocus() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final live = widget.queue.occurrences.map((e) => e.identity).toSet();
        for (final id in _rowFocus.keys.where((id) => !live.contains(id)).toList()) {
          _rowFocus.remove(id)?.dispose();
          _menus.remove(id);
        }
      });
  }

  void _closeMenus() {
    for (final menu in _menus.values) {
      if (menu.isOpen) menu.close();
    }
  }

  void _onNavigationChanged() {
    _closeMenus();
    if (mounted && _editing && !_hasEditPermission) {
      _drag = null;
      setState(() => _editing = false);
    }
  }

  void _setQuery(String value) {
    _closeMenus();
    _drag = null;
    ++_jumpGeneration;
    setState(() => _query = value.trim().toLowerCase());
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  @override
  void didUpdateWidget(covariant VideoQueuePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.queue, widget.queue)) {
      _queueChanges?.cancel();
      _listenToQueue();
      _drag = null;
      _editing = false;
      _failed = false;
      _failedOccurrence = null;
      _busy = false;
      ++_operationGeneration;
      ++_jumpGeneration;
      _pruneRowFocus();
    }
    if (oldWidget.navigationChanges != widget.navigationChanges) {
      oldWidget.navigationChanges?.removeListener(_onNavigationChanged);
      widget.navigationChanges?.addListener(_onNavigationChanged);
    }
    if (!_isEditing) {
      _editing = false;
      _drag = null;
      _closeMenus();
    }
  }

  @override
  void dispose() {
    _queueChanges?.cancel();
    final picker = _positionPicker;
    _positionPicker = null;
    if (picker != null) {
      // The parent may be disposed while the navigator is finalizing routes.
      scheduleMicrotask(() {
        final navigator = picker.navigator;
        if (navigator != null && navigator.mounted && picker.isActive) {
          navigator.removeRoute(picker);
        }
      });
    }
    _search.dispose();
    _searchFocus.dispose();
    for (final node in _controlFocus) {
      node.dispose();
    }
    _clearSearchFocus.dispose();
    _jumpPositionFocus.dispose();
    widget.navigationChanges?.removeListener(_onNavigationChanged);
    _scroll.dispose();
    for (final node in _rowFocus.values) {
      node.dispose();
    }
    super.dispose();
  }

  bool get _canNavigate => widget.canNavigate?.call() ?? true;
  bool get _canChangeModes => !_busy && _hasModePermission;
  bool get _hasModePermission => _canNavigate &&
      (widget.canChangeModes?.call() ?? true) && widget.queue.currentOccurrenceIdentity != null;
  int _jumpGeneration = 0;
  int _operationGeneration = 0;
  bool _busy = false;
  bool _failed = false;
  Future<void> _select(int index, Object identity, int epoch, String query) async {
    final entries = widget.queue.occurrences;
    if (_busy || query != _query ||
        epoch != widget.queue.occurrenceRevision ||
        !_canNavigate ||
        (index == widget.queue.currentIndex && !_failedCurrent) ||
        index < 0 || index >= entries.length ||
        !identical(entries[index].identity, identity)) {
      return;
    }
    await _perform(() => widget.onSelect(index), expected: identity);
  }

  Future<void> _perform(Future<bool> Function() action, {String actionName = 'select', Object? expected}) async {
    if (_busy || !_canNavigate) return;
    final operation = ++_operationGeneration;
    bool isCurrent() => mounted && operation == _operationGeneration;
    final revision = widget.queue.revision;
    setState(() {
      _busy = true;
      if (actionName != 'shuffle' && actionName != 'repeat' && actionName != 'edit') {
        _failed = false;
        _failedOccurrence = null;
      }
    });
    try {
      final accepted = await action();
      if (!accepted) return;
    } catch (error) {
      if (!isCurrent()) return;
      try {
        widget.onError?.call('Queue $actionName failed (${error.runtimeType})');
      } catch (_) {
        // Diagnostic failures cannot escape a handled playback failure.
      }
      if (isCurrent() && (expected == null
          ? revision == widget.queue.revision
          : widget.queue.indexOfOccurrence(expected) >= 0)) {
        setState(() {
          _failed = true;
          _failedOccurrence = expected;
        });
      }
    } finally {
      if (isCurrent()) {
        setState(() {
          _busy = false;
          if (!_canEdit) _editing = false;
        });
      }
    }
  }

  Future<void> _changeMode(Future<bool> Function()? action, String name, int epoch) async {
      if (!_canChangeModes || action == null || epoch != widget.queue.occurrenceRevision) return;
    await _perform(action, actionName: name);
  }

  void _jumpToCurrent() {
    final index = widget.queue.currentIndex;
    if (index < 0 || index >= widget.queue.length) return;
    if (_query.isNotEmpty) {
      _search.clear();
      _closeMenus();
      setState(() => _query = '');
    }
    final epoch = widget.queue.occurrenceRevision;
    final source = widget.queue.source;
    final request = ++_jumpGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || request != _jumpGeneration || !_scroll.hasClients ||
          epoch != widget.queue.occurrenceRevision ||
          index != widget.queue.currentIndex ||
          !identical(source, widget.queue.source)) {
        return;
      }
      // An instant, explicit jump has no in-flight animation that can land on
      // a stale occurrence. Keep focus on the invoking control, not the row.
      _scroll.jumpTo((index * _rowExtent).clamp(
        _scroll.position.minScrollExtent, _scroll.position.maxScrollExtent,
      ));
    });
  }

  Future<void> _jumpToPosition() async {
    if (_positionPicker != null) return;
    final openingRequest = ++_jumpGeneration;
    final openingQueue = widget.queue;
    final openingRevision = openingQueue.revision;
    var text = '';
    var invalid = false;
    final l10n = AppLocalizations.of(context);
    final navigator = Navigator.of(context, rootNavigator: true);
    late final DialogRoute<({int index, Object identity, int revision})> picker;
    picker = DialogRoute<({int index, Object identity, int revision})>(
      context: context,
      themes: InheritedTheme.capture(from: context, to: navigator.context),
      builder: (dialogContext) => StatefulBuilder(builder: (dialogContext, update) {
        if (!mounted) return const SizedBox.shrink();
        void submit() {
          if (!mounted || !picker.isCurrent) return;
          if (!identical(openingQueue, widget.queue) || openingRevision != openingQueue.revision) {
            update(() => invalid = true);
            return;
          }
          final index = (int.tryParse(text) ?? 0) - 1;
          final entries = widget.queue.occurrences;
          if (index < 0 || index >= entries.length) { update(() => invalid = true); return; }
          Navigator.pop(dialogContext, (index: index, identity: entries[index].identity, revision: widget.queue.revision));
        }
        return AlertDialog(
          title: Text(l10n.queueJumpToPosition),
          content: TextField(
            key: const ValueKey('queue-position-input'), autofocus: true,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: InputDecoration(labelText: '${l10n.position} (1–${widget.queue.length})',
              errorText: invalid ? (!identical(openingQueue, widget.queue) || openingRevision != openingQueue.revision
                  ? l10n.queuePositionChanged : '${l10n.position}: 1–${widget.queue.length}') : null),
            onChanged: (value) { text = value; if (invalid) update(() => invalid = false); },
            onSubmitted: (_) => submit(),
          ),
          actions: [
            TextButton(onPressed: () {
              if (picker.isCurrent) navigator.pop();
            }, child: Text(l10n.cancel)),
            TextButton(key: const ValueKey('queue-position-confirm'), onPressed: submit, child: Text(l10n.go)),
          ],
        );
      }),
    );
    _positionPicker = picker;
    final target = await navigator.push(picker);
    if (identical(_positionPicker, picker)) _positionPicker = null;
    if (!mounted || target == null || openingRequest != _jumpGeneration) return;
    bool hasTarget() {
      final entries = widget.queue.occurrences;
      return target.revision == widget.queue.revision && target.index < entries.length &&
          identical(entries[target.index].identity, target.identity);
    }
    if (!hasTarget()) return;
    if (_query.isNotEmpty) { _search.clear(); setState(() => _query = ''); }
    _closeMenus();
    final request = ++_jumpGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || request != _jumpGeneration || !_scroll.hasClients) return;
      if (!hasTarget()) return;
      _scroll.jumpTo((target.index * _rowExtent).clamp(
        _scroll.position.minScrollExtent, _scroll.position.maxScrollExtent));
    });
  }

  /// Moves focus from a queue row to the toolbar. False when no control can
  /// take focus (all disabled), so the key keeps its normal meaning.
  bool _focusControls() {
    for (final node in _controlFocus) {
      if (node.context?.mounted == true && node.canRequestFocus) {
        node.requestFocus();
        return true;
      }
    }
    return false;
  }

  /// Returns from the header to the row the user left, scrolling it back into
  /// the mounted window when the list has moved on. Falls back to the first
  /// matching row if that occurrence is gone or filtered out.
  bool _returnToRow() {
    final entries = widget.queue.occurrences;
    final positions = _matchingPositions(entries, widget.queue.revision);
    if (positions.isEmpty || !_scroll.hasClients) return false;
    final target = _lastRowFocused ?? widget.queue.currentOccurrenceIdentity;
    var index = positions.indexWhere((i) => identical(entries[i].identity, target));
    if (index < 0) index = 0;
    final identity = entries[positions[index]].identity;
    final node = _rowFocus[identity];
    final top = index * _rowExtent;
    final visible = top >= _scroll.offset &&
        top + _rowExtent <= _scroll.offset + _scroll.position.viewportDimension;
    if (node?.context?.mounted == true && visible) {
      node!.requestFocus();
      return true;
    }
    final request = ++_jumpGeneration;
    _scroll.jumpTo(top.clamp(_scroll.position.minScrollExtent, _scroll.position.maxScrollExtent));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || request != _jumpGeneration) return;
      final landed = _rowFocus[identity];
      if (landed?.context?.mounted == true) landed!.requestFocus();
    });
    return true;
  }

  KeyEventResult _headerBottomKey(FocusNode node, KeyEvent event) {
    // Television only: elsewhere Down keeps its ordinary traversal. A held key
    // repeats, and a repeat that fell through would walk focus out of the panel.
    if (PlatformDetection.isTV &&
        (event is KeyDownEvent || event is KeyRepeatEvent) &&
        event.logicalKey.isDownKey &&
        _returnToRow()) {
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// A shuffle/repeat toggle whose state does not depend on a colour or
  /// background shade alone. The focus highlight tints the whole button, so
  /// an active mode is told apart from a merely focused one by three things
  /// that survive it: the accent colour, a bar under the icon, and (for repeat)
  /// the "1" of repeat-one. Off is the plain outline in a dimmer white. The
  /// Material "_on" glyphs are not used: on the Fire TV shuffle_on and
  /// repeat_one_on drew as plain solid squares with no symbol.
  Widget _modeButton({
    required Key key,
    required FocusNode focusNode,
    required ButtonStyle style,
    required bool active,
    required IconData offIcon,
    required IconData onIcon,
    required String tooltip,
    required VoidCallback? onPressed,
  }) {
    final accent = AppColorScheme.accent;
    return Stack(alignment: Alignment.center, children: [
      IconButton(
        key: key, focusNode: focusNode, style: style, tooltip: tooltip,
        isSelected: active, onPressed: onPressed,
        icon: Icon(active ? onIcon : offIcon,
          color: onPressed == null ? null : (active ? accent : Colors.white60)),
      ),
      if (active) Positioned(
        bottom: 5,
        child: IgnorePointer(child: Container(
          key: ValueKey('${(key as ValueKey<String>).value}-active'),
          width: 18, height: 3,
          decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(2)),
        )),
      ),
    ]);
  }

  Widget _toolbar(AppLocalizations l10n, List<dynamic> items, bool wide) {
    ButtonStyle style(bool selected) => IconButton.styleFrom(
      backgroundColor: selected ? Colors.white24 : Colors.white10,
      foregroundColor: Colors.white,
      disabledForegroundColor: Colors.white38,
      minimumSize: const Size(48, 48),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    );
    final repeat = widget.queue.repeatMode;
    final epoch = widget.queue.occurrenceRevision;
    final counter = Semantics(
      label: l10n.playerQueue,
      child: Text(items.isEmpty ? '0 / 0' : '${widget.queue.currentIndex + 1} / ${items.length}',
        style: const TextStyle(color: Colors.white70, fontSize: 13, fontWeight: FontWeight.w600)),
    );
    final jump = IconButton(
      key: const ValueKey('queue-jump-current'), focusNode: _controlFocus[5], style: style(false),
      tooltip: l10n.queueJumpToCurrent, icon: const Icon(Icons.my_location),
      onPressed: items.isNotEmpty ? _jumpToCurrent : null,
    );
    final controls = <Widget>[
      IconButton(
        key: const ValueKey('queue-edit'), focusNode: _controlFocus[0], style: style(_isEditing),
        tooltip: _isEditing ? l10n.done : l10n.edit,
        icon: Icon(_isEditing ? Icons.done : Icons.edit), isSelected: _isEditing,
        onPressed: _isEditing || _canEdit ? () {
          _closeMenus();
          setState(() => _editing = !_isEditing);
        } : null,
      ),
      _modeButton(
        key: const ValueKey('queue-shuffle'), focusNode: _controlFocus[1],
        style: style(widget.queue.isShuffled), active: widget.queue.isShuffled,
        offIcon: Icons.shuffle, onIcon: Icons.shuffle,
        tooltip: widget.queue.isShuffled ? l10n.shuffle : '${l10n.shuffle}: ${l10n.off}',
        onPressed: _canChangeModes && items.length > 1 && widget.onShuffle != null
            ? () => _changeMode(widget.onShuffle, 'shuffle', epoch) : null,
      ),
      _modeButton(
        key: const ValueKey('queue-repeat'), focusNode: _controlFocus[2],
        style: style(repeat != RepeatMode.none), active: repeat != RepeatMode.none,
        offIcon: Icons.repeat,
        onIcon: repeat == RepeatMode.repeatOne ? Icons.repeat_one : Icons.repeat,
        tooltip: switch (repeat) {
          RepeatMode.none => l10n.queueRepeatOff,
          RepeatMode.repeatAll => l10n.queueRepeatAll,
          RepeatMode.repeatOne => l10n.queueRepeatOne,
        },
        onPressed: _canChangeModes && widget.onRepeat != null
            ? () => _changeMode(widget.onRepeat, 'repeat', epoch) : null,
      ),
      IconButton(
        focusNode: _controlFocus[3],
        style: style(false), tooltip: l10n.playerPreviousQueueItem,
        icon: const Icon(Icons.skip_previous),
        onPressed: _canNavigate && widget.queue.hasPrevious
            ? () => _perform(widget.onPrevious, actionName: 'previous') : null,
      ),
      IconButton(
        focusNode: _controlFocus[4],
        style: style(false), tooltip: l10n.playerNextQueueItem,
        icon: const Icon(Icons.skip_next),
        onPressed: _canNavigate && widget.queue.hasNext
            ? () => _perform(widget.onNext, actionName: 'next') : null,
      ),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
      child: wide
          ? Row(children: [counter, const Spacer(),
              for (var i = 0; i < controls.length; i++) ...[
                controls[i], const SizedBox(width: 8),
              ], jump])
          : Column(children: [
              Row(children: [counter, const Spacer(), jump]),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: controls),
            ]),
    );
  }

  Future<void> _edit(bool Function() action, Object target, int revision, {int? removedIndex}) async {
    if (!_canEdit || revision != widget.queue.revision) return;
    final generation = _jumpGeneration;
    var applied = false;
    await _perform(() async { applied = action(); return applied; }, actionName: 'edit');
    if (!applied || !mounted) return;
    final after = widget.queue.revision;
    var focusTarget = target;
    if (removedIndex != null) {
      final entries = widget.queue.occurrences;
      if (entries.isEmpty) return;
      focusTarget = entries[removedIndex.clamp(0, entries.length - 1)].identity;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || after != widget.queue.revision || generation != _jumpGeneration) return;
      final entries = widget.queue.occurrences;
      final positions = _matchingPositions(entries, after);
      var index = positions.indexWhere((i) => identical(entries[i].identity, focusTarget));
      if (index < 0 && removedIndex != null && positions.isNotEmpty) {
        index = positions.indexWhere((i) => i >= removedIndex);
        if (index < 0) index = positions.length - 1;
        focusTarget = entries[positions[index]].identity;
      }
      if (index < 0) { _searchFocus.requestFocus(); return; }
      if (!_scroll.hasClients) return;
      final node = _rowFocus[focusTarget];
      if (node?.context?.mounted == true && index * _rowExtent >= _scroll.offset &&
          (index + 1) * _rowExtent <= _scroll.offset + _scroll.position.viewportDimension) {
        node!.requestFocus();
        return;
      }
      _scroll.jumpTo((index * _rowExtent).clamp(0.0, _scroll.position.maxScrollExtent));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && after == widget.queue.revision && generation == _jumpGeneration &&
            _rowFocus[focusTarget]?.context?.mounted == true) {
          _rowFocus[focusTarget]!.requestFocus();
        }
      });
    });
  }

  Widget _queueList(BuildContext context, List<({Object identity, dynamic item})> entries,
      List<int> positions, int epoch, int revision, double width) {
    final l10n = AppLocalizations.of(context);
    final query = _query;
    if (positions.isEmpty) return Center(child: Text(entries.isEmpty ? l10n.queueIsEmpty : l10n.noResults));
    Widget row(BuildContext context, int index) {
      final actualIndex = positions[index];
      final entry = entries[actualIndex];
      final raw = entry.item;
      final item = queueItem(raw);
      final menu = _menus.putIfAbsent(entry.identity, MenuController.new);
      final card = PlayerMediaRow(
        key: ValueKey('queue-item-$actualIndex'), focusableWhenDisabled: true,
        item: item, imageUrl: _imageUrl(raw), cacheManager: queueArtworkCacheManager,
        title: item.name.isNotEmpty ? item.name : l10n.syncPlayQueueItemFallback(actualIndex + 1),
        contextLabel: _query.isEmpty ? queueItemLine(l10n, item) : '${actualIndex + 1} / ${entries.length} · ${queueItemLine(l10n, item)}',
        isPlaying: identical(entry.identity, widget.queue.currentOccurrenceIdentity),
        showPlayingIndicator: true, showMarkers: false, showOverview: widget.showOverview,
        thumbnailWidth: (width * .25).clamp(_isEditing ? 64.0 : 80.0, _isEditing ? 120.0 : 160.0),
        focusNode: _rowFocus.putIfAbsent(entry.identity, () => FocusNode(debugLabel: 'Queue occurrence $index')),
        autofocus: !_initialFocusClaimed && identical(entry.identity, _initialOccurrence),
        onSelect: _isEditing ? (_canEdit ? () => menu.open() : null)
            : (!_canNavigate ? null : () => _select(actualIndex, entry.identity, epoch, query)),
      );
      // Left is unused by a row (SELECT is its only key; in edit mode the row's
      // own controls sit to its right), so it is the shortcut to the toolbar.
      final shortcut = Focus(
        canRequestFocus: false,
        onFocusChange: (focused) {
          if (focused) _lastRowFocused = entry.identity;
        },
        onKeyEvent: (_, event) =>
            (event is KeyDownEvent || event is KeyRepeatEvent) &&
                    event.logicalKey.isLeftKey &&
                    _focusControls()
                ? KeyEventResult.handled
                : KeyEventResult.ignored,
        child: card,
      );
      return Row(key: ObjectKey(entry.identity), children: [Expanded(child: shortcut),
        if (_isEditing) SizedBox(width: 40, child: Column(mainAxisSize: MainAxisSize.min, children: [
          ReorderableDragStartListener(index: index, enabled: _canEdit && _query.isEmpty,
            child: Tooltip(message: l10n.queueDragToMove,
              child: SizedBox(height: 40, child: Icon(Icons.drag_handle, color: _canEdit ? Colors.white70 : Colors.white38)))),
          SizedBox(key: ValueKey(entry.identity), child: Builder(builder: (context) {
            void select(_QueueEditAction action) {
              if (query != _query) return;
              if (action == _QueueEditAction.remove) {
                unawaited(_edit(() => widget.onRemove!(entry.identity, revision), entry.identity, revision, removedIndex: actualIndex));
              } else {
                final anchorIndex = action == _QueueEditAction.up ? actualIndex - 1 : actualIndex + 2;
                if (anchorIndex < 0) return;
                final anchor = anchorIndex >= entries.length ? null : entries[anchorIndex].identity;
                unawaited(_edit(() => widget.onMove!(entry.identity, anchor, revision), entry.identity, revision));
              }
            }
            Widget menuItem(Widget child) => Focus(
              canRequestFocus: false, skipTraversal: true,
              onKeyEvent: (_, event) {
                if (!event.logicalKey.isBackKey) return KeyEventResult.ignored;
                if (event is KeyDownEvent) {
                  DialogBackSuppressor.markDismissed();
                  menu.close();
                  final node = _rowFocus[entry.identity];
                  if (node?.context?.mounted == true) node!.requestFocus();
                }
                return KeyEventResult.handled;
              },
              child: child,
            );
            return _QueueMenuLifetime(
              onDispose: () {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && identical(_openMenuOccurrence, entry.identity) && !menu.isOpen) {
                    setState(() => _openMenuOccurrence = null);
                  }
                });
              },
              child: MenuAnchor(
              controller: menu, consumeOutsideTap: true,
              onOpen: () => setState(() => _openMenuOccurrence = entry.identity),
              onClose: () {
                if (mounted && identical(_openMenuOccurrence, entry.identity)) {
                  setState(() => _openMenuOccurrence = null);
                }
              },
              menuChildren: [
                menuItem(MenuItemButton(autofocus: actualIndex > 0, onPressed: _canEdit && actualIndex > 0 ? () => select(_QueueEditAction.up) : null,
                  child: Text(l10n.moveUp))),
                menuItem(MenuItemButton(autofocus: actualIndex == 0 && entries.length > 1, onPressed: _canEdit && actualIndex < entries.length - 1 ? () => select(_QueueEditAction.down) : null,
                  child: Text(l10n.moveDown))),
                menuItem(MenuItemButton(
                  onPressed: _canEdit && !identical(entry.identity, widget.queue.currentOccurrenceIdentity)
                      ? () => select(_QueueEditAction.remove) : null,
                  child: Text(identical(entry.identity, widget.queue.currentOccurrenceIdentity) ? l10n.queueCurrentCannotRemove : l10n.remove))),
              ],
              builder: (context, controller, _) => IconButton(
                tooltip: l10n.queueEntryActions, icon: const Icon(Icons.more_vert, color: Colors.white),
                onPressed: _canEdit ? () => controller.isOpen ? controller.close() : controller.open() : null,
              ),
            ));
          })),
        ])),
      ]);
    }
    final list = _isEditing ? ReorderableListView.builder(
      scrollController: _scroll, itemExtent: _rowExtent, buildDefaultDragHandles: false,
      padding: const EdgeInsets.symmetric(horizontal: 20), itemCount: positions.length,
      onReorderStart: (from) {
        _drag = null;
        if (!_canEdit || query.isNotEmpty || query != _query ||
            revision != widget.queue.revision || from < 0 || from >= entries.length) {
          return;
        }
        _drag = (queue: widget.queue, revision: revision, identity: entries[from].identity);
      },
      onReorderItem: (from, target) {
        final drag = _drag;
        _drag = null;
        if (drag == null || !identical(drag.queue, widget.queue) ||
            drag.revision != revision || query != _query || query.isNotEmpty) {
          return;
        }
        // onReorderItem reports the post-removal index; convert to the
        // before-anchor position that moveOccurrence expects.
        final to = target > from ? target + 1 : target;
        if (from < 0 || from >= entries.length || to < 0 || to > entries.length) return;
        if (!identical(drag.identity, entries[from].identity)) return;
        final anchor = to == entries.length ? null : entries[to].identity;
        unawaited(_edit(() => widget.onMove!(drag.identity, anchor, revision), drag.identity, revision));
      }, itemBuilder: row,
    ) : ListView.builder(controller: _scroll, itemExtent: _rowExtent,
      padding: const EdgeInsets.symmetric(horizontal: 20), itemCount: positions.length, itemBuilder: row);
    return ScrollConfiguration(behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
      child: RawScrollbar(key: const ValueKey('queue-scrollbar'), controller: _scroll,
        thumbVisibility: true, interactive: true, thickness: 6, radius: const Radius.circular(2),
        thumbColor: Colors.white30, crossAxisMargin: 5, minThumbLength: 24, padding: EdgeInsets.zero,
        child: list));
  }

  String? _imageUrl(dynamic raw) {
    try {
      return widget.imageUrlForItem?.call(raw);
    } catch (_) {
      // A missing/offline server must not prevent inspecting the queue.
      return null;
    }
  }

  List<int> _matchingPositions(List<({Object identity, dynamic item})> entries, int revision) {
    if (identical(_cachedQueue, widget.queue) && _cachedRevision == revision && _cachedQuery == _query) {
      return _cachedPositions!;
    }
    if (!identical(_cachedQueue, widget.queue)) {
      _searchRevision = -1;
      _searchText.clear();
    }
    _cachedQueue = widget.queue;
    _cachedRevision = revision;
    _cachedQuery = _query;
    if (_query.isEmpty) {
      return _cachedPositions = List.generate(entries.length, (i) => i, growable: false);
    }
    if (_searchRevision != revision) {
      _searchText.clear();
      _searchRevision = revision;
    }
    final result = <int>[];
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      final text = _searchText.putIfAbsent(entry.identity, () {
        final raw = entry.item;
        final item = raw is AggregatedItem ? raw : AggregatedItem(
          id: '', serverId: '', rawData: raw is Map<String, dynamic> ? raw : const {});
        final season = item.parentIndexNumber;
        final episode = item.indexNumber;
        return [item.name, item.seriesName ?? '', item.type,
          if (item.productionYear != null) '${item.productionYear}', item.officialRating ?? '',
          if (season != null) 'season $season s$season',
          if (episode != null) 'episode $episode e$episode',
          if (season != null && episode != null) 's${season.toString().padLeft(2, '0')}e${episode.toString().padLeft(2, '0')}']
            .join(' ').toLowerCase();
      });
      if (text.contains(_query)) result.add(i);
    }
    return _cachedPositions = result;
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_isEditing || _openMenuOccurrence == null,
    onPopInvokedWithResult: (didPop, _) {
      if (didPop || _openMenuOccurrence == null) return;
      final node = _rowFocus[_openMenuOccurrence];
      _closeMenus();
      if (node?.context?.mounted == true) node!.requestFocus();
    },
    child: ListenableBuilder(
    listenable: Listenable.merge([widget.navigationChanges]),
    builder: (context, _) => StreamBuilder<void>(
      stream: widget.queue.queueChangedStream,
      builder: (context, _) {
        final entries = widget.queue.occurrences;
        final items = entries.map((e) => e.item).toList(growable: false);
        final revision = widget.queue.revision;
        final positions = _matchingPositions(entries, revision);
        final epoch = widget.queue.occurrenceRevision;
        final l10n = AppLocalizations.of(context);
        final name = widget.queue.origin?.name?.trim();
        final hasName = name != null && name.isNotEmpty;
        return LayoutBuilder(
          builder: (context, constraints) {
            final panelHeight = math.min(
                constraints.maxHeight,
                (constraints.maxWidth >= 480 ? 128 : (constraints.maxWidth < 272 ? 248 : 184)) +
                    (widget.readOnlyReason?.call() != null ? 64 : 0) +
                    (hasName ? MediaQuery.textScalerOf(context).scale(20) + 12 : 0) +
                    math.max(1, items.length) * _rowExtent +
                    (_failed ? 24 : 0) +
                    (_busy ? 2 : 0),
              );
            return Align(
            alignment: Alignment.topCenter,
            heightFactor: 1,
            child: SizedBox(
              width: double.infinity,
              height: panelHeight,
              child: Material(
                type: MaterialType.transparency,
                textStyle: DefaultTextStyle.of(context).style
                    .copyWith(color: Colors.white),
                child: Column(
                  children: [
                    ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: math.max(0.0,
                        panelHeight - math.min(_rowExtent, panelHeight / 2) - math.min(10, panelHeight / 2))),
                      child: SingleChildScrollView(
                        primary: false,
                        child: Column(children: [
                    if (hasName)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: Tooltip(
                            message: name,
                            child: Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 16,
                                height: 1.25,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (_failed)
                      Semantics(liveRegion: true, child: Text(l10n.error)),
                    if (_busy) const LinearProgressIndicator(minHeight: 2),
                    if (widget.readOnlyReason?.call() case final String reason)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                        child: Semantics(liveRegion: true, child: Text(reason,
                          style: const TextStyle(color: Colors.white70))),
                      ),
                    if (_isEditing) Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
                      child: Text(widget.queue.isShuffled ? l10n.queueEditShuffleHint : l10n.queueEditSessionOnly,
                        style: const TextStyle(color: Colors.white70)),
                    ),
                    if (_isEditing && _query.isNotEmpty) Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
                      child: Text(l10n.queueFilteredDragHint, style: const TextStyle(color: Colors.white70)),
                    ),
                    _toolbar(l10n, items, constraints.maxWidth >= 480),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Row(children: [Expanded(child: PlatformDetection.isTV
                        // Moving focus onto a plain TextField opens the Android
                        // keyboard, so on TV the search row uses the library
                        // search's field: focus only highlights it, SELECT opens
                        // the keyboard and Back closes it.
                        ? LocalSearchField(
                            key: const ValueKey('queue-search'), controller: _search,
                            focusNode: _searchFocus, hint: l10n.search,
                            onChanged: _setQuery, onTvKeyEvent: _headerBottomKey)
                        : TextField(
                        key: const ValueKey('queue-search'), controller: _search, focusNode: _searchFocus,
                        style: const TextStyle(color: Colors.white),
                        decoration: InputDecoration(labelText: l10n.search,
                          suffixIcon: _query.isEmpty ? null : IconButton(focusNode: _clearSearchFocus,
                            tooltip: l10n.clear, icon: const Icon(Icons.clear),
                            onPressed: () { _search.clear(); _setQuery(''); })),
                        onChanged: _setQuery,
                      )),
                      if (PlatformDetection.isTV && _query.isNotEmpty) Focus(
                        canRequestFocus: false,
                        onKeyEvent: _headerBottomKey,
                        child: IconButton(
                        focusNode: _clearSearchFocus, tooltip: l10n.clear, icon: const Icon(Icons.clear),
                        // The button disappears with the query, so focus moves
                        // to the search row first instead of being dropped.
                        onPressed: () { _search.clear(); _setQuery(''); _searchFocus.requestFocus(); })),
                      const SizedBox(width: 8), Focus(canRequestFocus: false, onKeyEvent: _headerBottomKey, child: IconButton(key: const ValueKey('queue-jump-position'), focusNode: _jumpPositionFocus,
                        style: IconButton.styleFrom(backgroundColor: Colors.white10,
                          foregroundColor: Colors.white, disabledForegroundColor: Colors.white38,
                          minimumSize: const Size(48, 48),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
                        tooltip: l10n.queueJumpToPosition, icon: const Icon(Icons.format_list_numbered),
                        onPressed: entries.isEmpty ? null : _jumpToPosition))]),
                    ),
                    if (_query.isNotEmpty) Text(l10n.queueSearchMatches(positions.length, entries.length),
                      style: const TextStyle(color: Colors.white70)),
                        ]),
                      ),
                    ),
                    SizedBox(height: math.min(10, panelHeight / 2)),
                    Expanded(child: _queueList(context, entries, positions, epoch, revision, constraints.maxWidth)),
                  ],
                ),
              ),
            ),
          );
          },
        );
      },
    ),
    ),
  );
}
