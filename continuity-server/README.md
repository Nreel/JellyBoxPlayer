# Self-hosted JellyBox Continuity

This service relays playback state, queue commands and handoffs between players signed in to the same Continuity account and media server. Each player fetches audio directly from its media server. The relay holds live sessions in memory. It does not provide library synchronization, media streaming or TV code pairing.

## Start with Docker Compose

From this directory, run

```sh
docker compose config --quiet
docker compose up -d --build
curl http://localhost:8003/health
```

Compose builds the local Dockerfile. The default mapping is **8003** on the host to **8000** in the container. The health response should contain `"status":"ok"` and `"protocol":2`.

1. Restrict access to trusted devices before first startup. Open `http://<server>:8003/admin` and create the first administrator. Whoever completes setup first controls the service. Add a regular account for playback.
2. [Build this fork](../README.md#build-this-fork). Sign in to your media library on each player. Under **Settings ? Connection ? Jellybox Link ? Connect**, enter your server and Continuity account credentials.
3. Enter a hostname or IP for port 8003, or a complete address such as `https://continuity.example.org` for a reverse proxy. The default socket path is `/ws`. A custom WebSocket URL must include its full socket path. On a phone, localhost refers to the phone.
4. Play a track, open the output picker and choose a second connected device. If the target cannot load the queue, the source keeps playing.

HTTP sends credentials and playback information in clear text. Use HTTPS outside a trusted local network. Forward WebSocket upgrades at `/ws` and set `CONTINUITY_COOKIE_SECURE=true` behind HTTPS. The app preserves secure connections and stores the account in profile-scoped secure storage. Disconnecting a profile removes its saved account. Revoking the shared app credential in the admin panel signs out all devices using it.

## Storage and upgrades

The named volume `continuity-data` is mounted at `/data`. The SQLite file configured by `CONTINUITY_DB` defaults to `/data/continuity.db` in Compose. It contains users, credentials and the server secret. Protect backups accordingly.

Keep the existing Compose project name, volume or bind mount, database path, port and environment. Verify the actual mount with `docker inspect` before changing a deployment. Take a consistent SQLite backup using the SQLite backup API and retain the old image and configuration. A raw copy of a running database can miss WAL changes.

Build and test the candidate with disposable storage. Recreate just the service with `docker compose up -d --build --no-deps continuity` from the original project. Check `/health` for the previous user count and `/api/state` for `needsSetup: false` on a configured installation. If setup unexpectedly appears, check the volume and restore the previous configuration before proceeding. Never remove volumes during upgrades.

## Local tests

Use Python 3.12 and a virtual environment. Run these commands in this directory with the environment activated.

```sh
python -m pip install -r requirements.txt
python test_smoke.py
python run_tests.py
```

For a real two-client Dart test, run `dart pub get` in `../packages/optional_features`, then `python run_tests.py --dart` here with Dart on PATH. The runner starts an isolated loopback server on a free port and removes its temporary database on exit. The protocol suite creates users and changes credentials. Never point it at a live installation.

For manual development, set `CONTINUITY_DB` to a separate local database and run `uvicorn main:app --host 127.0.0.1 --port 8003`. Without the environment variable a non-Docker run uses `continuity.db` beside `main.py`.
