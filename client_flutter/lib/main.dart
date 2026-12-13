import 'package:material_ui/material_ui.dart';

import 'src/app/app_shell.dart';
import 'src/rust/frb_generated.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  String? initialDeepLink;
  for (final argument in args) {
    if (argument.startsWith('vesselpdf://') ||
        argument.startsWith('inklayer://')) {
      initialDeepLink = argument;
      break;
    }
  }
  runApp(AppShell(initialDeepLink: initialDeepLink));
}
