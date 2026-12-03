# supabase_remote_config example

A one-screen app that initializes `RemoteConfig`, fetches and activates the values for this device, and shows `welcome_text` with where it came from (`remote` or `defaults`).

## Run it

The platform runners are not checked in. From this `example/` directory, generate the ones you need once (`--empty` keeps `lib/main.dart` and adds no test), then run with your project's URL and anon key:

```sh
flutter create --empty --platforms=android,ios,web .
flutter run \
  --dart-define=SUPABASE_URL=https://<project-ref>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<anon-key>
```

Without those values, or without `remote_config_fetch` in the database, the fetch fails and the app shows the in-code default.
