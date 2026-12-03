# Parameters, conditions and rules

A parameter has a default. A condition is a rule with a priority. A
conditional value is what a parameter becomes when a condition matches.

## Parameters

| `value_type` | `default_value` examples | Read with |
| --- | --- | --- |
| `string` | `'"Hello"'` | `getString` |
| `number` | `'20'`, `'0.5'` | `getInt`, `getDouble` |
| `boolean` | `'true'` | `getBool` |
| `json` | `'{"color": "blue"}'`, `'[1, 2, 3]'` | `getJson` |

A check constraint refuses a value that does not fit the type, JSON `null`
included, so a typo is caught when you save it and not on the device.

## Conditions

```sql
insert into remote_config_conditions (name, priority, rule)
values ('mobile', 10, '{"platform": {"in": ["android", "ios"]}}');
```

`priority` is unique, so two matching conditions never tie: the higher one
wins.

## Rules

A rule is a jsonb object with exactly one key:

| Rule | Matches when |
| --- | --- |
| `{"platform": {"in": ["android", "ios"]}}` | the device's platform is one of the strings |
| `{"all": [rule, ...]}` | every rule in the list matches; `{"all": []}` matches every device |
| `{"any": [rule, ...]}` | at least one rule matches; `{"any": []}` never matches |
| `{"rollout": {"salt": "new_ui", "percent": 10}}` | the device is in the first 10% of users, see [Rollouts](#rollouts) |
| `{"rollout": {"salt": "new_ui", "from": 50, "percent": 100}}` | the device is in the 50% to 100% slice of users, see [Rollouts](#rollouts) |
| anything else | never |

The header of `supabase/remote_config.sql` lists every rule, the ones on app
version, locale, country, user and date included.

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

## Rollouts

A rollout turns a feature on for a share of your users, and the same users
keep it. Each user gets a bucket from 0 to 9999, made by hashing the `salt`
with their id (md5), and the rule matches when the bucket is below
`percent * 100`. So a user who is in at 10% is still in at 20%, and nobody
flips back and forth between sessions. An optional `from`, a number from 0 to
`percent` (0 if left out), turns the rollout into a slice: the rule matches
when the bucket is `from * 100` or more and below `percent * 100`. Slices of
one salt that do not overlap never share a user, which is how
[experiments](experiments.md) split users into variants.

The id is the signed-in user's, read from the JWT, so it follows the person
across devices. Signed out, it is the `install_id` the client sends: a random
id made on first launch and kept in `shared_preferences`, so it changes when
the app is reinstalled or its data is cleared. With neither, the rule never
matches, not even at 100%.

The `salt` names the rollout. Use one salt for the life of a rollout, and a
new one for the next rollout, so it does not pick the same users first. A
`percent` is a number from 0 to 100, and the finest step is 0.01. A rollout
built any other way is refused when you save the condition.

A client can send any `install_id` it likes, like any other context value,
so do not use a rollout to guard something sensitive (see
[Security model](security.md)).

## Conditional values

```sql
insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
values ('welcome_text', 'mobile', 'string', '"Hello from your phone"');
```

`value_type` repeats the parameter's type, so a plain check constraint can
see it; a wrong one is a foreign key error. Deleting a parameter or a
condition deletes its conditional values.

## How a value is chosen

For each parameter, `remote_config_fetch` takes the value of the
highest-priority matching condition that has one, else the default:

```sql
select remote_config_fetch('{"platform": "ios"}');
-- {"values": {"welcome_text": "Hello from your phone"}}

select remote_config_fetch('{"platform": "web"}');
-- {"values": {"welcome_text": "Hello from Supabase"}}
```

## Examples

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

**A gradual rollout.** Show the new home to 5% of users, then widen it. The
users in at 5% stay in:

```sql
insert into remote_config_parameters (key, value_type, default_value)
values ('new_home', 'boolean', 'false');

insert into remote_config_conditions (name, priority, rule)
values ('new_home_rollout', 30, '{"rollout": {"salt": "new_home", "percent": 5}}');

insert into remote_config_conditional_values (parameter_key, condition_name, value_type, value)
values ('new_home', 'new_home_rollout', 'boolean', 'true');

update remote_config_conditions
   set rule = '{"rollout": {"salt": "new_home", "percent": 25}}'
 where name = 'new_home_rollout';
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
