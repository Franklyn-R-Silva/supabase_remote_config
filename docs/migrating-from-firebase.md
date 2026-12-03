# Coming from Firebase Remote Config

The model is the same: in-code defaults, conditions resolved on the server,
fetch then activate. What moves is where the config lives: from a Firebase
project to three tables in your Supabase Postgres.

## The API, side by side

| `firebase_remote_config` | `supabase_remote_config` |
|---|---|
| `FirebaseRemoteConfig.instance` | `await RemoteConfig.initialize(Supabase.instance.client, appVersion: ...)`, an instance you keep and pass around |
| `setDefaults({...})` | `defaults: {...}` on `initialize` |
| `setConfigSettings(RemoteConfigSettings(fetchTimeout: ..., minimumFetchInterval: ...))` | `fetchTimeout:` and `minimumFetchInterval:` on `initialize` |
| `fetch()`, `activate()`, `fetchAndActivate()` | The same three, with the same meaning |
| `getBool`, `getInt`, `getDouble`, `getString` | The same four; they never throw |
| `getValue(key).asString()` on a JSON string, then `jsonDecode` | `getJson(key)`: a `json` parameter comes back as a `Map` or `List` |
| `getValue(key).source` | `getSource(key)` |
| `ValueSource.valueRemote`, `valueDefault`, `valueStatic` | `RemoteConfigSource.remote`, `defaults`, `none` |
| Conditions in the Firebase console | Rows in `remote_config_conditions`, edited in Supabase Studio or SQL |

## Switching

1. Run [`supabase/remote_config.sql`](getting-started.md#database-setup) in
   your project, then add one row per parameter to
   `remote_config_parameters`, with the same keys and defaults as in Firebase.
2. Replace `FirebaseRemoteConfig.instance` with the instance
   `RemoteConfig.initialize` returns, and move `setDefaults` and
   `setConfigSettings` into its arguments.
3. Replace `getValue(key).source` with `getSource(key)`. The getters keep
   their names.
4. Recreate the conditions you rely on as rows with a priority: the
   [rules](rules.md) page lists what a condition can target today.

## Compared

Firebase Remote Config is the more complete product today. This package
covers its core and plans the rest:

| | Firebase Remote Config | supabase_remote_config |
| --- | --- | --- |
| Where the config lives | A Firebase project | Tables in your Supabase Postgres |
| Where you edit it | The Firebase console | Supabase Studio, SQL or a migration |
| Conditions resolved on the server | Yes | Yes, in `remote_config_fetch` |
| Condition on platform | Yes | Yes |
| Conditions on app version, locale, user, date | Yes | Planned ([#3](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/3)) |
| Percentage rollouts | Yes | Planned ([#4](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/4)) |
| A/B tests | Yes, with Firebase A/B Testing and Google Analytics | Planned ([#5](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/5)) |
| Live updates | Yes, `onConfigUpdated` | Planned ([#7](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/7)) |
| Version history and rollback | Yes | Planned after 0.1.0 ([#13](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/13)) |
| In-code defaults | `setDefaults` | `defaults:` on `initialize` |
| Fetch, then activate | Yes | Yes |
| Last activated values offline | Yes | Yes, per project and user |
| Default minimum fetch interval | 12 hours | 1 hour |
| Default fetch timeout | 60 seconds | 60 seconds |
| Value source | `ValueSource`: `valueRemote`, `valueDefault`, `valueStatic` | `RemoteConfigSource`: `remote`, `defaults`, `none` |

`RemoteConfigSource` has its own name so an app moving from Firebase can
import both packages in one file without a clash.

Choose this package when your app already runs on Supabase and targeting by
platform is enough for now, or when you want the config in your own
database. Choose Firebase when you need rollouts, experiments or live
updates today.
