/// Preset vector shapes used by the asset palette.
///
/// Assets are emitted as ordinary pen strokes in canonical PDF space, so
/// placing one needs no new CRDT or PDF object type: sync, baking, undo,
/// lasso selection and the eraser all keep working unchanged.
library;

import 'dart:math' as math;

import '../model/ink.dart';

enum ShapeAssetKind {
  line,
  arrow,
  rectangle,
  ellipse,
  circle,
  triangle,
  diamond,
  pentagon,
  hexagon,
  star,
}

extension ShapeAssetKindX on ShapeAssetKind {
  String get label => switch (this) {
    ShapeAssetKind.line => '直线',
    ShapeAssetKind.arrow => '箭头',
    ShapeAssetKind.rectangle => '矩形',
    ShapeAssetKind.ellipse => '椭圆',
    ShapeAssetKind.circle => '圆形',
    ShapeAssetKind.triangle => '三角形',
    ShapeAssetKind.diamond => '菱形',
    ShapeAssetKind.pentagon => '五边形',
    ShapeAssetKind.hexagon => '六边形',
    ShapeAssetKind.star => '星形',
  };

  bool get closed => switch (this) {
    ShapeAssetKind.line || ShapeAssetKind.arrow => false,
    _ => true,
  };
}

/// Builds a shape centred at ([centerX], [centerY]) with the requested extent.
///
/// [width] and [height] are canonical PDF points and describe the box the
/// asset is fitted into. Closed assets end on their first point so the baked
/// outline closes exactly.
List<InkPoint> shapeAssetPoints(
  ShapeAssetKind kind, {
  required double centerX,
  required double centerY,
  required double width,
  double? height,
  double pressure = 0.75,
  int durationMs = 240,
}) {
  final w = width.abs();
  final h = (height ?? width).abs();
  if (w < 0.5 || h < 0.5) return const <InkPoint>[];

  final points = <_P>[];

  void add(double x, double y) => points.add(_P(x, y));

  void edge(_P a, _P b, int steps) {
    for (var index = 0; index < steps; index += 1) {
      final t = index / steps;
      add(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t);
    }
  }

  void polygon(List<_P> vertices, {int stepsPerEdge = 10}) {
    for (var index = 0; index < vertices.length; index += 1) {
      edge(
        vertices[index],
        vertices[(index + 1) % vertices.length],
        stepsPerEdge,
      );
    }
    final first = vertices.first;
    add(first.x, first.y);
  }

  void centeredPolygon(List<_P> vertices, {int stepsPerEdge = 8}) {
    var minX = vertices.first.x;
    var maxX = vertices.first.x;
    var minY = vertices.first.y;
    var maxY = vertices.first.y;
    for (final vertex in vertices) {
      minX = math.min(minX, vertex.x);
      maxX = math.max(maxX, vertex.x);
      minY = math.min(minY, vertex.y);
      maxY = math.max(maxY, vertex.y);
    }
    final cx = (minX + maxX) / 2;
    final cy = (minY + maxY) / 2;
    polygon(<_P>[
      for (final vertex in vertices) _P(vertex.x - cx, vertex.y - cy),
    ], stepsPerEdge: stepsPerEdge);
  }

  void regularPolygon(int count, double radius, {int stepsPerEdge = 8}) {
    centeredPolygon(<_P>[
      for (var index = 0; index < count; index += 1)
        _P(
          radius * math.cos(math.pi / 2 + math.pi * 2 * index / count),
          radius * math.sin(math.pi / 2 + math.pi * 2 * index / count),
        ),
    ], stepsPerEdge: stepsPerEdge);
  }

  switch (kind) {
    case ShapeAssetKind.line:
      for (var index = 0; index <= 8; index += 1) {
        add(-w / 2 + w * index / 8, 0);
      }
    case ShapeAssetKind.arrow:
      final head = math.min(w, h) * 0.24;
      final shaftEnd = w / 2 - head;
      for (var index = 0; index <= 8; index += 1) {
        add(-w / 2 + (shaftEnd + w / 2) * index / 8, 0);
      }
      add(w / 2, 0);
      add(w / 2 - head, head);
      add(w / 2, 0);
      add(w / 2 - head, -head);
    case ShapeAssetKind.rectangle:
      polygon(<_P>[
        _P(-w / 2, -h / 2),
        _P(w / 2, -h / 2),
        _P(w / 2, h / 2),
        _P(-w / 2, h / 2),
      ], stepsPerEdge: 12);
    case ShapeAssetKind.ellipse:
      final rx = w / 2;
      final ry = h / 2;
      for (var index = 0; index <= 96; index += 1) {
        final angle = math.pi * 2 * index / 96;
        add(rx * math.cos(angle), ry * math.sin(angle));
      }
    case ShapeAssetKind.circle:
      final radius = math.min(w, h) / 2;
      for (var index = 0; index <= 96; index += 1) {
        final angle = math.pi * 2 * index / 96;
        add(radius * math.cos(angle), radius * math.sin(angle));
      }
    case ShapeAssetKind.triangle:
      polygon(<_P>[
        _P(0, h / 2),
        _P(-w / 2, -h / 2),
        _P(w / 2, -h / 2),
      ], stepsPerEdge: 14);
    case ShapeAssetKind.diamond:
      polygon(<_P>[
        _P(0, h / 2),
        _P(w / 2, 0),
        _P(0, -h / 2),
        _P(-w / 2, 0),
      ], stepsPerEdge: 12);
    case ShapeAssetKind.pentagon:
      regularPolygon(5, math.min(w, h) / 2);
    case ShapeAssetKind.hexagon:
      regularPolygon(6, math.min(w, h) / 2);
    case ShapeAssetKind.star:
      final radius = math.min(w, h) / 2;
      final vertices = <_P>[
        for (var index = 0; index < 10; index += 1)
          _P(
            (index.isEven ? radius : radius * 0.42) *
                math.cos(math.pi / 2 + math.pi * index / 5),
            (index.isEven ? radius : radius * 0.42) *
                math.sin(math.pi / 2 + math.pi * index / 5),
          ),
      ];
      centeredPolygon(vertices, stepsPerEdge: 6);
  }

  final lengths = <double>[0];
  for (var index = 1; index < points.length; index += 1) {
    final dx = points[index].x - points[index - 1].x;
    final dy = points[index].y - points[index - 1].y;
    lengths.add(lengths.last + math.sqrt(dx * dx + dy * dy));
  }
  final total = lengths.last;
  final safeDuration = durationMs < 0 ? 0 : durationMs;
  final safePressure = pressure.clamp(0.05, 1.0).toDouble();
  return <InkPoint>[
    for (var index = 0; index < points.length; index += 1)
      InkPoint(
        x: centerX + points[index].x,
        y: centerY + points[index].y,
        pressure: safePressure,
        t: (total < 1e-6 ? 0 : (lengths[index] / total * safeDuration).round())
            .clamp(0, 65535),
      ),
  ];
}

class _P {
  const _P(this.x, this.y);
  final double x;
  final double y;
}
