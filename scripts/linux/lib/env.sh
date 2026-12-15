#!/bin/bash
# =============================================================================
#  scripts/linux/*.sh 共用：定位仓库、确定 PHP 解释器、进入 root/
#
#  仓库路径按本文件所在位置推导（scripts/linux/lib/ 的上三级），代码放在哪都能跑，
#  不依赖固定的部署目录。
#
#  source 之后当前目录就是 root/：php think 一律写成 "$PHP_BIN" think xxx。
#  不用绝对路径的 think —— seed 里的 SQL 路径是相对的（'./database/xxx.sql'），
#  不在 root/ 下跑一个都找不到，而那几个 seeder 找不到文件时只 echo 不抛异常。
#
#  PHP 解释器：scripts/linux/config.env 里配了 PHP_BIN 就用它（cp config.sample.env config.env），
#  没有该文件则用 PATH 里的 php。服务器上多版本 PHP 共存、或 cron 的 PATH 与登录 shell 不同时一定要配：
#  否则可能悄悄跑在另一个 PHP 版本上。本仓库的脚本只在这里决定用哪个 PHP，别处不要再猜
#
#  用法：
#      source "$(dirname "${BASH_SOURCE[0]}")/lib/env.sh"
#  之后可用 PROJECT_DIR / ROOT_DIR / PHP_BIN，以及 cfg_get 读应用配置
# =============================================================================

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ROOT_DIR="$PROJECT_DIR/root"

if [ ! -f "$ROOT_DIR/think" ]; then
    echo "[Error] 找不到 $ROOT_DIR/think，请确认 scripts/linux/ 位于仓库根目录下" >&2
    exit 1
fi

if [ -f "$PROJECT_DIR/scripts/linux/config.env" ]; then
    source "$PROJECT_DIR/scripts/linux/config.env"
fi
PHP_BIN="${PHP_BIN:-php}"

cd "$ROOT_DIR" || { echo "[Error] 进不去 $ROOT_DIR" >&2; exit 1; }
echo "[Info] 仓库: $PROJECT_DIR · PHP: $PHP_BIN"

# 读一个应用配置的生效值（root/config/*.php），例：cfg_get cache.stores.redis.host
#   true/false 输出 1/0，数组输出 JSON；没有这个 key 或本机配置不完整时输出为空、返回非 0
cfg_get() { (cd "$ROOT_DIR" && "$PHP_BIN" think market:config_check --get="$1"); }
