# supabase_remote_config documentation

The [README](../README.md) is the tour. These pages are the reference: every
table, rule, option and error, and the reasoning behind the defaults.

| Page | What it covers |
|---|---|
| [Getting started](getting-started.md) | Installing, running the SQL in the SQL editor or as a migration, the first parameter |
| [Parameters, conditions and rules](rules.md) | Value types, conditions and priorities, every rule, rollouts, how a value is chosen |
| [Recipes](recipes.md) | A kill switch, a gradual rollout, a pilot in one branch, maintenance mode and an A/B test, as SQL and Dart to copy |
| [Experiments](experiments.md) | A/B variants with a rollout, the exposures the client logs, reading the results, cleanup |
| [The client API](client-api.md) | `RemoteConfig.initialize`, the getters, `getSource`, fetch and activate, when to fetch, the interval, live updates, testing with `FakeRemoteConfig` |
| [History and rollback](history-and-rollback.md) | Who changed what, `remote_config_rollback`, `history_keep`, what is not recorded |
| [Offline and caching](offline-and-caching.md) | What is cached, per project and user, and what happens when storage fails |
| [Error handling](error-handling.md) | Every exception `fetch()` throws, and what to do about it |
| [Security model](security.md) | What clients can and cannot do, the claimed context, `service_role` |
| [Coming from Firebase Remote Config](migrating-from-firebase.md) | The API side by side, how to switch, what is still missing |

Something missing or wrong? [Open an issue](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues)
— a page that says the wrong thing is a bug like any other.
