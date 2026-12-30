# History and rollback

Every change to the config is recorded, so you can see who changed what and
go back to an earlier version. It is on once the SQL file has run: there is
nothing to switch on and nothing to add to the app.

## What is recorded

A trigger on `remote_config_parameters`, `remote_config_conditions`,
`remote_config_conditional_values` and `remote_config_user_lists` writes one
row to `remote_config_history` for each row that an insert, update or delete
changes:

| Column | What it holds |
| --- | --- |
| `version` | The config version the change belongs to. |
| `table_name`, `operation` | The table, and `INSERT`, `UPDATE` or `DELETE`. |
| `old_row`, `new_row` | The whole row before and after, as jsonb. `null` for the side that does not exist. |
| `changed_by` | The signed-in user's id (the `sub` of the JWT, whatever its shape) if there is one, else the database role, such as `postgres` or `service_role`. |
| `changed_at` | When. |

**The version** is a counter in `remote_config_settings`. It goes up by one for
each transaction that changes a config table, so statements run between
`begin;` and `commit;` share a version, and a version is never half applied.
`remote_config_fetch` returns it next to the values:

```sql
select remote_config_fetch('{"platform": "ios"}');
-- {"values": {...}, "version": 3, "experiments": [], "next_change_at": null}
```

An update that changes nothing is not a version, and a change the database
refuses leaves no version and no history.

**Writers take turns.** A statement that changes a config table first locks the
version row, before it locks any row, so two transactions that change the
config never deadlock on it, and versions follow commit order. The lock is held
until the transaction commits, so keep a transaction that changes the config
short.

To see what changed lately, as `service_role` or in the SQL editor:

```sql
select version, table_name, operation, changed_by, changed_at
  from remote_config_history
 order by id desc
 limit 20;
```

## Roll back

```sql
select remote_config_rollback(41);
```

This restores every config table to how it was after version 41, in one
transaction, and returns the new version. Then:

- **The rollback is a version too.** History is never rewritten, so rolling
  back to the version just before the rollback undoes it.
- **Nothing to undo** returns the current version and makes no new one.
- **A version outside the history** raises an error (SQLSTATE `22023`) that
  names the range you can use. Version 0 is the config as it was when the
  history was installed: empty on a new project.
- **A column added later** to a recorded table is not restored. A rollback to a
  version from before the column came brings back the other columns only: a
  row it inserts gets the column's default, and a row it updates in place
  keeps its value (tables that other tables reference are updated in place,
  the others are deleted and inserted again).
- **Apps hear about it.** The rollback changes tables like any edit, so on
  Supabase, apps that listen for [live updates](client-api.md#live-updates)
  fetch again.

Only server code can roll back: `service_role` (with its secret key, never in
an app) or you in the SQL editor. `anon` and `authenticated` can neither call
it nor read the history. From server code, with a client made from the
`service_role` key:

```dart
await serviceClient.rpc('remote_config_rollback', params: {'p_version': 41});
```

## How much is kept

`history_keep` in `remote_config_settings` is how many versions stay in the
history, 100 by default. Older ones are deleted after each change, and a
version older than that cannot be restored. To keep more:

```sql
update remote_config_settings set history_keep = 500;
```

Lowering it prunes nothing by itself. Run `select remote_config_prune_history();`
to apply it now: it returns how many history rows it deleted. It is
`service_role` only too. `history_keep` and `exposures_keep_days` (see
[Experiments](experiments.md#clean-up)) are the only things in
`remote_config_settings` that `service_role` can change, so server code
cannot edit the version or the history by hand.

## What is not recorded

- **`truncate`.** Use `delete` instead.
- **[`remote_config_user_groups`](rules.md#groups).** It is a function, not a
  row: a rollback leaves it as it is. After renaming a group in it, a rollback
  brings back rules with the old name, and they match nobody.
- **The rows that were there before the history was installed,** on a project
  that already had config. Version 0 is what they were then.
- **A table you add yourself,** unless you record it. Once it exists and has a
  primary key (create it after the tables it references, and name no schema
  but `public`), add both triggers: the first makes writers take turns, the
  second records.

  ```sql
  create trigger remote_config_lock before insert or update or delete
    on public.my_table for each statement execute function public.remote_config_record_history();
  create trigger remote_config_history after insert or update or delete
    on public.my_table for each row execute function public.remote_config_record_history();
  ```

  A table that has only the second trigger is recorded and rolled back all the
  same, but is not covered by the lock above: add the first one.
