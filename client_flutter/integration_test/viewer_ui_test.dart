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

  testWidgets('viewer chrome selects tools and fits the page', (tester) async {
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

    IconButton buttonFor(String tooltip) {
      return tester.widget<IconButton>(
        find.descendant(
          of: find.byTooltip(tooltip),
          matching: find.byType(IconButton),
        ),
      );
    }

    expect(
      buttonFor('钢笔 (P)').style?.backgroundColor?.resolve(<WidgetState>{}),
      isNotNull,
    );

    await tester.tap(find.byTooltip('橡皮 (E)'));
    await tester.pump();
    expect(
      buttonFor('橡皮 (E)').style?.backgroundColor?.resolve(<WidgetState>{}),
      isNotNull,
    );
    expect(
      buttonFor('钢笔 (P)').style?.backgroundColor?.resolve(<WidgetState>{}),
      isNull,
    );

    await tester.tap(find.text('适应'));
    await tester.pump();
    expect(find.text('适应'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
