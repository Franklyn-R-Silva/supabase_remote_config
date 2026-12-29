# Experiments

An experiment gives two groups of users two values of one parameter, and
records who saw which, so you can compare them. The assignment is a
[rollout](rules.md#rollouts) rule, and the record is a table the client writes
to when the app reads the parameter.

## Set one up

Mark the parameter as an experiment, then add one condition per variant, with
the same `salt` and ranges that do not overlap:

```sql
insert into remote_config_parameters (key, value_type, default_value, experiment)
values ('checkout_button', 'string', '"Buy now"', true);

insert into remote_config_conditions (name, priority, rule) values
  ('checkout_control',   40, '{"rollout": {"salt": "checkout_button", "percent": 50}}'),
  ('checkout_treatment', 41, '{"rollout": {"salt": "checkout_button", "from": 50, "percent": 100}}');

insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value) values
  ('checkout_button', 'checkout_control',   'string', '"Buy now"'),
  ('checkout_button', 'checkout_treatment', 'string', '"Get it"');
```

A user's bucket (0 to 9999) comes from the salt and their id, so each user is
in exactly one of the two ranges: `from` is included, `percent` is not. The
ranges can leave a gap, say 0 to 10 and 10 to 20, and the users in the gap
get the default. So do users with no id at all (see [Rollouts](rules.md#rollouts)).

Keep the ranges and the salt for as long as the experiment runs: moving a
boundary moves users from one variant to the other. Use a new salt for the
next experiment, so that it does not split the same users the same way.

The app changes nothing. It reads the parameter as it reads any other:

```dart
final label = config.getString('checkout_button');
```

## What the client logs

The first time the app reads an experiment's key, with any getter, the client
queues the value it returned. A moment later it sends what is queued to
`remote_config_log_exposures`, with the install id, in calls of at most 50
experiments, the most the server takes. So:

- Only values from the server count. A key that is still on its in-code
  default (the server has not been fetched yet, or sent no value) is not
  logged.
- A value is logged once per user in a run of the app. After an `activate()`
  brings a new value, the next read logs that one. So does the first read
  after someone signs in, out, or as another user and their values are active,
  also when the value is the same: the server counts users, not values. Until
  then, the active values belong to the previous user, and reading them logs
  nothing.
- Reading is what counts, not fetching: a user who never gets to the screen is
  not an exposure.
- The call never fails a read. After a failed call, for example offline, the
  first read after the next fetch that succeeds logs the value again.
- `FakeRemoteConfig` logs nothing.

The server keeps one row per user, value and day. The user is the signed-in
user, else the install id. A call carries at most 50 experiments, and one user
or install logs at most 100 rows a day.

## Read the results

```sql
select * from remote_config_experiment_results
 where parameter_key = 'checkout_button';
-- parameter_key   | value       | units | exposures
-- checkout_button | "Buy now"   |  5120 |      9876
-- checkout_button | "Get it"    |  5098 |      9801
```

`units` is how many users or installs saw the value; `exposures` counts each
of them once per day. Only `service_role` can read the view and the table.

Conversions are your own events. Join them to `remote_config_exposures` in
SQL, where `unit` is the user id (as text) or the install id:

```sql
select e.value,
       count(distinct e.unit) as units,
       count(distinct o.user_id) as bought
  from remote_config_exposures e
  left join orders o on o.user_id::text = e.unit
 where e.parameter_key = 'checkout_button'
 group by e.value;
```

## Trust

`anon` can call `remote_config_log_exposures`, so anyone with your anon key
can log exposures. The server limits what they can do:

- It keeps only a value the parameter can have, its default or one of its
  conditional values, so nobody can invent a value. The check is against the
  current config: a value you have since changed or removed is dropped, so an
  old cached value is not counted after you edit the experiment.
- A user or install logs at most 100 rows a day, and the rest are skipped.
  A row is one value of one experiment, so a real app stays far below it.

But the install id comes from the call, so anyone can still log a real value
for any number of made-up install ids, and so skew the counts or add rows. Only
a signed-in user's id is safe: it comes from the JWT. Use the numbers to choose
between variants, not to bill or to prove anything.

## Clean up

Exposures older than `exposures_keep_days` days (90 by default, a column of
`remote_config_settings`) are deleted by `remote_config_prune_exposures()`,
which returns how many rows it deleted. Where `pg_cron` is installed, the
script schedules it daily as the job `remote_config_prune_exposures`, and
running the script again replaces that job. Without `pg_cron`, call it
yourself, from a scheduled function or by hand:

```sql
update remote_config_settings set exposures_keep_days = 30;  -- optional
select remote_config_prune_exposures();
```

If you install `pg_cron` later, run the script again to schedule the job. Only
`service_role` can call the function or change the setting.

To end an experiment, set `experiment` to `false`, delete its conditions, and
keep or delete its rows: deleting a parameter does not delete its results.
