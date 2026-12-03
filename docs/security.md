# Security model

What clients can and cannot do, with the anon or authenticated key:

- **They cannot read or write the tables.** Row level security is on with no
  policies, and `anon` and `authenticated` have no privileges on them.
- **They cannot evaluate rules directly.** `remote_config_rule_matches` is
  revoked from them.
- **They can call `remote_config_fetch`**, and get the resolved values for
  the context they send.
- **They can call `remote_config_log_exposures`**, which records that a user
  or install saw a value of an experiment. It writes, never reads, and takes
  the value and the install id from the caller, so the counts can be forged
  (see [Experiments](experiments.md#trust)). Nothing else.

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
