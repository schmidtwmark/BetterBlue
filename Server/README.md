# BetterBlue Server Suite (Swift)

Swift 6 server package for BetterBlue containing composable services:

- **`BetterBluePushRelay`** (Milestone 1 — ready now): Always-on APNs push relay designed for Railway (or self-hosted Docker Compose with your own Apple Developer `.p8` key). Replaces the legacy AWS Serverless `LiveActivityBackend` and adds the stateless E2EE `/liveactivity/push` relay endpoint.
- **`BetterBlueServer`** (Milestone 3 — upcoming): Full self-hosted proxy and automation server importing `BetterBlueKit` directly.

## Local Development & Tests

```bash
cd Server
swift test
```

## Deploying `BetterBluePushRelay` to Railway

1. Create a new Railway service connected to this GitHub repository and point its config file to `Server/railway.relay.json` (root directory: repository root `.`).
2. Attach a Railway **Volume** mounted at `/data` (stores `relay.sqlite` for active wakeup & nightly registrations).
3. Configure environment variables (repeat in separate `dev` and `prod` Railway environments):

| Variable | Required | Description |
|---|---|---|
| `APNS_KEY` | Yes | Contents of your Apple `.p8` APNs key (multiline PEM, `\n`-escaped single line, or base64-encoded PEM) |
| `APNS_KEY_ID` | Yes | 10-char APNs Key ID (default: `LRNJLUAH2P`) |
| `APNS_TEAM_ID` | Yes | Apple Developer Team ID (default: `C2UW47HS8X`) |
| `APNS_BUNDLE_ID` | Yes | App bundle ID (default: `com.markschmidt.BetterBlue`) |
| `APNS_ENVIRONMENT` | Yes | `development` (Debug builds) or `production` (TestFlight / App Store) |
| `ADMIN_TOKEN` | Optional | Secret Bearer token enabling `GET /admin/stats` |
| `SQLITE_PATH` | Optional | Path to SQLite file (default: `/data/relay.sqlite`) |
| `TICK_INTERVAL_SECONDS` | Optional | Scheduler tick interval in seconds (default: `60`) |

4. Attach custom domains (recommended, e.g., `push.betterblue.app` for `prod` and `push-dev.betterblue.app` for `dev`) so future hosting changes never require an app update.

## Endpoints

| Method & Path | Purpose |
|---|---|
| `GET /health` | Health check (`status`, `environment`, `apnsConfigured`, `uptimeSeconds`) |
| `GET /admin/stats` | Operational stats (`Authorization: Bearer <ADMIN_TOKEN>`) |
| `POST /wakeup` | Register device for adaptive wakeup pushes (`intervalMinutes`, `startAt`) |
| `POST /wakeup/unregister` | Unregister wakeup pushes |
| `POST /nightly` | Register or update nightly charge check (preserves `ackedNight`) |
| `POST /nightly/unregister` | Remove nightly charge check |
| `POST /nightly/ack` | Acknowledge nightly check outcome for tonight |
| `POST /liveactivity/start` | Push-to-start Live Activity relay (legacy / standard mode) |
| `POST /liveactivity/push` | Stateless E2EE Live Activity relay (`start` / `update` / `end`, `priority: 10`, stores nothing) |
