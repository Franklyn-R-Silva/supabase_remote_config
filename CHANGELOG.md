# Changelog

## 0.1.0-dev (unreleased)

- Flutter client: `RemoteConfig.initialize(client, appVersion:, defaults:)`, `fetch()`, `activate()` and `fetchAndActivate()`, typed getters that never throw, the value source, a minimum fetch interval, and the last activated values cached on disk so the app starts offline (#6).
- An example app in `example/` that fetches, activates and shows a value (#16).
