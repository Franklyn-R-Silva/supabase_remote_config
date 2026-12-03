# Changelog

## Unreleased

- `supabase/remote_config.sql`: tables for parameters, conditions and conditional values, and `remote_config_fetch(context)`, which resolves every parameter on the server and returns only `{key: value}` (#2).
- Flutter client: `RemoteConfig.initialize(client, appVersion:, defaults:)`, `fetch()`, `activate()` and `fetchAndActivate()`, typed getters that never throw, the value source, a minimum fetch interval, and the last activated values cached on disk so the app starts offline (#6).
