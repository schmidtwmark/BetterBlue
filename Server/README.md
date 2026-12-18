# BetterBlue Server Suite (Swift 6)

Composable Swift 6 server package containing both BetterBlue backend services:

1. **`BetterBluePushRelay`** — Zero-data APNs HTTP/2 push relay (`Dockerfile.relay`, `railway.relay.json`).
   - Serves standard BetterBlue silent wakeups (`/wakeup`, `/nightly`) and stateless priority-10 E2EE Live Activity pushes (`/liveactivity/push`).
2. **`BetterBlueServer`** — Self-hosted vehicle proxy & automation server (`Dockerfile.server`, `docker-compose.yml`, `railway.server.json`, `fly.server.toml`).
   - Imports `BetterBlueKit` directly (one OEM API implementation across iOS, watchOS, macOS, Widgets, and Linux).
   - Owns automaker sessions cleanly (zero multi-device login conflicts), encrypts credentials at rest in SQLite with AES-256-GCM, drives priority-10 end-to-end encrypted Live Activities through `BetterBluePushRelay`, and runs server-side **Walk-Away Lock** delayed commands.

---

## Composable Deployment Modes

### 1. Docker Compose — App Store / TestFlight Users (Default)

Runs `betterblue-server` alone and sends AES-256-GCM encrypted Live Activity payloads through BetterBlue's shared Railway push relay:

```bash
docker compose -f Server/docker-compose.yml up -d
docker logs betterblue-server
```

On first boot, `betterblue-server` prints a one-time `bb_pair_...` bootstrap pairing token. Enter your server URL + token in BetterBlue (**Settings → Self-Hosted Server**, or tap **Connect to Self-Hosted Server** on a fresh install). As soon as your first device pairs, the bootstrap token is invalidated and subsequent devices pair using 5-minute single-use invite codes generated from an already-paired device.

**Optional — Pre-configure accounts on the server (zero passwords in the iOS app):**

Set `BETTERBLUE_ACCOUNTS_JSON` (or drop `/data/accounts.json` on the mounted volume) with a JSON array:

```json
[
  {
    "brand": "hyundai",
    "region": "US",
    "username": "you@example.com",
    "password": "your-password",
    "pin": "1234"
  }
]
```

`BetterBlueServer` encrypts those credentials into SQLite on boot and returns the account metadata to your phone immediately on pairing — no username/password entry needed in the app.

**Private access with Tailscale Serve (recommended for home servers):**

```bash
tailscale serve --bg http://127.0.0.1:8080
```

Set `PUBLIC_URL=https://<your-node>.<your-tailnet>.ts.net` in `docker-compose.yml` to emit `betterblue://pair` URIs automatically.

### 2. Docker Compose — 100% Self-Contained Stack (`--profile own-apns`)

For users compiling BetterBlue with their own Apple Developer Team ID & APNs `.p8` key, run **both** containers together with zero external push relay dependency:

```bash
PUSH_RELAY_URL=http://push-relay:8080 \
APNS_KEY_ID=YOUR_KEY_ID \
APNS_TEAM_ID=YOUR_TEAM_ID \
APNS_BUNDLE_ID=com.yourname.BetterBlue \
APNS_KEY="$(cat AuthKey.p8)" \
docker compose -f Server/docker-compose.yml --profile own-apns up -d
```

### 3. Railway (1-Click Public Host)

- Point a Railway service at this repository with `RAILWAY_CONFIG_FILE=Server/railway.server.json` (or `RAILWAY_DOCKERFILE_PATH=Server/Dockerfile.server`).
- Attach a persistent volume mounted at `/data` and set `RAILWAY_RUN_UID=0` so the entrypoint can chown `/data` before dropping to the unprivileged `betterblue` user.
- Optionally set `BETTERBLUE_BOOTSTRAP_TOKEN` (e.g. `${{secret(32)}}`) and `PUBLIC_URL=https://${{RAILWAY_PUBLIC_DOMAIN}}`.
- Every endpoint except `GET /v1/health` and rate-limited `POST /v1/pair` requires a revocable per-device Bearer token.

### 4. Fly.io

```bash
fly launch --config Server/fly.server.toml --no-deploy
fly volumes create betterblue_data --size 1
fly deploy --config Server/fly.server.toml
fly logs
```

---

## Development & Tests

```bash
cd Server
swift test
```
