# supabase_remote_config

Remote Config and feature flags for Flutter on Supabase: conditions, percentage rollouts, A/B tests and live updates over Realtime.

> **Status:** planning, not published yet. See the [0.1.0 plan](../../issues/1).

## Database

[`supabase/remote_config.sql`](supabase/remote_config.sql) is the database side. Run it in the SQL editor or as a migration; it is re-runnable. It adds:

| Object | What it is |
| --- | --- |
| `remote_config_parameters` | One row per parameter: `key`, `value_type` (`string`, `number`, `boolean` or `json`), `default_value` (jsonb) and `description`. |
| `remote_config_conditions` | One row per condition: `name`, `priority` (unique, higher wins) and `rule` (jsonb). |
| `remote_config_conditional_values` | The value a parameter takes when a condition matches. Its `value_type` must be the parameter's. |
| `remote_config_rule_matches(rule, context)` | Evaluates a rule: `all`, `any` and `{"platform": {"in": [...]}}`. Anything else is false. |
| `remote_config_fetch(context)` | `{key: value}` for every parameter: the value of the highest-priority matching condition, else the default. The only object `anon` and `authenticated` can use. |

A check constraint refuses any default or conditional value that does not fit the parameter's type. The tables have RLS on and no policies, so targeting rules never reach the device.

Tests: `tool/test_sql.sh` runs `supabase/test/remote_config_test.sql` on a throwaway Postgres 17 in Docker.

## License

[MIT](LICENSE)
