import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/platform/prediction_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('prediction gain persists and clamps', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await PredictionSettings.loadGain(), PredictionSettings.defaultGain);

    await PredictionSettings.saveGain(1.6);
    expect(await PredictionSettings.loadGain(), 1.6);

    await PredictionSettings.saveGain(9);
    expect(await PredictionSettings.loadGain(), 2.0);

    await PredictionSettings.saveGain(0);
    expect(await PredictionSettings.loadGain(), 0.5);
  });

  test('finger drawing is off by default and persists', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await PredictionSettings.loadFingerDraw(), isFalse);

    await PredictionSettings.saveFingerDraw(true);
    expect(await PredictionSettings.loadFingerDraw(), isTrue);

    await PredictionSettings.saveFingerDraw(false);
    expect(await PredictionSettings.loadFingerDraw(), isFalse);
  });
}
