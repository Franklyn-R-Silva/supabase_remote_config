import 'dart:convert';

/// Where the value of a key comes from.
enum RemoteConfigSource {
  /// The values last activated from `remote_config_fetch` have the key.
  remote,

  /// Only the in-code defaults have the key.
  defaults,

  /// Neither has the key, so the getters return the type's zero value.
  none,
}

/// A read-only deep copy, so callers cannot change the active values or
/// the defaults through what `getJson` returns or the map they passed.
Map<String, Object?> frozen(Map<Object?, Object?> map) =>
    Map<String, Object?>.unmodifiable({
      for (final MapEntry(:key, :value) in map.entries)
        key as String: _freeze(value),
    });

Object? _freeze(Object? value) => switch (value) {
  Map() => frozen(value),
  List() => List<Object?>.unmodifiable(value.map(_freeze)),
  _ => value,
};

/// The keys added, removed or changed from [active] to [fetched].
Set<String> changedKeys(
  Map<String, Object?> active,
  Map<String, Object?> fetched,
) => {
  for (final key in {...active.keys, ...fetched.keys})
    if (active.containsKey(key) != fetched.containsKey(key) ||
        jsonEncode(active[key]) != jsonEncode(fetched[key]))
      key,
};

/// The getters over the [active] values and the [defaults], in one place so
/// that `RemoteConfig` and the testing fake answer the same. The docs of
/// each getter are on `RemoteConfig`.
class ConfigValues {
  const ConfigValues(this.active, this.defaults);

  final Map<String, Object?> active;
  final Map<String, Object?> defaults;

  RemoteConfigSource getSource(String key) => active.containsKey(key)
      ? RemoteConfigSource.remote
      : defaults.containsKey(key)
      ? RemoteConfigSource.defaults
      : RemoteConfigSource.none;

  bool getBool(String key) => _get(key, (v) => v is bool ? v : null) ?? false;

  int getInt(String key) =>
      _get(
        key,
        (v) => switch (v) {
          int i when -_maxSafeInt <= i && i <= _maxSafeInt => i,
          double d when d.abs() <= _maxSafeInt && d == d.truncateToDouble() =>
            d.toInt(),
          _ => null,
        },
      ) ??
      0;

  // The largest integer a JavaScript number holds exactly.
  static const _maxSafeInt = 9007199254740991;

  double getDouble(String key) =>
      _get(key, (v) => v is num ? v.toDouble() : null) ?? 0.0;

  String getString(String key) =>
      _get(key, (v) => v is String ? v : null) ?? '';

  Object? getJson(String key) =>
      _get(key, (v) => v is Map || v is List ? v : null);

  T? _get<T>(String key, T? Function(Object?) typed) =>
      typed(active[key]) ?? typed(defaults[key]);
}
