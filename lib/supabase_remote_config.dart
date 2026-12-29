/// Remote Config and feature flags for Flutter on Supabase.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';

import 'src/config_values.dart';

export 'src/config_values.dart' show RemoteConfigSource;

// What a fetch returns that the app keeps: the values, and which keys of them
// are experiments.
typedef _Cached = ({Map<String, Object?> values, Set<String> experiments});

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
///
/// To pick up changes while the app runs, listen to [onConfigUpdated] and
/// activate when it suits the app.
///
/// Reading a key that the server marks as an experiment with a getter also
/// tells the server which value this user saw, once per value and user,
/// without ever failing the read.
class RemoteConfig {
  RemoteConfig._(
    this._client,
    this._defaults,
    this._appVersion,
    this._minimumFetchInterval,
    this._fetchTimeout,
    this._prefs,
    this._installId,
    this._active,
    this._experiments,
  ) : _activeUser = _userOf(_client);

  static const _cacheKey = 'supabase_remote_config.active';
  static const _installIdKey = 'supabase_remote_config.install_id';

  final SupabaseClient _client;
  final Map<String, Object?> _defaults;
  final String _appVersion;
  final Duration _minimumFetchInterval;
  final Duration _fetchTimeout;
  // Null when the store could not be read: the app runs without a cache.
  final SharedPreferences? _prefs;
  // Who this install is for rollouts when nobody is signed in.
  final String _installId;
  Map<String, Object?> _active;
  Map<String, Object?>? _fetched;
  // Which keys of the active and of the fetched values are experiments.
  Set<String> _experiments;
  Set<String>? _fetchedExperiments;
  // Whose values are active: the signed-in user's at launch (the cache is
  // only read for them), then the one the last activated fetch was for.
  String? _activeUser;
  // The value of each experiment the app has read, as JSON, so that it is
  // logged once per user; and the reads waiting to be sent.
  final _exposed = <String, String>{};
  final _pending = <String, Object?>{};
  // Experiments whose log failed: a read after the next fetch logs them again.
  final _unlogged = <String>{};
  // Not a Stopwatch: on Android it stands still while the device sleeps.
  DateTime? _fetchedAt;
  // Whose values the last successful fetch returned.
  String? _lastUser;
  Future<void>? _inFlight;
  // Created with the first listener: apps that never listen open no socket.
  late final _updates = StreamController<Set<String>>.broadcast(
    onListen: _subscribe,
    onCancel: _unsubscribe,
  );
  final _random = Random();
  RealtimeChannel? _channel;
  // Whether the last listener has left before.
  bool _left = false;
  AppLifecycleListener? _lifecycle;
  Timer? _debounce;
  // When the last fetch said a time window starts or ends, if it did.
  DateTime? _nextChange;
  Timer? _nextChangeTimer;

  /// Loads the values activated last time from disk, so the app starts
  /// offline with them, and returns without touching the network. It never
  /// throws: an unreadable cache starts from the defaults.
  ///
  /// [appVersion] is sent to `remote_config_fetch` with the platform, the
  /// device locale and a random install id, which rollouts use for devices
  /// that nobody is signed in on. [fetch] does nothing while the last
  /// successful fetch is younger than [minimumFetchInterval]; the first fetch
  /// after launch always goes out. A fetch that takes longer than [fetchTimeout] fails.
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
    SharedPreferences? prefs;
    _Cached? cached;
    try {
      prefs = await SharedPreferences.getInstance();
      cached = _decode(prefs.getString(_cacheKey), client);
    } catch (_) {
      // The cache is a convenience: an unreadable store or a corrupt cache
      // must not stop the app from starting.
    }
    return RemoteConfig._(
      client,
      _frozen(defaults),
      appVersion,
      minimumFetchInterval,
      fetchTimeout,
      prefs,
      await _loadInstallId(prefs),
      cached?.values ?? {},
      cached?.experiments ?? {},
    );
  }

  // The id of this run when there is no store to keep it in, so that a second
  // initialize of the run has the same one.
  static String? _unsavedInstallId;

  /// The id made on first launch and kept in [prefs]: 128 random bits as hex.
  /// A store that cannot be read or written leaves an id for this run only.
  static Future<String> _loadInstallId(SharedPreferences? prefs) async {
    if (prefs == null) return _unsavedInstallId ??= _newInstallId();
    try {
      final saved = prefs.getString(_installIdKey);
      if (saved != null && saved.isNotEmpty) return saved;
    } catch (_) {
      // Made again below.
    }
    final id = _newInstallId();
    try {
      await prefs.setString(_installIdKey, id);
    } catch (_) {
      // Best effort: it is the same id until the app closes.
    }
    return id;
  }

  static String _newInstallId() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  /// The cached values, if they were saved for this project and user.
  static _Cached? _decode(String? json, SupabaseClient client) {
    final cache = json == null ? null : jsonDecode(json);
    if (cache case {
      'project': final String project,
      'user': final String? user,
      'values': final Map<String, Object?> values,
    } when project == client.rest.url && user == _userOf(client)) {
      // A cache from before experiments has none; a list that is not of
      // strings is not one this version wrote.
      final keys = cache['experiments'] ?? const <Object?>[];
      if (keys is List && keys.every((key) => key is String)) {
        return (
          values: _frozen(values),
          experiments: Set.unmodifiable(keys.cast<String>()),
        );
      }
    }
    return null;
  }

  // A read-only deep copy, shared with the testing fake: see config_values.
  static const _frozen = frozen;

  /// The signed-in user's id; null when signed out, or for a client built
  /// with `accessToken`, which has no `auth`.
  static String? _userOf(SupabaseClient client) {
    try {
      return client.auth.currentUser?.id;
    } on AuthException {
      return null;
    }
  }

  /// Fetches the values for this device without activating them.
  ///
  /// Does nothing while the last successful fetch is younger than the
  /// `minimumFetchInterval`, unless another user has signed in or out since.
  /// A call made while another is in flight shares its request.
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
  Future<void> fetch() => _fetchShared();

  // [force] skips the minimum fetch interval, not the other rules.
  Future<void> _fetchShared({bool force = false}) =>
      _inFlight ??= _fetch(force: force).whenComplete(() => _inFlight = null);

  Future<void> _fetch({required bool force}) async {
    final user = _userOf(_client);
    final fetchedAt = _fetchedAt;
    if (!force && fetchedAt != null && user == _lastUser) {
      final age = DateTime.now().difference(fetchedAt);
      // Negative: the device clock was set back, so the age is unknown.
      if (!age.isNegative && age < _minimumFetchInterval) return;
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
              'install_id': _installId,
            },
          },
        )
        .timeout(_fetchTimeout);
    // Signed in or out during the call: these values are someone else's.
    if (_userOf(_client) != user) return _fetch(force: force);
    // Keys beside `values` are metadata, never parameters.
    _fetched = switch (response) {
      {'values': final Map<String, Object?> values} => _frozen(values),
      _ => throw FormatException(
        'remote_config_fetch did not return {"values": {...}}',
        response,
      ),
    };
    // Anything but a list of keys is no experiments: a script from before
    // them does not send one.
    _fetchedExperiments = switch (response['experiments']) {
      final List<Object?> keys => {
        for (final key in keys)
          if (key is String) key,
      },
      _ => <String>{},
    };
    // Anything but a timestamp schedules nothing.
    _nextChange = switch (response['next_change_at']) {
      final String at => DateTime.tryParse(at),
      _ => null,
    };
    _lastUser = user;
    _fetchedAt = DateTime.now();
    _unlogged
      ..forEach(_exposed.remove)
      ..clear();
    _scheduleNextChange();
  }

  // shortcut: trusts the device clock. One that runs more than the jitter
  // ahead of the server fetches before the change, and the instant is then
  // already past here, so it waits for the next fetch or resume.
  void _scheduleNextChange() {
    _nextChangeTimer?.cancel();
    _nextChangeTimer = null;
    final wait = _nextChange?.difference(DateTime.now());
    if (wait == null || wait <= Duration.zero || !_updates.hasListener) return;
    // The jitter keeps devices from fetching in the same second. The cap
    // keeps a far date from making a huge timer, which web fires at once
    // past 24.8 days: the fetch at the cap schedules what is left.
    final delay = wait + Duration(milliseconds: _random.nextInt(60000));
    _nextChangeTimer = Timer(delay > _maxWait ? _maxWait : delay, () {
      _nextChangeTimer = null;
      unawaited(_refetch());
    });
  }

  static const _maxWait = Duration(hours: 24);

  /// Makes the last fetched values the active ones and caches them on disk,
  /// for this Supabase project and signed-in user only.
  ///
  /// Returns whether the active values changed. Values fetched for a user
  /// who has signed out since are dropped. A failed cache write is ignored:
  /// the values are active, only the next launch starts without them.
  Future<bool> activate() async {
    final fetched = _fetched;
    final experiments = _fetchedExperiments;
    _fetched = _fetchedExperiments = null;
    if (fetched == null || experiments == null) return false;
    if (_lastUser != _userOf(_client)) {
      // Dropped, so the interval must not hold back the next fetch of the
      // user they were for.
      _fetchedAt = null;
      return false;
    }
    final changed = jsonEncode(fetched) != jsonEncode(_active);
    _active = fetched;
    _experiments = experiments;
    // The server counts a user's exposures, so a user who has not seen a
    // value yet has not been logged for it, even when someone else has.
    if (_activeUser != _lastUser) _exposed.clear();
    _activeUser = _lastUser;
    // Saved even when unchanged: the same values may now belong to a
    // signed-in user, and the next launch only reads that user's cache.
    try {
      await _prefs?.setString(
        _cacheKey,
        jsonEncode({
          'project': _client.rest.url,
          'user': _lastUser,
          'values': fetched,
          'experiments': experiments.toList(),
        }),
      );
    } catch (_) {
      // Best effort: the values are active even when they cannot be saved.
    }
    return changed;
  }

  /// [fetch], then [activate]. Returns whether the active values changed.
  Future<bool> fetchAndActivate() async {
    await fetch();
    return activate();
  }

  /// Emits the keys whose values changed on the server: added, removed or
  /// changed since the active values. Nothing is emitted when the fetched
  /// values equal the active ones.
  ///
  /// The new values are fetched, not activated: call [activate] when the app
  /// is ready for them. Until then, later changes report these keys again.
  ///
  /// Opt-in, like `firebase_remote_config`'s `onConfigUpdated`. The first
  /// listener subscribes to a private Realtime channel and the last one to
  /// cancel leaves it, so an app that never listens opens no socket. There
  /// is nothing else to dispose: cancel the subscription. Use one
  /// [RemoteConfig] per client, because the channel has a fixed name.
  ///
  /// Realtime carries only an empty "changed" signal, and no config goes over
  /// the socket. After a signal the client waits a random 1 to 5 seconds, so
  /// that the devices do not all fetch at the same moment, then fetches
  /// regardless of `minimumFetchInterval`. Signals that arrive during the
  /// wait share that one fetch. The same refetch runs when the app is shown
  /// again after being hidden, since a signal may have been missed then, and
  /// when the channel joins after a join that failed, after a dropped
  /// connection or after a time with no listener.
  ///
  /// A time condition changes the values at a set moment with no table
  /// change, so no signal. `remote_config_fetch` also returns the next such
  /// moment, and while someone listens, the client refetches then, after a
  /// random 0 to 60 seconds so that the devices do not all fetch at the same
  /// moment. Each fetch replaces that wait, and a wait beyond 24 hours is
  /// cut to 24, then the fetch there schedules what is left.
  ///
  /// A refetch that fails is dropped without an error: the next signal or
  /// resume tries again, and [fetch] reports errors.
  ///
  /// The database side is the live updates section of
  /// `supabase/remote_config.sql`: run the script again to add it to an
  /// existing project.
  Stream<Set<String>> get onConfigUpdated => _updates.stream;

  void _subscribe() {
    // A signal sent while nobody listened never arrived either.
    var reported = _left;
    _channel = _client
        .channel(
          'remote_config',
          opts: const RealtimeChannelConfig(private: true),
        )
        .onBroadcast(event: 'changed', callback: (_) => handleChangeSignal())
        .subscribe((status, _) {
          final before = reported;
          reported = true;
          // A join after any other status (a join that failed, or a
          // connection that dropped) means the channel was down, and a signal
          // sent meanwhile never arrived. The very first join is not.
          if (before && status == RealtimeSubscribeStatus.subscribed) {
            handleChangeSignal();
          }
        });
    // A signal sent while the app was hidden may never have arrived.
    _lifecycle = AppLifecycleListener(onShow: handleChangeSignal);
    // A fetch before the first listener may have found a change to come.
    _scheduleNextChange();
  }

  void _unsubscribe() {
    _left = true;
    _debounce?.cancel();
    _debounce = null;
    _nextChangeTimer?.cancel();
    _nextChangeTimer = null;
    _lifecycle?.dispose();
    _lifecycle = null;
    final channel = _channel;
    _channel = null;
    if (channel != null) unawaited(_client.removeChannel(channel));
  }

  /// What the Realtime channel does on a "changed" signal or on joining
  /// again, and the app on being shown again: starts the wait before
  /// [onConfigUpdated] refetches.
  @visibleForTesting
  void handleChangeSignal() {
    // A signal can still arrive while the channel is leaving.
    if (!_updates.hasListener) return;
    _debounce ??= Timer(
      Duration(milliseconds: 1000 + _random.nextInt(4000)),
      () {
        _debounce = null;
        unawaited(_refetch());
      },
    );
  }

  Future<void> _refetch() async {
    try {
      // A fetch already in flight may have read the values before the change.
      await _inFlight;
    } catch (_) {
      // Its caller has the error.
    }
    try {
      await _fetchShared(force: true);
    } catch (_) {
      // Dropped: see onConfigUpdated.
      return;
    }
    final fetched = _fetched;
    if (fetched == null) return; // Activated by the app meanwhile.
    final changed = changedKeys(_active, fetched);
    if (changed.isNotEmpty) _updates.add(Set.unmodifiable(changed));
  }

  /// Where [key]'s value comes from. A value of the wrong type still reports
  /// its source, while the getter falls back to the default, then to the
  /// type's zero value.
  RemoteConfigSource getSource(String key) => _values.getSource(key);

  ConfigValues get _values => ConfigValues(_active, _defaults);

  // What the getters read from: reading an experiment's key is the exposure.
  ConfigValues _read(String key) {
    _expose(key);
    return _values;
  }

  // Queues the value the app is about to use, once per value and user, and
  // sends what is queued in calls of at most 50 after the current event. Only
  // a remote value counts: an app that never got one is not in the experiment.
  // Nor does a value fetched for another user: the server takes the user from
  // the request, and would count it for whoever is signed in now.
  // A lost call is not sent again by itself: a read after the next fetch is.
  void _expose(String key) {
    if (!_experiments.contains(key) ||
        !_active.containsKey(key) ||
        _activeUser != _userOf(_client)) {
      return;
    }
    final value = _active[key];
    final seen = jsonEncode(value);
    if (_exposed[key] == seen) return;
    _exposed[key] = seen;
    if (_pending.isEmpty) scheduleMicrotask(_logExposures);
    _pending[key] = value;
  }

  // The most keys remote_config_log_exposures takes in one call.
  static const _maxExposures = 50;

  Future<void> _logExposures() async {
    final user = _userOf(_client);
    final exposures = _pending.entries.toList();
    _pending.clear();
    for (var i = 0; i < exposures.length; i += _maxExposures) {
      // The server would count the rest for whoever signed in meanwhile.
      if (_userOf(_client) != user) return;
      final batch = Map.fromEntries(exposures.skip(i).take(_maxExposures));
      try {
        await _client.rpc(
          'remote_config_log_exposures',
          params: {'p_exposures': batch, 'p_install_id': _installId},
        );
      } catch (_) {
        // The app never sees it: a read must not fail for want of a log.
        _unlogged.addAll(batch.keys);
      }
    }
  }

  /// The value of [key] if it is a bool, else the default's, else `false`.
  bool getBool(String key) => _read(key).getBool(key);

  /// The value of [key] if it is a whole number, else the default's, else `0`.
  /// A fraction such as `2.5` falls back instead of being truncated, and so
  /// does a number beyond ±(2^53 - 1), which web and native read differently.
  int getInt(String key) => _read(key).getInt(key);

  /// The value of [key] if it is a number, else the default's, else `0.0`.
  double getDouble(String key) => _read(key).getDouble(key);

  /// The value of [key] if it is a string, else the default's, else `''`.
  String getString(String key) => _read(key).getString(key);

  /// The value of [key] if it is a JSON object or array (a `Map` or a `List`),
  /// else the default's, else `null`. It is read-only.
  Object? getJson(String key) => _read(key).getJson(key);
}
