import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';

import '../../l10n/app_localizations.dart';
import '../../preference/preference_constants.dart';
import '../../preference/user_preferences.dart';
import '../../util/focus/dpad_keys.dart';
import '../widgets/overlay_sheet.dart';
import '../widgets/playback/loading_animation_widget.dart';
import '../widgets/playback/player_loading_overlay.dart';

/// The player's loading animation over the screen while a saved playlist
/// session is read, before the player itself can open. Cancel, Back or
/// Escape abandon the resume; the caller closes it on success or failure.
class PlaylistResumeLoading {
  PlaylistResumeLoading._(this._route);

  final _ResumeLoadingRoute _route;
  bool _closing = false;

  /// Shows it over [context]'s screen. [onCancel] runs once if the user
  /// dismisses it, never when [close] takes it away.
  static PlaylistResumeLoading show(
    BuildContext context, {
    required String label,
    required VoidCallback onCancel,
  }) {
    late final PlaylistResumeLoading loading;
    final route = _ResumeLoadingRoute(label: label);
    loading = PlaylistResumeLoading._(route);
    Navigator.of(context, rootNavigator: true).push(route).whenComplete(() {
      if (!loading._closing) onCancel();
    });
    return loading;
  }

  /// Still the top of its navigator: nothing has been opened over it.
  bool get isCurrent => !_closing && _route.isCurrent;

  /// Takes it away, wherever it is in its navigator.
  void close() {
    if (_closing) return;
    _closing = true;
    final navigator = _route.navigator;
    if (navigator == null || !_route.isActive) return;
    if (_route.isCurrent) {
      navigator.pop();
    } else {
      navigator.removeRoute(_route);
    }
  }
}

/// A popup like a dialog, so the app's Back handling leaves it to close
/// itself instead of also leaving the page underneath.
class _ResumeLoadingRoute extends PopupRoute<void> {
  _ResumeLoadingRoute({required this.label});

  final String label;

  @override
  bool get barrierDismissible => false;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 200);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => PlaylistResumeLoadingView(
    label: label,
    onCancel: () => Navigator.of(context).pop(),
  );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => FadeTransition(opacity: animation, child: child);
}

/// What [PlaylistResumeLoading] shows: the loading animation the player uses,
/// placed where the user's loading settings put it, and a Cancel button that
/// holds focus.
@visibleForTesting
class PlaylistResumeLoadingView extends StatelessWidget {
  const PlaylistResumeLoadingView({
    super.key,
    required this.label,
    required this.onCancel,
  });

  final String label;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final prefs = GetIt.instance.isRegistered<UserPreferences>()
        ? GetIt.instance<UserPreferences>()
        : null;
    final position =
        prefs?.get(UserPreferences.loadingAnimationPosition) ??
        LoadingAnimationPosition.middle;
    final animation = position == LoadingAnimationPosition.bouncing
        ? BouncingPositionWrapper(
            speed:
                prefs?.get(UserPreferences.loadingAnimationSpeed) ??
                LoadingAnimationSpeed.fast,
            safePadding: const EdgeInsets.all(40.0),
            builder: (context, movingLeft) =>
                PlayerLoadingOverlay(label: label, flipHorizontal: movingLeft),
          )
        : Align(
            alignment: position.alignment,
            child: Padding(
              padding: position.safePadding,
              child: PlayerLoadingOverlay(label: label),
            ),
          );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      // Back is a cancel here, however the remote or keyboard sends it,
      // handled the way Moonfin's dialogs handle it.
      onKeyEvent: (_, event) {
        if (!event.logicalKey.isBackKey) return KeyEventResult.ignored;
        if (event is KeyDownEvent) {
          // Android follows an unhandled Back with a route pop of its own.
          DialogBackSuppressor.markDismissed();
          onCancel();
        }
        return KeyEventResult.handled;
      },
      child: Material(
        type: MaterialType.transparency,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: Colors.black.withValues(alpha: 0.75)),
            IgnorePointer(child: animation),
            Align(
              alignment: Alignment.bottomCenter,
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 48),
                  child: OutlinedButton(
                    autofocus: true,
                    onPressed: onCancel,
                    child: Text(AppLocalizations.of(context).cancel),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
