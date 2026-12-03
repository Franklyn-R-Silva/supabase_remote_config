# Changelog

## 0.1.0-dev (unreleased)

- `supabase/remote_config.sql`: tables for parameters, conditions and conditional values, and `remote_config_fetch(context)`, which resolves every parameter on the server and returns only `{key: value}` (#2).
- Flutter client: `RemoteConfig.initialize(client, appVersion:, defaults:)`, `fetch()`, `activate()` and `fetchAndActivate()`, typed getters that never throw, the value source, a minimum fetch interval, and the last activated values cached on disk so the app starts offline (#6).
- An example app in `example/` that fetches, activates and shows a value (#16).
- `remote_config_fetch` also returns `next_change_at`, the nearest time-window start or end still to come, and clients that listen to `onConfigUpdated` fetch again then, up to a minute late so that devices do not all fetch at once (#10).
