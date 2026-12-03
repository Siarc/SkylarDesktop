import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'app.dart';
import 'src/rust/frb_generated.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Loads the native skylar_bridge library (Rust core + xmpp-rs, stubbed).
  await RustLib.init();
  runApp(const ProviderScope(child: SkylarApp()));
}
