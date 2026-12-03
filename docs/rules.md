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
