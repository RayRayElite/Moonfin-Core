import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/l10n/app_localizations_en.dart';
import 'package:moonfin/playback/playlist_session_sync.dart';
import 'package:moonfin/ui/navigation/playlist_sync_ui.dart';

void main() {
  final l10n = AppLocalizationsEn();
  const key = (server: 's', user: 'u', playlist: 'p');

  test('a refused takeover names the device that still holds the session', () {
    final message = playlistTakeoverMessage(
      l10n,
      const PlaylistTakeoverNotice(key, PlaylistTakeoverFailure.elsewhere, 'Windows'),
    );
    expect(message, contains('Windows'));
    expect(message, contains('this device only'));
  });

  test('a takeover of an ended session says it ended', () {
    final message = playlistTakeoverMessage(
      l10n,
      const PlaylistTakeoverNotice(key, PlaylistTakeoverFailure.ended, ''),
    );
    expect(message, contains('dismissed'));
    expect(message, contains('this device only'));
  });

  testWidgets('the message shows over a screen with no Scaffold, then goes away', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SizedBox.expand()));
    final root = tester.state<NavigatorState>(find.byType(Navigator));
    showPlaylistSyncToast(root, 'Playing on this device only');
    await tester.pump();
    expect(find.text('Playing on this device only'), findsOneWidget);
    await tester.pump(const Duration(seconds: 9));
    expect(find.text('Playing on this device only'), findsNothing);
  });
}
