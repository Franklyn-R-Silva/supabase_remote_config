// Widgets only: Flutter 3.50 deprecates package:flutter/material.dart for
// package:material_ui, and the example must build from Flutter 3.35 on.
import 'package:flutter/widgets.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_remote_config/supabase_remote_config.dart';

// Your project's values, passed with --dart-define (see README.md).
const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');

Future<void> main() async {
  // RemoteConfig reads the disk cache and the device locale.
  WidgetsFlutterBinding.ensureInitialized();

  final config = await RemoteConfig.initialize(
    SupabaseClient(supabaseUrl, supabaseAnonKey),
    appVersion: '1.0.0', // from package_info_plus or your build config
    defaults: {'welcome_text': 'Hello from the in-code default'},
  );

  try {
    await config.fetchAndActivate();
  } catch (error) {
    // Offline, no --dart-define values, or no remote_config_fetch in the
    // database: the app keeps the values activated last time, or the default.
    debugPrint('Remote config fetch failed: $error');
  }

  runApp(ExampleApp(config: config));
}

class ExampleApp extends StatelessWidget {
  const ExampleApp({super.key, required this.config});

  final RemoteConfig config;

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: Text(
          '${config.getString('welcome_text')}\n'
          '(source: ${config.getSource('welcome_text').name})',
          textAlign: TextAlign.center,
        ),
      ),
    );
  }
}
