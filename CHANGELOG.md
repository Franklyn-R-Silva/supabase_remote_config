# Changelog

## 0.1.0-dev (unreleased)

- `supabase/remote_config.sql`: tables for parameters, conditions and conditional values, and `remote_config_fetch(context)`, which resolves every parameter on the server and returns only the values, as `{"values": {key: value}}` (#2).
- Flutter client: `RemoteConfig.initialize(client, appVersion:, defaults:)`, `fetch()`, `activate()` and `fetchAndActivate()`, typed getters that never throw, the value source, a minimum fetch interval, and the last activated values cached on disk so the app starts offline (#6).
- An example app in `example/` that fetches, activates and shows a value (#16).
- Conditions by app version, locale, country, signed-in user, user list, sign-in state and date: the rules `app_version`, `locale`, `country`, `user`, `user_list`, `signed_in` and `time`, beside `platform`, `all` and `any`. A rule built wrong is refused when you save it, and one that needs something the client did not send never matches (#3).
- Live updates: `RemoteConfig.onConfigUpdated`, opt-in, emits the keys whose fetched values differ from the active ones. The database sends an empty private Realtime broadcast when a config table changes, and listening apps fetch again after a random 1 to 5 seconds and when the app is shown again (#7).
- Config history and rollback: every change to the config tables is recorded with who made it and when, `remote_config_fetch` returns the config `version`, and `remote_config_rollback(version)` restores an earlier one, for `service_role` only. `history_keep` is how many versions are kept (#13).
- Percentage rollouts: the rule `{"rollout": {"salt": "...", "percent": 10}}` buckets users with a stable md5 hash of the signed-in user, or of an install id the client makes once and sends, so raising the percent keeps the users who were in (#4).
- `FakeRemoteConfig` in `package:supabase_remote_config/testing.dart`: an in-memory `RemoteConfig` for tests of apps that read flags, with `setValues` to change them and emit `onConfigUpdated` (#11).
- `remote_config_fetch` also returns `next_change_at`, the nearest time-window start or end still to come, and clients that listen to `onConfigUpdated` fetch again then, up to a minute late so that devices do not all fetch at once (#10).
- SQL fixes: a JWT whose `sub` is not a uuid (Clerk, Auth0, Firebase) no longer makes `remote_config_fetch` or a config write raise (#46); writers take the version row before any row, so concurrent transactions no longer deadlock on it (#47), and a recorded table now takes a second, statement-level trigger; `remote_config_rollback` restores only the columns the history rows have, so it works after a column was added (#48).
