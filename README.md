<h1 align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_remote_config/main/screenshots/banner.png" alt="supabase_remote_config" width="860">
</h1>

<p align="center">
  <a href="https://pub.dev/packages/supabase_remote_config"><img src="https://img.shields.io/pub/v/supabase_remote_config" alt="pub version"></a>
  <a href="https://pub.dev/packages/supabase_remote_config/score"><img src="https://img.shields.io/pub/points/supabase_remote_config?label=pub%20points&color=brightgreen" alt="pub points"></a>
  <a href="https://pub.dev/packages/supabase_remote_config/score"><img src="https://img.shields.io/pub/likes/supabase_remote_config" alt="likes"></a>
  <a href="https://flutter.dev"><img src="https://img.shields.io/badge/Flutter-%3E%3D3.35.0-blue" alt="Flutter SDK"></a>
  <a href="https://github.com/Franklyn-R-Silva/supabase_remote_config/actions/workflows/ci.yaml"><img src="https://github.com/Franklyn-R-Silva/supabase_remote_config/actions/workflows/ci.yaml/badge.svg" alt="CI"></a>
  <a href="https://scorecard.dev/viewer/?uri=github.com/Franklyn-R-Silva/supabase_remote_config"><img src="https://api.scorecard.dev/projects/github.com/Franklyn-R-Silva/supabase_remote_config/badge" alt="OpenSSF Scorecard"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-yellow.svg" alt="License: MIT"></a>
</p>

**Remote Config and feature flags for Flutter, kept in your Supabase Postgres:
the database picks each device's values, the app reads them through typed
getters, and starts offline with the values it activated last.**

```sh
flutter pub add supabase_remote_config
```

Firebase Remote Config's model — in-code defaults, conditions resolved on the
server, fetch then activate — in the database you already run, with no Firebase
project next to Supabase.
[Switching](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/migrating-from-firebase.md)
keeps the getter names.

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#targeting">Targeting</a> ·
  <a href="#security">Security</a> ·
  <a href="#faq">FAQ</a> ·
  <a href="https://github.com/Franklyn-R-Silva/supabase_remote_config/tree/main/docs">Documentation</a> ·
  <a href="https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/CHANGELOG.md">Changelog</a>
</p>

## Features

- **Values in your own Postgres** — three tables, edited in Supabase Studio or
  with SQL. They are in your backups, they ship in a migration, and you query
  them like the rest of your data.
- **Resolved on the server** — the app makes one call,
  `remote_config_fetch(context)`, and gets back only its own values. The rules
  never reach the device.
- **Conditions with priorities** — a rule the database does not understand
  never matches, instead of matching every device.
- **Fetch, then activate** — like Firebase, so values change when the app
  decides, not in the middle of a screen.
- **Typed getters that never throw** — a missing value or one of the wrong type
  falls back to the in-code default.
- **Starts offline** — the last activated values are cached on disk, per
  Supabase project and signed-in user.
- **Bounded network use** — a minimum fetch interval, a timeout, and
  overlapping fetches that share one request.
- **Locked down** — row level security on with no policies; the fetch function
  is the only thing a client can call.

## Quick start

```sh
flutter pub add supabase_remote_config
```

### In the database

Run
[`supabase/remote_config.sql`](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/supabase/remote_config.sql)
once per Supabase project, in the SQL editor or as a migration
([how](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/getting-started.md#database-setup)).
It is re-runnable. Then add a parameter:

```sql
insert into remote_config_parameters (key, value_type, default_value, description)
values ('welcome_text', 'string', '"Hello from Supabase"', 'Home screen title');
```

### In the app

```dart
final config = await RemoteConfig.initialize(
  Supabase.instance.client,
  appVersion: '1.4.0', // from package_info_plus or your build config
  defaults: {'welcome_text': 'Hello', 'max_items': 20, 'new_checkout': false},
);

try {
  await config.fetchAndActivate();
} catch (_) {
  // Offline, or the call failed: the app runs on the values it activated
  // last time, or on the defaults.
}

config.getString('welcome_text'); // 'Hello from Supabase'
config.getInt('max_items');       // 20: no such parameter, so the default
```

`initialize` never touches the network, and the getters never throw. Then pick
[when to fetch](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/client-api.md#when-to-fetch)
and add [conditions](#targeting). A runnable app is in
[`example/`](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/example/lib/main.dart).

## Why supabase_remote_config?

Changing an app without shipping a release — turning a feature off, fixing a
text, tuning a limit — needs values that live outside the app. In an app whose
backend is Supabase, the usual answer is a Firebase project and its SDK next to
it, plus Google Analytics for audiences, only to read a few values.
`supabase_remote_config` keeps Firebase's model in the Postgres you already run.

| | Without it | What `supabase_remote_config` adds |
|---|---|---|
| A config table the app reads | Every client downloads every row, targeting rules included, and filters on the device | Postgres resolves the values; each client sees only its own |
| Firebase Remote Config | A second backend, its console and SDK, beside Supabase | The same model in your database, edited in Studio, shipped in migrations |
| Values hard-coded in the app | A store release to change one | A row update, picked up on the next fetch |

### When something else is enough

| You want | Enough on its own | `supabase_remote_config` adds |
|---|---|---|
| One global on/off switch | A one-row table with a `select` policy | Typed defaults, an offline cache, values per platform, fetch then activate |
| Remote Config in an app that already runs on Firebase | [`firebase_remote_config`](https://pub.dev/packages/firebase_remote_config) | The config in your Postgres, next to your data |
| A force-update screen | [`app_version_gate_supabase`](https://pub.dev/packages/app_version_gate_supabase), [`update_checker_plus`](https://pub.dev/packages/update_checker_plus) | Only the rule (a `min_app_version` parameter), not the screen |

## Usage

```dart
final config = await RemoteConfig.initialize(client, appVersion: '1.4.0', defaults: {...});

await config.fetchAndActivate();    // or fetch() now and activate() later
config.getBool('new_checkout');     // getBool, getInt, getDouble, getString, getJson
config.getSource('new_checkout');   // RemoteConfigSource.remote, .defaults or .none
```

`fetch()` keeps the values aside and `activate()` makes them the active ones,
so a screen never changes under the user's finger; both `activate()` and
`fetchAndActivate()` return whether anything changed. `RemoteConfig` is a plain
class, not a singleton: keep the instance and pass it where you need it.
→ [The client API](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/client-api.md)

## Targeting

A parameter has a default. A condition is a rule with a priority. A conditional
value is what a parameter becomes when its condition matches; the
highest-priority match wins.

```sql
insert into remote_config_conditions (name, priority, rule)
values ('mobile', 10, '{"platform": {"in": ["android", "ios"]}}');

insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
values ('welcome_text', 'mobile', 'string', '"Hello from your phone"');

select remote_config_fetch('{"platform": "ios"}');
-- {"values": {"welcome_text": "Hello from your phone"}}
```

| Rule | Matches when |
|---|---|
| `{"platform": {"in": ["android", "ios"]}}` | The device's platform is one of the strings |
| `{"all": [rule, ...]}` | Every rule in the list matches |
| `{"any": [rule, ...]}` | At least one rule in the list matches |
| Anything else | Never: an unknown operator, a wrong shape or a missing context fails closed |

A check constraint keeps every value to its parameter's type (`string`,
`number`, `boolean` or `json`), so a typo is caught when you save it, not on the
device. → [Parameters, conditions and rules](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/rules.md),
with recipes for a kill switch, a per-platform switch and a maintenance banner.

## Configuration

Everything is an argument of `RemoteConfig.initialize`:

| Argument | Default | What it does |
|---|---|---|
| `client` | *required* | The `SupabaseClient` that calls `remote_config_fetch`; its project and signed-in user pick the cache |
| `appVersion` | *required* | Sent to the database as `app_version` |
| `defaults` | `{}` | In-code values, used until a fetched value of the right type is active |
| `minimumFetchInterval` | 1 hour | `fetch()` does nothing while the last successful fetch is younger; a sign-in as another user skips it |
| `fetchTimeout` | 60 seconds | `fetch()` gives up with a `TimeoutException` after this long |

→ [Offline and caching](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/offline-and-caching.md) ·
[Error handling](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/error-handling.md)

## Security

- Clients **cannot read or write the tables**: row level security is on with no
  policies, and `anon` and `authenticated` have no privileges on them.
- They **can call `remote_config_fetch`**, a `security definer` function that
  returns the resolved values for the context they send. Nothing else.
- **The context is claimed by the client.** Anyone with your anon key can ask
  for any platform, so treat every value as public and never gate anything
  sensitive on a condition.
- `service_role` has full access, for seeding scripts, CI and edge functions.

Supabase's Security Advisor flags `remote_config_fetch` as a security definer
function `anon` can execute. That is expected: it is the only way in.
→ [Security model](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/security.md)

## Documentation

| | |
|---|---|
| [Getting started](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/getting-started.md) | Installing, running the SQL in the SQL editor or as a migration, the first parameter |
| [Parameters, conditions and rules](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/rules.md) | Value types, conditions and priorities, the rule format, how a value is chosen, recipes |
| [The client API](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/client-api.md) | `initialize`, the getters, `getSource`, fetch and activate, when to fetch, the interval |
| [Offline and caching](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/offline-and-caching.md) | What is cached, per project and user, and what happens when storage fails |
| [Error handling](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/error-handling.md) | Every exception `fetch()` throws, and what to do about it |
| [Security model](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/security.md) | What clients can and cannot do, the claimed context, `service_role` |
| [Coming from Firebase Remote Config](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/migrating-from-firebase.md) | The API side by side, how to switch |

**With an AI assistant:** point the agent at
[`llms.txt`](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/llms.txt),
an index of these pages, so it answers from the current API instead of
guessing.

## Coming from Firebase Remote Config

`fetch`, `activate`, `fetchAndActivate` and the typed getters keep their names
and meaning; `setDefaults` and `setConfigSettings` become arguments of
`initialize`, and `getValue(key).source` becomes `getSource(key)`. The
conditions move from the Firebase console to rows in your Postgres.
→ [The API side by side, and how to switch](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/docs/migrating-from-firebase.md)

## FAQ

### Do I need `supabase_flutter`?

No. `initialize` takes a `SupabaseClient` from
[`supabase`](https://pub.dev/packages/supabase), the pure Dart client. In a
`supabase_flutter` app, `Supabase.instance.client` is that same class, so pass
it as it is.

### I changed a value and the app still shows the old one

The app has to fetch and then activate, and `fetch()` goes out at most once per
`minimumFetchInterval` (the first fetch after launch always does). While you
develop, drop the interval:

```dart
minimumFetchInterval: kDebugMode ? Duration.zero : const Duration(hours: 1),
```

### Why does a getter return the default when the database has a value?

The value is not active yet, or it has another type than the getter asks for:
`getInt` on a string, or on `2.5`. The database keeps each value to its
parameter's type, so the second happens when a type changed after the app was
built.

### Can users read my targeting rules?

No. Clients can only call `remote_config_fetch`, which returns values. They can
try contexts one by one and compare the values, which reveals values, never the
rules.

### Can a value hold a secret?

No. Anyone with your anon key can fetch the values for any context, and the
cache on the device is not encrypted. Treat every value as public.

### Can it force users to update?

It delivers the rule, not the screen: a `min_app_version` string parameter and
a version check in the app cover it.

### Is there an admin UI?

Supabase Studio is the editor: the Table Editor for rows, the SQL editor for
anything else.

### Which Flutter versions does it support?

Flutter 3.35 and newer, on Android, iOS, web, Windows, macOS and Linux. CI runs
the tests on 3.35.0, on the current stable and on beta.

## Roadmap

Tracked in the [0.1.0 plan](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/1):
conditions on app version, locale, user and date
([#3](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/3)),
percentage rollouts ([#4](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/4)),
A/B experiments ([#5](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/5)),
live updates over Realtime ([#7](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/7)),
a refresh when a time window starts or ends ([#10](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/10)),
a testing fake ([#11](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/11)),
and config history with rollback ([#13](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/13)).

## Contributing

Pull requests are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) for the dev
setup, the Dart and SQL tests and the commit format.
Start with a
[`good first issue`](https://github.com/Franklyn-R-Silva/supabase_remote_config/labels/good%20first%20issue);
questions go to
[issues](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/new/choose).
[Code of Conduct](CODE_OF_CONDUCT.md) · [Security Policy](SECURITY.md) ·
[Changelog](CHANGELOG.md)

## License

[MIT](LICENSE) © Franklyn R. Silva
