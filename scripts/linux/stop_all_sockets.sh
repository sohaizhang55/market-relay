#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/env.sh"

# ======================================================================
#  Stop All Daemon and Socket Processes for market-relay
# ======================================================================

echo "=========================================="
# 清单与 restart_market.sh 启动的常驻进程一一对应；那边增删进程，这里要同步。
# market-relay 不启动 Workerman Gateway，也没有撮合 / 结算引擎，无需停止。

# 1. 停止行情数据采集器（直连/数据源方）
echo "Step 1: Stopping Market Data Collectors..."
"$PHP_BIN" think market:huobi stop -t 1
"$PHP_BIN" think market:huobi stop -t 2
"$PHP_BIN" think market:binance stop -t 1
"$PHP_BIN" think market:binance stop -t 2
"$PHP_BIN" think market:bingx stop -t 2
"$PHP_BIN" think market:db_flush stop

# 2. 停止分发 / 回补器 / 费率进程
echo "Step 2: Stopping Market Dispatcher / Price Fallback / Kline Backfill / Funding..."
"$PHP_BIN" think market:dispatch stop -t 1
"$PHP_BIN" think market:dispatch stop -t 2
"$PHP_BIN" think market:price_fallback stop -e huobi
"$PHP_BIN" think market:price_fallback stop -e binance
"$PHP_BIN" think market:price_fallback stop -e bingx
"$PHP_BIN" think market:kline_backfill stop -e huobi
"$PHP_BIN" think market:kline_backfill stop -e binance
"$PHP_BIN" think market:kline_backfill stop -e bingx
"$PHP_BIN" think market:funding stop -e huobi
"$PHP_BIN" think market:funding stop -e binance
"$PHP_BIN" think market:funding stop -e bingx
"$PHP_BIN" think market:source_select stop

echo "=========================================="
echo "All market daemons have been stopped."
echo "You can now safely perform database migrations."
echo "=========================================="
