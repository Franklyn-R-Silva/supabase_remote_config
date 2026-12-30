# Parameters, conditions and rules

A parameter has a default. A condition is a rule with a priority. A
conditional value is what a parameter becomes when a condition matches.
Worked setups are in [Recipes](recipes.md).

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
wins. It is checked at the end of each statement, so one update can shift or
swap priorities.

A check constraint also reads every rule when you save it: one that is built
wrong is refused, so a typo is caught here too. If you run the SQL file on a
project that already holds such a rule, it stops and names the conditions
instead of installing.

## Rules

A rule is a jsonb object with exactly one key:

| Rule | Matches when |
| --- | --- |
| `{"all": [rule, ...]}` | every rule in the list matches; `{"all": []}` matches every device |
| `{"any": [rule, ...]}` | at least one rule matches; `{"any": []}` never matches |
| `{"platform": {"in": ["android", "ios"]}}` | the device's platform is one of the strings |
| `{"app_version": {">=": "2.3.0"}}` | the app's version passes the comparison with the version; the operator is one of `=`, `!=`, `<`, `<=`, `>`, `>=` |
| `{"locale": {"in": ["pt-BR", "en"]}}` | the device's locale, or its language, is one of the tags: `en` matches `en-US` |
| `{"country": {"in": ["BR"]}}` | the region of the device's locale is one of the codes: `pt-BR` is `BR` |
| `{"user": {"in": ["<uuid>", ...]}}` | the signed-in user is one of these ids |
| `{"user_list": "beta_testers"}` | the signed-in user is in that list of `remote_config_user_lists` |
| `{"group": {"in": ["branch:9", "role:manager"]}}` | the signed-in user is in one of these groups, see [Groups](#groups) |
| `{"signed_in": true}` | someone is signed in, an anonymous sign-in included; `false` matches when nobody is |
| `{"time": {"after": "2026-12-24T00:00:00Z", "before": "2027-01-02T00:00:00Z"}}` | now is at or after `after` and before `before`; leave one out, not both |
| `{"rollout": {"salt": "new_ui", "percent": 10}}` | the user is in the first 10%, see [Rollouts](#rollouts) |
| `{"rollout": {"salt": "new_ui", "from": 50, "percent": 100}}` | the user is in the 50% to 100% slice, see [Rollouts](#rollouts) |

Combine them with `all` and `any`:

```sql
insert into remote_config_conditions (name, priority, rule)
values ('brazil_new_app', 20,
        '{"all": [{"country": {"in": ["BR"]}}, {"app_version": {">=": "2.3.0"}}]}');
```

A rule that is not in this table is refused when you save it, and it is false
if it is ever evaluated, so it cannot match every device by mistake. A rule
that needs something the client did not send, such as an `app_version` rule
and a context without one, is false too. The cost is that a typo in a value
fails quietly: platforms are compared exactly, so `iOS` is not `ios`. Test a
rule before you rely on it:

```sql
select remote_config_rule_matches('{"platform": {"in": ["ios"]}}', '{"platform": "ios"}');
-- true
```

The details:

- **Platform.** The client sends `android`, `ios`, `macos`, `windows`, `linux`,
  `fuchsia` or `web`. On the web it is always `web`, whatever the operating
  system.
- **App version.** It is the `appVersion` you pass to `initialize`. A version
  has one to four numbers separated by dots and compares number by number:
  `2.10.0` is above `2.9.0`, and a missing number is 0 (`2.3` is `2.3.0`).
  Anything after a `-` or `+` is ignored, so `2.3.0-beta.1` is `2.3.0`. A
  device that sends no version matches no `app_version` rule, `!=` included.
- **Locale and country.** The client sends the device locale as a language tag
  such as `pt-BR`. A tag with no region, `pt`, has no country. Case is ignored.
- **Users.** `user` ids must be uuids, as in Supabase Auth. `user_list` reads
  the table `remote_config_user_lists`, one row per list and user, which has
  no foreign key to `auth.users`: an id that is not a user matches nobody.
  If your users sign in with a third-party provider (Clerk, Auth0, Firebase)
  their id is not a uuid: `signed_in`, `group` and `rollout` work for them,
  `user` and `user_list` never match, since both hold uuids.

  ```sql
  insert into remote_config_user_lists (list, user_id)
  values ('beta_testers', '<user id>');
  ```

- **Time.** Bounds are ISO 8601 with an offset (`Z` or `+02:00`); one without
  it is refused, because it would depend on a time zone. Now is the database's
  clock, not the device's. A time window changes the values with no table
  changing, so `remote_config_fetch` also returns `next_change_at`, the
  nearest bound still to come, and apps that listen for updates fetch again
  then: see [live updates](client-api.md#live-updates).

### Who says what

| Rule | Read from | A client can fake it |
| --- | --- | --- |
| `platform`, `app_version`, `locale`, `country` | The context the client sends | Yes |
| `user`, `user_list`, `signed_in` | The JWT of the request, never the context | No |
| `group` | Your function, called with the id in the JWT | No |
| `time` | The database clock | No |
| `rollout` | The JWT for a signed-in user, else the context's `install_id` | Only when signed out |

See the [Security model](security.md).

## Groups

A `group` rule targets a role, a branch, a tenant or a plan that already lives
in your own tables, with no copy to keep in sync. The SQL file creates
`remote_config_user_groups`, which takes a user's id and returns the names of
their groups. It returns none until you replace it with one that reads your
tables:

```sql
create or replace function public.remote_config_user_groups(p_user_id text)
returns text[]
language sql
stable
set search_path = ''
as $$
  select coalesce(array_agg('role:' || m.role) || array_agg('branch:' || m.branch_id), '{}')
    from public.members m
   where m.user_id::text = p_user_id
$$;

select remote_config_user_groups('<user id>');
-- {role:manager,branch:9}
```

- **Names** are free text (`plan:pro`, `tenant:acme`) and case is ignored.
  The rule matches a user in at least one of its groups; for a user in both of
  two groups, put two `group` rules in an `all`.
- **Several rows per user.** The function above puts the roles and branches of
  all of a user's rows in one list, so staff in branch 9 who manage branch 10
  match both `branch:9` and `role:manager`. When the pair matters, return it as
  one more name, `array_agg('branch:' || m.branch_id || ':' || m.role)`, and
  test `branch:9:manager`.
- **The function** keeps its name, its argument and its return type. The id is
  text, the `sub` of the JWT, so it also works with third-party sign-ins. With
  an empty `search_path`, write the schema of each table. Running the SQL file
  again keeps your version.
- **Signed out**, the rule never matches and the function is not called.
- **An error in it** is a rule that does not match and a warning in the
  Postgres log. The fetch still answers. A statement timeout is the exception:
  it cancels the whole fetch.
- **Cost.** It runs once for each `group` test in your conditions, on every
  fetch, so index what it looks the user up by. For the function above that is
  the expression, because a plain index on a `uuid` column is not used:
  `create index on public.members ((user_id::text));`.
- **Live updates.** A change in your tables is not a config change: it makes no
  new version and sends no signal, so devices see it on their next fetch. If
  the apps that [listen](client-api.md#live-updates) need it at once, send the
  signal from a `security definer` trigger function on your table, knowing
  that it makes every one of them fetch:
  `perform realtime.send('{}', 'changed', 'remote_config', true);`.

What the function can read is in the [Security model](security.md). A worked
setup is in [Recipes](recipes.md#a-pilot-in-one-branch).

## Rollouts

A rollout turns a feature on for a share of your users, and the same users
keep it. Each user gets a bucket from 0 to 9999, made by hashing the `salt`
with their id (md5), and the rule matches when the bucket is below
`percent * 100`. So a user who is in at 10% is still in at 20%, and nobody
flips back and forth between sessions. The hash is md5 so that it never
changes between Postgres versions.

An optional `from`, a number from 0 to `percent` (0 if left out), turns the
rollout into a slice: the rule matches when the bucket is `from * 100` or more
and below `percent * 100`. Slices of one salt that do not overlap never share a
user, which is how [experiments](experiments.md) split users into variants.

The id is the signed-in user's, read from the JWT, so it follows the person
across devices. Signed out, it is the `install_id` the client sends: a random
id made on first launch and kept in `shared_preferences`, so it changes when
the app is reinstalled or its data is cleared. A user who signs in moves from
their install id to their user id, so they may be in or out of a rollout
after. With neither, the rule never matches, not even at 100%.

The `salt` names the rollout. Use one salt for the life of a rollout, and a
new one for the next rollout, so it does not pick the same users first. The
same salt on two conditions gives the same users, which lets you split them
into groups with `from`: see the [A/B recipe](recipes.md#an-ab-test). A
`percent` is a number from 0 to 100, and the finest step is 0.01. A rollout
built any other way is refused when you save the condition.

A signed-out client can send any `install_id` it likes, like any other
context value, so do not use a rollout to guard something sensitive (see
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
-- {"values": {"welcome_text": "Hello from your phone"}, "version": 3, "experiments": [], "next_change_at": null}

select remote_config_fetch('{"platform": "web"}');
-- {"values": {"welcome_text": "Hello from Supabase"}, "version": 3, "experiments": [], "next_change_at": null}
```

Beside `values`, the answer has the config `version`, which goes up with
every change ([History and rollback](history-and-rollback.md)),
`experiments`, the keys of the parameters marked as
[experiments](experiments.md), and `next_change_at`, the next moment a time
condition changes the values, or `null`. The values sit under their own key,
so a parameter can have any name, `version` included.
