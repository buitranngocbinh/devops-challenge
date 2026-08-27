## What I found

Verified against `docker compose up --build` **before** changes:

| Check | Result |
| --- | --- |
| `GET /` | 200 `Welcome to the platform` |
| `GET /api/users` | **502 Bad Gateway** |
| `GET /status` | **404** (nginx static, not the API) |
| nginx error log | `connect() failed (111: Connection refused) ... upstream: "http://172.18.0.4:3001/api/users"` |
| API log | `API running on 3000` |

### 1. Wrong upstream port (primary outage)

nginx `proxy_pass http://api:3001` while Express `listen(3000)`. Connection refused → 502 on every `/api/*` call. That is not “sometimes”; it is always broken. “Sometimes inaccessible” in the brief is explained by the other defects once this is fixed, and by the welcome page still working (so the platform looks “up”).

### 2. Startup race

`depends_on` without health checks only waits for **container start**, not Postgres accepting connections. The API created a `pg.Pool` immediately. First requests (or pool init) can fail with `ECONNREFUSED` until Postgres finishes init. Combined with no `restart` policy, a crash on boot stays down.

### 3. Connection leak under errors

```js
const db = await pool.connect();
const result = await db.query("SELECT NOW()");
db.release();
```

If `query` throws, `release()` never runs. Those clients sit idle until the pool is exhausted (`max` default 10), then `/api/users` hangs or 500s — classic “unreliable after a while.”

### 4. Health endpoint not routed

`GET /status` exists on the API but nginx only served `/` and `/api/`. Load balancers and humans checking `http://localhost:8080/status` got 404 while the process was fine.

### 5. Unused / hostile Postgres init

`postgres/init.sql` set `max_connections = 20` but was **never mounted**, so it did nothing. If someone “fixed” that by mounting it unchanged, 20 connections plus a leak (and any extra API replicas) would start failing with `too many connections`. `nginx/nginx.conf` was empty and unused; if bind-mounted over the image’s main config it would have prevented nginx from starting.

### 6. Redis on the request success path

A Redis `SET` after a successful SQL query meant Redis blips turned healthy DB reads into 500s. Fine for a demo cache; bad as a hard dependency with no retry/timeout budget.

### 7. Process / ops hygiene

API ran as root, no health checks, no graceful shutdown, Compose `version:` obsolete, credentials only in compose YAML, no volume for Postgres (data gone on `compose down -v` — acceptable for a lab, surprising if you thought data persisted).

## How I diagnosed it

1. Read compose, nginx `default.conf`, `index.js`, Dockerfile, `init.sql`.
2. `docker compose up --build` and curl the three URLs.
3. `docker compose logs nginx` — 111 to port **3001**.
4. `docker compose logs api` — listening on **3000**.
5. Mentally traced `pool.connect()` without `finally`, `depends_on` vs `pg_isready`.

## Fixes applied

- nginx proxies to `http://api:3000`; Docker DNS `resolver 127.0.0.11` + variable `proxy_pass` so a replaced API container is not stuck on a stale IP.
- `/health` and `/status` reverse-proxied; `/health` checks Postgres and Redis.
- `depends_on: condition: service_healthy` for Postgres, Redis, and API; `restart: unless-stopped`.
- `pool.query()` (no leaked clients); pool `max` 10; Redis reconnect strategy; SIGTERM drain.
- Mount `init.sql` with `max_connections = 100` (headroom, not 20); Postgres data volume.
- `.env` for DB user/password/db name; API reads them instead of hard-coding only in JS.
- Dockerfile runs as `USER node`.
- Real `nginx.conf` (the empty file is no longer a footgun).

After `docker compose up --build`: `GET /api/users` returns `{"ok":true,...}` and `GET /health` is 200.

## Monitoring / alerts I would add

| Signal | Why |
| --- | --- |
| nginx 5xx rate (`$status` / `$upstream_status`) | Catches the next port/DNS mistake immediately |
| Upstream connect failures (111) | Distinct from app 500s |
| API `/health` failing on scrape | Postgres/Redis vs process dead |
| Pool wait / `too many connections` | Leak regression |
| Redis `rejected_connections` / memory | Cache as a dependency |
| Container restart count | Crash loops `depends_on` used to hide |
| Disk and log volume on the Docker host | Full disk → same 502s as a dead upstream |

For this lab: scrape `/health` every 15s (Compose healthcheck already does a local version). In AWS: ALB health check on `/health`, plus log-based metric filters on nginx `upstream_status`.

## Preventing this in production

- **Contract tests** in CI: compose file + a smoke script (`curl -f` `/health` and `/api/users`) as a required check. The port mismatch would never merge.
- **Do not use Compose as prod.** ECS/EKS/EC2 with health checks, circuit breaking, and a real reverse proxy/ALB.
- Image scan + non-root (done here in miniature).
- Secrets in a manager, not `.env` committed (the `.env` here is local lab only).
- Init SQL reviewed: `max_connections=20` is a landmine, not a hardening win, unless the pool is sized and enforced below it.
- OpenTelemetry from nginx + API + Postgres exporter — “502” without upstream IP/port in the trace is how this stayed mysterious for users.

I did **not** add API replicas in Compose (needs a shared session story and a proper load-balanced upstream). I did **not** put Redis failures on a fallback path that pretends the write succeeded; `/api/users` still needs Redis for the `last_call` key as designed. A production version would make that cache optional.
