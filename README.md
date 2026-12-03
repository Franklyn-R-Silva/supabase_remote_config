# supabase_remote_config

[![pub package](https://img.shields.io/pub/v/supabase_remote_config.svg)](https://pub.dev/packages/supabase_remote_config)
[![pub points](https://img.shields.io/pub/points/supabase_remote_config?label=pub%20points&color=brightgreen)](https://pub.dev/packages/supabase_remote_config/score)
[![CI](https://github.com/Franklyn-R-Silva/supabase_remote_config/actions/workflows/ci.yaml/badge.svg)](https://github.com/Franklyn-R-Silva/supabase_remote_config/actions/workflows/ci.yaml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/Franklyn-R-Silva/supabase_remote_config/badge)](https://scorecard.dev/viewer/?uri=github.com/Franklyn-R-Silva/supabase_remote_config)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Remote Config and feature flags for Flutter on Supabase: conditions, percentage rollouts, A/B tests and live updates over Realtime.

## Install

```sh
flutter pub add supabase_remote_config
```

> **Status:** planning, not published yet. See the [0.1.0 plan](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/1).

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

## Database

[`supabase/remote_config.sql`](supabase/remote_config.sql) is the database side. Run it in the SQL editor or as a migration; it is re-runnable. It adds:

| Object | What it is |
| --- | --- |
| `remote_config_parameters` | One row per parameter: `key`, `value_type` (`string`, `number`, `boolean` or `json`), `default_value` (jsonb) and `description`. |
| `remote_config_conditions` | One row per condition: `name`, `priority` (unique, higher wins) and `rule` (jsonb). |
| `remote_config_conditional_values` | The value a parameter takes when a condition matches. Its `value_type` must be the parameter's. |
| `remote_config_rule_matches(rule, context)` | Evaluates a rule: `all`, `any` and `{"platform": {"in": [...]}}`. Anything else is false. |
| `remote_config_fetch(context)` | `{key: value}` for every parameter: the value of the highest-priority matching condition, else the default. The only object `anon` and `authenticated` can use. |

A check constraint refuses any default or conditional value that does not fit the parameter's type. The tables have RLS on and no policies, so targeting rules never reach the device.

Tests: `tool/test_sql.sh` runs `supabase/test/remote_config_test.sql` on a throwaway Postgres 17 in Docker.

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
