/// An in-memory [RemoteConfig] for tests of apps that read flags.
///
/// ```dart
/// final config = FakeRemoteConfig(values: {'new_checkout': true});
/// ```
library;

import 'dart:async';

import 'supabase_remote_config.dart';
import 'src/config_values.dart';

/// A [RemoteConfig] that keeps its values in memory and never touches the
/// network or the disk, for unit and widget tests.
///
/// It goes where app code takes a [RemoteConfig]. The getters, [getSource],
/// [fetch], [activate] and [onConfigUpdated] behave as the real ones do, so
/// a test covers both branches of a flag and the live update path:
///
/// ```dart
/// final config = FakeRemoteConfig(
///   values: {'new_checkout': false},
///   defaults: {'max_items': 20},
/// );
/// expect(config.getBool('new_checkout'), isFalse);
///
/// config.setValues({'new_checkout': true}); // Emits {'new_checkout'}.
/// await config.activate();
/// expect(config.getBool('new_checkout'), isTrue);
/// ```
class FakeRemoteConfig implements RemoteConfig {
  /// Starts with [values] active, as if they were fetched and activated
  /// earlier, and [defaults] as the in-code defaults.
  FakeRemoteConfig({
    Map<String, Object?> values = const {},
    Map<String, Object?> defaults = const {},
  }) : _active = frozen(values),
       _defaults = frozen(defaults);

  final Map<String, Object?> _defaults;
  Map<String, Object?> _active;
  Map<String, Object?>? _fetched;
  final _updates = StreamController<Set<String>>.broadcast();

  ConfigValues get _values => ConfigValues(_active, _defaults);

  /// Pretends the server's values are now [values]: all of them, so a key
  /// left out is a removed one.
  ///
  /// As with a live update, the values are fetched but not active until
  /// [activate]. Emits the keys that differ from the active values on
  /// [onConfigUpdated], and nothing when none differ.
  void setValues(Map<String, Object?> values) {
    final fetched = _fetched = frozen(values);
    final changed = changedKeys(_active, fetched);
    if (changed.isNotEmpty) _updates.add(Set.unmodifiable(changed));
  }

  /// Does nothing: there is no server, and [setValues] has the values.
  @override
  Future<void> fetch() async {}

  /// Makes the values from the last [setValues] the active ones. Returns
  /// whether the active values changed.
  @override
  Future<bool> activate() async {
    final fetched = _fetched;
    _fetched = null;
    if (fetched == null) return false;
    final changed = changedKeys(_active, fetched).isNotEmpty;
    _active = fetched;
    return changed;
  }

  /// [fetch], then [activate].
  @override
  Future<bool> fetchAndActivate() async {
    await fetch();
    return activate();
  }

  /// The keys that [setValues] changed, added or removed.
  @override
  Stream<Set<String>> get onConfigUpdated => _updates.stream;

  /// Does nothing: there is no Realtime channel, and [setValues] is the
  /// change signal.
  @override
  void handleChangeSignal() {}

  /// Like [RemoteConfig.getSource].
  @override
  RemoteConfigSource getSource(String key) => _values.getSource(key);

  /// Like [RemoteConfig.getBool].
  @override
  bool getBool(String key) => _values.getBool(key);

  /// Like [RemoteConfig.getInt].
  @override
  int getInt(String key) => _values.getInt(key);

  /// Like [RemoteConfig.getDouble].
  @override
  double getDouble(String key) => _values.getDouble(key);

  /// Like [RemoteConfig.getString].
  @override
  String getString(String key) => _values.getString(key);

  /// Like [RemoteConfig.getJson].
  @override
  Object? getJson(String key) => _values.getJson(key);
}
