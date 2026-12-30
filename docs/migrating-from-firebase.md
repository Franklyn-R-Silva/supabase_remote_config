# Coming from Firebase Remote Config

The model is the same: in-code defaults, conditions resolved on the server,
fetch then activate. What moves is where the config lives: from a Firebase
project to tables in your Supabase Postgres.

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
   [rules](rules.md) page lists what a condition can target.

## Compared

Firebase Remote Config is the more complete product. This package covers its
core. What it does not have is Firebase's A/B analysis:

| | Firebase Remote Config | supabase_remote_config |
| --- | --- | --- |
| Where the config lives | A Firebase project | Tables in your Supabase Postgres |
| Where you edit it | The Firebase console | Supabase Studio, SQL or a migration |
| Conditions resolved on the server | Yes | Yes, in `remote_config_fetch` |
| Condition on platform | Yes | Yes |
| Conditions on app version, locale, country, user, date | Yes | Yes, [rules](rules.md#rules), plus lists of users and [groups](rules.md#groups) from your own tables |
| Percentage rollouts | Yes | Yes, with a [stable hash](rules.md#rollouts) |
| A/B tests | Yes, with Firebase A/B Testing and Google Analytics | Variants are [rollout slices](recipes.md#an-ab-test), exposures are logged and counted per variant, [conversions are joined in SQL](experiments.md#read-the-results) |
| Live updates | Yes, `onConfigUpdated` | Yes, `onConfigUpdated`, [opt-in](client-api.md#live-updates) |
| Version history and rollback | Yes | Yes, [`remote_config_rollback`](history-and-rollback.md) |
| In-code defaults | `setDefaults` | `defaults:` on `initialize` |
| Fetch, then activate | Yes | Yes |
| Last activated values offline | Yes | Yes, per project and user |
| Default minimum fetch interval | 12 hours | 1 hour |
| Default fetch timeout | 60 seconds | 60 seconds |
| Value source | `ValueSource`: `valueRemote`, `valueDefault`, `valueStatic` | `RemoteConfigSource`: `remote`, `defaults`, `none` |

`RemoteConfigSource` has its own name so an app moving from Firebase can
import both packages in one file without a clash.

Choose this package when your app already runs on Supabase, or when you want
the config in your own database. Choose Firebase when you need A/B
experiments with their analysis built in today.
