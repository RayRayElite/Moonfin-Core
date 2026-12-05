import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/models/aggregated_item.dart';
import 'package:moonfin/l10n/app_localizations.dart';
import 'package:moonfin/util/playlist_duration.dart';

const _minute = 60 * 10000000;

AggregatedItem _entry(String id, int? minutes) => AggregatedItem(
  id: id,
  serverId: 's',
  rawData: {
    'Id': id,
    'RunTimeTicks': ?(minutes == null ? null : minutes * _minute),
  },
);

AggregatedItem _playlist([Map<String, dynamic> extra = const {}]) =>
    AggregatedItem(
      id: 'p',
      serverId: 's',
      rawData: {'Id': 'p', 'Type': 'Playlist', ...extra},
    );

void main() {
  group('playlistRuntimeOf', () {
    test(
      'adds every loaded entry, duplicates included, and counts unknowns',
      () {
        final runtime = playlistRuntimeOf(
          playlist: _playlist({'RunTimeTicks': 999 * _minute}),
          entries: [
            _entry('a', 30),
            _entry('a', 30),
            _entry('b', 45),
            _entry('live', null),
          ],
          reportedCount: 4,
          offline: false,
        );
        expect(
          runtime,
          (total: const Duration(minutes: 105), unknown: 1),
          reason: 'the whole list is loaded, so it wins over the server total',
        );
      },
    );

    test(
      'a list shorter than the server says falls back to the server total',
      () {
        // Filtered (blocked items removed) or partly loaded.
        final runtime = playlistRuntimeOf(
          playlist: _playlist({'RunTimeTicks': 600 * _minute}),
          entries: [_entry('a', 30)],
          reportedCount: 5599,
          offline: false,
        );
        expect(runtime, (total: const Duration(minutes: 600), unknown: null));
      },
    );

    test('a cumulative runtime is preferred over a plain one', () {
      final runtime = playlistRuntimeOf(
        playlist: _playlist({
          'CumulativeRunTimeTicks': 90 * _minute,
          'RunTimeTicks': 10 * _minute,
        }),
        entries: const [],
        reportedCount: null,
        offline: false,
      );
      expect(runtime!.total, const Duration(minutes: 90));
    });

    test('an offline list is never taken for the whole playlist', () {
      expect(
        playlistRuntimeOf(
          playlist: _playlist(),
          entries: [_entry('a', 30)],
          reportedCount: 1,
          offline: true,
        ),
        isNull,
      );
    });

    test('nothing known shows nothing; all unknown shows only the count', () {
      expect(
        playlistRuntimeOf(
          playlist: _playlist(),
          entries: const [],
          reportedCount: 0,
          offline: false,
        ),
        isNull,
      );
      expect(
        playlistRuntimeOf(
          playlist: _playlist(),
          entries: [_entry('a', null), _entry('b', null)],
          reportedCount: 2,
          offline: false,
        ),
        (total: null, unknown: 2),
      );
    });
  });

  testWidgets('the detail page parts read in days, hours and minutes', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const SizedBox(),
      ),
    );
    final l10n = AppLocalizations.of(tester.element(find.byType(SizedBox)));
    expect(playlistRuntimeParts(l10n, null), isEmpty);
    expect(
      playlistRuntimeParts(l10n, (
        total: const Duration(days: 94, hours: 8, minutes: 10),
        unknown: 0,
      )),
      ['94d 8h'],
    );
    expect(
      playlistRuntimeParts(l10n, (
        total: const Duration(minutes: 45),
        unknown: 3,
      )),
      ['45m', '3 items without a duration'],
    );
    expect(playlistRuntimeParts(l10n, (total: null, unknown: 2)), [
      '2 items without a duration',
    ]);
  });
}
