# Self-Hosting BetterBlueServer

`BetterBlueServer` is an optional, open-source Swift 6 companion server you can run on your own hardware or cloud host for any BetterBlue account.

- **Always-on Live Activities & Widget updates:** Your server stays awake 24/7, polls your car on schedule, and sends sealed Live Activity updates and iOS 26 / watchOS 26 widget reload pings through BetterBlue's push relay — no waiting for iOS to wake a locked phone.
- **Privacy preserved end to end:** Your automaker credentials stay encrypted at rest in SQLite on *your* server (AES-256-GCM). Live Activity payloads are sealed on your server with a key shared only with your paired devices, and widget reload pings carry zero vehicle data. The push relay never sees your credentials or vehicle status.
- **Share access without sharing passwords:** Pair additional phones (including a partner's device on a different Apple ID), iPads, or Apple Watch using 5-minute single-use QR codes with per-device revocation.
- **Per-account flexibility:** Each account in BetterBlue can connect directly or point to its own self-hosted server (or share one server across multiple accounts).

---

## Choosing Where to Run It

| Option | Best For | Public Port Needed? | HTTPS | Cost |
| :--- | :--- | :--- | :--- | :--- |
| **Tailscale on a Raspberry Pi or Mac** *(Recommended)* | Home servers, maximum privacy, zero cloud hosting | **No** (tailnet-only) | Automatic via Tailscale Serve | Free |
| **Railway** | Easiest 5-minute cloud setup, works from anywhere without VPN | Yes (token-authenticated) | Automatic | ~$1–5/mo |
| **Fly.io** | Low-cost always-on cloud VM with full CLI control | Yes (token-authenticated) | Automatic | ~$2–5/mo |

> **Security note for public hosts (Railway / Fly.io):** Every endpoint except `GET /v1/health` and rate-limited `POST /v1/pair` requires a revocable per-device Bearer token. Once your first device pairs, the one-time `bb_pair_` bootstrap token is permanently disabled and new devices require a 5-minute invite code from an already-paired device.

---

## Option 1: Tailscale on a Raspberry Pi or Mac (Recommended)

Running `BetterBlueServer` at home behind [Tailscale](https://tailscale.com) means your server is never exposed to the public internet, requires zero router port-forwarding, and gets automatic Let's Encrypt HTTPS inside your tailnet.

### A. Raspberry Pi / Linux (Docker Compose)

1. Install Docker and [Tailscale](https://tailscale.com/download/linux) on your Raspberry Pi or Linux server.
2. Clone the repository and start the container using the prebuilt multi-arch (`amd64` / `arm64`) image from GitHub Container Registry:
   ```bash
   git clone https://github.com/schmidtwmark/BetterBlue.git
   cd BetterBlue
   docker compose -f Server/docker-compose.yml pull
   docker compose -f Server/docker-compose.yml up -d
   ```
   *(Prefer building from source? Clone with `--recursive` and run `docker compose -f Server/docker-compose.yml up -d --build`.)*
3. Expose the server privately over HTTPS on your tailnet with Tailscale Serve:
   ```bash
   tailscale serve --bg http://127.0.0.1:8080
   ```
   Tailscale will print your private URL (for example, `https://raspberrypi.your-tailnet.ts.net`).
4. Read the one-time first-boot pairing token from the container logs:
   ```bash
   docker logs betterblue-server
   ```

### B. Mac (Mac Mini / Always-On Mac — Native Swift or Docker)

You can run the Docker Compose setup above via Docker Desktop / OrbStack, **or** compile and run `BetterBlueServer` natively as a lightweight macOS LaunchAgent (~15 MB RAM):

1. Build the release binary (requires Xcode / Swift 6.2+):
   ```bash
   git clone --recursive https://github.com/schmidtwmark/BetterBlue.git
   cd BetterBlue/Server
   swift build -c release --product BetterBlueServer
   ```
2. Create a data directory and start it on a local port (e.g. `8046`):
   ```bash
   mkdir -p "$HOME/Library/Application Support/BetterBlueServer"
   HOST=127.0.0.1 PORT=8046 \
     SQLITE_PATH="$HOME/Library/Application Support/BetterBlueServer/server.sqlite" \
     PUBLIC_URL="https://betterblue.your-tailnet.ts.net" \
     .build/release/BetterBlueServer
   ```
   *(To run automatically on boot, wrap that command in a `~/Library/LaunchAgents/com.betterblue.server.plist` with `KeepAlive = true` and `RunAtLoad = true`.)*
3. Expose it privately over HTTPS via Tailscale Serve (either on your Mac's hostname or a dedicated [Tailscale Service](https://tailscale.com/kb/1552/tailscale-services)):
   ```bash
   # On your Mac's own MagicDNS name:
   tailscale serve --bg http://127.0.0.1:8046

   # Or on a dedicated Tailscale Service (e.g. betterblue.your-tailnet.ts.net):
   tailscale serve --bg --service=svc:betterblue --https=443 http://127.0.0.1:8046
   ```
   *(Remember to install Tailscale on your iPhone/iPad and keep it connected so your devices can reach your tailnet URL.)*

---

## Option 2: Railway (Easiest Cloud Setup)

[Railway](https://railway.app) builds `Server/Dockerfile.server` directly from GitHub and gives you automatic HTTPS in a few minutes:

1. Create a new Railway project from this GitHub repository (or fork it).
2. In your service **Settings**, set:
   - **Config file path:** `Server/railway.server.json` *(or **Dockerfile Path:** `Server/Dockerfile.server`)*
3. Attach a **Volume** mounted at `/data` (this stores your encrypted `server.sqlite` and master key across redeploys).
4. Add environment variables:
   - `RAILWAY_RUN_UID=0` *(allows the container entrypoint to `chown /data` before dropping to the unprivileged `betterblue` user)*
   - `PUBLIC_URL=https://${{RAILWAY_PUBLIC_DOMAIN}}` *(optional — emits `betterblue://pair` URIs in logs and QR codes)*
   - `BETTERBLUE_BOOTSTRAP_TOKEN=${{secret(32)}}` *(optional — sets a known first-boot token instead of generating a random one)*
   - `TRUSTED_PROXY_HOPS=1` *(Railway's edge proxy sets `X-Forwarded-For` to the client address; without this every client shares the edge's address for rate limiting — see [Running Behind a Reverse Proxy](#running-behind-a-reverse-proxy))*
5. Generate a public domain under **Settings → Networking**, then open **Deploy Logs** to copy the first-boot `bb_pair_...` token.

---

## Option 3: Fly.io

[Fly.io](https://fly.io) runs `BetterBlueServer` on an always-on micro-VM with persistent storage:

```bash
git clone https://github.com/schmidtwmark/BetterBlue.git
cd BetterBlue

fly launch --config Server/fly.server.toml --no-deploy
fly volumes create betterblue_data --size 1
fly deploy --config Server/fly.server.toml
fly logs
```

Copy your `<app-name>.fly.dev` hostname and the one-time `bb_pair_...` token printed in `fly logs`.

`fly.server.toml` sets `TRUSTED_PROXY_HOPS = "2"`: Fly's proxy appends the client address and then your app's own Fly IP to `X-Forwarded-For`, so the client is the second entry from the right (see [Running Behind a Reverse Proxy](#running-behind-a-reverse-proxy)).

---

## Pairing BetterBlue with Your Server

1. In BetterBlue, open **Settings → select an Account → Server Settings** (or tap **Server Settings** on **Add Account**).
2. Enter your server hostname (e.g. `betterblue.your-tailnet.ts.net` — `https://` is added automatically, or use `http://` for a local LAN IP).
3. Paste your one-time `bb_pair_...` bootstrap token (or paste the full `betterblue://pair?...` URI to fill both fields at once).
4. Tap **Test Connection**, then **Pair & Connect**.

- **Apple Watch:** If you have BetterBlue installed on your paired Apple Watch, your iPhone automatically mints a dedicated, revocable Watch token and syncs it over WatchConnectivity.
- **Additional devices or partner's phone:** From an already-paired device, open **Server Settings → Generate 5-Minute Invite Code** and scan the QR code or paste the invite token on the second device.

### Optional: Pre-configure Accounts on the Server

If you prefer not to enter automaker credentials in the iOS app at all, set `BETTERBLUE_ACCOUNTS_JSON` (or place `/data/accounts.json` on your mounted volume):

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

`BetterBlueServer` encrypts those credentials into SQLite on boot and sends the account metadata to your phone automatically when you pair.

---

## Updating BetterBlueServer

`BetterBlueServer` uses **calendar versioning** (`YYYY.M.PATCH`, e.g. `2026.12.4`) matching the BetterBlue iOS app. When a newer version is released, BetterBlue displays an **Update Available** notice in the app and under **Server Settings**.

Your encrypted SQLite database (`/data/server.sqlite`), paired devices, and Live Activity keys are preserved across updates — you do **not** need to re-pair your phone or Watch.

### Docker Compose (Prebuilt GHCR Image — Recommended)

```bash
cd BetterBlue
docker compose -f Server/docker-compose.yml pull
docker compose -f Server/docker-compose.yml up -d
```

*(Pin a specific release with `BETTERBLUE_VERSION=2026.12.4 docker compose -f Server/docker-compose.yml up -d`.)*

### Docker Compose (Building from Source)

```bash
cd BetterBlue
git pull --recurse-submodules
docker compose -f Server/docker-compose.yml up -d --build
```

### Mac (Native Swift Binary)

```bash
cd BetterBlue
git pull --recurse-submodules
cd Server
swift build -c release --product BetterBlueServer
cp .build/release/BetterBlueServer "$HOME/Library/Application Support/BetterBlueServer/BetterBlueServer"
launchctl kickstart -k gui/$(id -u)/com.betterblue.server
```

### Railway

- If your Railway service tracks `schmidtwmark/BetterBlue` (`main`), new commits auto-deploy automatically.
- If you forked the repository, sync your fork on GitHub and trigger a **Redeploy** from the Railway dashboard.

### Fly.io

```bash
cd BetterBlue
git pull --recurse-submodules
fly deploy --config Server/fly.server.toml
```

After restarting your server, tap **Check Again** in **Server Settings** (or wait for the next background check) to verify the updated version.

---

## Advanced: Running Your Own Push Relay (`--profile own-apns`)

App Store and TestFlight users use BetterBlue's shared `BetterBluePushRelay` automatically (it only relays sealed Live Activity packets and empty widget reload pings).

If you compile BetterBlue yourself with your own Apple Developer Team ID and APNs `.p8` key, you can run both containers together with zero external relay dependency:

```bash
PUSH_RELAY_URL=http://push-relay:8080 \
APNS_KEY_ID=YOUR_KEY_ID \
APNS_TEAM_ID=YOUR_TEAM_ID \
APNS_BUNDLE_ID=com.yourname.BetterBlue \
APNS_KEY="$(cat AuthKey.p8)" \
docker compose -f Server/docker-compose.yml --profile own-apns up -d
```

---

## Running Behind a Reverse Proxy

Failed pairing and authentication attempts are rate limited per client address. By default that address is the TCP peer of the connection, and `X-Forwarded-For` / `X-Real-IP` are ignored, because any client can send them.

If the server (or `BetterBluePushRelay`) only receives traffic through reverse proxies you control or trust, set `TRUSTED_PROXY_HOPS` to the number of `X-Forwarded-For` entries those proxies add. The server then uses the entry that many places from the right; anything further left was written by the client and is never used.

| Setup | `TRUSTED_PROXY_HOPS` |
| :--- | :--- |
| Port published directly (Docker Compose on a LAN, native binary) | `0` *(default)* |
| One reverse proxy that appends the client address (nginx with `$proxy_add_x_forwarded_for`, Caddy) | `1` |
| Railway | `1` |
| Fly.io | `2` *(set in `fly.server.toml`)* |

Docker Desktop and other userland-proxy setups usually present every LAN client to the container as the gateway address, so they all share one rate-limit bucket and `TRUSTED_PROXY_HOPS` cannot help.

Leaving it at `0` behind a proxy is safe but makes every client share the proxy's address, so failed pairing attempts from one client also slow down pairing for the others. Setting it higher than the real number of proxies lets clients choose their own rate-limit address, so only set it when every request reaches the server through those proxies.

---

## Environment Variables Reference

| Variable | Default | Description |
| :--- | :--- | :--- |
| `HOST` | `0.0.0.0` | Listen address |
| `PORT` | `8080` | Listen port |
| `SQLITE_PATH` | `/data/server.sqlite` | Path to encrypted SQLite database |
| `PUSH_RELAY_URL` | `https://betterblue-push-relay-production.up.railway.app` | BetterBluePushRelay base URL |
| `PUBLIC_URL` | *(optional)* | External HTTPS URL used in `betterblue://pair` QR codes |
| `BETTERBLUE_BOOTSTRAP_TOKEN` | *(auto-generated)* | Optional fixed one-time first-boot pairing token |
| `BETTERBLUE_MASTER_KEY` | *(auto-generated in `/data`)* | Optional 32-byte base64 key for encrypting stored OEM credentials |
| `BETTERBLUE_ACCOUNTS_JSON` | *(optional)* | Optional JSON array of accounts to seed on boot |
| `TRUSTED_PROXY_HOPS` | `0` | Number of trusted reverse proxies whose `X-Forwarded-For` entries identify the client for rate limiting (see [Running Behind a Reverse Proxy](#running-behind-a-reverse-proxy)) |

---

## Development & Tests

```bash
cd Server
swift test
```
