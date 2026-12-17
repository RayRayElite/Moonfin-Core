import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';

import '../../l10n/app_localizations.dart';
import '../../preference/preference_constants.dart';
import '../../preference/user_preferences.dart';
import '../../util/playlist_artwork.dart';
import 'focus/menu_action_row.dart';
import 'overlay_sheet.dart';

String playlistArtworkFormatLabel(
  AppLocalizations l10n,
  PlaylistArtworkFormat format,
) => switch (format) {
  PlaylistArtworkFormat.square => l10n.playlistArtworkSquare,
  PlaylistArtworkFormat.portrait => l10n.playlistArtworkPortrait,
};

/// Lets anyone pick [target]'s artwork shape: the library default, Square or
/// Portrait. Only the shape is stored on this device; the server's artwork is
/// never touched.
Future<void> showPlaylistArtworkFormatDialog(
  BuildContext context, {
  required PlaylistArtworkTarget target,
  required String title,
}) async {
  final prefs = GetIt.instance<UserPreferences>();
  final l10n = AppLocalizations.of(context);
  final current = playlistArtworkChoiceFor(prefs, target);
  final fallback = playlistArtworkFormatLabel(
    l10n,
    prefs.get(UserPreferences.playlistArtworkFormat),
  );
  final options = [
    (
      PlaylistArtworkChoice.inherit,
      Icons.settings_suggest_outlined,
      l10n.playlistArtworkInherit(fallback),
    ),
    (PlaylistArtworkChoice.square, Icons.crop_square, l10n.playlistArtworkSquare),
    (
      PlaylistArtworkChoice.portrait,
      Icons.crop_portrait,
      l10n.playlistArtworkPortrait,
    ),
  ];
  final picked = await showFocusRestoringDialog<PlaylistArtworkChoice>(
    context: context,
    useRootNavigator: false,
    builder: (dialog) => SimpleDialog(
      title: Text(title),
      contentPadding: const EdgeInsets.fromLTRB(4, 12, 4, 16),
      children: [
        for (final (choice, icon, label) in options)
          MenuActionRow(
            icon: choice == current ? Icons.check : icon,
            label: label,
            autofocus: choice == current,
            onPressed: () => Navigator.of(dialog).pop(choice),
          ),
      ],
    ),
  );
  if (picked == null || picked == current) return;
  await setPlaylistArtworkChoice(prefs, target, picked);
}
