# JellyBoxPlayer fork

## Goal

Keep this fork close to `avdept/JellyBoxPlayer` so future upstream merges stay small. The maintained differences are a self-hosted Docker Continuity service, the player integration for cross-device playback, and local release scripts for Android, Windows and Linux. Preserve upstream branding, UI conventions and unrelated features. Avoid importing the old fork wholesale or adding publishing automation.

## Working boundaries

- Check the working tree and remotes first. In the maintainer checkout, `origin` is the Nreel fork and `upstream` is avdept. Verify the target before pushing. Keep local handoff notes, credentials, database files, generated builds and private paths out of commits.
- Keep the client in `packages/optional_features/lib/src/jellybox_cloud/`. Preserve the public interface and use the existing app host adapter and providers. Build against the checked-in package without a private override.
- Continuity covers playback, queue edits, commands and handoffs. Avoid exposing cloud data sync or TV code pairing unless both sides implement them. Keep unrelated services such as fanart on their own endpoints.
- Store accounts in profile-scoped secure storage. Reconnect only to the saved origin, preserve TLS, and never send an existing token to a newly entered host. App tokens are shared across devices. Signing out locally must leave other clients connected.
- Keep local playback functional without a connection. Forward commands only to an active renderer on the same media server. Preserve queue order, index, position, source, shuffle, repeat and pause state. Release the previous output only after the target accepts.

## Verification

- Use `flutter pub get` and `flutter test` at the root. For focused coverage, run the playback, output controller, target picker and profile tests under `test/`.
- Run `dart pub get` and `dart test` inside `packages/optional_features`. Follow [the server guide](continuity-server/README.md) for the disposable Python and two-client Dart integration suite. Never run the protocol suite against a live installation.
- Use [the build scripts](README.md#build-this-fork) and verify the packaged files in `dist/android`, `dist/windows/portable`, `dist/windows/installer` and `dist/linux`. Keep Linux and Windows build caches separate.

## Deployment

The default mapping is host port 8003 to container port 8000. Preserve the SQLite schema and credential format. When deployment is requested, inspect the live Compose project, image, mount, database path and port mapping without printing secrets. Test on a separate loopback port with disposable storage. Back up SQLite with its backup API and retain the previous image and configuration. Recreate only the Continuity service with its original project and volume. Verify health, protocol, setup status, user count and connectivity. Roll back on failure. Never delete the data volume during an upgrade.
