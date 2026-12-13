import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inklayer_flutter/src/api/api_client.dart';
import 'package:inklayer_flutter/src/platform/config_store.dart';
import 'package:inklayer_flutter/src/rust/frb_generated.dart';
import 'package:inklayer_flutter/src/viewer/canvas_view.dart';
import 'package:inklayer_flutter/src/viewer/viewer_page.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

const String _server = 'http://127.0.0.1:7801';
const String _token = 'dev';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('drawing frame timings', (tester) async {
    await RustLib.init();
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = ApiClient(baseUrl: _server, token: _token);
    final docs = await api.listDocs();
    final doc = docs.first;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ViewerPage(
            api: api,
            config: const Config(serverUrl: _server, token: _token),
            docId: doc.docId,
          ),
        ),
      ),
    );

    for (var attempt = 0; attempt < 100; attempt += 1) {
      await tester.pump(const Duration(milliseconds: 100));
      if (find.byType(InkCanvasView).evaluate().isNotEmpty) break;
    }
    expect(find.byType(InkCanvasView), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 800));

    final timings = <FrameTiming>[];
    SchedulerBinding.instance.addTimingsCallback(timings.addAll);
    final gesture = await tester.startGesture(const Offset(500, 400));
    for (var stroke = 0; stroke < 12; stroke += 1) {
      await gesture.moveBy(const Offset(4, 2));
      for (var step = 0; step < 18; step += 1) {
        await gesture.moveBy(Offset(6, step.isEven ? 4 : -3));
        await tester.pump(const Duration(milliseconds: 8));
      }
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 40));
      await gesture.down(Offset(500 + stroke * 2.0, 400));
    }
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 800));
    SchedulerBinding.instance.removeTimingsCallback(timings.addAll);

    final build = timings.map((t) => t.buildDuration.inMicroseconds).toList()
      ..sort();
    final raster = timings.map((t) => t.rasterDuration.inMicroseconds).toList()
      ..sort();
    int pct(List<int> values, double p) {
      if (values.isEmpty) return 0;
      return values[(values.length * p).floor().clamp(0, values.length - 1)];
    }

    debugPrint(
      'PERF frames=${timings.length} '
      'build_p50=${pct(build, 0.5)}us build_p95=${pct(build, 0.95)}us '
      'raster_p50=${pct(raster, 0.5)}us raster_p95=${pct(raster, 0.95)}us '
      'raster_max=${raster.isEmpty ? 0 : raster.last}us',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
