import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/core/model/pressure_curve.dart';
import 'package:inklayer_flutter/src/viewer/pressure_controls.dart';
import 'package:material_ui/material_ui.dart';

/// Drives the real brush-dialog controls with the same callbacks the viewer
/// wires: a tap must select a curve, a drag must move the gain, and the label
/// must follow the value.
void main() {
  testWidgets('curve preset and gain slider report user interaction', (
    tester,
  ) async {
    var curve = PressureCurve.linear;
    var gain = 1.35;
    final saved = <String>[];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              return SingleChildScrollView(
                child: PressureControls(
                  curve: curve,
                  gain: gain,
                  onCurveChanged: (value) {
                    setState(() => curve = value);
                    saved.add('curve:${value.id}');
                  },
                  onGainChanged: (value) {
                    setState(() => gain = value);
                  },
                  onGainChangeEnd: (value) {
                    saved.add('gain:${value.toStringAsFixed(2)}');
                  },
                ),
              );
            },
          ),
        ),
      ),
    );

    expect(find.text('压感曲线'), findsOneWidget);
    expect(find.text('压感力度 1.35×'), findsOneWidget);
    expect(find.text('柔和'), findsOneWidget);
    expect(find.text('线性'), findsOneWidget);
    expect(find.text('硬朗'), findsOneWidget);

    await tester.tap(find.text('硬朗'));
    await tester.pumpAndSettle();
    expect(curve, PressureCurve.firm);
    expect(saved, contains('curve:firm'));
    final segmented = tester.widget<SegmentedButton<PressureCurve>>(
      find.byType(SegmentedButton<PressureCurve>),
    );
    expect(segmented.selected, <PressureCurve>{PressureCurve.firm});

    final slider = find.byType(Slider);
    await tester.drag(slider, const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(gain, greaterThan(1.35));
    expect(find.text('压感力度 ${gain.toStringAsFixed(2)}×'), findsOneWidget);
    expect(
      saved.where((entry) => entry.startsWith('gain:')),
      isNotEmpty,
      reason: 'release must persist the gain, not just the drag',
    );

    // The slider must never leave the range the engine accepts.
    await tester.drag(slider, const Offset(2000, 0));
    await tester.pumpAndSettle();
    expect(gain, closeTo(pressureGainMax, 1e-9));
  });
}
