import 'package:flutter/widgets.dart';

/// A playlist card in a grid whose cells keep one artwork shape,
/// [cellAspectRatio], while the playlist's own artwork is [aspectRatio].
///
/// A narrower playlist keeps the cell's artwork height and sits in the
/// middle; a wider one fills the width and sits at the bottom of the artwork
/// area. Either way every title and item count in a row stays on one line,
/// and nothing is drawn in the space left over.
class PlaylistGridCell extends StatelessWidget {
  const PlaylistGridCell({
    super.key,
    required this.aspectRatio,
    required this.cellAspectRatio,
    required this.child,
  });

  final double aspectRatio;
  final double cellAspectRatio;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (aspectRatio == cellAspectRatio) return child;
    if (aspectRatio < cellAspectRatio) {
      return Align(
        alignment: Alignment.topCenter,
        child: FractionallySizedBox(
          widthFactor: aspectRatio / cellAspectRatio,
          child: child,
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, cell) {
        final width = cell.maxWidth;
        if (!width.isFinite) return child;
        return Padding(
          padding: EdgeInsets.only(
            top: width / cellAspectRatio - width / aspectRatio,
          ),
          child: child,
        );
      },
    );
  }
}
