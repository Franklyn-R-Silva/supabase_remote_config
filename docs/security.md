# Security model

What clients can and cannot do, with the anon or authenticated key:

- **They cannot read or write the tables.** Row level security is on with no
  policies, and `anon` and `authenticated` have no privileges on them.
- **They cannot read the history or roll back.** The change history,
  `remote_config_settings`, `remote_config_rollback` and
  `remote_config_prune_history` are for `service_role` only
  ([History and rollback](history-and-rollback.md)).
- **They cannot read the exposures.** `remote_config_exposures`,
  `remote_config_experiment_results` and `remote_config_prune_exposures` are
  for `service_role` only ([Experiments](experiments.md)).
- **They cannot evaluate rules directly**, or ask for anyone's groups.
  `remote_config_rule_matches` and `remote_config_user_groups` are revoked
  from them.
- **They can call `remote_config_fetch`**, and get the resolved values for
  the context they send, with the config version and `next_change_at`.
- **They can call `remote_config_log_exposures`**, which records that a user
  or install saw a value of an experiment. It writes, never reads, keeps only
  values the parameter can have and at most 100 rows per user a day, and takes
  the install id from the caller, so the counts can still be forged (see
  [Experiments](experiments.md#trust)).
- **They can receive the "changed" signal and cannot send it.** For
  [live updates](client-api.md#live-updates), a Realtime policy lets `anon`
  and `authenticated` listen on the private `remote_config` topic, and there is
  no policy to send on it, so no one can fake the signal. It is empty: no
  config travels over the socket.

Nothing else is open to them.

`remote_config_fetch` is a `security definer` function: it runs as its owner
so it can read the tables the caller cannot. Supabase's Security Advisor
flags it as a security definer function that `anon` can execute. That is
expected: it is the only way to read the config, its only input is the
context, and it returns only values. It runs with an empty `search_path`, so objects a
caller creates cannot stand in for the ones it reads.

**The context is claimed by the client.** Platform, app version, locale and
the install id come from the device, and anyone with your anon key, which
ships inside the app, can call the function with any context. So:

- Treat every value as public. Never put a secret, an API key or a private
  URL in a parameter.
- Never gate anything sensitive on a condition. A platform condition decides
  which value a device gets; it does not stop anyone from asking for the
  other value. Enforce access with row level security on the data itself.
- A client can try contexts one by one and compare the values. That reveals
  values, never the rules. The one thing about them that it sees is
  `next_change_at`, the nearest time bound to come across all conditions,
  whoever they target. It says when, never what.

What the server can trust is the signed-in user in the JWT and its own clock.
The rules `user`, `user_list`, `group` and `signed_in` read the user from the JWT
(its `sub` claim), never from the context, so a client cannot sign itself in by
sending an id. The rule `time` reads the database clock. A `rollout` reads the
JWT for a signed-in user, and the context's `install_id` for everyone else, so
a signed-out client can choose its own bucket. Even so, treat a condition as
targeting, not access control: enforce access with row level security on the
data itself.

**`remote_config_user_groups` is your code, run with the owner's rights.** The
[`group` rule](rules.md#groups) calls it inside `remote_config_fetch`, so it can
read every table the owner can (on Supabase, the `postgres` role), row level
security included: a policy on your table does not filter what it sees. It
receives only the id from the JWT, so a client cannot claim a group, and what
it returns is compared with the rules and never sent to the device. Keep it to
reading the groups of that one id, with an empty `search_path`. Only the
database can call it: the SQL file revokes it from `anon`, `authenticated` and
`service_role`, and `create or replace` keeps it that way. If you drop it and
create it again, run the SQL file again.

**`service_role` has full access** to the tables and the function, for
server-side scripts: seeding, CI, edge functions. It can also read the
history, roll back and prune. Its key bypasses row level security, so it must
never ship in an app.

Report a vulnerability privately, as
[SECURITY.md](https://github.com/Franklyn-R-Silva/supabase_remote_config/blob/main/SECURITY.md)
explains, not in a public issue.
