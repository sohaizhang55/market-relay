**English** | [中文](README.zh.md)

# market-relay

Market-data hub: collects spot / futures / TradFi (forex, precious metals, energy) quotes directly from **Huobi (HTX)**, **Binance** and **BingX**, stores them in MySQL, and distributes them over WebSocket to downstream business servers.

Built on ThinkPHP 8 + ThinkAdmin 6; long-running processes use Workerman / GatewayWorker.

## Features

- **Market data collection**: direct WebSocket connections to each exchange, collecting prices, klines, order book depth, trades and funding rates
- **Decoupled persistence**: collectors only write to a Redis hot layer, and the Flusher batch-writes to the database, so high-frequency market data does not overwhelm MySQL
- **One-to-many distribution**: pushes pair market data to multiple subscribers over WebSocket
- **Backfill and fallback**: REST fills in prices / depth when the WS feed goes quiet; klines are automatically kept complete for the most recent 2000 bars of each interval (ranges the exchange confirms it does not have are recorded and not requested again)
- **Market-hours calendar**: uses exchange calendars to determine trading sessions and holidays for TradFi instruments
- **Monitoring and alerts**: process heartbeats, stale-data detection, alert-channel self-checks; alerts are pushed to admin notifications + Telegram
- **Admin panel**: coin categories, market data sources, trading calendars, market monitoring, pipeline status

## Flow

There is only one flow, with no separate machine roles: collect → update pair → distribute.

```
            Exchanges (Huobi / Binance / BingX)
                         │ WS / REST
                         ▼
   ┌───────────────────────────── market-relay ─────────────────────────────┐
   │  Collectors ──► source layer market_data ──► pair layer exchange_pair  │
   │                 (keyed by source_key)        (mapped by source_key,    │
   │                                               passed through as-is)    │
   │                                                    │                   │
   │                                                    ├──► market:dispatch spot ws:8594 / futures ws:8595
   │                                                    └──► inner_api/pair (http)
   └────────────────────────────────────────────────────┬───────────────────┘
                                                        │ pair only: {symbol_code}_{type}
                                          ┌─────────────┴─────────────┐
                                          ▼                           ▼
                                      Subscriber                  Subscriber
```

See the header of `root/config/market.sample.php` for each process and the config items that must be changed; every local config file is a `*.php` copied from `root/config/*.sample.php`.

## Distribution Protocol v3 (Subscriber Integration)

Subscribers only deal with **pairs**, identified as `{symbol_code}_{type}` (e.g. `btcusdt_2`; type: 1 = spot, 2 = futures), and matched against their local `exchange_pair` by `symbol_code + type`. Frames and endpoints do **not** carry the exchange, `source_key` or `pair_id` (auto-incremented on each machine, so they do not match across machines). Prices are pair-layer values, i.e. the actual exchange prices.

### WebSocket

Spot and futures are distributed by **two independent dispatch processes**, each on its own port (mirroring how Binance deploys spot and futures separately). If one process stalls, crashes or restarts, the other market type keeps being distributed as normal:

| Address | Pushes | Process |
|------|------|------|
| `ws://<A>:8594` | Spot only (`*_1`) | `market:dispatch -t 1` |
| `ws://<A>:8595` | Futures only (`*_2`) | `market:dispatch -t 2` |

Ports can be changed with `dispatch.ports` in `config/market.php`. To expose them under unified addresses such as `wss://<domain>/spot` and `/contract`, reverse-proxy those paths to the two ports in nginx.

0. **Send `X-Inner-Token: <this subscriber's token>` in the handshake request headers.** Tokens are issued in the admin panel under `行情分发 → 订阅方管理` (Market Distribution → Subscriber Management), one per subscriber, and are the same tokens used for `/inner_api/*`. When `分发鉴权开关` (Distribution Auth toggle) is enabled in the admin panel, a missing or wrong token makes the handshake return HTTP 403 immediately; when it is disabled the header is optional, but only connections that send it are identified and have their last connecting IP recorded.

1. **After connecting, send hello first** (text frame); nothing is pushed until you do. hello has exactly three fields, `cmd`, `node` and `streams`:

   ```json
   {"cmd":"hello","node":"server-b","streams":["btcusdt@ticker","btcusdt@depth@500ms","ethusdt@kline_1m"]}
   ```

   | Field | Meaning |
   |------|------|
   | `streams` | Which streams to receive, as `{symbol}@{name}`: `ticker`, `markPrice` (futures only), `depth` (optionally with `@100ms`/`@500ms`/`@1000ms`, default 100ms), `trade`, `kline_1m/5m/15m/1h/4h/1d`. symbol is the bare symbol; the port already determines spot vs futures. **Omitted = everything on this port** |
   | `node` | Identifier of this machine, used for monitoring on the A side |

   An invalid hello (extra fields, a malformed stream, subscribing to markPrice on spot, etc.) gets `{"_sys":"error","msg":"reason"}`. After connecting, a snapshot of the current state is sent once for the subscribed streams; after that, a message is pushed whenever a stream changes.

2. **Market data arrives as binary frames, one message = one frame**: `gzdeflate(frame JSON)` (`MarketWireProtocol::decodeMessage()`). Every frame carries `stream`, `pair`, `symbol`, `type` and `_channel`:

   | stream | `_channel` | Data fields |
   |------|------|------|
   | `@ticker` | `market:raw:price` | `tick{last_price, open, high, low, close, amount, vol, change}`, `ts` |
   | `@markPrice` | `market:raw:mark_price` | `mark_price`, `ts` |
   | `@depth` | `market:raw:depth` | `depth{bids, asks, ts}` (20 levels each) |
   | `@trade` | `market:raw:trade` | `data[{id, price, quantity, direction, ts}]`, the most recent N trades, newest first; **the whole window is replaced** each time, dedupe by `id` |
   | `@kline_*` | `market:raw:kline` | `period`, `kline{ts, open, high, low, close, vol, amount}`, the latest state of the current bar |

   All `ts` values are in milliseconds. Overwrite semantics: only the latest value is kept per stream, so duplicate delivery is idempotent.
   When a subscriber reads slowly and its send buffer is past the soft watermark (1/4 of the limit) and still growing, or is full, only that connection's depth is throttled (100 → 500 → 1000 → 2000 → 5000ms; the last two levels are used only for degradation), and a `{"_sys":"throttle","depth_ms":500}` notice is sent; after 30 seconds without a further downgrade, and once the buffer has drained, it steps back up one level. See `行情分发 → 分发对接说明` (Market Distribution → Integration Guide) in the admin panel for the full description, and `分发监控` (Distribution Monitor) for the live state of each connection.

3. **Heartbeat**: roughly every 15 seconds you receive a text frame `{"_sys":"ping","ts":<ms>}`, and must reply with `{"_sys":"pong","ts":<echoed as-is>}` (starting exactly with `{"_sys":`, no spaces); connections that do not reply within 45 seconds are disconnected.

### HTTP Backfill API (`/inner_api/pair/*`)

Send `X-Inner-Token` in the request headers (this subscriber's token from `订阅方管理` (Subscriber Management); A's `market.inner_api.token` still works, kept for local health checks and older subscribers that have not switched tokens yet). Responses are `{"code":1,"data":...}`; on failure `code=0`.

| Endpoint | Parameters | Returns |
|------|------|------|
| `pairs` | — | Pair metadata: precision, status, `calendar_code` (trading calendar; empty string = 24/7). Subscribers no longer hold `market_data`, so they rely on this column to tell whether the market is open or closed |
| `prices` | — | Latest price and mark price for all pairs |
| `fundingRates` | — | Funding rates for all futures pairs (funding rates are **not sent over WS**; this is the only source) |
| `depth` | `pair` | Order book for a single pair |
| `klines` | `pair`, `period`, `since_ts` (exclusive), `to_ts` (inclusive, optional), `limit` | Klines in ascending order, `ts` in milliseconds |

## Directory Structure

```
market-relay/
├── root/                 ThinkPHP 8 + ThinkAdmin core
│   ├── app/
│   │   ├── admin/        System administration (login, permissions, menus, users)
│   │   ├── business/     Business admin (coin categories, market data, trading calendars, monitoring, pipeline)
│   │   ├── inner_api/    Internal machine-to-machine API (subscriber backfill; token + IP allowlist auth)
│   │   ├── command/      Long-running processes and ops commands (market:*, alert:*, etc.)
│   │   ├── service/      Business services
│   │   ├── lib/          Core libraries (exchange REST clients, distribution protocol, heartbeat, encryption/decryption, etc.)
│   │   ├── model/        Data models
│   │   └── enum/         Enums
│   ├── config/           Configuration: database/cache/market/app/log/key/admin are tracked *.sample.php copied to *.php per machine; the rest is tracked as-is
│   ├── database/         Migrations and seeds
│   └── think             CLI entry point
├── Workerman/            GatewayWorker dependencies and config (admin notification push; root/config/gateway.php reads its config.php)
├── go/                   Go implementation of market distribution, trialled side by side with the PHP dispatcher; reads only go/.env, see "5. Go dispatcher"
└── scripts/              Start/stop and maintenance scripts: linux/ (init, update, restart, stop, health check) · windows/ (local development: init, update, restart)
```

## Requirements

- PHP 8.5 (same version for local development and production), extensions: `redis`, `bcmath`, `pdo_mysql`, `mbstring`
- MySQL 5.7+ / MariaDB 10.4+ (the schema snapshot is compatible with MySQL 5.7 and 8.4)
- Redis
- Composer
- Go 1.27+ (only to run / build the Go dispatcher locally; servers use the prebuilt binary in the repository)

## Local Setup

### 1. Prepare configuration

```bash
cd root

cp config/database.sample.php config/database.php  # database connection
cp config/cache.sample.php    config/cache.php     # cache driver, Redis connection and key prefix
cp config/market.sample.php   config/market.php    # market pipeline: dispatch ports, inner_api token, tuning
cp config/app.sample.php      config/app.php
cp config/log.sample.php      config/log.php
cp config/key.sample.php      config/key.php
cp config/admin.sample.php    config/admin.php     # initial admin account

cp ../Workerman/config/config.sample.php ../Workerman/config/config.php
```

After copying, set the database and Redis connection for this machine; in addition, three sample values are not meant to be used as-is:

- `new_key` in `config/key.php`: replace it with a random value, e.g. `openssl rand -base64 30`. It is currently used only to encrypt admin Google 2FA secrets (`system_user.google_auth_secret`); **do not change it once any admin has bound 2FA**, or their 2FA checks will all fail and they will have to re-bind.
- `inner_api.token` in `config/market.php`: generate it with `openssl rand -hex 16`; without it every `/inner_api/*` request returns 403.
- `config/admin.php`: fill in the initial admin credentials; it can be deleted once `AddAdminUser` in step 3 has run.

The copied files above are in `.gitignore` and maintained separately on each machine; the project does not use `root/.env`. Code reads config without defaults: if a local `config/*.php` file or any of its keys is missing, both the web app and `php think` fail at startup and list what is missing (except `admin.php`, which can be deleted after use).

⚠️ After an upgrade, changed recommended values and new keys in the templates do **not** reach the local copies: missing keys are caught at the start of `scripts/linux/update.sh`; for changed values, `php think market:config_check --diff` lists every local value that differs from its template (`update.sh` also prints it at the end) so you can decide item by item. Use `php think market:config_check` to check the effective values.

### 2. Install dependencies

```bash
cd root && composer install
cd ../Workerman && composer install
```

### 3. Initialize the database

First create the database and grant privileges to the account in `config/database.php`, then run in `root/` (or just run `scripts\windows\init.bat` / `bash scripts/linux/init.sh`, which do the same):

```bash
php think migrate:run
php think seed:run -s InitMasterMenu      # admin menus
php think seed:run -s AddAdminUser        # admin user (reads config/admin.php)
php think seed:run -s InitCoinCategory    # coin categories
php think seed:run -s InitMarketData      # market data sources (must run before pairs)
php think seed:run -s InitExchangePair    # exchange pairs and their source bindings
php think market:import_calendar          # holiday market-closure calendar (idempotent, safe to re-run)
```

### 4. Start the market processes

**Windows** (local development; scripts live in `scripts\windows\` and use the `php` on `PATH`):

```bat
scripts\windows\init.bat             :: first-time data initialization (same as init.sh on Linux)
scripts\windows\restart_market.bat   :: one window per long-running process, then verify heartbeats
scripts\windows\update.bat           :: after pulling new code: migrate, register tasks, clear cache, import calendar
```

The admin queue (admin notifications and scheduled tasks depend on it) needs its own window, running in `root\`: `php think xadmin:queue listen`.

**Linux** (scripts live in `scripts/linux/`): the code can live in any directory; the scripts locate the repository from their own path and run every `php think` inside `root/`. After steps 1–3 above (for step 3 you can also just run `bash scripts/linux/init.sh`):

```bash
bash scripts/linux/restart_market.sh     # launch all long-running processes, then verify heartbeats
bash scripts/linux/stop_all_sockets.sh   # stop all long-running processes
bash scripts/linux/update.sh             # after pulling new code: migrate, register tasks, clear cache, import calendar
bash scripts/linux/market_health.sh      # read-only health check of the market pipeline
```

- The scripts use `php` from `PATH` by default; when several PHP versions are installed or the scripts run from cron, `cp scripts/linux/config.sample.env scripts/linux/config.env` and edit `PHP_BIN`.
- `restart_market.sh` launches all processes (the source-select process reports `[SKIP]` when it is not enabled), then runs the heartbeat check to confirm that every process that should be running has started.
- The admin queue `php think xadmin:queue start` must stay running (admin notifications and scheduled tasks depend on it); you can have cron relaunch it every minute, e.g.
  `* * * * * cd /path/to/market-relay/root && php think xadmin:queue start >/dev/null 2>&1`
- Web server (nginx etc.), HTTPS, firewall and database backups are up to your own environment; this repository no longer ships them.

### 5. Go dispatcher (optional: side-by-side trial with the PHP dispatcher)

`go/` is a Go implementation of the dispatcher that runs next to PHP's `market:dispatch` for comparison. It **only reads `go/.env`** (template `go/.env.example`) and never reads anything under `root/`; it reads data from the same Redis, so two things must be aligned with the PHP side by hand:

- `REDIS_HOST / REDIS_PORT / REDIS_PASSWORD / REDIS_DB / REDIS_PREFIX` in `go/.env` must point to the same database and prefix as `stores.redis` in `root/config/cache.php` (a mismatch raises no error; it silently reads other keys)
- Turn on the shadow dirty set on the PHP collector side: set `dispatch.shadow_dirty` to `true` in `root/config/market.php`, then restart the market processes. Go reads only the shadow dirty set by default (`DISPATCH_DIRTY=shadow`), so it never competes with the PHP dispatcher; without it Go receives no data at all

**Locally (Windows, Go 1.27+ required)**, inside `go/`:

```bat
copy .env.example .env                 :: first time: set REDIS_* as above; listens on 127.0.0.1 by default
go run . dispatch -t 1                 :: Go spot dispatcher on DISPATCH_SPOT_PORT (default 18594)
go run . dispatch -t 2                 :: Go swap dispatcher on DISPATCH_SWAP_PORT (default 18595), in another window
go run . watch -t 2 -dur 20s           :: connect to the Go dispatcher and see what arrives
go run . watch -t 2 -port 8595 -dur 20s  :: connect to the PHP dispatcher to compare; add -token <subscriber token> if dispatch auth is on
go test ./...                          :: unit tests
```

When building an executable, name it with `-o` (e.g. `go build -o market_dispatch.exe .`); otherwise the output is `go.exe`, which shadows the Go toolchain itself in cmd.

**Servers (Linux, no Go installation needed)**: the repository ships a prebuilt Linux binary `go/market_dispatch_go`, delivered by `git pull`. After changing Go code, rebuild locally and commit it (with `-buildvcs=false -trimpath`, so unchanged source gives a byte-identical binary):

```bat
cd go && set GOOS=linux&& set GOARCH=amd64&& go build -buildvcs=false -trimpath -o market_dispatch_go .
```

`set` persists in that cmd window: before running `go run` there again, clear it with `set GOOS=` and `set GOARCH=`, or you will build a Linux binary.

On the server, manage the trial with `go/install.sh` (it only reads `go/.env`; it never edits PHP config or restarts PHP processes):

```bash
bash go/install.sh setup        # chmod, self-check the binary, create go/.env from go/.env.example, print the Redis / PHP ports to verify
bash go/install.sh start        # start the Go spot + swap dispatchers (always on the shadow dirty set); logs in go/logs/
bash go/install.sh status       # processes, ports, log tails
bash go/install.sh compare 2    # watch Go and PHP for 20 s side by side; 1 spot / 2 swap. PHP ports come from COMPARE_PHP_* in go/.env
bash go/install.sh stop         # stop the Go dispatchers
bash go/install.sh cleanup      # stop the Go dispatchers and remind you to set shadow_dirty back to false and restart the market processes
```

If Go shows 0 frames during compare, the PHP shadow dirty set is most likely off, or `REDIS_PREFIX` differs from PHP.

## Common Commands

All `php think` commands must be run in the `root/` directory.

### Long-running processes

| Command | Purpose |
|------|------|
| `market:huobi` / `market:binance` / `market:bingx` | Direct exchange collection (`-t 1` spot, `-t 2` futures; BingX only has `-t 2`) |
| `market:db_flush` | Batch-writes the Redis hot layer to the database; **must run alongside the collectors** |
| `market:dispatch -t 1` / `-t 2` | Market distribution service: spot WS 8594, futures WS 8595, one process each |
| `market:price_fallback -e <exchange>` | Price fallback: when the WS feed goes quiet, uses REST to keep the last price / mark price going |
| `market:kline_backfill -e <exchange>` | Kline backfill: keeps the most recent 2000 bars (`kline_retention`) of each interval complete |
| `market:funding -e <exchange>` | Funding rate feed (the only channel) |
| `market:source_select` | Primary/backup source failover, disabled by default (enable with `source_select.enable = true` in `config/market.php`) |

All long-running processes support `start | stop | restart | status`; add `-d` to run in the background. For example:

```bash
php think market:huobi start -t 1 -d
php think market:huobi status -t 1
```

### Health checks and operations

| Command | Purpose |
|------|------|
| `market:data_check [--bad]` | Checks, source by source, whether tick / kline / depth / trade are still updating |
| `market:config_check` | Lists the effective market config on this machine and flags problems; `--diff` lists local `config/*.php` values that differ from the templates |
| `market:inner_check --url=<site URL>` | Uses the local token to check inner_api connectivity, auth and funding-rate freshness on the given site (`--url` is required; `--local` checks only the local config) |
| `market:schema_check` | Checks the database schema |
| `market:kline_reconcile` | Reconciles klines between the two layers, the source layer and the controlled layer |
| `command_heartbeat:check_expire --verify` | Verifies long-running process heartbeats |
| `xdata:db` | Exports a database schema snapshot |

See the header comments of the corresponding classes under `root/app/command/` for detailed parameters and design notes for each command.

## Troubleshooting

- **A command prints only one line, `proc_open(): Command conversion failed`**: the framework failed to get the terminal width while rendering an exception in the Windows console, which hides the real error. Run `set ANSICON=200x1000 (200x50)` first, then rerun the command to see the original error.
- **Prices in MySQL are not updating but Redis has data**: check that `market:db_flush` is running.
- **All subscriber backfill requests return 403**: run `php think market:inner_check --url=http://127.0.0.1:<site port>`; it distinguishes between IP not in the allowlist, token not configured, and token mismatch.
- **Process logs**: `root/runtime/log/`; business logs are split into files by channel and date.

## Development Conventions

Project coding, commenting and architecture conventions are in `.agents/`:

- `.agents/skills/Project_Rules/SKILL.md` architecture and directory layout
- `.agents/skills/Coding_Standards/SKILL.md` coding standards (status values, bcmath precision, Layui, database, security)
- `.agents/skills/Comment_Standards/SKILL.md` commenting standards
- `.agents/roles/` backend developer / code reviewer responsibilities

## Copyright

Copyright © 2026 jianxian. All Rights Reserved.

This repository is a personal portfolio showcase only and is not released under any open-source license. It may not be copied, modified, distributed, or used for commercial purposes without the author's written permission.
