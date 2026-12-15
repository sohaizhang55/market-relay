#!/bin/bash
#
# Go 分发试跑 —— 影子模式与 PHP 分发并行：只读影子脏集合、只监听旁路端口，不动现有订阅方
#
# 独立  本脚本只读 go/.env（模板 go/.env.example），不读、不改 market-relay 的 root/ 配置，也不启停 PHP 进程。
#       PHP 侧要配合的两件事（Redis 指向同一个库、打开影子脏集合）由人按提示手动做，见下方「前提」
# 前提  1. Linux 版二进制 go/market_dispatch_go 已就位（仓库自带；自行编译见 setup 的提示）
#       2. go/.env 的 REDIS_* 与 market-relay root/config/cache.php 的 stores.redis 指向同一个 Redis、同一个库、同一个前缀
#       3. market-relay root/config/market.php 的 dispatch.shadow_dirty 改为 true，并重启 PHP 行情进程
#          （bash scripts/linux/restart_market.sh）—— 否则 Go 读不到任何脏字段，compare 会看到 0 帧
# 产物  go/.env · go/logs/dispatch_{1,2}.log · go/logs/dispatch_{1,2}.pid
#
# 用法:
#   bash go/install.sh setup        # 赋执行权限、自检、从 go/.env.example 生成 go/.env（已存在则不动）
#   bash go/install.sh start        # 启动现货 + 合约 Go 分发（固定读影子脏集合）
#   bash go/install.sh status       # 进程、端口、日志尾
#   bash go/install.sh compare 2    # Go 与 PHP 同时 watch 20 秒并排对比；1 现货 / 2 合约，默认 2
#   bash go/install.sh stop         # 停 Go 分发
#   bash go/install.sh cleanup      # 停 Go 分发，并提示 PHP 侧要手动恢复的项
#
# 外部访问  默认只监听 127.0.0.1。要让别的机器连：go/.env 改 DISPATCH_HOST=0.0.0.0、按需填 DISPATCH_ALLOW_IPS
#           （白名单精确匹配来源 IP，本机 compare 需要包含 127.0.0.1），防火墙放行 18594 / 18595，再 start
#
# 退出码  0 = 成功；1 = 失败（原因见输出）

set -uo pipefail

# 只按本脚本所在目录定位，不依赖仓库其它部分
GO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GO_ENV="$GO_DIR/.env"
GO_ENV_EXAMPLE="$GO_DIR/.env.example"
BIN="$GO_DIR/market_dispatch_go"
LOG_DIR="$GO_DIR/logs"

fail() { echo "[FAIL] $*" >&2; exit 1; }
ok()   { echo "[OK] $*"; }
info() { echo "[Info] $*"; }

# 读 go/.env 里某个键的值，去掉两边引号；没有这一行时输出默认值
env_get() {
    local key="$1" def="${2:-}" line
    line="$(grep -E "^${key}=" "$GO_ENV" 2>/dev/null | tail -n 1)"
    if [ -z "$line" ]; then
        echo "$def"
        return
    fi
    line="${line#*=}"
    line="${line%\"}"; line="${line#\"}"
    line="${line%\'}"; line="${line#\'}"
    echo "$line"
}

# 读 go/.env 里必须写出的键：没有这一行或值为空就失败，不替人猜
env_need() {
    local v
    v="$(env_get "$1")"
    [ -n "$v" ] || fail "go/.env 缺 $1（取值见 go/.env.example）"
    echo "$v"
}

pid_file() { echo "$LOG_DIR/dispatch_$1.pid"; }
log_file() { echo "$LOG_DIR/dispatch_$1.log"; }
type_name() { [ "$1" = 1 ] && echo "现货" || echo "合约"; }

# 某类 Go 分发的 pid，进程不在时输出空
running_pid() {
    local pf pid
    pf="$(pid_file "$1")"
    [ -f "$pf" ] || return 0
    pid="$(cat "$pf")"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        echo "$pid"
    fi
}

# 默认值与 Go 配置加载（internal/config）一致：二进制没写这一行时也用同一个端口
go_port() {
    if [ "$1" = 1 ]; then env_get DISPATCH_SPOT_PORT 18594; else env_get DISPATCH_SWAP_PORT 18595; fi
}

# 并排对比要连的 PHP 分发端口：只有 compare 用，Go 二进制不读
php_port() {
    if [ "$1" = 1 ]; then env_need COMPARE_PHP_SPOT_PORT; else env_need COMPARE_PHP_SWAP_PORT; fi
}

# PHP 侧影子脏集合的手动步骤：本脚本不碰 market-relay 的配置与进程
shadow_hint() {
    local val="$1"
    echo "   market-relay 侧（手动）：root/config/market.php 的 dispatch.shadow_dirty 改为 $val，再 bash scripts/linux/restart_market.sh"
}

check_ready() {
    [ -x "$BIN" ] || fail "$BIN 不存在或没有执行权限，先跑：bash go/install.sh setup"
    [ -f "$GO_ENV" ] || fail "找不到 $GO_ENV，先跑：bash go/install.sh setup"
}

do_setup() {
    [ -f "$BIN" ] || fail "找不到 $BIN，先编译 Linux 版：cd go && GOOS=linux GOARCH=amd64 go build -buildvcs=false -trimpath -o market_dispatch_go ."
    chmod +x "$BIN" || fail "chmod 失败"

    # 不带参数运行会打印用法并以 2 退出；能打印出「用法」说明二进制能在本机执行。
    # 先存进变量再判断：直接接管道的话，pipefail 会把正常的退出码 2 当成失败
    local usage
    usage="$("$BIN" 2>&1)"
    case "$usage" in
        *用法*) ;;
        *) fail "$BIN 无法运行（输出：${usage:-无}）。确认编译时设了 GOOS=linux GOARCH=amd64，且上传后文件完整" ;;
    esac
    ok "二进制可执行"

    if [ -f "$GO_ENV" ]; then
        ok "go/.env 已存在，不覆盖"
    else
        cp "$GO_ENV_EXAMPLE" "$GO_ENV" || fail "无法从 go/.env.example 生成 go/.env"
        ok "已从 go/.env.example 生成 go/.env"
    fi

    # Redis 连错库或前缀不报错，只会静默读到别的键 —— 把当前值摆出来让人核对，不自动去 PHP 那边取
    echo "── 请核对 go/.env 的 Redis 与 market-relay root/config/cache.php 的 stores.redis 一致："
    echo "   REDIS_HOST=$(env_get REDIS_HOST) REDIS_PORT=$(env_get REDIS_PORT) REDIS_DB=$(env_get REDIS_DB)" \
         "REDIS_PREFIX=$(env_get REDIS_PREFIX) REDIS_PASSWORD=$([ -n "$(env_get REDIS_PASSWORD)" ] && echo 已设置 || echo 无)"
    echo "── compare 要连的 PHP 分发端口：COMPARE_PHP_SPOT_PORT=$(env_get COMPARE_PHP_SPOT_PORT 未设置)" \
         "COMPARE_PHP_SWAP_PORT=$(env_get COMPARE_PHP_SWAP_PORT 未设置)（与 root/config/market.php 的 dispatch.ports 一致）"
    echo "下一步：改好 go/.env 后，按下面一行打开 PHP 侧影子脏集合，再 bash go/install.sh start"
    shadow_hint true
}

do_start() {
    check_ready
    env_need REDIS_HOST >/dev/null

    local t pid log
    for t in 1 2; do
        if [ -n "$(running_pid "$t")" ]; then
            info "$(type_name "$t") Go 分发已在运行，先停掉再启动"
            stop_one "$t"
        fi
        log="$(log_file "$t")"
        # -dirty shadow 写死：本脚本只做并行试跑，不管 go/.env 的 DISPATCH_DIRTY 写了什么，都不能读正式脏集合跟 PHP 抢数据
        nohup "$BIN" dispatch -t "$t" -dirty shadow -config "$GO_ENV" </dev/null >>"$log" 2>&1 &
        echo $! > "$(pid_file "$t")"
    done

    sleep 2
    local failed=0
    for t in 1 2; do
        pid="$(running_pid "$t")"
        if [ -n "$pid" ]; then
            ok "$(type_name "$t") Go 分发已启动 pid=$pid 端口=$(go_port "$t") 日志=go/logs/dispatch_$t.log"
        else
            echo "[FAIL] $(type_name "$t") Go 分发没起来，日志末尾：" >&2
            tail -n 10 "$(log_file "$t")" >&2
            failed=1
        fi
    done
    [ "$failed" = 0 ] || exit 1
    echo "提醒：Go 只读影子脏集合，PHP 侧没打开时不会有任何数据"
    shadow_hint true
    echo "下一步：bash go/install.sh compare 2"
}

# 先 TERM 让进程写停机标记、正常退出（心跳检查不会误报），10 秒还不退再 KILL
stop_one() {
    local t="$1" pid i
    pid="$(running_pid "$t")"
    if [ -z "$pid" ]; then
        rm -f "$(pid_file "$t")"
        return
    fi
    kill -TERM "$pid" 2>/dev/null
    for i in $(seq 1 10); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null
        info "$(type_name "$t") Go 分发 10 秒内没退出，已强制结束 pid=$pid"
    else
        ok "$(type_name "$t") Go 分发已停止 pid=$pid"
    fi
    rm -f "$(pid_file "$t")"
}

do_stop() {
    stop_one 1
    stop_one 2
    # 兜底：pid 文件丢了但进程还在（例如手动用 nohup 起的）
    if pgrep -f "$BIN dispatch" >/dev/null 2>&1; then
        pkill -TERM -f "$BIN dispatch"
        info "已停止不在 pid 文件里的 Go 分发进程"
    fi
}

do_status() {
    local t pid port
    for t in 1 2; do
        pid="$(running_pid "$t")"
        port="$(go_port "$t")"
        echo "── $(type_name "$t")（-t $t）"
        if [ -n "$pid" ]; then
            echo "   进程  运行中 pid=$pid"
        else
            echo "   进程  未运行"
        fi
        # 不接 grep -q 管道：grep 提前退出会让 ss 收到 SIGPIPE，pipefail 下判成没监听
        if [[ "$(ss -lnt 2>/dev/null)" =~ :${port}[[:space:]] ]]; then
            echo "   端口  $port 在监听"
        else
            echo "   端口  $port 没在监听"
        fi
        if [ -f "$(log_file "$t")" ]; then
            echo "   日志末尾："
            tail -n 3 "$(log_file "$t")" | sed 's/^/     /'
        fi
    done
    echo "── 监听地址    go/.env DISPATCH_HOST=$(env_get DISPATCH_HOST 127.0.0.1)（改完要 start 重启才生效）"
    echo "── 影子脏集合  属于 PHP 侧，本脚本不读；compare 一直 0 帧时去 root/config/market.php 看 dispatch.shadow_dirty"
}

do_compare() {
    local t="${1:-2}" go_out php_out gp pp
    [ "$t" = 1 ] || [ "$t" = 2 ] || fail "compare 的参数只能是 1（现货）或 2（合约）"
    check_ready
    [ -n "$(running_pid "$t")" ] || fail "$(type_name "$t") Go 分发没在运行，先跑：bash go/install.sh start"
    gp="$(go_port "$t")"
    pp="$(php_port "$t")" || exit 1

    go_out="$(mktemp)"; php_out="$(mktemp)"
    info "同时 watch 20 秒：Go 端口 $gp / PHP 端口 $pp"
    "$BIN" watch -t "$t" -config "$GO_ENV" -dur 20s -show 0 >"$go_out" 2>&1 &
    "$BIN" watch -t "$t" -config "$GO_ENV" -port "$pp" -dur 20s -show 0 >"$php_out" 2>&1 &
    wait

    echo "════ Go（$gp）"
    cat "$go_out"
    echo "════ PHP（$pp）"
    cat "$php_out"
    rm -f "$go_out" "$php_out"
    echo "两边每秒帧数、各类 stream 数量大致接近即正常；Go 一直 0 帧，多半是 PHP 侧影子脏集合没打开或 REDIS_PREFIX 不对"
}

do_cleanup() {
    do_stop
    echo "Go 分发已停止（go/.env 与 go/logs/ 保留，可直接删除）。要回到试跑前状态，还要手动关掉 PHP 侧影子脏集合："
    shadow_hint false
}

mkdir -p "$LOG_DIR" || fail "无法创建 $LOG_DIR"
case "${1:-}" in
    setup)          do_setup ;;
    start)          do_start ;;
    status)         do_status ;;
    compare)        do_compare "${2:-2}" ;;
    stop)           do_stop ;;
    cleanup)        do_cleanup ;;
    *)
        echo "用法: bash go/install.sh setup|start|status|compare [1|2]|stop|cleanup" >&2
        exit 1
        ;;
esac
