/// Invariant 1: the only legal screen ⇄ canonical-PDF-user-space conversion.
///
/// Canonical space is unrotated, y-up, origin at the CropBox lower-left corner,
/// unit = PDF point. Screen space is CSS pixels, y-down, origin at the canvas
/// top-left. Ported from `client/src/engine/coord/CoordTransformer.ts`.
library;

// The wire/protocol constants in this kernel intentionally mirror the
// upstream TypeScript names (SCREAMING_CAPS) so the two ports stay traceable.
// ignore_for_file: constant_identifier_names

import 'dart:math' as math;

/// Smallest allowed viewport scale, in CSS pixels per PDF point.
const double MIN_SCALE = 0.1;

/// Largest allowed viewport scale, in CSS pixels per PDF point.
const double MAX_SCALE = 40;

/// Canonical/display coordinate quantum, in PDF points.
const double COORD_QUANTUM = 0.001;

/// The four legal PDF `/Rotate` values, in clockwise degrees.
enum Rotation {
  r0(0),
  r90(90),
  r180(180),
  r270(270);

  const Rotation(this.degrees);

  /// Clockwise rotation in degrees.
  final int degrees;

  /// Normalizes an arbitrary numeric rotation to one of the four legal values.
  static Rotation fromDegrees(num degrees) => normalizeRotation(degrees);
}

/// Normalizes an arbitrary rotation to the nearest legal quarter turn.
///
/// Mirrors `Math.round` semantics (halves round toward +∞) and treats
/// non-finite input as zero, like the TypeScript original.
Rotation normalizeRotation(num value) {
  if (!value.isFinite) return Rotation.r0;
  final rounded = (value + 0.5).floorToDouble();
  final normalized = ((rounded % 360) + 360) % 360;
  if (normalized >= 45 && normalized <= 134) return Rotation.r90;
  if (normalized >= 135 && normalized <= 224) return Rotation.r180;
  if (normalized >= 225 && normalized <= 314) return Rotation.r270;
  return Rotation.r0;
}

/// A page's canonical CropBox plus its `/Rotate` value.
class PageBox {
  PageBox({
    required this.index,
    required List<double> crop,
    required this.rotation,
  }) : crop = List<double>.unmodifiable(crop) {
    if (crop.length != 4) {
      throw ArgumentError.value(crop, 'crop', 'must be [x0, y0, x1, y1]');
    }
  }

  /// Zero-based page index.
  final int index;

  /// Absolute CropBox in PDF coordinates: `[x0, y0, x1, y1]`.
  final List<double> crop;

  /// Page rotation; always one of the four legal values.
  final Rotation rotation;

  double get left => crop[0];

  double get bottom => crop[1];

  double get right => crop[2];

  double get top => crop[3];

  /// CropBox width in canonical PDF points.
  double get width => (crop[2] - crop[0]).abs();

  /// CropBox height in canonical PDF points.
  double get height => (crop[3] - crop[1]).abs();
}

/// CSS-pixel viewport: scale plus translation.
class Viewport {
  const Viewport({this.scale = 1, this.panX = 0, this.panY = 0});

  /// CSS pixels per PDF point.
  final double scale;

  final double panX;

  final double panY;

  Viewport copyWith({double? scale, double? panX, double? panY}) {
    return Viewport(
      scale: scale ?? this.scale,
      panX: panX ?? this.panX,
      panY: panY ?? this.panY,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is Viewport &&
        other.scale == scale &&
        other.panX == panX &&
        other.panY == panY;
  }

  @override
  int get hashCode => Object.hash(scale, panX, panY);

  @override
  String toString() => 'Viewport(scale: $scale, panX: $panX, panY: $panY)';
}

/// An immutable point in either canonical PDF space or screen space.
class Pt {
  const Pt(this.x, this.y);

  final double x;

  final double y;

  Pt copyWith({double? x, double? y}) => Pt(x ?? this.x, y ?? this.y);

  @override
  bool operator ==(Object other) {
    return other is Pt && other.x == x && other.y == y;
  }

  @override
  int get hashCode => Object.hash(x, y);

  @override
  String toString() => 'Pt($x, $y)';
}

/// An axis-aligned rectangle with a top-left origin and non-negative extents.
class RectD {
  const RectD({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  final double x;

  final double y;

  final double width;

  final double height;

  double get right => x + width;

  double get bottom => y + height;

  @override
  bool operator ==(Object other) {
    return other is RectD &&
        other.x == x &&
        other.y == y &&
        other.width == width &&
        other.height == height;
  }

  @override
  int get hashCode => Object.hash(x, y, width, height);

  @override
  String toString() => 'RectD(x: $x, y: $y, width: $width, height: $height)';
}

/// A display-space size (swapped for quarter turns).
typedef SizeD = ({double width, double height});

/// Affine matrix in PDF `cm` order: `x' = a*x + c*y + e`,
/// `y' = b*x + d*y + f`.
typedef AffineMatrix = ({
  double a,
  double b,
  double c,
  double d,
  double e,
  double f,
});

/// Screen ⇄ canonical coordinate transformer for one page and viewport.
class CoordTransformer {
  CoordTransformer(PageBox page, [Viewport viewport = const Viewport()])
    : page = PageBox(
        index: page.index,
        crop: page.crop,
        rotation: normalizeRotation(page.rotation.degrees),
      ),
      _viewport = viewport;

  final PageBox page;

  Viewport _viewport;

  /// Canonical CropBox width in PDF points.
  double get width => page.width;

  /// Canonical CropBox height in PDF points.
  double get height => page.height;

  /// Display-space size after `/Rotate`.
  SizeD get displaySize {
    return page.rotation == Rotation.r90 || page.rotation == Rotation.r270
        ? (width: height, height: width)
        : (width: width, height: height);
  }

  Rotation get rotation => page.rotation;

  double get scale => _viewport.scale;

  Pt get pan => Pt(_viewport.panX, _viewport.panY);

  /// Replaces the viewport, clamping the scale to the legal range.
  void setViewport(Viewport viewport) {
    _viewport = Viewport(
      scale: clamp(viewport.scale, MIN_SCALE, MAX_SCALE),
      panX: viewport.panX,
      panY: viewport.panY,
    );
  }

  /// Canonical (C) → display (D), both y-up.
  Pt toDisplay(double u, double v) {
    final w = width;
    final h = height;
    switch (rotation) {
      case Rotation.r90:
        return Pt(v, w - u);
      case Rotation.r180:
        return Pt(w - u, h - v);
      case Rotation.r270:
        return Pt(h - v, u);
      case Rotation.r0:
        return Pt(u, v);
    }
  }

  /// Display (D) → canonical (C).
  Pt toCanonical(double dx, double dy) {
    final w = width;
    final h = height;
    switch (rotation) {
      case Rotation.r90:
        return Pt(w - dy, dx);
      case Rotation.r180:
        return Pt(w - dx, h - dy);
      case Rotation.r270:
        return Pt(dy, h - dx);
      case Rotation.r0:
        return Pt(dx, dy);
    }
  }

  /// Canvas-local CSS px → canonical PDF points (quantized).
  Pt screenToCanonical(double x, double y) {
    final dx = (x - _viewport.panX) / _viewport.scale;
    final dy = displaySize.height - (y - _viewport.panY) / _viewport.scale;
    final point = toCanonical(dx, dy);
    return Pt(quantize(point.x), quantize(point.y));
  }

  /// Canonical PDF points → canvas-local CSS px.
  Pt canonicalToScreen(double u, double v) {
    final display = toDisplay(u, v);
    return Pt(
      display.x * _viewport.scale + _viewport.panX,
      (displaySize.height - display.y) * _viewport.scale + _viewport.panY,
    );
  }

  /// Affine matrix mapping canonical points to CSS pixels.
  ///
  /// Derived from three sample points so every rotation is covered by one
  /// path, exactly like the TypeScript implementation.
  AffineMatrix canonicalMatrix() {
    final origin = canonicalToScreen(0, 0);
    final unitX = canonicalToScreen(1, 0);
    final unitY = canonicalToScreen(0, 1);
    return (
      a: unitX.x - origin.x,
      b: unitX.y - origin.y,
      c: unitY.x - origin.x,
      d: unitY.y - origin.y,
      e: origin.x,
      f: origin.y,
    );
  }

  /// Converts a screen-space rectangle to a canonical rectangle.
  RectD screenRectToCanonical(RectD rect) {
    final corners = <Pt>[
      screenToCanonical(rect.x, rect.y),
      screenToCanonical(rect.x + rect.width, rect.y),
      screenToCanonical(rect.x, rect.y + rect.height),
      screenToCanonical(rect.x + rect.width, rect.y + rect.height),
    ];
    var minX = corners.first.x;
    var minY = corners.first.y;
    var maxX = corners.first.x;
    var maxY = corners.first.y;
    for (final corner in corners) {
      minX = math.min(minX, corner.x);
      minY = math.min(minY, corner.y);
      maxX = math.max(maxX, corner.x);
      maxY = math.max(maxY, corner.y);
    }
    return RectD(x: minX, y: minY, width: maxX - minX, height: maxY - minY);
  }

  /// Converts a canonical rectangle to a screen-space rectangle.
  RectD canonicalRectToScreen(RectD rect) {
    final corners = <Pt>[
      canonicalToScreen(rect.x, rect.y),
      canonicalToScreen(rect.x + rect.width, rect.y),
      canonicalToScreen(rect.x, rect.y + rect.height),
      canonicalToScreen(rect.x + rect.width, rect.y + rect.height),
    ];
    var minX = corners.first.x;
    var minY = corners.first.y;
    var maxX = corners.first.x;
    var maxY = corners.first.y;
    for (final corner in corners) {
      minX = math.min(minX, corner.x);
      minY = math.min(minY, corner.y);
      maxX = math.max(maxX, corner.x);
      maxY = math.max(maxY, corner.y);
    }
    return RectD(x: minX, y: minY, width: maxX - minX, height: maxY - minY);
  }
}

/// Snaps a coordinate to the canonical quantum (1/1000 pt).
double quantize(num value) {
  if (!value.isFinite) return value.toDouble();
  return (value / COORD_QUANTUM + 0.5).floorToDouble() * COORD_QUANTUM;
}

/// Clamps [value] into `[min, max]`.
double clamp(num value, num min, num max) {
  return math.min(max.toDouble(), math.max(min.toDouble(), value.toDouble()));
}
