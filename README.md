# supabase_remote_config

[![pub package](https://img.shields.io/pub/v/supabase_remote_config.svg)](https://pub.dev/packages/supabase_remote_config)
[![pub points](https://img.shields.io/pub/points/supabase_remote_config?label=pub%20points&color=brightgreen)](https://pub.dev/packages/supabase_remote_config/score)
[![likes](https://img.shields.io/pub/likes/supabase_remote_config)](https://pub.dev/packages/supabase_remote_config/score)
[![CI](https://github.com/Franklyn-R-Silva/supabase_remote_config/actions/workflows/ci.yaml/badge.svg)](https://github.com/Franklyn-R-Silva/supabase_remote_config/actions/workflows/ci.yaml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/Franklyn-R-Silva/supabase_remote_config/badge)](https://scorecard.dev/viewer/?uri=github.com/Franklyn-R-Silva/supabase_remote_config)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/LICENSE)
![Platforms](https://img.shields.io/badge/platforms-android%20%7C%20ios%20%7C%20web%20%7C%20windows%20%7C%20macos%20%7C%20linux-4F46E5)

**Remote Config and feature flags for Flutter, kept in your Supabase
Postgres.** The database picks each device's values, so targeting rules never
reach the app. The app reads them through typed getters with in-code
defaults, and starts offline with the values it activated last time.

> **0.1.0 is the first release.** It targets by platform. Conditions on app
> version, locale, user and date, percentage rollouts, A/B tests and live
> updates are on the [roadmap](#roadmap).

---

## Why

Firebase Remote Config is the usual way to change an app without shipping a
release: turn a feature off, change a text, tune a limit. In an app whose
backend is Supabase, it means a Firebase project and its SDK next to
Supabase, and Google Analytics as well for audiences and A/B tests, only to
read a few values.

`supabase_remote_config` keeps Firebase's model (in-code defaults,
conditions resolved on the server, fetch then activate) in the database you
already run. Parameters are rows in your Postgres: they are in your backups,
they can ship in a migration, and you query them with the same SQL as the
rest of your data. See the
[full comparison](#compared-with-firebase-remote-config).

## Features

- **Values in your own Postgres** — three tables, edited in Supabase Studio or
  with SQL.
- **Resolved on the server** — the app makes one call,
  `remote_config_fetch(context)`, and gets back only its own values. The rules
  stay in the database.
- **Conditions by platform**, with priorities. A rule the database does not
  understand never matches.
- **Fetch, then activate** — like Firebase, so values change when the app
  decides, not in the middle of a screen.
- **Typed getters that never throw** — a missing value or one of the wrong
  type falls back to the in-code default.
- **Starts offline** — the last activated values are cached on disk, per
  Supabase project and signed-in user.
- **Bounded network use** — a minimum fetch interval, a timeout, and
  overlapping fetches that share one request.
- **Locked down** — row level security on, no policies, and the fetch
  function is the only thing a client can call.
- **Small** — depends on [`supabase`](https://pub.dev/packages/supabase) (the
  pure Dart client) and
  [`shared_preferences`](https://pub.dev/packages/shared_preferences). Runs
  on all six Flutter platforms.

## Contents

- [How it works](#how-it-works)
- [Install](#install)
- [Database setup](#database-setup)
- [Quick start](#quick-start)
- [Parameters, conditions and rules](#parameters-conditions-and-rules)
- [Client API](#client-api)
- [Fetch and activate](#fetch-and-activate)
- [Offline and caching](#offline-and-caching)
- [Error handling](#error-handling)
- [Security model](#security-model)
- [Compared with Firebase Remote Config](#compared-with-firebase-remote-config)
- [FAQ](#faq)
- [Roadmap](#roadmap)
- [Contributing](#contributing)

## How it works

1. Parameters, conditions and conditional values live in three Postgres
   tables. You edit them in Supabase Studio or with SQL. Clients cannot read
   or write them.
2. The app calls `RemoteConfig.initialize` with its in-code defaults. It
   loads the values activated last time from disk and does not touch the
   network, so the app starts at once, online or not.
3. `fetch()` calls one function, `remote_config_fetch(context)`, with the
   device's platform, app version and locale. Postgres evaluates the
   conditions and returns only the resolved values.
4. `activate()` makes those values the active ones and caches them on disk.
   The getters read the active values and fall back to the defaults.

## Install

```bash
flutter pub add supabase_remote_config
```

```dart
import 'package:supabase_remote_config/supabase_remote_config.dart';
```

Requires Flutter 3.35 or newer. The client needs a `SupabaseClient`: in a
[`supabase_flutter`](https://pub.dev/packages/supabase_flutter) app, that is
`Supabase.instance.client`.

## Database setup

The database side is one SQL file,
[`supabase/remote_config.sql`](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/supabase/remote_config.sql).
Run it once per Supabase project, either way below. It is re-runnable:
running it again creates what is missing, replaces the functions and keeps
your rows.

Take the file from the release you installed: in the link and the command
below, replace `main` with its tag, such as `v0.1.0`.

**In the SQL editor.** Open the SQL editor in Supabase Studio, paste the whole
file and run it.

**As a Supabase CLI migration.** `supabase migration new` writes what it reads
on stdin into the new migration file:

```bash
curl -fsSL https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_remote_config/main/supabase/remote_config.sql \
  | supabase migration new remote_config
supabase db push           # the linked project
supabase migration up      # or the local database
```

Check it worked in the SQL editor. With no parameters yet, the result is
empty:

```sql
select remote_config_fetch('{}');
-- {"values": {}}
```

What the file creates:

| Object | What it is |
| --- | --- |
| `remote_config_parameters` | One row per parameter: `key`, `value_type`, `default_value` (jsonb) and `description`. |
| `remote_config_conditions` | One row per condition: `name`, `priority` (unique, higher wins) and `rule` (jsonb). |
| `remote_config_conditional_values` | The value a parameter takes when a condition matches. |
| `remote_config_rule_matches(rule, context)` | Evaluates one rule. Only the database can call it. |
| `remote_config_fetch(context)` | Resolves every parameter for a context. The only object clients can call. |

To upgrade, run the file of the new version again, as a new migration.

## Quick start

**1. Add a parameter.** In the SQL editor (or Studio's Table Editor):

```sql
insert into remote_config_parameters (key, value_type, default_value, description)
values ('welcome_text', 'string', '"Hello from Supabase"', 'Home screen title');
```

`default_value` is jsonb, so a string keeps its double quotes inside the SQL
quotes: `'"Hello from Supabase"'`.

**2. Read it in the app.**

```dart
import 'package:flutter/widgets.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:supabase_remote_config/supabase_remote_config.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(
    url: 'https://<project-ref>.supabase.co',
    anonKey: '<anon-key>',
  );

  final config = await RemoteConfig.initialize(
    Supabase.instance.client,
    appVersion: '1.4.0', // from package_info_plus or your build config
    defaults: {
      'welcome_text': 'Hello',
      'max_items': 20,
      'new_checkout': false,
    },
  );

  try {
    await config.fetchAndActivate();
  } catch (_) {
    // Offline, or the call failed: the app runs on the values it activated
    // last time, or on the defaults.
  }

  runApp(MyApp(config: config));
}
```

Then, anywhere you have `config`:

```dart
config.getString('welcome_text'); // 'Hello from Supabase'
config.getInt('max_items');       // 20: no such parameter, so the default
config.getBool('new_checkout');   // false
```

That is the whole setup. A runnable version is in
[`example/`](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/example/lib/main.dart);
its
[README](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/example/README.md)
shows how to point it at your project.

## Parameters, conditions and rules

A parameter has a default. A condition is a rule with a priority. A
conditional value is what a parameter becomes when a condition matches.

### Parameters

| `value_type` | `default_value` examples | Read with |
| --- | --- | --- |
| `string` | `'"Hello"'` | `getString` |
| `number` | `'20'`, `'0.5'` | `getInt`, `getDouble` |
| `boolean` | `'true'` | `getBool` |
| `json` | `'{"color": "blue"}'`, `'[1, 2, 3]'` | `getJson` |

A check constraint refuses a value that does not fit the type, JSON `null`
included, so a typo is caught when you save it and not on the device.

### Conditions

```sql
insert into remote_config_conditions (name, priority, rule)
values ('mobile', 10, '{"platform": {"in": ["android", "ios"]}}');
```

`priority` is unique, so two matching conditions never tie: the higher one
wins.

### Rules

A rule is a jsonb object with exactly one key:

| Rule | Matches when |
| --- | --- |
| `{"platform": {"in": ["android", "ios"]}}` | the device's platform is one of the strings |
| `{"all": [rule, ...]}` | every rule in the list matches; `{"all": []}` matches every device |
| `{"any": [rule, ...]}` | at least one rule matches; `{"any": []}` never matches |
| anything else | never |

These three are all there is today. App version, locale, user and date come
with [#3](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/3).

Anything else is false on purpose: an unknown operator, an extra key, a
wrong shape or a missing context. A rule this version does not understand
never matches, instead of matching every device. The cost is that a typo
fails quietly, so test a rule before you rely on it:

```sql
select remote_config_rule_matches('{"platform": {"in": ["ios"]}}', '{"platform": "ios"}');
-- true
```

The client sends `platform` as `android`, `ios`, `macos`, `windows`, `linux`
or `web`. On the web it is always `web`, whatever the operating system.

### Conditional values

```sql
insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
values ('welcome_text', 'mobile', 'string', '"Hello from your phone"');
```

`value_type` repeats the parameter's type, so a plain check constraint can
see it; a wrong one is a foreign key error. Deleting a parameter or a
condition deletes its conditional values.

### How a value is chosen

For each parameter, `remote_config_fetch` takes the value of the
highest-priority matching condition that has one, else the default:

```sql
select remote_config_fetch('{"platform": "ios"}');
-- {"values": {"welcome_text": "Hello from your phone"}}

select remote_config_fetch('{"platform": "web"}');
-- {"values": {"welcome_text": "Hello from Supabase"}}
```

### Examples

**A kill switch.** A boolean that defaults to on; set it to `false` to turn
the feature off. Apps pick it up on their next fetch (live updates are
[#7](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/7)).

```sql
insert into remote_config_parameters (key, value_type, default_value)
values ('payments_enabled', 'boolean', 'true');

update remote_config_parameters set default_value = 'false'
 where key = 'payments_enabled';
```

**Off on one platform only.** Keep the default and override it where the bug
is:

```sql
insert into remote_config_conditions (name, priority, rule)
values ('android', 20, '{"platform": {"in": ["android"]}}');

insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
values ('payments_enabled', 'android', 'boolean', 'false');
```

**A maintenance banner.** A `json` parameter carries several fields at once:

```sql
insert into remote_config_parameters (key, value_type, default_value)
values ('maintenance', 'json', '{"active": false, "message": ""}');
```

```dart
if (config.getJson('maintenance')
    case {'active': true, 'message': final String message}) {
  showBanner(message);
}
```

## Client API

### RemoteConfig.initialize

```dart
final config = await RemoteConfig.initialize(
  Supabase.instance.client,
  appVersion: '1.4.0',
  defaults: {'welcome_text': 'Hello'},
  minimumFetchInterval: const Duration(hours: 1),
  fetchTimeout: const Duration(seconds: 60),
);
```

| Parameter | Type | Default | Description |
| --- | --- | --- | --- |
| `client` | `SupabaseClient` | *required* | The client that calls `remote_config_fetch`. Its project and signed-in user decide which cache is used. |
| `appVersion` | `String` | *required* | Sent to the database as `app_version`. From `package_info_plus` or your build config. |
| `defaults` | `Map<String, Object?>` | `{}` | In-code values, used until a fetched value of the right type is active. |
| `minimumFetchInterval` | `Duration` | 1 hour | `fetch()` does nothing while the last successful fetch is younger. |
| `fetchTimeout` | `Duration` | 60 seconds | `fetch()` gives up and throws a `TimeoutException` after this long. |

`initialize` reads the disk cache and never touches the network.
`RemoteConfig` is a plain class, not a singleton: keep the instance it
returns and pass it where you need it.

### RemoteConfig

| Member | Returns | Description |
| --- | --- | --- |
| `fetch()` | `Future<void>` | Fetches this device's values and keeps them aside. See [Fetch and activate](#fetch-and-activate). |
| `activate()` | `Future<bool>` | Makes the fetched values the active ones and caches them. Returns whether the active values changed. |
| `fetchAndActivate()` | `Future<bool>` | `fetch()`, then `activate()`. Returns whether the active values changed. |
| `getBool(key)` | `bool` | See [Getters](#getters). |
| `getInt(key)` | `int` | |
| `getDouble(key)` | `double` | |
| `getString(key)` | `String` | |
| `getJson(key)` | `Object?` | |
| `getSource(key)` | `RemoteConfigSource` | Where `key`'s value comes from. |

### Getters

Each getter returns the active value if it has the right type, else the
in-code default if that has the right type, else a zero value. They never
throw: a value someone changed in the database must not crash an app that
was built for the old one.

| Getter | Takes | Zero value |
| --- | --- | --- |
| `getBool` | a JSON boolean | `false` |
| `getInt` | a whole number, `20` or `20.0`; a fraction such as `2.5` falls back instead of being truncated | `0` |
| `getDouble` | any number; `20` becomes `20.0` | `0.0` |
| `getString` | a JSON string; a number is not converted | `''` |
| `getJson` | a JSON object or array, as an unmodifiable `Map` or `List` | `null` |

`getJson` hands out unmodifiable values, so code that reads a value cannot
change the active values by accident.

### RemoteConfigSource

| Value | Meaning |
| --- | --- |
| `RemoteConfigSource.remote` | The key is in the activated values. |
| `RemoteConfigSource.defaults` | The key is only in the in-code defaults. |
| `RemoteConfigSource.none` | Neither has it, so the getters return the zero value. |

## Fetch and activate

`fetch()` calls `remote_config_fetch` with this context and keeps the result
in memory:

```json
{"platform": "android", "app_version": "1.4.0", "locale": "pt-BR"}
```

Rules only read `platform` today. The app version and locale are sent
already, so the conditions in
[#3](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/3) can
use them without a new client.

`activate()` makes the fetched values the active ones. The two are apart so
the app decides when values change: a screen does not switch texts or
features while someone is using it. `fetchAndActivate()` does both, for
when that does not matter.

Fetched values that were never activated stay in memory only. The next
launch starts from the last activated ones.

### When to fetch

**Before `runApp`**, as in the [quick start](#quick-start). The first frame
has fresh values, and the start waits for the network. That wait is at most
`fetchTimeout`, so lower it when you fetch here:

```dart
final config = await RemoteConfig.initialize(
  Supabase.instance.client,
  appVersion: '1.4.0',
  fetchTimeout: const Duration(seconds: 5),
);
```

**In the background.** The app starts at once on the cached values, and
picks up new ones when they arrive:

```dart
Future<void> refreshConfig() async {
  try {
    if (await config.fetchAndActivate()) {
      // New values are active: rebuild what reads them (setState, a
      // ChangeNotifier, your state management).
    }
  } catch (_) {
    // Keep the active values.
  }
}
```

Calling it again when the app comes back to the foreground (for example
with `AppLifecycleListener(onResume: refreshConfig)`) costs at most one
request per `minimumFetchInterval`.

### The fetch interval

`fetch()` does nothing while the last successful fetch is younger than
`minimumFetchInterval` (1 hour by default), so calling it often is cheap.

- The interval lives in memory: the first fetch after launch always goes
  out, and a new app version never waits for an old one's interval.
- A failed fetch does not start it.
- After a sign-in as another user, `fetch()` goes out even inside the
  interval.
- Calls that overlap share one request, so a fetch at startup and one on
  resume do not both go out.

## Offline and caching

- `initialize` loads the values activated last time from disk
  (`shared_preferences`), so the app starts with them offline. On the very
  first launch there are none, and the getters use the defaults.
- Only activated values are cached, and only resolved values: the rules
  never reach the device, not even its disk.
- The cache belongs to one Supabase project and one signed-in user. Values
  cached for another project (a debug environment switcher, white-label
  builds) or another user are never shown. No rule reads the user today, but
  user conditions
  ([#3](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/3))
  and rollouts
  ([#4](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/4))
  will, and the cache is ready for them.
- Storage errors never escape. If the store cannot be read, `initialize`
  starts from the defaults. If a write fails, `activate()` still makes the
  values active and returns `true`; they are just not cached for the next
  launch.
- `shared_preferences` is not encrypted, which is one more reason values
  must not be secret (see [Security model](#security-model)).

## Error handling

The getters, `initialize` and `activate()` do not throw. `fetch()` (and so
`fetchAndActivate()`) does, and a failed fetch never changes the active
values, so catching the error is all you need to do:

| Exception | When |
| --- | --- |
| `TimeoutException` | No answer within `fetchTimeout`. |
| A network error | Offline, DNS or TLS failures: what the HTTP client throws, usually `ClientException` from `package:http`. |
| `AuthException` | The session expired and could not be refreshed, for example offline. |
| `PostgrestException` | The database refused the call. Code `PGRST202` means `remote_config_fetch` does not exist: run the SQL file. |
| `FormatException` | The response is not what this client expects. Run the SQL file of the package version you installed. |

Catch them all when any failure means "keep going". Catch some by type when
you want to log them:

```dart
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:supabase_remote_config/supabase_remote_config.dart';

Future<void> refreshConfig(RemoteConfig config) async {
  try {
    await config.fetchAndActivate();
  } on TimeoutException {
    // Slow network: try again later.
  } on PostgrestException catch (error) {
    // A setup problem, not a network one.
    debugPrint('remote_config_fetch failed: ${error.code} ${error.message}');
  } catch (_) {
    // Offline, or a session that could not be refreshed.
  }
}
```

## Security model

What clients can and cannot do, with the anon or authenticated key:

- **They cannot read or write the tables.** Row level security is on with no
  policies, and `anon` and `authenticated` have no privileges on them.
- **They cannot evaluate rules directly.** `remote_config_rule_matches` is
  revoked from them.
- **They can call `remote_config_fetch`**, and get the resolved values for
  the context they send. Nothing else.

`remote_config_fetch` is a `security definer` function: it runs as its owner
so it can read the tables the caller cannot. Supabase's Security Advisor
flags it as a security definer function that `anon` can execute. That is
expected: it is the only way in, its only input is the context, and it
returns only values. It runs with an empty `search_path`, so objects a
caller creates cannot stand in for the ones it reads.

**The context is claimed by the client.** Platform, app version and locale
come from the device, and anyone with your anon key, which ships inside
the app, can call the function with any context. So:

- Treat every value as public. Never put a secret, an API key or a private
  URL in a parameter.
- Never gate anything sensitive on a condition. A platform condition decides
  which value a device gets; it does not stop anyone from asking for the
  other value. Enforce access with row level security on the data itself.
- A client can try contexts one by one and compare the values. That reveals
  values, never the rules.

The only thing the server can trust is the signed-in user in the JWT, and no
rule reads it yet.

**`service_role` has full access** to the tables and the function, for
server-side scripts: seeding, CI, edge functions. Its key bypasses row level
security, so it must never ship in an app.

Report a vulnerability privately, as
[SECURITY.md](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/SECURITY.md)
explains, not in a public issue.

## Compared with Firebase Remote Config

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

## FAQ

**Do I need `supabase_flutter`?** No. `initialize` takes a `SupabaseClient`
from [`supabase`](https://pub.dev/packages/supabase), the pure Dart client.
In a `supabase_flutter` app, `Supabase.instance.client` is that same class,
so pass it as it is.

**Which Flutter versions does it support?** Flutter 3.35 and newer. CI runs
the tests on 3.35.0, on the current stable and on beta.

**I changed a value and the app still shows the old one.** The app has to
fetch and then activate, and `fetch()` goes out at most once per
`minimumFetchInterval` (the first fetch after launch always does). While
you develop, drop the interval:

```dart
// kDebugMode is in package:flutter/foundation.dart.
minimumFetchInterval: kDebugMode ? Duration.zero : const Duration(hours: 1),
```

**Why does a getter return the default when the database has a value?** The
value is not active yet, or it has another type than the getter asks for:
`getInt` on a string, or on `2.5`. The database keeps each value to its
parameter's type, so the second happens when a type changed after the app
was built.

**Can users read my targeting rules?** No. Clients can only call
`remote_config_fetch`, which returns values. See
[Security model](#security-model).

**Can a value hold a secret?** No. Anyone with your anon key can fetch the
values for any context. Treat them as public.

**What happens when I delete a parameter?** The next `activate()` drops it
from the active values, and the getters return the default again.

**Can it force users to update?** It delivers the rule, not the screen: a
`min_app_version` string parameter and a version check in the app cover it.

**Is there an admin UI?** No. Supabase Studio is the editor: the Table
Editor for rows, the SQL editor for anything else.

**How do I test widgets that read flags?** A testing fake is planned
([#11](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/11)).
Until then, read the flags through a small class of your own that tests can
replace.

## Roadmap

The [0.1.0 plan](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/1)
tracks the work. None of this is available yet:

- **Conditions by app version, locale, user and date** —
  [#3](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/3).
- **Percentage rollouts** with a stable hash, so the same users stay in as
  the percentage grows —
  [#4](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/4).
- **A/B experiments** with weighted variants and exposure logging —
  [#5](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/5).
- **Live updates over Realtime**, so a kill switch reaches running apps in
  seconds —
  [#7](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/7).
- **A refresh when a time window starts or ends**, so a launch-day flag
  turns on on time —
  [#10](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/10).
- **A testing fake** for apps that read flags —
  [#11](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/11).
- After 0.1.0: **config history and rollback** —
  [#13](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/13).

## Contributing

Issues, questions and pull requests are welcome, and none of them has to be
perfect.
[CONTRIBUTING.md](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/CONTRIBUTING.md)
gets you from clone to a passing Dart and SQL test run in five minutes;
issues labelled
[`good first issue`](https://github.com/Franklyn-R-Silva/supabase_remote_config/labels/good%20first%20issue)
are a good place to start. Questions go to
[issues](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/new/choose),
and a blank one is fine. Please follow the
[Code of Conduct](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/CODE_OF_CONDUCT.md).

## License

[MIT](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/LICENSE) © Franklyn R. Silva
