import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_remote_config/supabase_remote_config.dart';

// Its own file, without TestWidgetsFlutterBinding: on web and desktop an app
// can reach initialize without ever creating a binding.
void main() {
  test('initialize sets up the binding that fetch needs', () async {
    SharedPreferences.setMockInitialValues({});
    final client = SupabaseClient(
      'https://project.supabase.co',
      'anon-key',
      httpClient: MockClient(
        (request) async => http.Response(
          '{"values": {}}',
          200,
          headers: {'content-type': 'application/json'},
          request: request,
        ),
      ),
    );
    addTearDown(client.dispose);

    final config = await RemoteConfig.initialize(client, appVersion: '1.0.0');

    await config.fetch();
  });
}
