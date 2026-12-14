import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/geometry/coord_transformer.dart';
import 'package:inklayer_flutter/src/core/model/laser.dart';

void main() {
  test('laser trail holds full opacity, fades, then expires', () {
    final trail = LaserTrail(
      points: const <Pt>[Pt(1, 2)],
      createdAt: 1000,
      color: 0xff3b30ff,
      width: 2.5,
    );
    expect(trail.alphaAt(1000), 1);
    expect(trail.alphaAt(1260), 1);
    final fading = trail.alphaAt(1500);
    expect(fading, greaterThan(0));
    expect(fading, lessThan(1));
    expect(trail.alphaAt(1850), 0);
    expect(trail.expiredAt(1849), isFalse);
    expect(trail.expiredAt(1850), isTrue);
  });
}
