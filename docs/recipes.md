# Recipes

Short, copy-pasteable setups. Each one is SQL for the SQL editor plus the
Dart that reads it. They assume the [database setup](getting-started.md#database-setup)
is done and `config` is the `RemoteConfig` you got from `initialize`.

`priority` is unique across all conditions, so if a number below is taken,
pick another. The names and keys are yours to change.

- [A kill switch](#a-kill-switch)
- [A gradual rollout](#a-gradual-rollout)
- [Maintenance mode](#maintenance-mode)
- [An A/B test](#an-ab-test)

## A kill switch

A boolean that is on by default. Set it to `false` to turn the feature off for
everyone.

```sql
insert into remote_config_parameters (key, value_type, default_value, description)
values ('payments_enabled', 'boolean', 'true', 'Kill switch for payments');

-- The day it breaks:
update remote_config_parameters set default_value = 'false'
 where key = 'payments_enabled';
```

```dart
final config = await RemoteConfig.initialize(
  client,
  appVersion: '1.4.0',
  // Without this, the getter is false until the first fetch: feature off.
  defaults: {'payments_enabled': true},
);

if (config.getBool('payments_enabled')) {
  // Show the pay button.
}
```

Apps pick the change up on their next fetch. To reach apps that are open now,
listen for [live updates](client-api.md#live-updates) and activate:

```dart
config.onConfigUpdated.listen((_) async {
  if (await config.activate()) {
    // Rebuild what reads the flags.
  }
});
```

**Off on one platform only.** Keep the default and override it where the bug
is:

```sql
insert into remote_config_conditions (name, priority, rule)
values ('android', 20, '{"platform": {"in": ["android"]}}');

insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
values ('payments_enabled', 'android', 'boolean', 'false');
```

Flipped the wrong switch? [Roll back](history-and-rollback.md).

## A gradual rollout

Show the new home to 5% of users, then widen it. A user who is in at 5% is
still in at 25%, because the [rollout rule](rules.md#rollouts) hashes the
`salt` with the user's id.

```sql
insert into remote_config_parameters (key, value_type, default_value)
values ('new_home', 'boolean', 'false');

insert into remote_config_conditions (name, priority, rule)
values ('new_home_rollout', 30, '{"rollout": {"salt": "new_home", "percent": 5}}');

insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
values ('new_home', 'new_home_rollout', 'boolean', 'true');

-- Widen it:
update remote_config_conditions
   set rule = '{"rollout": {"salt": "new_home", "percent": 25}}'
 where name = 'new_home_rollout';

-- Done: everyone gets it, and the rollout is no longer needed. Deleting
-- the condition deletes its conditional values.
update remote_config_parameters set default_value = 'true' where key = 'new_home';
delete from remote_config_conditions where name = 'new_home_rollout';
```

To stop, set `percent` to 0. In the app, nothing changes between 5% and 100%:

```dart
config.getBool('new_home'); // defaults: {'new_home': false}
```

Keep the same `salt` for the whole rollout, and use another for the next one.

## Maintenance mode

A flag you can turn on by hand, and a time window that turns it on by itself.
Times need an offset (`Z` or `+02:00`) and are read on the database clock.

```sql
insert into remote_config_parameters (key, value_type, default_value, description)
values ('maintenance', 'boolean', 'false', 'Show the maintenance screen');

-- Planned: on from 02:00 to 04:00 UTC.
insert into remote_config_conditions (name, priority, rule)
values ('maintenance_window', 40,
        '{"time": {"after": "2026-12-24T02:00:00Z", "before": "2026-12-24T04:00:00Z"}}');

insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
values ('maintenance', 'maintenance_window', 'boolean', 'true');

-- Unplanned: on now, off when you set it back to 'false'.
update remote_config_parameters set default_value = 'true' where key = 'maintenance';
```

```dart
if (config.getBool('maintenance')) {
  // Show the maintenance screen instead of the app.
}
```

No table changes when the window starts or ends, so there is no change signal.
Instead `remote_config_fetch` returns `next_change_at`, and an app that listens
to `onConfigUpdated` fetches again then, up to a minute late. Apps that do
not listen see it on their next fetch. See
[live updates](client-api.md#live-updates).

For a message, add a `string` parameter and give it a conditional value on the
same condition.

## An A/B test

Two `rollout` conditions with the same salt and adjacent `from` and `percent`
ranges split users into groups that never overlap: control gets the buckets
from 0% up to 50%, treatment from 50% up to 100%. `from` is included and
`percent` is not, so no user is in both. The ranges do not depend on priority.
`experiment` marks the parameter, so the client logs which value each user
sees.

```sql
insert into remote_config_parameters (key, value_type, default_value, experiment)
values ('checkout_variant', 'string', '"control"', true);

insert into remote_config_conditions (name, priority, rule) values
  ('checkout_control',   51, '{"rollout": {"salt": "checkout_test", "percent": 50}}'),
  ('checkout_treatment', 50, '{"rollout": {"salt": "checkout_test", "from": 50, "percent": 100}}');

insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value) values
  ('checkout_variant', 'checkout_control',   'string', '"control"'),
  ('checkout_variant', 'checkout_treatment', 'string', '"treatment"');
```

```dart
config.getString('checkout_variant'); // 'control' or 'treatment'
```

Each user keeps the same group. Do not change the `salt` or the ranges while
the test runs, or users move between groups. A user with no id at all (signed
out, and no install id sent) is in neither range and gets the default. To
compare a variant with a smaller share, leave a gap: 0 to 10 and 10 to 20, with
everyone else on the default. Reading the results is in
[Experiments](experiments.md).
