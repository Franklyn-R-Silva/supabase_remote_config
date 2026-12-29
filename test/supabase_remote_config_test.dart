import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_remote_config/supabase_remote_config.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  binding.platformDispatcher.localeTestValue = const Locale('pt', 'BR');

  final requests = <http.Request>[];
  late FutureOr<http.Response> Function() respond;
  final httpClient = MockClient((request) async {
    requests.add(request);
    final response = await respond();
    // postgrest reads response.request, which a bare Response lacks.
    return http.Response(
      response.body,
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  });
  SupabaseClient newClient([String url = 'https://project.supabase.co']) =>
      SupabaseClient(url, 'anon-key', httpClient: httpClient);
  final client = newClient();
  tearDownAll(client.dispose);

  // Signs [id] in without the network: a token with no expiry is never
  // refreshed.
  Future<void> signIn(SupabaseClient client, String id) =>
      client.auth.recoverSession(
        jsonEncode({
          'access_token': 'token-$id',
          'token_type': 'bearer',
          'user': {'id': id, 'aud': 'authenticated'},
        }),
      );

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
    SupabaseClient? on,
  }) => RemoteConfig.initialize(
    on ?? client,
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
          'install_id': isA<String>(),
        },
      });
      expect(
        (jsonDecode(requests.last.body) as Map)['p_context']['platform'],
        'ios',
      );
    },
  );

  String installId(http.Request request) =>
      (jsonDecode(request.body) as Map)['p_context']['install_id'] as String;

  test('sends an install id of 128 random bits in the context', () async {
    respond = () => values({});
    final config = await init();
    await config.fetch();
    await config.fetch();

    expect(installId(requests.first), matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(installId(requests.last), installId(requests.first));
  });

  test('the install id survives a restart', () async {
    respond = () => values({});
    await (await init()).fetch();
    final prefs = await SharedPreferences.getInstance();
    SharedPreferences.setMockInitialValues({
      'supabase_remote_config.install_id': prefs.getString(
        'supabase_remote_config.install_id',
      )!,
    });
    await (await init()).fetch();

    expect(installId(requests.last), installId(requests.first));
    SharedPreferences.setMockInitialValues({});
    await (await init()).fetch();
    expect(installId(requests.last), isNot(installId(requests.first)));
  });

  test('an unreadable store still sends one install id per run', () async {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _FailingStore(reads: true);
    respond = () => values({});
    final config = await init();
    await config.fetch();
    await config.fetch();

    expect(installId(requests.first), matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(installId(requests.last), installId(requests.first));
  });

  test(
    'a second initialize keeps the install id of an unreadable store',
    () async {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = _FailingStore(reads: true);
      respond = () => values({});
      await (await init()).fetch();
      await (await init()).fetch();

      expect(installId(requests.last), installId(requests.first));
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

    test('hand out values the caller cannot change', () async {
      final defaults = {
        's': 'default',
        'list': [1],
      };
      respond = () => values({
        'j': {'a': 1},
      });
      final config = await init(defaults: defaults);
      await config.fetchAndActivate();

      expect(
        () => (config.getJson('j')! as Map)['a'] = 2,
        throwsUnsupportedError,
      );
      expect(
        () => (config.getJson('list')! as List).add(2),
        throwsUnsupportedError,
      );
      defaults['s'] = 'changed later';
      expect(config.getString('s'), 'default');

      final restarted = await init();
      expect(
        () => (restarted.getJson('j')! as Map)['a'] = 2,
        throwsUnsupportedError,
        reason: 'values read from the cache too',
      );
    });

    test('getInt falls back past 2^53, where web and native differ', () async {
      respond = () => http.Response(
        '{"values": {"big": 100000000000000000000, "neg": -9007199254740993}}',
        200,
        headers: {'content-type': 'application/json'},
      );
      final config = await init(defaults: {'big': 1, 'neg': 2});
      await config.fetchAndActivate();

      expect(config.getInt('big'), 1);
      expect(config.getInt('neg'), 2);
    });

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

  test('a cache saved for another project or user is ignored', () async {
    for (final (project, user) in [
      ('https://other.supabase.co/rest/v1', null),
      ('https://project.supabase.co/rest/v1', 'someone'),
    ]) {
      SharedPreferences.setMockInitialValues({
        'supabase_remote_config.active': jsonEncode({
          'project': project,
          'user': user,
          'values': {'s': 'cached'},
        }),
      });
      final config = await init(defaults: {'s': 'default'});

      expect(config.getString('s'), 'default', reason: '$project $user');
    }
  });

  test('a sign-in skips the interval and is cached for that user', () async {
    final authed = newClient();
    addTearDown(authed.dispose);
    final config = await init(on: authed, interval: const Duration(hours: 1));
    respond = () => values({'beta': false});
    await config.fetchAndActivate();

    await signIn(authed, 'user-b');
    respond = () => values({'beta': true});
    expect(await config.fetchAndActivate(), isTrue);
    expect(requests, hasLength(2));

    final restarted = await init(on: authed);
    expect(restarted.getBool('beta'), isTrue);
    final other = newClient();
    addTearDown(other.dispose);
    expect(
      (await init(on: other)).getBool('beta'),
      isFalse,
      reason: 'signed out, so not user-b\'s cache',
    );
  });

  test('values dropped at a sign-out are fetched again for that user, inside '
      'the interval', () async {
    final authed = newClient();
    addTearDown(authed.dispose);
    await signIn(authed, 'user-a');
    final config = await init(on: authed, interval: const Duration(hours: 1));
    respond = () => values({'beta': true});
    await config.fetch();

    await authed.auth.signOut(scope: SignOutScope.local);
    expect(await config.activate(), isFalse, reason: 'user-a\'s values');
    await signIn(authed, 'user-a');
    expect(await config.fetchAndActivate(), isTrue);
    expect(config.getBool('beta'), isTrue);
  });

  test('a fetch that ends after a sign-in fetches for the new user', () async {
    final authed = newClient();
    addTearDown(authed.dispose);
    final config = await init(on: authed);
    final first = Completer<http.Response>();
    respond = () => first.future;

    final fetching = config.fetchAndActivate();
    await signIn(authed, 'user-b');
    respond = () => values({'beta': true});
    first.complete(values({'beta': false}));

    expect(await fetching, isTrue);
    expect(config.getBool('beta'), isTrue);
    expect(requests, hasLength(2));
  });

  test('an unreadable store starts from the defaults', () async {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _FailingStore(reads: true);

    final config = await init(defaults: {'s': 'default'});
    respond = () => values({'s': 'remote'});

    expect(config.getString('s'), 'default');
    expect(await config.fetchAndActivate(), isTrue);
    expect(config.getString('s'), 'remote');
  });

  test('a failed cache write still activates and reports it', () async {
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _FailingStore(reads: false);
    final config = await init(defaults: {'s': 'default'});
    respond = () => values({'s': 'remote'});

    expect(await config.fetchAndActivate(), isTrue);
    expect(config.getString('s'), 'remote');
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
    (
      'next_change_at without a values object',
      () => json({'next_change_at': '2999-01-01T00:00:00Z'}),
    ),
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

  group('experiments', () {
    // Answers the fetch with [values] and [experiments]; the log with an
    // error when [logFails].
    void serve(
      Map<String, Object?> values,
      List<String> experiments, {
      bool logFails = false,
    }) {
      respond = () => requests.last.url.path.endsWith('log_exposures')
          ? (logFails ? throw http.ClientException('offline') : json(null))
          : json({'values': values, 'experiments': experiments});
    }

    // The bodies of the log calls so far.
    List<Object?> exposures() => [
      for (final request in requests)
        if (request.url.path.endsWith('remote_config_log_exposures'))
          jsonDecode(request.body),
    ];

    test(
      'reading an experiment logs its value once, with the install id',
      () async {
        serve({'ab': 'treatment', 'plain': 1}, ['ab']);
        final config = await init(defaults: {'ab': 'control'});
        await config.fetchAndActivate();
        await pumpEventQueue();
        expect(exposures(), isEmpty, reason: 'not read yet');

        expect(config.getString('ab'), 'treatment');
        expect(config.getString('ab'), 'treatment');
        await pumpEventQueue();

        expect(exposures(), [
          {
            'p_exposures': {'ab': 'treatment'},
            'p_install_id': installId(requests.first),
          },
        ]);
        expect(
          requests.last.url.toString(),
          'https://project.supabase.co/rest/v1/rpc/remote_config_log_exposures',
        );
      },
    );

    test('every getter reads, and many reads make one call', () async {
      serve(
        {
          'b': true,
          'i': 1,
          'd': 1.5,
          's': 'x',
          'j': {'a': 1},
        },
        ['b', 'i', 'd', 's', 'j'],
      );
      final config = await init();
      await config.fetchAndActivate();

      config
        ..getBool('b')
        ..getInt('i')
        ..getDouble('d')
        ..getString('s')
        ..getJson('j')
        ..getBool('b');
      await pumpEventQueue();
      config.getString('s');
      await pumpEventQueue();

      expect(exposures(), [
        {
          'p_exposures': {
            'b': true,
            'i': 1,
            'd': 1.5,
            's': 'x',
            'j': {'a': 1},
          },
          'p_install_id': installId(requests.first),
        },
      ]);
    });

    test('defaults and keys that are not experiments are not logged', () async {
      // `ab` is an experiment that this device got no value for.
      serve({'plain': 1}, ['ab']);
      final config = await init(defaults: {'ab': 'control'});
      config.getString('ab');
      await config.fetchAndActivate();

      expect(config.getString('ab'), 'control');
      expect(config.getInt('plain'), 1);
      expect(config.getInt('missing'), 0);
      expect(config.getSource('ab'), RemoteConfigSource.defaults);
      await pumpEventQueue();

      expect(exposures(), isEmpty);
    });

    test('a value that has not been activated is not logged', () async {
      serve({'ab': 'treatment'}, ['ab']);
      final config = await init(defaults: {'ab': 'control'});
      await config.fetch();
      config.getString('ab');
      await pumpEventQueue();

      expect(exposures(), isEmpty);
    });

    test(
      'a new active value is logged again, an unchanged one is not',
      () async {
        serve({'ab': 'one'}, ['ab']);
        final config = await init();
        await config.fetchAndActivate();
        config.getString('ab');
        await pumpEventQueue();

        serve({'ab': 'two'}, ['ab']);
        await config.fetch();
        config.getString('ab');
        await pumpEventQueue();
        expect(exposures(), hasLength(1), reason: 'fetched, not active yet');

        await config.activate();
        config.getString('ab');
        config.getString('ab');
        await pumpEventQueue();
        expect(exposures().map((e) => (e as Map)['p_exposures']).toList(), [
          {'ab': 'one'},
          {'ab': 'two'},
        ]);

        await config.fetchAndActivate();
        config.getString('ab');
        await pumpEventQueue();
        expect(exposures(), hasLength(2), reason: 'the same value again');
      },
    );

    test('a key that stops being an experiment is not logged', () async {
      serve({'ab': 'one'}, ['ab']);
      final config = await init();
      await config.fetchAndActivate();
      serve({'ab': 'two'}, []);
      await config.fetchAndActivate();
      config.getString('ab');
      await pumpEventQueue();

      expect(exposures(), isEmpty);
    });

    test('a user who signs in is logged, also for the same value', () async {
      final authed = newClient();
      addTearDown(authed.dispose);
      serve({'ab': 'treatment'}, ['ab']);
      final config = await init(on: authed);
      await config.fetchAndActivate();
      config.getString('ab');
      await pumpEventQueue();
      expect(exposures(), hasLength(1), reason: 'the signed-out user');

      await signIn(authed, 'user-b');
      await config.fetchAndActivate();
      config.getString('ab');
      await pumpEventQueue();
      expect(exposures(), hasLength(2), reason: 'b sees the same value');
      expect(requests.last.headers['Authorization'], 'Bearer token-user-b');

      await signIn(authed, 'user-c');
      await config.fetchAndActivate();
      config.getString('ab');
      await pumpEventQueue();
      expect(exposures(), hasLength(3), reason: 'so does c');
    });

    test('a value fetched for the previous user is not logged for the next, '
        'who has not been fetched for yet', () async {
      final authed = newClient();
      addTearDown(authed.dispose);
      serve({'ab': 'treatment'}, ['ab']);
      final config = await init(on: authed);
      await config.fetchAndActivate();
      await signIn(authed, 'user-b');

      config.getString('ab');
      await pumpEventQueue();
      expect(exposures(), isEmpty, reason: 'the signed-out user\'s value');

      await config.fetchAndActivate();
      config.getString('ab');
      await pumpEventQueue();
      expect(exposures(), hasLength(1), reason: 'b\'s value, once fetched');
    });

    test(
      'a call carries at most 50 experiments, all of them are sent',
      () async {
        final keys = [for (var i = 0; i < 120; i++) 'key$i'];
        serve({for (final key in keys) key: 'v'}, keys);
        final config = await init();
        await config.fetchAndActivate();
        keys.forEach(config.getString);
        await pumpEventQueue();

        final calls = [
          for (final call in exposures()) (call as Map)['p_exposures'] as Map,
        ];
        expect(
          calls.map((call) => call.length),
          everyElement(lessThanOrEqualTo(50)),
        );
        expect({for (final call in calls) ...call.keys}, keys.toSet());
      },
    );

    test('a failing log never reaches the getter', () async {
      serve({'ab': 'one'}, ['ab'], logFails: true);
      final config = await init();
      await config.fetchAndActivate();

      expect(config.getString('ab'), 'one');
      await pumpEventQueue();
      expect(exposures(), hasLength(1), reason: 'it was tried');
      expect(config.getString('ab'), 'one');

      // The next value is logged once the server answers again.
      serve({'ab': 'two'}, ['ab']);
      await config.fetchAndActivate();
      config.getString('ab');
      await pumpEventQueue();
      expect(exposures(), hasLength(2));
    });

    test(
      'a value whose log failed is logged when read after the next fetch',
      () async {
        serve({'ab': 'one'}, ['ab'], logFails: true);
        final config = await init();
        await config.fetchAndActivate();
        config.getString('ab');
        await pumpEventQueue();
        config.getString('ab');
        await pumpEventQueue();
        expect(exposures(), hasLength(1), reason: 'not on every read');

        serve({'ab': 'one'}, ['ab']);
        await config.fetchAndActivate();
        config.getString('ab');
        await pumpEventQueue();
        expect(exposures(), hasLength(2));

        await config.fetchAndActivate();
        config.getString('ab');
        await pumpEventQueue();
        expect(exposures(), hasLength(2), reason: 'logged, so not again');
      },
    );

    test('calls left when another user signs in are not sent', () async {
      final live = newClient();
      addTearDown(live.dispose);
      await signIn(live, 'ana');
      final keys = [for (var i = 0; i < 60; i++) 'key$i'];
      serve({for (final key in keys) key: 'v'}, keys);
      final config = await init(on: live);
      await config.fetchAndActivate();
      final reply = Completer<http.Response>();
      respond = () => reply.future;
      keys.forEach(config.getString);
      await pumpEventQueue();
      expect(exposures(), hasLength(1));

      await signIn(live, 'bia');
      respond = () => json(null);
      reply.complete(json(null));
      await pumpEventQueue();
      expect(exposures(), hasLength(1), reason: 'they are what ana saw');
    });

    test('a new instance logs from the cached experiments', () async {
      serve({'ab': 'one'}, ['ab']);
      await (await init()).fetchAndActivate();
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString('supabase_remote_config.active')!;
      expect((jsonDecode(saved) as Map)['experiments'], ['ab']);

      SharedPreferences.setMockInitialValues({
        'supabase_remote_config.active': saved,
      });
      requests.clear();
      respond = () => json(null);
      final config = await init();
      expect(config.getString('ab'), 'one');
      await pumpEventQueue();

      expect(exposures(), hasLength(1));
    });

    test('a cache from before experiments loads and logs nothing', () async {
      SharedPreferences.setMockInitialValues({
        'supabase_remote_config.active': jsonEncode({
          'project': 'https://project.supabase.co/rest/v1',
          'user': null,
          'values': {'ab': 'one'},
        }),
      });
      respond = () => json(null);
      final config = await init();

      expect(config.getString('ab'), 'one');
      await pumpEventQueue();
      expect(exposures(), isEmpty);
    });

    test(
      'a cache whose experiments are not a list of keys is ignored',
      () async {
        for (final experiments in <Object?>[
          'ab',
          {'ab': true},
          ['ab', 1],
        ]) {
          SharedPreferences.setMockInitialValues({
            'supabase_remote_config.active': jsonEncode({
              'project': 'https://project.supabase.co/rest/v1',
              'user': null,
              'values': {'ab': 'one'},
              'experiments': experiments,
            }),
          });
          final config = await init(defaults: {'ab': 'default'});

          expect(config.getString('ab'), 'default', reason: '$experiments');
        }
      },
    );
  });

  group('onConfigUpdated', () {
    // The Realtime socket opens at once and answers nothing. `sent` holds
    // what the client wrote to it.
    final sent = <String>[];
    var sockets = 0;
    _FakeSocket? lastSocket;
    setUp(() {
      sent.clear();
      sockets = 0;
      lastSocket = null;
    });
    // With [answer], the socket replies "ok" to everything, like a server
    // that lets the client join.
    SupabaseClient newLiveClient({bool answer = false, int failJoins = 0}) {
      final live = SupabaseClient(
        'https://project.supabase.co',
        'anon-key',
        httpClient: httpClient,
        realtimeClientOptions: RealtimeClientOptions(
          transport: (url, headers) {
            sockets++;
            return lastSocket = _FakeSocket(
              sent,
              answer: answer,
              failJoins: failJoins,
            );
          },
        ),
      );
      addTearDown(live.dispose);
      return live;
    }

    // An instance whose active values are [first], with the next fetch about
    // to return [next].
    Future<RemoteConfig> primed(
      Map<String, Object?> first,
      Map<String, Object?> next, {
      Duration interval = const Duration(hours: 1),
      bool answer = false,
      int failJoins = 0,
    }) async {
      respond = () => values(first);
      final config = await init(
        on: newLiveClient(answer: answer, failJoins: failJoins),
        interval: interval,
      );
      await config.fetchAndActivate();
      requests.clear();
      respond = () => values(next);
      return config;
    }

    const second = Duration(seconds: 1);

    test(
      'opens no socket until the first listener, and leaves with the last',
      () async {
        final config = await init(on: newLiveClient());
        await pumpEventQueue();
        expect(sockets, 0);

        final first = config.onConfigUpdated.listen((_) {});
        final other = config.onConfigUpdated.listen((_) {});
        await pumpEventQueue();
        final joins = sent.where((m) => m.contains('phx_join'));
        expect(sockets, 1);
        expect(joins, hasLength(1), reason: 'listeners share the channel');
        expect(joins.single, contains('realtime:remote_config'));
        expect(joins.single, contains('"private":true'));

        await first.cancel();
        await pumpEventQueue();
        expect(sent.where((m) => m.contains('phx_leave')), isEmpty);
        await other.cancel();
        await pumpEventQueue();
        expect(sent.where((m) => m.contains('phx_leave')), hasLength(1));

        final again = config.onConfigUpdated.listen((_) {});
        await pumpEventQueue();
        expect(sent.where((m) => m.contains('phx_join')), hasLength(2));
        await again.cancel();
      },
    );

    test('a signal fetches after 1 to 5 seconds despite the interval, and '
        'emits the keys that differ without activating', () async {
      final config = await primed(
        {
          'changed': 'old',
          'removed': true,
          'same': 1,
          'nested': {'a': 1, 'b': 2},
        },
        {
          'changed': 'new',
          'added': 1,
          'same': 1,
          'nested': {'a': 1, 'b': 3},
        },
      );
      final updates = <Set<String>>[];

      fakeAsync((async) {
        final sub = config.onConfigUpdated.listen(updates.add);
        config.handleChangeSignal();

        async.elapse(second - const Duration(milliseconds: 1));
        expect(requests, isEmpty, reason: 'it waits at least a second');
        async.elapse(const Duration(seconds: 4, milliseconds: 1));
        expect(requests, hasLength(1), reason: 'and at most five seconds');
        expect(updates, [
          {'changed', 'removed', 'added', 'nested'},
        ]);
        expect(config.getString('changed'), 'old', reason: 'not activated');
        sub.cancel();
      });

      expect(await config.activate(), isTrue);
      expect(config.getString('changed'), 'new');
    });

    test('joining again after the channel failed fetches, the first join '
        'does not', () async {
      final config = await primed({'s': 'old'}, {'s': 'new'}, answer: true);
      final updates = <Set<String>>[];

      fakeAsync((async) {
        final sub = config.onConfigUpdated.listen(updates.add);
        async.elapse(const Duration(seconds: 10));
        expect(sockets, 1);
        expect(requests, isEmpty, reason: 'the first join is not a rejoin');

        lastSocket!.failChannel();
        async.elapse(const Duration(seconds: 20));
        expect(
          sent.where((m) => m.contains('phx_join')),
          hasLength(2),
          reason: 'the channel joined again',
        );
        expect(requests, hasLength(1), reason: 'a signal may have been lost');
        expect(updates, [
          {'s'},
        ]);
        sub.cancel();
      });
    });

    test(
      'a join that follows one that timed out fetches, as any later join',
      () async {
        final config = await primed(
          {'s': 'old'},
          {'s': 'new'},
          answer: true,
          failJoins: 1,
        );
        final updates = <Set<String>>[];

        fakeAsync((async) {
          final sub = config.onConfigUpdated.listen(updates.add);
          async.elapse(const Duration(seconds: 30));
          expect(
            sent.where((m) => m.contains('phx_join')),
            hasLength(2),
            reason: 'the first join got no answer, the second one worked',
          );
          expect(requests, hasLength(1), reason: 'a signal may have been lost');
          expect(updates, [
            {'s'},
          ]);
          sub.cancel();
        });
      },
    );

    test('listening again after the last listener left fetches', () async {
      final config = await primed({'s': 'old'}, {'s': 'new'}, answer: true);
      final updates = <Set<String>>[];

      fakeAsync((async) {
        config.onConfigUpdated.listen((_) {}).cancel();
        async.elapse(const Duration(seconds: 10));
        expect(requests, isEmpty);

        final sub = config.onConfigUpdated.listen(updates.add);
        async.elapse(const Duration(seconds: 10));
        expect(requests, hasLength(1), reason: 'a signal may have been lost');
        expect(updates, [
          {'s'},
        ]);
        sub.cancel();
      });
    });

    test('signals during the wait share one fetch', () async {
      final config = await primed({'s': 'old'}, {'s': 'new'});

      fakeAsync((async) {
        final sub = config.onConfigUpdated.listen((_) {});
        config.handleChangeSignal();
        async.elapse(second);
        config.handleChangeSignal();
        async.elapse(const Duration(seconds: 5));
        expect(requests, hasLength(1));
        sub.cancel();
      });
    });

    test('a signal fetches again after a fetch already in flight, which may '
        'have read the values before the change', () async {
      final config = await primed(
        {'s': 'old'},
        {'s': 'new'},
        interval: Duration.zero,
      );
      final updates = <Set<String>>[];

      fakeAsync((async) {
        // Made here, so that completing it runs in the fake zone.
        final reply = Completer<http.Response>();
        respond = () => reply.future;
        final sub = config.onConfigUpdated.listen(updates.add);
        config.fetch();
        async.flushMicrotasks();
        config.handleChangeSignal();
        async.elapse(const Duration(seconds: 5));
        expect(requests, hasLength(1));

        respond = () => values({'s': 'new'});
        reply.complete(values({'s': 'old'}));
        async.flushMicrotasks();
        expect(requests, hasLength(2));
        expect(updates, [
          {'s'},
        ]);
        sub.cancel();
      });
    });

    test(
      'emits nothing when the fetched values equal the active ones',
      () async {
        final config = await primed({'s': 'same'}, {'s': 'same'});
        final updates = <Set<String>>[];

        fakeAsync((async) {
          final sub = config.onConfigUpdated.listen(updates.add);
          config.handleChangeSignal();
          async.elapse(const Duration(seconds: 5));
          expect(requests, hasLength(1));
          expect(updates, isEmpty);
          sub.cancel();
        });
      },
    );

    test('a failed refetch is dropped, and the next signal works', () async {
      final config = await primed({'s': 'old'}, {'s': 'new'});
      final updates = <Set<String>>[];
      final working = respond;

      fakeAsync((async) {
        final sub = config.onConfigUpdated.listen(updates.add);
        respond = () => throw http.ClientException('offline');
        config.handleChangeSignal();
        async.elapse(const Duration(seconds: 5));
        expect(requests, hasLength(1));
        expect(updates, isEmpty);

        respond = working;
        config.handleChangeSignal();
        async.elapse(const Duration(seconds: 5));
        expect(updates, [
          {'s'},
        ]);
        sub.cancel();
      });
    });

    test('does nothing without a listener', () async {
      final config = await primed({'s': 'old'}, {'s': 'new'});

      fakeAsync((async) {
        config.handleChangeSignal();
        async.elapse(const Duration(seconds: 5));

        final sub = config.onConfigUpdated.listen((_) {});
        config.handleChangeSignal();
        sub.cancel();
        async.elapse(const Duration(seconds: 5));
        expect(requests, isEmpty, reason: 'cancelling stops the wait');
      });
    });

    test(
      'refetches once when the app is shown again, not on a focus change',
      () async {
        final config = await primed({'s': 'old'}, {'s': 'new'});
        final updates = <Set<String>>[];
        // The states the engine reports, one at a time, as in the app.
        void lifecycle(List<AppLifecycleState> states) =>
            states.forEach(binding.handleAppLifecycleStateChanged);
        const background = [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ];
        lifecycle([AppLifecycleState.resumed]);

        fakeAsync((async) {
          final sub = config.onConfigUpdated.listen(updates.add);
          lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
          async.elapse(const Duration(seconds: 5));
          expect(requests, isEmpty, reason: 'it was never hidden');

          lifecycle(background);
          async.elapse(const Duration(seconds: 5));
          expect(requests, hasLength(1));
          expect(updates, [
            {'s'},
          ]);

          sub.cancel();
          lifecycle(background);
          async.elapse(const Duration(seconds: 5));
          expect(requests, hasLength(1), reason: 'no listener, no refetch');
        });
      },
    );

    group('next_change_at', () {
      // A fetch response that says a time window starts or ends in [after].
      http.Response changeIn(Duration after) => json({
        'values': {'s': 'old'},
        'next_change_at': DateTime.now().toUtc().add(after).toIso8601String(),
      });
      const minute = Duration(minutes: 1);

      Future<RemoteConfig> listened() =>
          primed({'s': 'old'}, {'s': 'old'}, interval: Duration.zero);

      test('refetches at the instant, up to a minute late, and emits what '
          'changed', () async {
        final config = await listened();
        final updates = <Set<String>>[];

        fakeAsync((async) {
          final sub = config.onConfigUpdated.listen(updates.add);
          respond = () => changeIn(minute * 10);
          config.fetch();
          async.flushMicrotasks();
          expect(requests, hasLength(1));

          respond = () => values({'s': 'new'});
          async.elapse(minute * 10 - second);
          expect(requests, hasLength(1), reason: 'not before the instant');
          async.elapse(second + minute);
          expect(requests, hasLength(2), reason: 'and within a minute of it');
          expect(updates, [
            {'s'},
          ]);
          sub.cancel();
        });
      });

      test('a newer fetch replaces the pending one', () async {
        final config = await listened();

        fakeAsync((async) {
          final sub = config.onConfigUpdated.listen((_) {});
          respond = () => changeIn(minute * 10);
          config.fetch();
          async.flushMicrotasks();
          respond = () => changeIn(minute * 60);
          config.fetch();
          async.flushMicrotasks();
          expect(requests, hasLength(2));

          respond = () => values({'s': 'new'});
          async.elapse(minute * 11 + minute);
          expect(requests, hasLength(2), reason: 'the first instant is gone');
          async.elapse(minute * 50);
          expect(requests, hasLength(3), reason: 'the second one is not');
          sub.cancel();
        });
      });

      test('schedules nothing unless it is a future instant', () async {
        final config = await listened();
        final past = DateTime.now()
            .toUtc()
            .subtract(const Duration(hours: 1))
            .toIso8601String();
        final bodies = <Map<String, Object?>>[
          {'values': {}},
          {'values': {}, 'next_change_at': null},
          {'values': {}, 'next_change_at': 'soon'},
          {'values': {}, 'next_change_at': 42},
          {'values': {}, 'next_change_at': past},
        ];

        fakeAsync((async) {
          final sub = config.onConfigUpdated.listen((_) {});
          for (final body in bodies) {
            respond = () => json(body);
            config.fetch();
            async.flushMicrotasks();
          }
          async.elapse(const Duration(days: 2));
          expect(requests, hasLength(bodies.length));
          sub.cancel();
        });
      });

      test('only a client that listens refetches on its own', () async {
        final config = await listened();

        fakeAsync((async) {
          respond = () => changeIn(minute * 10);
          config.fetch();
          async.flushMicrotasks();
          async.elapse(const Duration(hours: 1));
          expect(requests, hasLength(1), reason: 'nobody listens');

          // The change found while nobody listened still counts.
          final sub = config.onConfigUpdated.listen((_) {});
          async.elapse(minute * 11);
          expect(requests, hasLength(2));

          respond = () => changeIn(minute * 10);
          config.fetch();
          async.flushMicrotasks();
          sub.cancel();
          async.elapse(const Duration(hours: 1));
          expect(requests, hasLength(3), reason: 'cancelling drops the wait');
        });
      });

      test(
        'waits at most a day, then the next fetch schedules the rest',
        () async {
          final config = await listened();

          fakeAsync((async) {
            final sub = config.onConfigUpdated.listen((_) {});
            respond = () => changeIn(const Duration(days: 3));
            config.fetch();
            async.flushMicrotasks();

            async.elapse(const Duration(hours: 23));
            expect(requests, hasLength(1), reason: 'not at once, not early');
            async.elapse(const Duration(hours: 1, seconds: 1));
            expect(requests, hasLength(2), reason: 'a day after the fetch');
            sub.cancel();
          });
        },
      );
    });
  });
}

/// A store whose writes fail, and its reads too when [reads] is set, as a
/// full or blocked web localStorage or a corrupt preferences file does.
class _FailingStore extends InMemorySharedPreferencesStore {
  _FailingStore({required this.reads}) : super.empty();

  final bool reads;

  @override
  Future<Map<String, Object>> getAll() => reads
      ? Future.error(PlatformException(code: 'SecurityError'))
      : super.getAll();

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      Future.error(PlatformException(code: 'QuotaExceededError'));
}

/// A WebSocket that is open from the start and keeps what is written to it
/// in [sent]. It receives nothing, or with [answer] an "ok" reply to every
/// message.
class _FakeSocket implements WebSocketChannel {
  _FakeSocket(this.sent, {this.answer = false, this.failJoins = 0});

  final List<String> sent;
  final bool answer;

  /// With [answer], how many of the first joins get no reply, so that they
  /// time out.
  final int failJoins;
  var _joins = 0;
  final _incoming = StreamController<Object?>();

  List<Object?>? _lastJoin;

  /// Fails the last channel joined, as the server does when it drops it.
  void failChannel() {
    final [joinRef, _, topic, _, _] = _lastJoin!;
    _incoming.add(jsonEncode([joinRef, null, topic, 'phx_error', {}]));
  }

  void _written(String message) {
    sent.add(message);
    if (!answer) return;
    // Realtime protocol 2.0.0: [join_ref, ref, topic, event, payload].
    final frame = jsonDecode(message) as List;
    final [joinRef, ref, topic, event, _] = frame;
    if (event == 'phx_join') _lastJoin = frame;
    if (event == 'phx_join' && ++_joins <= failJoins) return;
    _incoming.add(
      jsonEncode([
        joinRef,
        ref,
        topic,
        'phx_reply',
        {'status': 'ok', 'response': <String, Object?>{}},
      ]),
    );
  }

  @override
  String? get protocol => null;

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  Future<void> get ready => Future.value();

  @override
  Stream<Object?> get stream => _incoming.stream;

  @override
  late final WebSocketSink sink = _FakeSink(_written);

  // The rest of StreamChannel, which the client does not use.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSink implements WebSocketSink {
  _FakeSink(this.written);

  final void Function(String) written;

  @override
  void add(Object? data) => written(data as String);

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<Object?> stream) => stream.drain<void>();

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}

  @override
  Future<void> get done => Completer<void>().future;
}
