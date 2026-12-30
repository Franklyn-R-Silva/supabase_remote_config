# Changelog

## 0.2.0

The new rule needs `supabase/remote_config.sql` from `v0.2.0` run again on each project; it keeps your rows, version and history. The Dart API is the same as in 0.1.3.

### New features

- Conditions by group: `{"group": {"in": ["branch:9"]}}` matches a role, a branch, a tenant or a plan that lives in the app's own tables. `remote_config_user_groups(user_id)`, a function you replace with your own, says which groups the signed-in user is in, ids of third-party sign-ins included (#93).

## 0.1.3

Client only: `supabase/remote_config.sql` is the same as in `v0.1.2`.

- Live updates: listening to `onConfigUpdated` again after the last listener left fetches once the channel joins, so a change made while nobody listened is no longer missed (#86).
- Experiments: a value whose log failed, for example because the app started offline, is logged by the first read after the next successful fetch. It used to wait for a new value or the next launch (#88).
- Experiments: with more than 50 values to log, the calls still to go out when another user signs in are dropped. They used to be counted for the new user (#89).

## 0.1.2

The SQL fix needs `supabase/remote_config.sql` from `v0.1.2` run again on each project; it keeps your rows, version and history.

- Changing many config rows in one statement, such as importing a user list, no longer takes quadratic time: 4,000 rows took over 15 seconds, enough to hit a statement timeout, and now take about 0.2 (#83).
- `minimumFetchInterval` counts the time an Android device sleeps. It used to stand still then, so an app resumed hours later could skip the fetch (#83).
- Live updates: a change signal that comes while a fetch is in flight fetches again after it. That fetch may have read the values before the change, and the change was then missed until the next signal or resume (#83).
- After `activate()` drops the values of a user who signed out, `fetch()` goes out if the same user signs in again, also inside `minimumFetchInterval`. They used to stay on the old values until it passed (#83).

## 0.1.1

The SQL fixes need `supabase/remote_config.sql` from `v0.1.1` run again on each project; it keeps your rows, version and history.

- Experiments: an exposure is logged once per value and user, not once per value for the run. A user who signs in, or signs in as another user, is logged for the same variant, and a value fetched for the previous user is no longer logged for the new one (#62).
- Experiments: exposures are sent in calls of at most 50, the most `remote_config_log_exposures` takes. An app that read more in one turn had the whole call refused and lost (#63).
- A second `RemoteConfig.initialize` in the same run keeps the install id when the store cannot be read, so rollouts and exposures do not change user in the middle of a run (#64).
- Live updates: the channel's first successful join refetches when an earlier join failed or timed out, as every later join does, so a change made while the app started offline is not missed (#65).
- `remote_config_rollback` restores a table you recorded yourself that has a `generated always as identity` or a stored generated column: generated columns are computed again, and an identity column gets its old value back, where it used to raise (#67).
- Live updates are installed only where Realtime has `realtime.send` and `realtime.topic()` as well as `realtime.messages`; with an older Realtime that lacks `send`, every write to a config table used to fail (#68).
- `remote_config_log_exposures`: a row already logged today no longer uses up the room that is left under the 100 rows a day, so a new row of the same batch is no longer skipped (#69).
- History is written with the time zone UTC, so `remote_config_rollback` matches the copies of a recorded table with a `timestamptz` column whatever the time zone of the sessions that changed it; it used to restore a wrong row or fail (#70).
- `service_role` has no EXECUTE on `remote_config_rule_matches`, `remote_config_user_id`, `remote_config_record_history` and `remote_config_notify_changed` in a project with the older default grants either, as in a project without them (#72).
- The example answer of `remote_config_fetch` in the header of `supabase/remote_config.sql` lists the keys in the order the database prints them (#73).
- `remote_config_log_exposures` logs a `json` experiment value of any size. A value over about 2.7 KB did not fit the unique key of `remote_config_exposures` and made the call, and the whole batch, raise; the key is now a unique index on the md5 of the value, with no column changed, and the script moves a 0.1.0 install to it (#75).

## 0.1.0

- `supabase/remote_config.sql`: tables for parameters, conditions and conditional values, and `remote_config_fetch(context)`, which resolves every parameter on the server and returns only the values, as `{"values": {key: value}}` (#2).
- Flutter client: `RemoteConfig.initialize(client, appVersion:, defaults:)`, `fetch()`, `activate()` and `fetchAndActivate()`, typed getters that never throw, the value source, a minimum fetch interval, and the last activated values cached on disk so the app starts offline (#6).
- An example app in `example/` that fetches, activates and shows a value (#16).
- Conditions by app version, locale, country, signed-in user, user list, sign-in state and date: the rules `app_version`, `locale`, `country`, `user`, `user_list`, `signed_in` and `time`, beside `platform`, `all` and `any`. A rule built wrong is refused when you save it, and one that needs something the client did not send never matches (#3).
- Live updates: `RemoteConfig.onConfigUpdated`, opt-in, emits the keys whose fetched values differ from the active ones. The database sends an empty private Realtime broadcast when a config table changes, and listening apps fetch again after a random 1 to 5 seconds when the app is shown again, and when the channel joins again after the connection dropped (#7).
- Config history and rollback: every change to the config tables is recorded with who made it and when, `remote_config_fetch` returns the config `version`, and `remote_config_rollback(version)` restores an earlier one, for `service_role` only. `history_keep` is how many versions are kept (#13).
- Percentage rollouts: the rule `{"rollout": {"salt": "...", "percent": 10}}` buckets users with a stable md5 hash of the signed-in user, or of an install id the client makes once and sends, so raising the percent keeps the users who were in (#4).
- `FakeRemoteConfig` in `package:supabase_remote_config/testing.dart`: an in-memory `RemoteConfig` for tests of apps that read flags, with `setValues` to change them and emit `onConfigUpdated` (#11).
- A/B experiments: `{"rollout": {"salt": "...", "from": 50, "percent": 100}}` slices the rollout hash into variants, a parameter marked `experiment` is listed in `remote_config_fetch`'s `experiments`, and the client logs the value an app reads, batched and once per value, through `remote_config_log_exposures` into `remote_config_exposures`, counted by the view `remote_config_experiment_results`. It keeps only values the parameter can have and at most 100 rows per user a day, and `remote_config_prune_exposures()` deletes rows older than `exposures_keep_days` (90), scheduled daily where pg_cron exists (#5).
- `remote_config_fetch` also returns `next_change_at`, the nearest time-window start or end still to come, and clients that listen to `onConfigUpdated` fetch again then, up to a minute late so that devices do not all fetch at once (#10).
- SQL fixes: a JWT whose `sub` is not a uuid (Clerk, Auth0, Firebase) no longer makes `remote_config_fetch`, a config write or `remote_config_log_exposures` raise (#46); writers take the version row before any row, so concurrent transactions no longer deadlock on it (#47), and a recorded table now takes a second, statement-level trigger; `remote_config_rollback` restores only the columns the history rows have, so it works after a column was added (#48).
