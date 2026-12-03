# Error handling

The getters, `initialize` and `activate()` do not throw. `fetch()` (and so
`fetchAndActivate()`) does, and a failed fetch never changes the active
values, so catching the error is all you need to do:

| Exception | When |
| --- | --- |
| `TimeoutException` | No answer within `fetchTimeout`. |
| A network error | Offline, DNS or TLS failures: what the HTTP client throws, usually `ClientException` from `package:http`. |
| `AuthException` | The session expired and could not be refreshed, for example offline. |
| `PostgrestException` | The database refused the call. Code `PGRST202` means `remote_config_fetch` does not exist: run the SQL file. |
| `FormatException` | The response is not what this client expects. Run the SQL file of the package version you installed. |

Catch them all when any failure means "keep going". Catch some by type when
you want to log them:

```dart
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:supabase_remote_config/supabase_remote_config.dart';

Future<void> refreshConfig(RemoteConfig config) async {
  try {
    await config.fetchAndActivate();
  } on TimeoutException {
    // Slow network: try again later.
  } on PostgrestException catch (error) {
    // A setup problem, not a network one.
    debugPrint('remote_config_fetch failed: ${error.code} ${error.message}');
  } catch (_) {
    // Offline, or a session that could not be refreshed.
  }
}
```
