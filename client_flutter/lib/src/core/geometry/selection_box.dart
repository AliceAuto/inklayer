/// Canonical selection geometry shared by the viewer controller and painters.
library;

import 'dart:math' as math;

import 'coord_transformer.dart';

/// Axis-aligned union of the selected strokes in canonical PDF space.
class SelectionBox {
  const SelectionBox({
    required this.minX,
    required this.minY,
    required this.maxX,
    required this.maxY,
  });

  final double minX;
  final double minY;
  final double maxX;
  final double maxY;

  double get width => maxX - minX;
  double get height => maxY - minY;

  Pt get center => Pt((minX + maxX) / 2, (minY + maxY) / 2);

  /// Bottom-left, bottom-right, top-right, top-left (canonical y-up).
  List<Pt> get corners => <Pt>[
    Pt(minX, minY),
    Pt(maxX, minY),
    Pt(maxX, maxY),
    Pt(minX, maxY),
  ];

  bool get isEmpty => width <= 0 && height <= 0;
}

/// Live preview transform for a selection drag.
///
/// Only one mode is active at a time (move uses [offset], corner handles use
/// [scale], the rotation handle uses [rotation]), but applying them in a fixed
/// order keeps the on-screen preview identical to the committed stroke
/// transform.
class SelectionPreview {
  const SelectionPreview({
    this.offset = const Pt(0, 0),
    this.scale = 1,
    this.rotation = 0,
    this.scaleAnchor = const Pt(0, 0),
    this.rotationCenter = const Pt(0, 0),
  });

  final Pt offset;
  final double scale;
  final double rotation;
  final Pt scaleAnchor;
  final Pt rotationCenter;

  bool get isIdentity =>
      offset.x == 0 && offset.y == 0 && scale == 1 && rotation == 0;

  Pt apply(Pt point) {
    var x = point.x;
    var y = point.y;
    if (scale != 1) {
      x = scaleAnchor.x + (x - scaleAnchor.x) * scale;
      y = scaleAnchor.y + (y - scaleAnchor.y) * scale;
    }
    if (rotation != 0) {
      final dx = x - rotationCenter.x;
      final dy = y - rotationCenter.y;
      final cos = math.cos(rotation);
      final sin = math.sin(rotation);
      x = rotationCenter.x + dx * cos - dy * sin;
      y = rotationCenter.y + dx * sin + dy * cos;
    }
    return Pt(x + offset.x, y + offset.y);
  }
}
