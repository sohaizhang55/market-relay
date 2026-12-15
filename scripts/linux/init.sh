#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/env.sh"

# lib/env.sh 已把当前目录切到 root/：seed 里的 SQL 路径是相对的（'./database/xxx.sql'），
# 不在 root/ 下跑一个都找不到，而那几个 seeder 找不到文件时只 echo 不抛异常 —— 装机会"成功"跑完但数据全是空的

# 本机 config/*.php 由 *.sample.php 复制并改好之后才能初始化；缺文件 / 缺 key 时 ConfigGuard 把缺失项打到 stderr
"$PHP_BIN" think list >/dev/null || { echo "[Error] 本机 config/*.php 不完整（缺失项见上方），按对应的 *.sample.php 补齐后再初始化"; exit 1; }

# db 数据初始化
"$PHP_BIN" think migrate:run
"$PHP_BIN" think seed:run -s InitMasterMenu
"$PHP_BIN" think seed:run -s AddAdminUser

# 初始数据
# InitMarketData 必须在 InitExchangePair 之前：交易对的 source_key 指向 market_data 里的行情源
"$PHP_BIN" think seed:run -s InitCoinCategory
"$PHP_BIN" think seed:run -s InitMarketData
"$PHP_BIN" think seed:run -s InitExchangePair

# 节假日休市日历（幂等，update.sh 每次部署也会重跑）
"$PHP_BIN" think market:import_calendar
