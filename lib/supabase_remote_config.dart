/// Remote Config and feature flags for Flutter on Supabase.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';

/// Where the value of a key comes from.
enum RemoteConfigSource {
  /// The values last activated from `remote_config_fetch` have the key.
  remote,

  /// Only the in-code defaults have the key.
  defaults,

  /// Neither has the key, so the getters return the type's zero value.
  none,
}

/// Parameters that `remote_config_fetch` resolves on Supabase, with in-code
/// defaults and the last activated values cached on disk.
///
/// Values are fetched, then activated, so the app decides when they change:
///
/// ```dart
/// final config = await RemoteConfig.initialize(
///   Supabase.instance.client,
///   appVersion: '1.4.0',
///   defaults: {'welcome_text': 'Hello', 'max_items': 20},
/// );
/// await config.fetchAndActivate();
/// config.getString('welcome_text');
/// ```
class RemoteConfig {
  RemoteConfig._(
    this._client,
    this._defaults,
    this._appVersion,
    this._minimumFetchInterval,
    this._fetchTimeout,
    this._prefs,
    this._active,
  );

  static const _cacheKey = 'supabase_remote_config.active';

  final SupabaseClient _client;
  final Map<String, Object?> _defaults;
  final String _appVersion;
  final Duration _minimumFetchInterval;
  final Duration _fetchTimeout;
  final SharedPreferences _prefs;
  Map<String, Object?> _active;
  Map<String, Object?>? _fetched;
  DateTime? _lastFetch;
  Future<void>? _inFlight;

  /// Loads the values activated last time from disk, so the app starts
  /// offline with them, and returns without touching the network.
  ///
  /// [appVersion] is sent to `remote_config_fetch` with the platform and the
  /// device locale. [fetch] does nothing while the last successful fetch is
  /// younger than [minimumFetchInterval]; the first fetch after launch always
  /// goes out. A fetch that takes longer than [fetchTimeout] fails.
  ///
  /// Calls `WidgetsFlutterBinding.ensureInitialized()`, so it can run before
  /// `runApp`.
  static Future<RemoteConfig> initialize(
    SupabaseClient client, {
    required String appVersion,
    Map<String, Object?> defaults = const {},
    Duration minimumFetchInterval = const Duration(hours: 1),
    Duration fetchTimeout = const Duration(seconds: 60),
  }) async {
    // The cache and the device locale need it, also where no channel does.
    WidgetsFlutterBinding.ensureInitialized();
    final prefs = await SharedPreferences.getInstance();
    return RemoteConfig._(
      client,
      defaults,
      appVersion,
      minimumFetchInterval,
      fetchTimeout,
      prefs,
      _decode(prefs.getString(_cacheKey)) ?? {},
    );
  }

  static Map<String, Object?>? _decode(String? json) {
    if (json == null) return null;
    try {
      final value = jsonDecode(json);
      return value is Map<String, Object?> ? value : null;
    } on FormatException {
      return null; // A corrupt cache must not stop the app from starting.
    }
  }

  /// Fetches the values for this device without activating them.
  ///
  /// Does nothing while the last successful fetch is younger than the
  /// `minimumFetchInterval`. A call made while another is in flight shares
  /// its request.
  ///
  /// Throws when the fetch fails:
  ///
  /// * a `PostgrestException` when the database rejects the call, for
  ///   example when `remote_config_fetch` does not exist;
  /// * a network error, such as `ClientException` or `SocketException`;
  /// * an `AuthException` when the session has expired and cannot be
  ///   refreshed, for example offline;
  /// * a [TimeoutException] when the call takes longer than `fetchTimeout`;
  /// * a [FormatException] when the response is not `{"values": {...}}`.
  ///
  /// The active values never change here, and a failed fetch keeps nothing,
  /// so catching the error is enough.
  Future<void> fetch() =>
      _inFlight ??= _fetch().whenComplete(() => _inFlight = null);

  Future<void> _fetch() async {
    final last = _lastFetch;
    if (last != null &&
        DateTime.now().difference(last) < _minimumFetchInterval) {
      return;
    }
    final response = await _client
        .rpc(
          'remote_config_fetch',
          params: {
            'p_context': {
              'platform': kIsWeb
                  ? 'web'
                  : defaultTargetPlatform.name.toLowerCase(),
              'app_version': _appVersion,
              'locale': WidgetsBinding.instance.platformDispatcher.locale
                  .toLanguageTag(),
            },
          },
        )
        .timeout(_fetchTimeout);
    // Keys beside `values` are metadata, never parameters.
    _fetched = switch (response) {
      {'values': final Map<String, Object?> values} => values,
      _ => throw FormatException(
        'remote_config_fetch did not return {"values": {...}}',
        response,
      ),
    };
    _lastFetch = DateTime.now();
  }

  /// Makes the last fetched values the active ones and caches them on disk.
  ///
  /// Returns whether the active values changed.
  Future<bool> activate() async {
    final fetched = _fetched;
    _fetched = null;
    if (fetched == null) return false;
    final json = jsonEncode(fetched);
    if (json == jsonEncode(_active)) return false;
    _active = fetched;
    await _prefs.setString(_cacheKey, json);
    return true;
  }

  /// [fetch], then [activate]. Returns whether the active values changed.
  Future<bool> fetchAndActivate() async {
    await fetch();
    return activate();
  }

  /// Where [key]'s value comes from. A value of the wrong type still reports
  /// its source, while the getter falls back to the default, then to the
  /// type's zero value.
  RemoteConfigSource getSource(String key) => _active.containsKey(key)
      ? RemoteConfigSource.remote
      : _defaults.containsKey(key)
      ? RemoteConfigSource.defaults
      : RemoteConfigSource.none;

  /// The value of [key] if it is a bool, else the default's, else `false`.
  bool getBool(String key) => _get(key, (v) => v is bool ? v : null) ?? false;

  /// The value of [key] if it is a whole number, else the default's, else `0`.
  /// A fraction such as `2.5` falls back instead of being truncated.
  int getInt(String key) =>
      _get(
        key,
        (v) => switch (v) {
          int i => i,
          double d when d.isFinite && d == d.truncateToDouble() => d.toInt(),
          _ => null,
        },
      ) ??
      0;

  /// The value of [key] if it is a number, else the default's, else `0.0`.
  double getDouble(String key) =>
      _get(key, (v) => v is num ? v.toDouble() : null) ?? 0.0;

  /// The value of [key] if it is a string, else the default's, else `''`.
  String getString(String key) =>
      _get(key, (v) => v is String ? v : null) ?? '';

  /// The value of [key] if it is a JSON object or array (a `Map` or a `List`),
  /// else the default's, else `null`.
  Object? getJson(String key) =>
      _get(key, (v) => v is Map || v is List ? v : null);

  T? _get<T>(String key, T? Function(Object?) typed) =>
      typed(_active[key]) ?? typed(_defaults[key]);
}
