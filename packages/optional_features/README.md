# optional_features

This fork implements playback continuity in `jellybox_cloud.dart`.
See the [server setup](../../continuity-server/README.md). Build with the
local package. A private package override would replace this client.
The upstream UPnP, genre-mix and catalogue stubs are unchanged.

Each feature keeps its own entrypoint, so imports say what they are:

```dart
import 'package:optional_features/upnp_quirks.dart';
import 'package:optional_features/genre_playlists.dart';
import 'package:optional_features/jellybox_cloud.dart';
import 'package:optional_features/catalog.dart';
```

The app hands each feature what it needs through a port it implements —
`GenrePlaylistSource<S>` and `CloudHost<S>` — so none of this code knows what a
Jellyfin item id means.
