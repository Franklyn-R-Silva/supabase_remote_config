import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_remote_config/supabase_remote_config.dart';
import 'package:supabase_remote_config/testing.dart';

// App code takes a RemoteConfig, which is what the fake has to fit.
class _Welcome extends StatefulWidget {
  const _Welcome(this.config);

  final RemoteConfig config;

  @override
  State<_Welcome> createState() => _WelcomeState();
}

class _WelcomeState extends State<_Welcome> {
  late final StreamSubscription<Set<String>> _sub;

  @override
  void initState() {
    super.initState();
    _sub = widget.config.onConfigUpdated.listen((_) async {
      await widget.config.activate();
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.ltr,
    child: Text(widget.config.getString('welcome_text')),
  );
}

void main() {
  group('getters', () {
    test('return the given value when its type fits', () {
      final config = FakeRemoteConfig(
        values: {
          'b': true,
          'i': 7,
          'd': 2.5,
          's': 'text',
          'j': {'a': 1},
        },
      );

      expect(config.getBool('b'), isTrue);
      expect(config.getInt('i'), 7);
      expect(config.getDouble('d'), 2.5);
      expect(config.getString('s'), 'text');
      expect(config.getJson('j'), {'a': 1});
      expect(config.getSource('b'), RemoteConfigSource.remote);
    });

    test('coerce as the real client does', () {
      final config = FakeRemoteConfig(
        values: {'whole': 20.0, 'fraction': 2.5, 'count': 3, 'text': 5},
        defaults: {'fraction': 9, 'text': 'default'},
      );

      expect(config.getInt('whole'), 20);
      expect(config.getInt('fraction'), 9, reason: 'a fraction is not an int');
      expect(config.getDouble('count'), 3.0);
      expect(config.getString('text'), 'default', reason: 'no conversion');
    });

    test('fall back to the default, then to the zero value', () {
      final config = FakeRemoteConfig(defaults: {'s': 'default'});

      expect(config.getString('s'), 'default');
      expect(config.getSource('s'), RemoteConfigSource.defaults);
      expect(config.getString('missing'), '');
      expect(config.getJson('missing'), isNull);
      expect(config.getSource('missing'), RemoteConfigSource.none);
    });

    test('hand out read-only JSON and keep their own copy of the maps', () {
      final given = {
        'j': {'a': 1},
      };
      final config = FakeRemoteConfig(values: given);
      (given['j']! as Map)['a'] = 2;

      expect(config.getJson('j'), {'a': 1});
      expect(
        () => (config.getJson('j')! as Map)['a'] = 2,
        throwsUnsupportedError,
      );
    });
  });

  group('setValues', () {
    test('emits exactly the keys added, removed or changed', () async {
      final config = FakeRemoteConfig(
        values: {'same': 1, 'changed': 1, 'removed': 1},
      );
      final events = <Set<String>>[];
      final sub = config.onConfigUpdated.listen(events.add);

      config.setValues({'same': 1, 'changed': 2, 'added': 1});
      await pumpEventQueue();

      expect(events, [
        {'changed', 'removed', 'added'},
      ]);
      await sub.cancel();
    });

    test('emits nothing when the values equal the active ones', () async {
      final config = FakeRemoteConfig(values: {'a': 1});
      final events = <Set<String>>[];
      final sub = config.onConfigUpdated.listen(events.add);

      config.setValues({'a': 1});
      await pumpEventQueue();

      expect(events, isEmpty);
      await sub.cancel();
    });

    test('keeps the new values aside until activate', () async {
      final config = FakeRemoteConfig(values: {'a': 1});

      config.setValues({'a': 2});
      expect(config.getInt('a'), 1);
      expect(await config.activate(), isTrue);
      expect(config.getInt('a'), 2);
      expect(await config.activate(), isFalse, reason: 'nothing left to apply');
    });
  });

  group('fetch and activate', () {
    test('never fail and change nothing without setValues', () async {
      final config = FakeRemoteConfig(values: {'a': 1});

      await config.fetch();
      expect(await config.fetchAndActivate(), isFalse);
      expect(config.getInt('a'), 1);
    });

    test('fetchAndActivate applies the values from setValues', () async {
      final config = FakeRemoteConfig()..setValues({'a': 1});

      expect(await config.fetchAndActivate(), isTrue);
      expect(config.getSource('a'), RemoteConfigSource.remote);
    });
  });

  testWidgets('a widget rebuilds on onConfigUpdated', (tester) async {
    final config = FakeRemoteConfig(values: {'welcome_text': 'Hello'});
    await tester.pumpWidget(_Welcome(config));
    expect(find.text('Hello'), findsOneWidget);

    config.setValues({'welcome_text': 'Hi again'});
    // The app activates on the event, then rebuilds: two frames.
    await tester.pumpAndSettle();

    expect(find.text('Hi again'), findsOneWidget);
  });
}
