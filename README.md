# supabase_remote_config

Remote Config and feature flags for Flutter on Supabase: conditions, percentage rollouts, A/B tests and live updates over Realtime.

> **Status:** planning, not published yet. See the [0.1.0 plan](../../issues/1).

## Flutter client

```dart
final config = await RemoteConfig.initialize(
  Supabase.instance.client,
  appVersion: '1.4.0', // from package_info_plus or your build config
  defaults: {'welcome_text': 'Hello', 'max_items': 20, 'new_checkout': false},
  minimumFetchInterval: const Duration(hours: 1), // the default
);

try {
  await config.fetchAndActivate(); // or fetch() now and activate() later
} catch (_) {
  // Offline or the call failed: the active values stay as they were.
}

config.getString('welcome_text');
config.getInt('max_items');
config.getBool('new_checkout');
config.getSource('new_checkout'); // ValueSource.remote or ValueSource.defaults
```

- `initialize` loads the values activated last time from disk, so the app starts offline with them. It does not touch the network.
- `fetch()` calls `remote_config_fetch` with a context such as `{"platform": "android", "app_version": "1.4.0", "locale": "pt-BR"}` and keeps the result aside; `activate()` makes it the active values and caches them. `activate()` and `fetchAndActivate()` return whether the active values changed.
- `fetch()` does nothing while the last successful fetch is younger than `minimumFetchInterval`. The interval is kept in memory, so the first fetch after launch always goes out.
- `getBool`, `getInt`, `getDouble`, `getString` and `getJson` never throw: a missing value or one of the wrong type returns the default, then `false`, `0`, `0.0`, `''` or `null`.
- A failed fetch throws (a `PostgrestException`, a network error, or a `FormatException` for a response that is not an object) and leaves the active values as they were.

The client depends on [`supabase`](https://pub.dev/packages/supabase), the pure Dart client that `supabase_flutter` is built on, and [`shared_preferences`](https://pub.dev/packages/shared_preferences) for the cache.

## License

[MIT](LICENSE)
