import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide RepeatMode;
import 'package:playback_core/playback_core.dart';

import '../../../data/models/aggregated_item.dart';
import '../../../l10n/app_localizations.dart';
import 'player_media_row.dart';
import 'queue_artwork.dart';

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

class _VideoQueuePanelState extends State<VideoQueuePanel> {
  static const _rowExtent = 130.0;
  final _rowFocus = <int, FocusNode>{};
  late final int _initialIndex;
  late final ScrollController _scroll;
  StreamSubscription<void>? _queueChanges;
  int? _failedRevision;
  int? _failedIndex;
  bool get _failedCurrent => _failed &&
      _failedRevision == widget.queue.revision &&
      _failedIndex == widget.queue.currentIndex;
  @override
  void initState() {
    super.initState();
    _initialIndex = widget.queue.currentIndex;
    _queueChanges = widget.queue.queueChangedStream.listen((_) {
      if (mounted && _failed) setState(() => _failed = false);
    });
    _scroll = ScrollController(
      initialScrollOffset: _initialIndex < 0 ? 0 : _initialIndex * _rowExtent,
    );
  }

  @override
  void dispose() {
    _queueChanges?.cancel();
    _scroll.dispose();
    for (final node in _rowFocus.values) {
      node.dispose();
    }
    super.dispose();
  }

  bool get _canNavigate => widget.canNavigate?.call() ?? true;
  bool get _canChangeModes => !_busy && _canNavigate &&
      (widget.canChangeModes?.call() ?? true) && widget.queue.length > 0;
  int _jumpGeneration = 0;
  bool _busy = false;
  bool _failed = false;
  Future<void> _select(int index, dynamic expected, int epoch) async {
    final items = widget.queue.items;
    if (_busy ||
        epoch != widget.queue.occurrenceRevision ||
        !_canNavigate ||
        (index == widget.queue.currentIndex && !_failedCurrent) ||
        index >= items.length ||
        !identical(items[index], expected)) {
      return;
    }
    await _perform(() => widget.onSelect(index));
  }

  Future<void> _perform(Future<bool> Function() action, {String actionName = 'select'}) async {
    if (_busy || !_canNavigate) return;
    final revision = widget.queue.revision;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final accepted = await action();
      if (!accepted) return;
    } catch (error) {
      try {
        widget.onError?.call('Queue $actionName failed (${error.runtimeType})');
      } catch (_) {
        // Diagnostic failures cannot escape a handled playback failure.
      }
      if (mounted && revision == widget.queue.revision) {
        setState(() {
          _failed = true;
          _failedRevision = revision;
          _failedIndex = widget.queue.currentIndex;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _changeMode(Future<bool> Function()? action, String name, int epoch) async {
      if (!_canChangeModes || action == null || epoch != widget.queue.occurrenceRevision) return;
    await _perform(action, actionName: name);
  }

  void _jumpToCurrent() {
    final index = widget.queue.currentIndex;
    if (index < 0 || index >= widget.queue.length) return;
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
      key: const ValueKey('queue-jump-current'), style: style(false),
      tooltip: l10n.queueJumpToCurrent, icon: const Icon(Icons.my_location),
      onPressed: items.isNotEmpty ? _jumpToCurrent : null,
    );
    final controls = <Widget>[
      IconButton(
        key: const ValueKey('queue-shuffle'), style: style(widget.queue.isShuffled),
        tooltip: l10n.shuffle, icon: const Icon(Icons.shuffle),
        isSelected: widget.queue.isShuffled,
        onPressed: _canChangeModes && items.length > 1 && widget.onShuffle != null
            ? () => _changeMode(widget.onShuffle, 'shuffle', epoch) : null,
      ),
      IconButton(
        key: const ValueKey('queue-repeat'), style: style(repeat != RepeatMode.none),
        tooltip: switch (repeat) {
          RepeatMode.none => l10n.queueRepeatOff,
          RepeatMode.repeatAll => l10n.queueRepeatAll,
          RepeatMode.repeatOne => l10n.queueRepeatOne,
        },
        isSelected: repeat != RepeatMode.none,
        icon: Icon(repeat == RepeatMode.repeatOne ? Icons.repeat_one : Icons.repeat),
        onPressed: _canChangeModes && widget.onRepeat != null
            ? () => _changeMode(widget.onRepeat, 'repeat', epoch) : null,
      ),
      IconButton(
        style: style(false), tooltip: l10n.playerPreviousQueueItem,
        icon: const Icon(Icons.skip_previous),
        onPressed: _canNavigate && widget.queue.hasPrevious
            ? () => _perform(widget.onPrevious, actionName: 'previous') : null,
      ),
      IconButton(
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

  String? _imageUrl(dynamic raw) {
    try {
      return widget.imageUrlForItem?.call(raw);
    } catch (_) {
      // A missing/offline server must not prevent inspecting the queue.
      return null;
    }
  }

  String _metadata(AppLocalizations l10n, AggregatedItem item) {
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

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.navigationChanges]),
    builder: (context, _) => StreamBuilder<void>(
      stream: widget.queue.queueChangedStream,
      builder: (context, _) {
        final items = widget.queue.items;
        final epoch = widget.queue.occurrenceRevision;
        final l10n = AppLocalizations.of(context);
        final name = widget.queue.origin?.name?.trim();
        final hasName = name != null && name.isNotEmpty;
        return LayoutBuilder(
          builder: (context, constraints) {
            final panelHeight = math.min(
                constraints.maxHeight,
                (constraints.maxWidth >= 480 ? 64 : (constraints.maxWidth < 272 ? 184 : 120)) +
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
                        panelHeight - math.min(_rowExtent, panelHeight / 2))),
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
                    _toolbar(l10n, items, constraints.maxWidth >= 480),
                        ]),
                      ),
                    ),
                    Expanded(
                      child: items.isEmpty
                          ? Center(child: Text(l10n.queueIsEmpty))
                          : ScrollConfiguration(
                              behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                              child: RawScrollbar(
                                key: const ValueKey('queue-scrollbar'),
                                controller: _scroll,
                                thumbVisibility: true,
                                interactive: true,
                                thickness: 6,
                                radius: const Radius.circular(2),
                                thumbColor: Colors.white30,
                                crossAxisMargin: 5,
                                minThumbLength: 24,
                                padding: EdgeInsets.zero,
                                child: ListView.builder(
                              controller: _scroll,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                              ),
                              itemExtent: _rowExtent,
                              itemCount: items.length,
                              itemBuilder: (context, index) {
                                final raw = items[index];
                                final item = raw is AggregatedItem
                                    ? raw
                                    : AggregatedItem(
                                        id: raw is Map<String, dynamic>
                                            ? raw['Id']?.toString() ?? ''
                                            : '',
                                        serverId: '',
                                        rawData: raw is Map<String, dynamic>
                                            ? raw
                                            : const {},
                                      );
                                return PlayerMediaRow(
                                  focusableWhenDisabled: true,
                                  key: ValueKey('queue-item-$index'),
                                  item: item,
                                  imageUrl: _imageUrl(raw),
                        cacheManager: queueArtworkCacheManager,
                                  title: item.name.isNotEmpty
                                      ? item.name
                                      : l10n.syncPlayQueueItemFallback(
                                          index + 1,
                                        ),
                                  contextLabel: _metadata(l10n, item),
                                  isPlaying: index == widget.queue.currentIndex,
                                  showPlayingIndicator: true,
                                  showMarkers: false,
                                  showOverview: widget.showOverview,
                                  thumbnailWidth: (constraints.maxWidth * 0.25)
                                      .clamp(80.0, 160.0),
                                  focusNode: _rowFocus.putIfAbsent(
                                    index,
                                    () => FocusNode(
                                      debugLabel: 'Queue occurrence $index',
                                    ),
                                  ),
                                  autofocus: index == _initialIndex,
                                  onSelect: !_canNavigate
                                      ? null
                                      : () => _select(index, raw, epoch),
                                );
                              },
                                ),
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            ),
          );
          },
        );
      },
    ),
  );
}
