[English](README.md) | **中文**

# market-relay

行情中台：从 **火币 (Huobi)**、**币安 (Binance)**、**BingX** 直连采集现货 / 合约 / 传统金融（外汇、贵金属、能源）行情，落库到 MySQL，并通过 WebSocket 分发给下游业务服务器。

基于 ThinkPHP 8 + ThinkAdmin 6，常驻进程使用 Workerman / GatewayWorker。

## 功能概览

- **行情采集**：各交易所 WebSocket 直连，采集价格、K 线、盘口深度、逐笔成交、资金费率
- **落库分离**：采集进程只写 Redis 热层，由 Flusher 批量落库，避免高频行情压垮 MySQL
- **一对多分发**：通过 WebSocket 把 pair 行情推给多台订阅方
- **补数与兜底**：WS 静默时 REST 兜底价格 / 深度，K 线自动保持每个周期最近 2000 根不缺（交易所确认没有的段记下不再问）
- **休市日历**：按交易所日历判断传统金融标的的交易时段与节假日
- **监控告警**：进程心跳、数据陈旧、告警通道自检，告警推送到后台通知 + Telegram
- **管理后台**：币种分类、行情源、交易日历、行情监控、链路状态

## 流程

只有一条流程，不分机器角色：采集 → 更新 pair → 分发。

```
            交易所 (Huobi / Binance / BingX)
                         │ WS / REST
                         ▼
   ┌───────────────────────── market-relay ──────────────────────────┐
   │  采集器 ──► 源层 market_data ──► pair 层 exchange_pair         │
   │             (按 source_key)      (按 source_key 映射，         │
   │                                   原样透传)                    │
   │                                       │                       │
   │                                       ├──► market:dispatch 现货 ws:8594 / 合约 ws:8595
   │                                       └──► inner_api/pair (http)
   └───────────────────────────────────────┬───────────────────────┘
                                           │ 只有 pair：{symbol_code}_{type}
                             ┌─────────────┴─────────────┐
                             ▼                           ▼
                          订阅方                       订阅方
```

各进程与必改的配置项见 `root/config/market.sample.php` 头部；本机配置都是 `root/config/*.sample.php` 复制出来的 `*.php`。

## 分发协议 v3（订阅方对接）

订阅方只认 **pair**，标识为 `{symbol_code}_{type}`（如 `btcusdt_2`，type：1 现货、2 合约），与本机 `exchange_pair` 按 `symbol_code + type` 对号入座。帧和接口里都**不带**交易所、`source_key`、`pair_id`（各机自增，跨机对不上）。价格是 pair 层的值，即交易所真实价。

### WebSocket

现货与合约由**两个独立的分发进程**分发，各一个端口（对标 Binance 现货与合约分开部署）。一个进程卡住、崩溃或重启，另一类行情照常分发：

| 地址 | 推送范围 | 进程 |
|------|------|------|
| `ws://<A>:8594` | 只有现货（`*_1`） | `market:dispatch -t 1` |
| `ws://<A>:8595` | 只有合约（`*_2`） | `market:dispatch -t 2` |

端口可用 `config/market.php` 的 `dispatch.ports` 修改。想对外统一成 `wss://<域名>/spot`、`/contract` 这类地址，在 nginx 里按路径反代到这两个端口即可。

0. **握手请求头带 `X-Inner-Token: <本订阅方 token>`**。token 在后台「行情分发 → 订阅方管理」发放，一个订阅方一个，与 `/inner_api/*` 用同一个。后台「分发鉴权开关」开启后，不带或带错握手直接回 HTTP 403；未开启时可不带，但带上才会被认出、记下最后连接 IP。

1. **连上后先发 hello**（文本帧），不发则一帧都不推。hello 只有 `cmd`、`node`、`streams` 三个字段：

   ```json
   {"cmd":"hello","node":"server-b","streams":["btcusdt@ticker","btcusdt@depth@500ms","ethusdt@kline_1m"]}
   ```

   | 字段 | 含义 |
   |------|------|
   | `streams` | 要哪些 stream，`{symbol}@{名字}`：`ticker`、`markPrice`（仅合约）、`depth`（可带 `@100ms`/`@500ms`/`@1000ms`，默认 100ms）、`trade`、`kline_1m/5m/15m/1h/4h/1d`。symbol 是裸 symbol，端口已决定现货/合约。**不传 = 本端口全部** |
   | `node` | 本机标识，用于 A 侧监控 |

   非法 hello（写了别的字段、stream 写错、现货订 markPrice 等）会收到 `{"_sys":"error","msg":"原因"}`。连上后先按订阅补发一次当前快照，之后某个 stream 一变化就推一条。

2. **行情是二进制帧，一条消息 = 一帧**：`gzdeflate(帧 JSON)`（`MarketWireProtocol::decodeMessage()`）。每帧都带 `stream`、`pair`、`symbol`、`type`、`_channel`：

   | stream | `_channel` | 数据字段 |
   |------|------|------|
   | `@ticker` | `market:raw:price` | `tick{last_price, open, high, low, close, amount, vol, change}`、`ts` |
   | `@markPrice` | `market:raw:mark_price` | `mark_price`、`ts` |
   | `@depth` | `market:raw:depth` | `depth{bids, asks, ts}`（各 20 档） |
   | `@trade` | `market:raw:trade` | `data[{id, price, quantity, direction, ts}]`，最近 N 笔、新到旧，**整窗覆盖**，按 `id` 去重 |
   | `@kline_*` | `market:raw:kline` | `period`、`kline{ts, open, high, low, close, vol, amount}`，当前这一根的最新状态 |

   所有 `ts` 都是毫秒。覆盖语义：同一个 stream 只留最新值，重复投递是幂等的。
   订阅方读得慢、发送缓冲过软水位（上限的 1/4）且还在涨或涨满时，只把这条连接的 depth 降频（100 → 500 → 1000 → 2000 → 5000ms，后两档只用于降级），并发 `{"_sys":"throttle","depth_ms":500}` 通知；30 秒没再降且缓冲回落后升回一档。完整说明见后台「行情分发 → 分发对接说明」，每条连接的现场见「分发监控」。

3. **心跳**：约每 15 秒收到文本帧 `{"_sys":"ping","ts":<毫秒>}`，须回 `{"_sys":"pong","ts":<原样>}`（紧贴 `{"_sys":` 开头，不要带空格），45 秒内没回会被断开。

### HTTP 补数接口（`/inner_api/pair/*`）

请求头带 `X-Inner-Token`（本订阅方在「订阅方管理」里的 token；A 的 `market.inner_api.token` 仍然有效，留给本机巡检与还没换 token 的老订阅方），返回 `{"code":1,"data":...}`，失败 `code=0`。

| 接口 | 参数 | 返回 |
|------|------|------|
| `pairs` | — | pair 元数据：精度、状态、`calendar_code`（交易日历，空串 = 24/7）。订阅方不再持有 `market_data`，开休市靠这一列 |
| `prices` | — | 全部 pair 的最新价与标记价 |
| `fundingRates` | — | 全部合约 pair 的资金费率（费率**不走 WS**，这是唯一来源） |
| `depth` | `pair` | 单个 pair 的盘口 |
| `klines` | `pair`、`period`、`since_ts`（开区间）、`to_ts`（闭区间，可选）、`limit` | K 线，升序，`ts` 毫秒 |

## 目录结构

```
market-relay/
├── root/                 ThinkPHP 8 + ThinkAdmin 主体
│   ├── app/
│   │   ├── admin/        系统管理（登录、权限、菜单、用户）
│   │   ├── business/     业务后台（币种分类、行情、交易日历、监控、链路）
│   │   ├── inner_api/    机器间内部接口（订阅方回补数据，token + IP 白名单鉴权）
│   │   ├── command/      常驻进程与运维命令（market:*、alert:* 等）
│   │   ├── service/      业务服务
│   │   ├── lib/          核心库（各交易所 REST、分发协议、心跳、安全加解密等）
│   │   ├── model/        数据模型
│   │   └── enum/         枚举
│   ├── config/           配置：database/cache/market/app/log/key/admin 为 *.sample.php（入库），按机器复制成 *.php；其余直接入库
│   ├── database/         迁移 (migrations) 与种子 (seeds)
│   └── think             CLI 入口
├── Workerman/            GatewayWorker 依赖与配置（后台通知推送用；root/config/gateway.php 读它的 config.php）
├── go/                   Go 版行情分发，与 PHP 分发并行试跑；只读 go/.env，见「5. Go 分发」
└── scripts/              启停与维护脚本：linux/（初始化、更新、重启、停止、巡检）· windows/（本地开发：初始化、更新、重启）
```

## 环境要求

- PHP 8.5（本地开发与线上一致），扩展：`redis`、`bcmath`、`pdo_mysql`、`mbstring`
- MySQL 5.7+ / MariaDB 10.4+（数据库结构快照兼容 MySQL 5.7 与 8.4）
- Redis
- Composer
- Go 1.27+（只在本地运行 / 编译 Go 分发时需要；服务器用仓库里编好的二进制）

## 本地安装

### 1. 准备配置

```bash
cd root

cp config/database.sample.php config/database.php  # 数据库连接
cp config/cache.sample.php    config/cache.php     # 缓存驱动与 Redis 连接、键前缀
cp config/market.sample.php   config/market.php    # 行情链路：分发端口、inner_api 令牌、各项参数
cp config/app.sample.php      config/app.php
cp config/log.sample.php      config/log.php
cp config/key.sample.php      config/key.php
cp config/admin.sample.php    config/admin.php     # 初始管理员账号

cp ../Workerman/config/config.sample.php ../Workerman/config/config.php
```

复制完先按机器改数据库与 Redis 连接，另外三处 sample 里的值不能直接用：

- `config/key.php` 的 `new_key`：换成随机值，例如 `openssl rand -base64 30`。它目前只用来加密管理员的 Google 2FA 密钥（`system_user.google_auth_secret`）；**有管理员绑定 2FA 之后不要再改**，否则他们的 2FA 校验全部失败，需要重新绑定。
- `config/market.php` 的 `inner_api.token`：`openssl rand -hex 16` 生成，不配则 `/inner_api/*` 一律 403。
- `config/admin.php`：填好初始管理员账号密码；第 3 步 `AddAdminUser` 跑完后即可删除。

以上复制出来的文件均已加入 `.gitignore`，每台机器各自维护；项目不使用 `root/.env`。代码读配置不带默认值：本机 `config/*.php` 缺文件或缺 key 时，web 与 `php think` 都会启动即报错并列出缺失项（`admin.php` 除外，用完可删）。

⚠️ 升级后模板改了推荐值、加了 key，本机副本**不会**跟着变：缺 key 会在 `scripts/linux/update.sh` 一开始被拦下；值的变化用 `php think market:config_check --diff` 列出本机与模板不一致的项（`update.sh` 末尾也会打印），逐项决定要不要跟进。`php think market:config_check` 检查生效值配得对不对。

### 2. 安装依赖

```bash
cd root && composer install
cd ../Workerman && composer install
```

### 3. 初始化数据库

先建好库并给 `config/database.php` 中的账号授权，然后在 `root/` 下执行（或直接跑 `scripts\windows\init.bat` / `bash scripts/linux/init.sh`，内容相同）：

```bash
php think migrate:run
php think seed:run -s InitMasterMenu      # 后台菜单
php think seed:run -s AddAdminUser        # 管理员（读取 config/admin.php）
php think seed:run -s InitCoinCategory    # 币种分类
php think seed:run -s InitMarketData      # 行情源（必须先于交易对）
php think seed:run -s InitExchangePair    # 交易对与数据源绑定
php think market:import_calendar          # 节假日休市日历（幂等，可重复执行）
```

### 4. 启动行情进程

**Windows**（本地开发，脚本在 `scripts\windows\`，直接用 `PATH` 里的 `php`）：

```bat
scripts\windows\init.bat             :: 首次初始化数据（同 Linux 的 init.sh）
scripts\windows\restart_market.bat   :: 每个常驻进程开一个独立窗口，最后核对心跳
scripts\windows\update.bat           :: 拉新代码后：迁移、注册定时任务、清缓存、导入休市日历
```

后台队列（站内通知、定时任务依赖它）要另开一个窗口在 `root\` 下常驻：`php think xadmin:queue listen`。

**Linux**（脚本在 `scripts/linux/`）：代码可以放在任意目录，脚本按自身位置定位仓库，并统一切到 `root/` 下执行 `php think`。完成上面 1~3 步后（第 3 步也可以直接跑 `bash scripts/linux/init.sh`）：

```bash
bash scripts/linux/restart_market.sh     # 下发全部常驻进程，最后核对心跳
bash scripts/linux/stop_all_sockets.sh   # 停止全部常驻进程
bash scripts/linux/update.sh             # 拉新代码后：迁移、注册定时任务、清缓存、导入休市日历
bash scripts/linux/market_health.sh      # 行情链路只读体检
```

- 默认用 `PATH` 里的 `php`；多版本 PHP 共存或从 cron 调用时，`cp scripts/linux/config.sample.env scripts/linux/config.env` 并修改 `PHP_BIN`。
- `restart_market.sh` 会下发全部进程（选源进程未启用时会报 `[SKIP]`），最后调用心跳检查核对该跑的进程是否都已启动。
- 后台队列 `php think xadmin:queue start` 需要保持运行（站内通知、定时任务依赖它），可以挂到 crontab 每分钟拉起一次，例如：
  `* * * * * cd /path/to/market-relay/root && php think xadmin:queue start >/dev/null 2>&1`
- Web 服务器（nginx 等）、HTTPS、防火墙、数据库备份按自己的环境配置，本仓库不再附带。

### 5. Go 分发（可选：与 PHP 分发并行试跑）

`go/` 是 Go 版分发机，和 PHP 的 `market:dispatch` 并行跑、互相比对。它**只读 `go/.env`**（模板 `go/.env.example`），不读 `root/` 的任何配置；数据从同一个 Redis 读，所以有两件事要和 PHP 侧手动对齐：

- `go/.env` 的 `REDIS_HOST / REDIS_PORT / REDIS_PASSWORD / REDIS_DB / REDIS_PREFIX` 与 `root/config/cache.php` 的 `stores.redis` 指向同一个库、同一个前缀（写错不报错，只会读到别的键）
- PHP 采集侧打开影子脏集合：`root/config/market.php` 的 `dispatch.shadow_dirty` 改为 `true`，再重启行情进程。Go 默认只读影子脏集合（`DISPATCH_DIRTY=shadow`），不会和 PHP 分发抢数据；不打开则 Go 收不到任何数据

**本地（Windows，需要 Go 1.27+）**，在 `go/` 下：

```bat
copy .env.example .env                 :: 第一次：按上面两条改 REDIS_*，本地监听默认 127.0.0.1
go run . dispatch -t 1                 :: 现货 Go 分发，端口 DISPATCH_SPOT_PORT（默认 18594）
go run . dispatch -t 2                 :: 合约 Go 分发，端口 DISPATCH_SWAP_PORT（默认 18595），另开一个窗口
go run . watch -t 2 -dur 20s           :: 连 Go 分发看收到了什么
go run . watch -t 2 -port 8595 -dur 20s  :: 连 PHP 分发对比；后台开了分发鉴权要加 -token <订阅方 token>
go test ./...                          :: 单元测试
```

要编出可执行文件时用 `-o` 指定名字（如 `go build -o market_dispatch.exe .`），否则产物叫 `go.exe`，会在 cmd 里盖掉 Go 工具链本身。

**服务器（Linux，不需要装 Go）**：仓库里自带编好的 Linux 版 `go/market_dispatch_go`，`git pull` 即可拿到。改了 Go 源码后在本地重新编译再提交（带 `-buildvcs=false -trimpath`，源码不变时产物逐字节相同）：

```bat
cd go && set GOOS=linux&& set GOARCH=amd64&& go build -buildvcs=false -trimpath -o market_dispatch_go .
```

`set` 会留在当前 cmd 窗口里：编完要在同一个窗口 `go run`，先执行 `set GOOS=` 和 `set GOARCH=` 清掉，否则编出来的是 Linux 程序。

服务器上用 `go/install.sh` 管理试跑（只读 `go/.env`，不改 PHP 配置、不重启 PHP 进程）：

```bash
bash go/install.sh setup        # 赋执行权限、自检二进制、从 go/.env.example 生成 go/.env，并打出需要核对的 Redis 与 PHP 端口
bash go/install.sh start        # 启动现货 + 合约 Go 分发（固定读影子脏集合），日志在 go/logs/
bash go/install.sh status       # 进程、端口、日志尾
bash go/install.sh compare 2    # Go 与 PHP 同时 watch 20 秒并排对比；1 现货 / 2 合约。PHP 端口取 go/.env 的 COMPARE_PHP_*
bash go/install.sh stop         # 停 Go 分发
bash go/install.sh cleanup      # 停 Go 分发，并提示把 PHP 侧 shadow_dirty 改回 false、重启行情进程
```

compare 时 Go 一直 0 帧，多半是 PHP 侧影子脏集合没打开，或 `REDIS_PREFIX` 与 PHP 不一致。

## 常用命令

所有 `php think` 命令都必须在 `root/` 目录下执行。

### 常驻进程

| 命令 | 作用 |
|------|------|
| `market:huobi` / `market:binance` / `market:bingx` | 交易所直连采集（`-t 1` 现货，`-t 2` 合约；BingX 只有 `-t 2`） |
| `market:db_flush` | Redis 热层批量落库，**必须与采集器同时运行** |
| `market:dispatch -t 1` / `-t 2` | 行情分发服务：现货 WS 8594、合约 WS 8595，各一个进程 |
| `market:price_fallback -e <交易所>` | 价格兜底：WS 静默时用 REST 续上成交价 / 标记价 |
| `market:kline_backfill -e <交易所>` | K 线补数：保证每个周期最近 2000 根（`kline_retention`）不缺 |
| `market:funding -e <交易所>` | 资金费率供数（唯一通道） |
| `market:source_select` | 主备切换，默认不启用（`config/market.php` 的 `source_select.enable` 改为 `true` 打开） |

常驻进程统一支持 `start | stop | restart | status`，加 `-d` 后台运行。例如：

```bash
php think market:huobi start -t 1 -d
php think market:huobi status -t 1
```

### 巡检与运维

| 命令 | 作用 |
|------|------|
| `market:data_check [--bad]` | 逐个行情源检查 tick / kline / depth / trade 是否在持续更新 |
| `market:config_check` | 列出本机生效的行情配置并逐项判定；`--diff` 列出本机 `config/*.php` 与模板不一致的值 |
| `market:inner_check --url=<站点地址>` | 用本机 token 检查指定站点 inner_api 的连通性、鉴权与费率新鲜度（`--url` 必填；`--local` 只看本机配置） |
| `market:schema_check` | 检查数据库结构 |
| `market:kline_reconcile` | 对账源层与受控层两层 K 线 |
| `command_heartbeat:check_expire --verify` | 核对常驻进程心跳 |
| `xdata:db` | 导出数据库结构快照 |

各命令的详细参数与设计说明见 `root/app/command/` 下对应类的头部注释。

## 故障排查

- **命令只输出一行 `proc_open(): Command conversion failed`**：这是框架在 Windows 控制台渲染异常时获取终端宽度失败，真实错误被盖住了。先执行 `set ANSICON=200x1000 (200x50)` 再运行命令，即可看到原始报错。
- **MySQL 价格不更新但 Redis 有数据**：检查 `market:db_flush` 是否在运行。
- **订阅方回补全部 403**：运行 `php think market:inner_check --url=http://127.0.0.1:<站点端口>`，它会区分 IP 不在白名单、token 未配置、token 不匹配几种情况。
- **进程日志**：`root/runtime/log/`，业务日志按通道和日期分文件。

## 开发规范

项目编码、注释、架构约定见 `.agents/`：

- `.agents/skills/Project_Rules/SKILL.md` 架构与目录
- `.agents/skills/Coding_Standards/SKILL.md` 编码规范（状态值、bcmath 精度、Layui、数据库、安全）
- `.agents/skills/Comment_Standards/SKILL.md` 注释规范
- `.agents/roles/` 后端开发 / 代码审查职责

## 版权声明

Copyright © 2026 jianxian. All Rights Reserved.

本仓库仅作个人作品展示，未授予任何开源许可。未经作者书面许可，不得复制、修改、分发或用于商业用途。
