import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/core/model/ink.dart';
import 'package:inklayer_flutter/src/render/ink_page.dart';
import 'package:inklayer_flutter/src/render/page_painter.dart';
import 'package:inklayer_flutter/src/render/tile_source.dart';

class _NoTiles extends TileSource {
  _NoTiles()
    : super(baseUrl: 'http://127.0.0.1:1', docId: 'doc', token: 'token');

  @override
  List<TileDraw> visibleTiles({
    required CoordTransformer transformer,
    required TilePageInfo page,
    required double viewportWidth,
    required double viewportHeight,
    required double devicePixelRatio,
  }) {
    return const <TileDraw>[];
  }
}

const int _size = 400;
const double _width = 12;

InkPoint _p(double x, double y, double pressure) =>
    InkPoint(x: x, y: y, pressure: pressure, t: 0);

List<InkPoint> _horizontal({
  required double y,
  required double pressure,
  double from = 40,
  double to = 160,
}) {
  final points = <InkPoint>[];
  for (var x = from; x <= to; x += 10) {
    points.add(_p(x, y, pressure));
  }
  return points;
}

Future<Uint8List> _render(InkPageModel ink) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final page = PageBox(
    index: 1,
    crop: const <double>[0, 0, 200, 200],
    rotation: Rotation.r0,
  );
  final transformer = CoordTransformer(
    page,
    const Viewport(scale: 1, panX: 50, panY: 50),
  );
  PagePainter(
    transformer: transformer,
    tilePage: TilePageInfo(
      index: 1,
      pageBox: page,
      epoch: 0,
      contentTag: 'pressure-test',
    ),
    tileSource: _NoTiles(),
    ink: ink,
    devicePixelRatio: 1,
    repaint: ink,
  ).paint(canvas, ui.Size(_size.toDouble(), _size.toDouble()));
  final image = await recorder.endRecording().toImage(_size, _size);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  return data!.buffer.asUint8List();
}

/// Ink thickness in pixels along a vertical screen column.
///
/// The page is opaque white, so "ink" is a dark pixel. Counting a column
/// rather than sampling one pixel makes the measurement insensitive to
/// antialiasing and to the exact vertical phase of the raster.
int _thickness(Uint8List pixels, {required int column, required int centerY}) {
  var count = 0;
  for (var y = centerY - 20; y <= centerY + 20; y += 1) {
    if (y < 0 || y >= _size) continue;
    final red = pixels[((y * _size) + column) * 4];
    if (red < 200) count += 1;
  }
  return count;
}

Stroke _stroke(List<InkPoint> points, {String id = 'committed'}) {
  return Stroke(
    id: id,
    page: 1,
    tool: Tool.pen,
    color: 0x000000ff,
    width: _width,
    points: points,
    bbox: bboxOf(points, _width),
    created: 0,
    author: 'test',
  );
}

void main() {
  test(
    'pressure is visible: committed ink gets thicker as pressure rises',
    () async {
      final ink = InkPageModel();
      addTearDown(ink.dispose);
      ink.replaceSnapshot(<Stroke>[
        _stroke(_horizontal(y: 40, pressure: 0.15), id: 'low'),
        _stroke(_horizontal(y: 100, pressure: 0.5), id: 'mid'),
        _stroke(_horizontal(y: 160, pressure: 0.9), id: 'high'),
      ], const <TextAnnotation>[]);

      final pixels = await _render(ink);
      // Canonical (100, y) maps to screen (150, 250 - y): canonical y is up.
      final low = _thickness(pixels, column: 150, centerY: 210);
      final mid = _thickness(pixels, column: 150, centerY: 150);
      final high = _thickness(pixels, column: 150, centerY: 90);

      expect(
        low,
        greaterThan(1),
        reason: 'light pressure must still be visible',
      );
      expect(mid, greaterThan(low), reason: 'mid pressure must be thicker');
      expect(high, greaterThan(mid), reason: 'heavy pressure must be thickest');

      // Width follows width * (0.2 + 0.8 * p): 3.84 / 7.2 / 11.04 px. Allow
      // antialiasing to add a pixel at each edge.
      expect(low, inInclusiveRange(2, 6));
      expect(mid, inInclusiveRange(5, 9));
      expect(high, inInclusiveRange(8, 14));
      expect(high / low, inInclusiveRange(2.2, 3.6));
    },
  );

  test('live wet ink and the committed stroke have the same width', () async {
    // The pointer path appends shaped samples to ActiveInk; committing wraps
    // the same points in a Stroke. A visible width jump at pen-up means the
    // two renderers disagree.
    final points = <InkPoint>[
      _p(40, 100, 0.2),
      _p(70, 100, 0.2),
      _p(90, 100, 0.5),
      _p(110, 100, 0.5),
      _p(140, 100, 0.8),
      _p(170, 100, 0.8),
    ];

    final ink = InkPageModel();
    addTearDown(ink.dispose);
    final active = ActiveInk(
      id: 'live',
      tool: Tool.pen,
      color: 0x000000ff,
      width: _width,
      startedAt: 0,
    );
    for (final point in points) {
      active.addPoint(point);
    }
    ink.setActive(active);
    final livePixels = await _render(ink);
    final live = _thickness(livePixels, column: 150, centerY: 150);

    ink.setActive(null);
    ink.replaceSnapshot(<Stroke>[_stroke(points)], const <TextAnnotation>[]);
    final committedPixels = await _render(ink);
    final committed = _thickness(committedPixels, column: 150, centerY: 150);

    expect(live, greaterThan(1));
    expect(
      (live - committed).abs(),
      lessThanOrEqualTo(2),
      reason: 'live $live px vs committed $committed px',
    );
  });

  test('one stroke keeps its pressure taper after commit', () async {
    final points = <InkPoint>[
      for (var x = 40.0; x <= 160; x += 10) _p(x, 100, (x - 40) / 120),
    ];
    final ink = InkPageModel();
    addTearDown(ink.dispose);
    final active = ActiveInk(
      id: 'taper',
      tool: Tool.pen,
      color: 0x000000ff,
      width: _width,
      startedAt: 0,
    );
    for (final point in points) {
      active.addPoint(point);
    }
    ink.setActive(active);
    final livePixels = await _render(ink);

    ink.setActive(null);
    ink.replaceSnapshot(<Stroke>[_stroke(points)], const <TextAnnotation>[]);
    final committedPixels = await _render(ink);

    for (final pixels in <Uint8List>[livePixels, committedPixels]) {
      final start = _thickness(pixels, column: 100, centerY: 150); // x = 50
      final end = _thickness(pixels, column: 200, centerY: 150); // x = 150
      expect(end, greaterThan(start + 2));
    }
  });
}
