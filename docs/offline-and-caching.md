# Offline and caching

- `initialize` loads the values activated last time from disk
  (`shared_preferences`), so the app starts with them offline. On the very
  first launch there are none, and the getters use the defaults.
- Only activated values are cached, and only resolved values: the rules
  never reach the device, not even its disk.
- The cache belongs to one Supabase project and one signed-in user. Values
  cached for another project (a debug environment switcher, white-label
  builds) or another user are never shown. That matters because the rules
  `user`, `user_list`, `group`, `signed_in` and `rollout` read the signed-in
  user, so two users can get different values. After a sign-in or sign-out, `fetch()`
  goes out even inside `minimumFetchInterval`, and values fetched for the
  previous user are dropped by `activate()`.
- Storage errors never escape. If the store cannot be read, `initialize`
  starts from the defaults. If a write fails, `activate()` still makes the
  values active and returns `true`; they are just not cached for the next
  launch.
- `shared_preferences` is not encrypted, which is one more reason values
  must not be secret (see [Security model](security.md)).
