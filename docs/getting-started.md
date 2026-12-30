# Getting started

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
below, replace `main` with its tag, such as `v0.1.3`.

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

Check it worked in the SQL editor. With no parameters yet, the values are
empty:

```sql
select remote_config_fetch('{}');
-- {"values": {}, "version": 0, "experiments": [], "next_change_at": null}
```

`version` is the config version, which goes up with every change,
`experiments` lists the parameters that are [A/B experiments](experiments.md),
and `next_change_at` is the next moment a time condition changes the values.

What the file creates:

| Object | What it is |
| --- | --- |
| `remote_config_parameters` | One row per parameter: `key`, `value_type`, `default_value` (jsonb) and `description`. |
| `remote_config_conditions` | One row per condition: `name`, `priority` (unique, higher wins) and `rule` (jsonb). |
| `remote_config_conditional_values` | The value a parameter takes when a condition matches. |
| `remote_config_user_lists` | One row per list and user, for the `user_list` rule. |
| `remote_config_settings`, `remote_config_history` | The config version, how much history to keep, and every change to the tables above. See [History and rollback](history-and-rollback.md). |
| `remote_config_rule_matches(rule, context)` | Evaluates one rule. Only the database can call it. |
| `remote_config_user_groups(user_id)` | The groups of a user, for the `group` rule. Yours to replace: see [Groups](rules.md#groups). Only the database can call it. |
| `remote_config_rollback(version)`, `remote_config_prune_history()` | Restore an earlier version, and trim the history. `service_role` only. |
| `remote_config_exposures`, `remote_config_experiment_results` | Which user or install saw which value of an experiment, and a view that counts them. `service_role` only. See [Experiments](experiments.md). |
| `remote_config_prune_exposures()` | Deletes old exposures. `service_role` only. |
| `remote_config_log_exposures(exposures, install_id)` | Records the values an app showed for experiments. With `remote_config_fetch`, the only objects clients can call. |
| `remote_config_fetch(context)` | Resolves every parameter for a context. |

It also installs the triggers that record the history, and, where Supabase
Realtime exists, the ones that send the signal for
[live updates](client-api.md#live-updates).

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
