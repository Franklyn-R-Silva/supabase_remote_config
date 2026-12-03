import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_remote_config/supabase_remote_config.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  binding.platformDispatcher.localeTestValue = const Locale('pt', 'BR');

  final requests = <http.Request>[];
  late FutureOr<http.Response> Function() respond;
  final client = SupabaseClient(
    'https://project.supabase.co',
    'anon-key',
    httpClient: MockClient((request) async {
      requests.add(request);
      final response = await respond();
      // postgrest reads response.request, which a bare Response lacks.
      return http.Response(
        response.body,
        response.statusCode,
        headers: response.headers,
        request: request,
      );
    }),
  );
  tearDownAll(client.dispose);

  http.Response json(Object? body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );

  // A remote_config_fetch response.
  http.Response values(Map<String, Object?> values) => json({'values': values});

  Future<RemoteConfig> init({
    Map<String, Object?> defaults = const {},
    Duration interval = Duration.zero,
    Duration timeout = const Duration(seconds: 60),
  }) => RemoteConfig.initialize(
    client,
    appVersion: '1.2.3',
    defaults: defaults,
    minimumFetchInterval: interval,
    fetchTimeout: timeout,
  );

  setUp(() {
    requests.clear();
    respond = () => throw http.ClientException('offline');
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'calls remote_config_fetch with platform, app version and locale',
    () async {
      respond = () => values({});
      final config = await init();

      await config.fetch();
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await config.fetch();
      debugDefaultTargetPlatformOverride = null;

      expect(requests, hasLength(2));
      expect(requests.first.method, 'POST');
      expect(
        requests.first.url.toString(),
        'https://project.supabase.co/rest/v1/rpc/remote_config_fetch',
      );
      expect(jsonDecode(requests.first.body), {
        'p_context': {
          'platform': 'android',
          'app_version': '1.2.3',
          'locale': 'pt-BR',
        },
      });
      expect(
        (jsonDecode(requests.last.body) as Map)['p_context']['platform'],
        'ios',
      );
    },
  );

  group('getters', () {
    test('return the remote value when its type fits', () async {
      respond = () => values({
        'b': true,
        'i': 7,
        'd': 2.5,
        's': 'remote',
        'j': {'a': 1},
      });
      final config = await init(
        defaults: {'b': false, 'i': 1, 'd': 1.0, 's': 'default', 'j': []},
      );
      await config.fetchAndActivate();

      expect(config.getBool('b'), isTrue);
      expect(config.getInt('i'), 7);
      expect(config.getDouble('d'), 2.5);
      expect(config.getString('s'), 'remote');
      expect(config.getJson('j'), {'a': 1});
      expect(config.getSource('s'), RemoteConfigSource.remote);
    });

    test('fall back to the default when the remote type is wrong', () async {
      respond = () =>
          values({'b': 'yes', 'i': 2.5, 'd': '2.5', 's': 3, 'j': 'x'});
      final config = await init(
        defaults: {
          'b': true,
          'i': 4,
          'd': 1.5,
          's': 'default',
          'j': [1],
        },
      );
      await config.fetchAndActivate();

      expect(config.getBool('b'), isTrue);
      expect(config.getInt('i'), 4);
      expect(config.getDouble('d'), 1.5);
      expect(config.getString('s'), 'default');
      expect(config.getJson('j'), [1]);
    });

    test(
      'fall back to the zero value without a default of that type',
      () async {
        final config = await init(defaults: {'s': 1, 'b': 'true'});

        expect(config.getBool('b'), isFalse);
        expect(config.getInt('missing'), 0);
        expect(config.getDouble('missing'), 0.0);
        expect(config.getString('s'), '');
        expect(config.getJson('missing'), isNull);
        expect(config.getSource('s'), RemoteConfigSource.defaults);
        expect(config.getSource('missing'), RemoteConfigSource.none);
      },
    );

    test('convert between whole numbers and doubles', () async {
      respond = () => values({'whole': 10.0, 'int': 3});
      final config = await init();
      await config.fetchAndActivate();

      expect(config.getInt('whole'), 10);
      expect(config.getDouble('int'), 3.0);
    });
  });

  test('reads the parameters from values and ignores other keys', () async {
    respond = () => json({
      'values': {'s': 'remote'},
      'next_change_at': '2030-01-01T00:00:00Z',
    });
    final config = await init();
    await config.fetchAndActivate();

    expect(config.getString('s'), 'remote');
    expect(config.getString('next_change_at'), '');
    expect(config.getSource('next_change_at'), RemoteConfigSource.none);
  });

  test('fetch does not change the active values until activate', () async {
    respond = () => values({'s': 'remote'});
    final config = await init(defaults: {'s': 'default'});

    await config.fetch();
    expect(config.getString('s'), 'default');
    expect(config.getSource('s'), RemoteConfigSource.defaults);

    expect(await config.activate(), isTrue);
    expect(config.getString('s'), 'remote');
    expect(await config.activate(), isFalse, reason: 'nothing new fetched');

    expect(await config.fetchAndActivate(), isFalse, reason: 'same values');
  });

  test('fetch skips the network inside the minimum interval', () async {
    final config = await init(interval: const Duration(hours: 1));

    respond = () => throw http.ClientException('offline');
    await expectLater(config.fetch(), throwsA(isA<http.ClientException>()));
    respond = () => values({});
    await config.fetch();
    await config.fetch();

    expect(requests, hasLength(2), reason: 'a failed fetch does not count');
  });

  test('overlapping fetches share one request', () async {
    final reply = Completer<http.Response>();
    respond = () => reply.future;
    final config = await init();

    final first = config.fetch();
    final second = config.fetch();
    reply.complete(values({'s': 'remote'}));
    await Future.wait([first, second]);

    expect(requests, hasLength(1));
  });

  test('a fetch slower than fetchTimeout throws and keeps nothing', () async {
    final reply = Completer<http.Response>();
    respond = () => reply.future;
    final config = await init(
      defaults: {'s': 'default'},
      timeout: const Duration(milliseconds: 10),
    );

    await expectLater(
      config.fetchAndActivate(),
      throwsA(isA<TimeoutException>()),
    );
    reply.complete(values({'s': 'late'}));
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(await config.activate(), isFalse);
    expect(config.getString('s'), 'default');
  });

  test('a new instance starts with the cached active values', () async {
    respond = () => values({'s': 'remote'});
    final first = await init();
    await first.fetchAndActivate();
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('supabase_remote_config.active')!;

    SharedPreferences.setMockInitialValues({
      'supabase_remote_config.active': saved,
    });
    respond = () => throw http.ClientException('offline');
    final second = await init(defaults: {'s': 'default'});

    expect(second.getString('s'), 'remote');
    expect(second.getSource('s'), RemoteConfigSource.remote);
  });

  test('a corrupt cache starts from the defaults', () async {
    SharedPreferences.setMockInitialValues({
      'supabase_remote_config.active': '{not json',
    });
    final config = await init(defaults: {'s': 'default'});

    expect(config.getString('s'), 'default');
  });

  for (final (name, response) in <(String, http.Response Function())>[
    ('network error', () => throw http.ClientException('offline')),
    (
      'PostgREST error',
      () => json({'code': 'PGRST202', 'message': 'not found'}, 404),
    ),
    ('response that is not an object', () => json([1, 2])),
    ('response without a values object', () => json({'s': 'flat'})),
  ]) {
    test('a failed fetch ($name) keeps the active values and throws', () async {
      respond = () => values({'s': 'remote'});
      final config = await init(defaults: {'s': 'default'});
      await config.fetchAndActivate();

      respond = response;
      await expectLater(config.fetchAndActivate(), throwsA(anything));
      expect(config.getString('s'), 'remote');

      respond = () => values({'s': 'again'});
      await config.fetchAndActivate();
      expect(
        config.getString('s'),
        'again',
        reason: 'the instance still works',
      );
    });
  }
}
