# The client API

## RemoteConfig.initialize

```dart
final config = await RemoteConfig.initialize(
  Supabase.instance.client,
  appVersion: '1.4.0',
  defaults: {'welcome_text': 'Hello'},
  minimumFetchInterval: const Duration(hours: 1),
  fetchTimeout: const Duration(seconds: 60),
);
```

| Parameter | Type | Default | Description |
| --- | --- | --- | --- |
| `client` | `SupabaseClient` | *required* | The client that calls `remote_config_fetch`. Its project and signed-in user decide which cache is used. |
| `appVersion` | `String` | *required* | Sent to the database as `app_version`. From `package_info_plus` or your build config. |
| `defaults` | `Map<String, Object?>` | `{}` | In-code values, used until a fetched value of the right type is active. |
| `minimumFetchInterval` | `Duration` | 1 hour | `fetch()` does nothing while the last successful fetch is younger. |
| `fetchTimeout` | `Duration` | 60 seconds | `fetch()` gives up and throws a `TimeoutException` after this long. |

`initialize` reads the disk cache and never touches the network.
`RemoteConfig` is a plain class, not a singleton: keep the instance it
returns and pass it where you need it.

## RemoteConfig

| Member | Returns | Description |
| --- | --- | --- |
| `fetch()` | `Future<void>` | Fetches this device's values and keeps them aside. See [Fetch and activate](#fetch-and-activate). |
| `activate()` | `Future<bool>` | Makes the fetched values the active ones and caches them. Returns whether the active values changed. |
| `fetchAndActivate()` | `Future<bool>` | `fetch()`, then `activate()`. Returns whether the active values changed. |
| `getBool(key)` | `bool` | See [Getters](#getters). |
| `getInt(key)` | `int` | |
| `getDouble(key)` | `double` | |
| `getString(key)` | `String` | |
| `getJson(key)` | `Object?` | |
| `getSource(key)` | `RemoteConfigSource` | Where `key`'s value comes from. |
| `onConfigUpdated` | `Stream<Set<String>>` | The keys whose fetched values differ from the active ones. See [Live updates](#live-updates). |

## Getters

Each getter returns the active value if it has the right type, else the
in-code default if that has the right type, else a zero value. They never
throw: a value someone changed in the database must not crash an app that
was built for the old one.

| Getter | Takes | Zero value |
| --- | --- | --- |
| `getBool` | a JSON boolean | `false` |
| `getInt` | a whole number, `20` or `20.0`; a fraction such as `2.5` falls back instead of being truncated | `0` |
| `getDouble` | any number; `20` becomes `20.0` | `0.0` |
| `getString` | a JSON string; a number is not converted | `''` |
| `getJson` | a JSON object or array, as an unmodifiable `Map` or `List` | `null` |

`getJson` hands out unmodifiable values, so code that reads a value cannot
change the active values by accident.

## RemoteConfigSource

| Value | Meaning |
| --- | --- |
| `RemoteConfigSource.remote` | The key is in the activated values. |
| `RemoteConfigSource.defaults` | The key is only in the in-code defaults. |
| `RemoteConfigSource.none` | Neither has it, so the getters return the zero value. |

## Fetch and activate

`fetch()` calls `remote_config_fetch` with this context and keeps the result
in memory:

```json
{"platform": "android", "app_version": "1.4.0", "locale": "pt-BR", "install_id": "9f2c…"}
```

`install_id` is 128 random bits, made once and kept in `shared_preferences`;
[rollouts](rules.md#rollouts) use it when nobody is signed in.

`activate()` makes the fetched values the active ones. The two are apart so
the app decides when values change: a screen does not switch texts or
features while someone is using it. `fetchAndActivate()` does both, for
when that does not matter.

Fetched values that were never activated stay in memory only. The next
launch starts from the last activated ones.

### When to fetch

**Before `runApp`**, as in the [quick start](getting-started.md#quick-start). The first frame
has fresh values, and the start waits for the network. That wait is at most
`fetchTimeout`, so lower it when you fetch here:

```dart
final config = await RemoteConfig.initialize(
  Supabase.instance.client,
  appVersion: '1.4.0',
  fetchTimeout: const Duration(seconds: 5),
);
```

**In the background.** The app starts at once on the cached values, and
picks up new ones when they arrive:

```dart
Future<void> refreshConfig() async {
  try {
    if (await config.fetchAndActivate()) {
      // New values are active: rebuild what reads them (setState, a
      // ChangeNotifier, your state management).
    }
  } catch (_) {
    // Keep the active values.
  }
}
```

Calling it again when the app comes back to the foreground (for example
with `AppLifecycleListener(onResume: refreshConfig)`) costs at most one
request per `minimumFetchInterval`.

### The fetch interval

`fetch()` does nothing while the last successful fetch is younger than
`minimumFetchInterval` (1 hour by default), so calling it often is cheap.

- The interval lives in memory: the first fetch after launch always goes
  out, and a new app version never waits for an old one's interval.
- A failed fetch does not start it.
- After a sign-in as another user, `fetch()` goes out even inside the
  interval.
- Calls that overlap share one request, so a fetch at startup and one on
  resume do not both go out.

## Live updates

`onConfigUpdated` is a `Stream<Set<String>>` of the keys whose fetched values
differ from the active ones. It fetches and does not activate: call
`activate()` when the app is ready. The first listener opens a private
Realtime channel and the last one to cancel leaves it, so an app that never
listens opens no socket. While someone listens, the client fetches again,
whatever `minimumFetchInterval` says, when:

- A config table changes. The database sends an empty "changed" signal, and
  the client waits a random 1 to 5 seconds.
- The app is shown again after being hidden.
- The channel joins after a join that failed, or again after the connection
  dropped, or when someone listens again after the last listener left, since
  a signal sent meanwhile never arrived.
- A time condition starts or ends. That changes the values with no table
  change, so there is no signal: `remote_config_fetch` also returns
  `next_change_at`, the nearest `after` or `before` still to come (UTC, or
  `null`), and the client fetches at that moment plus a random 0 to 60
  seconds, so that the devices do not all hit Postgres in the same second.
  It reveals only when something changes, not what. Each fetch replaces the
  pending one, and a wait longer than 24 hours is cut to 24, then the fetch
  there schedules what is left.

A refetch that fails is dropped without an error: the next signal or resume
tries again.

The database side is part of `supabase/remote_config.sql` and needs
Supabase Realtime, which Supabase projects have. A trigger sends the signal
on every change to a config table, and clients can receive it but not send
it. On a project set up before live updates, run the file again.

## Testing

`package:supabase_remote_config/testing.dart` has `FakeRemoteConfig`, a
`RemoteConfig` that keeps its values in memory and never touches the network
or the disk. Pass it where your code takes a `RemoteConfig`; the getters,
`getSource`, `fetch`, `activate` and `onConfigUpdated` behave as the real
ones do.

```dart
final config = FakeRemoteConfig(
  values: {'new_checkout': false},
  defaults: {'max_items': 20},
);
expect(config.getBool('new_checkout'), isFalse);

// The server changed: emits {'new_checkout'} on onConfigUpdated.
config.setValues({'new_checkout': true});
await config.activate();
expect(config.getBool('new_checkout'), isTrue);
```

`setValues` takes all the values the server would return, so a key left out
counts as removed. As with a live update, they wait for `activate()`.
