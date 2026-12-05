import 'dart:async';

import 'package:flutter/foundation.dart';

/// How long a server can keep applying chosen artwork after it has answered.
/// Plex fetches a picked poster in the background, so a read straight away
/// can still carry the old image.
const Duration artworkFollowUpDelay = Duration(milliseconds: 2500);

/// Items whose server artwork was just changed. [followUp] marks the second
/// announcement, sent once the server has had [artworkFollowUpDelay] to
/// catch up.
typedef ArtworkChange = ({Set<String> itemIds, bool followUp});

/// Announces artwork changes so screens showing one of the items read it
/// again. Every image URL carries the server's image tag, so a fresh read is
/// enough and no image cache is cleared.
final ValueNotifier<ArtworkChange?> artworkChanges =
    ValueNotifier<ArtworkChange?>(null);

final Set<String> _pendingFollowUp = {};
Timer? _followUpTimer;

/// Announces [itemIds] now and once more after [artworkFollowUpDelay].
void noteArtworkChanged(Iterable<String> itemIds) {
  final ids = Set<String>.unmodifiable(itemIds.where((id) => id.isNotEmpty));
  if (ids.isEmpty) return;
  _pendingFollowUp.addAll(ids);
  // Callers reach here from a dialog's dispose, where the tree is locked and a
  // listener's setState would throw.
  scheduleMicrotask(
    () => artworkChanges.value = (itemIds: ids, followUp: false),
  );
  _followUpTimer?.cancel();
  _followUpTimer = Timer(artworkFollowUpDelay, () {
    final pending = Set<String>.unmodifiable(_pendingFollowUp);
    _pendingFollowUp.clear();
    artworkChanges.value = (itemIds: pending, followUp: true);
  });
}

/// [current] with the image fields of [fresh], a new read of the same item,
/// or null when they are the same. Only those fields move, so whatever else a
/// screen already shows for the item stays as it is.
Map<String, dynamic>? withNewArtworkTags(
  Map<String, dynamic> current,
  Map<String, dynamic> fresh,
) {
  const keys = [
    'ImageTags',
    'BackdropImageTags',
    'ImageBlurHashes',
    'PrimaryImageAspectRatio',
  ];
  if (keys.every((key) => _same(current[key], fresh[key]))) return null;
  return {
    ...current,
    for (final key in keys)
      if (current.containsKey(key) || fresh.containsKey(key)) key: fresh[key],
  };
}

bool _same(Object? a, Object? b) => switch ((a, b)) {
  (final Map a, final Map b) =>
    a.length == b.length &&
        a.keys.every((key) => b.containsKey(key) && _same(a[key], b[key])),
  (final List a, final List b) =>
    a.length == b.length &&
        Iterable<int>.generate(a.length).every((i) => _same(a[i], b[i])),
  _ => a == b,
};
