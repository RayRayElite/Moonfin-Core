import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:moonfin/util/artwork_changes.dart';

void main() {
  test('a change is announced at once and again once the server caught up', () {
    fakeAsync((async) {
      final heard = <(Set<String>, bool)>[];
      void listener() {
        final change = artworkChanges.value!;
        heard.add((change.itemIds, change.followUp));
      }

      void expectLast(Set<String> ids, {required bool followUp}) {
        expect(heard.last.$1, ids);
        expect(heard.last.$2, followUp);
      }

      artworkChanges.addListener(listener);
      addTearDown(() => artworkChanges.removeListener(listener));

      noteArtworkChanged({'a'});
      async.flushMicrotasks();
      expect(heard, hasLength(1));
      expectLast({'a'}, followUp: false);

      // A second change before the follow-up shares it, so nothing is lost.
      async.elapse(const Duration(milliseconds: 1000));
      noteArtworkChanged({'b', ''});
      async.flushMicrotasks();
      expectLast({'b'}, followUp: false);

      async.elapse(artworkFollowUpDelay);
      expectLast({'a', 'b'}, followUp: true);
      expect(heard, hasLength(3));

      noteArtworkChanged(const []);
      async.elapse(artworkFollowUpDelay * 2);
      expect(heard, hasLength(3));
    });
  });

  test('only new image tags are taken from a fresh read', () {
    const current = {
      'Name': 'Shown name',
      'ImageTags': {'Primary': 'old'},
      'BackdropImageTags': ['b1'],
    };
    expect(
      withNewArtworkTags(current, {
        'Name': 'Other',
        'ImageTags': {'Primary': 'old'},
        'BackdropImageTags': ['b1'],
      }),
      isNull,
    );
    expect(
      withNewArtworkTags(current, {
        'Name': 'Other',
        'ImageTags': {'Primary': 'new'},
        'BackdropImageTags': ['b1'],
      }),
      {
        'Name': 'Shown name',
        'ImageTags': {'Primary': 'new'},
        'BackdropImageTags': ['b1'],
      },
    );
    // Nested blur hashes compare by value, not identity.
    expect(
      withNewArtworkTags(
        {
          ...current,
          'ImageBlurHashes': {
            'Primary': {'old': 'hash'},
          },
        },
        {
          ...current,
          'ImageBlurHashes': {
            'Primary': {'old': 'hash'},
          },
        },
      ),
      isNull,
    );
    // Artwork that was removed is taken too.
    expect(
      withNewArtworkTags(current, {
        'ImageTags': <String, dynamic>{},
      })?['ImageTags'],
      isEmpty,
    );
  });
}
