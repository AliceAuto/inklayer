/// Pressure curve and gain controls for the brush settings dialog.
library;

import 'package:material_ui/material_ui.dart';

import '../core/model/pressure_curve.dart';

/// Three curve presets plus a continuous gain slider.
///
/// Kept as a plain stateless widget (state lives in [BrushSettings]) so the
/// brush dialog can rebuild it inside its own `setState`, and tests can drive
/// the callbacks without constructing a whole viewer controller.
class PressureControls extends StatelessWidget {
  const PressureControls({
    super.key,
    required this.curve,
    required this.gain,
    required this.onCurveChanged,
    required this.onGainChanged,
    required this.onGainChangeEnd,
  });

  final PressureCurve curve;
  final double gain;
  final ValueChanged<PressureCurve> onCurveChanged;
  final ValueChanged<double> onGainChanged;
  final ValueChanged<double> onGainChangeEnd;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 24),
        Text(
          '压感曲线',
          style: Theme.of(context).textTheme.bodyMedium
              ?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        SegmentedButton<PressureCurve>(
          showSelectedIcon: false,
          segments: const <ButtonSegment<PressureCurve>>[
            ButtonSegment<PressureCurve>(
              value: PressureCurve.soft,
              label: Text('柔和'),
            ),
            ButtonSegment<PressureCurve>(
              value: PressureCurve.linear,
              label: Text('线性'),
            ),
            ButtonSegment<PressureCurve>(
              value: PressureCurve.firm,
              label: Text('硬朗'),
            ),
          ],
          selected: <PressureCurve>{curve},
          onSelectionChanged: (selection) {
            onCurveChanged(selection.first);
          },
        ),
        const SizedBox(height: 8),
        Text('压感力度 ${gain.toStringAsFixed(2)}×'),
        Slider(
          value: gain.clamp(pressureGainMin, pressureGainMax).toDouble(),
          min: pressureGainMin,
          max: pressureGainMax,
          divisions: 30,
          onChanged: onGainChanged,
          onChangeEnd: onGainChangeEnd,
        ),
        Text(
          '力度越大，轻压和重压的粗细差越明显；1.00× 为线性。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 4),
        Text(
          '柔和更容易出粗线；硬朗需要更大力气，适合精细书写。',
          style: Theme.of(context).textTheme.bodySmall
              ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}
