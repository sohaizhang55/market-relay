#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/env.sh"

# 必须在任何 php think 之前：新版本的 config/*.sample.php 可能加了 key，本机副本缺 key 时框架直接起不来
# （app\lib\ConfigGuard 会把缺的项打到 stderr）。先在这里拦下，免得迁移跑到一半才失败
"$PHP_BIN" think list >/dev/null || { echo "[Error] 本机 config/*.php 不完整（缺失项见上方），按对应的 *.sample.php 补齐后再部署"; exit 1; }

"$PHP_BIN" think migrate:run
"$PHP_BIN" think xadmin:task 

# migrate 刚加过列，缓存没清干净后面就会跑在旧的表结构/权限节点上，中止比带病继续安全
bash "$SCRIPT_DIR/clear.sh" || { echo "[Error] clear.sh 执行失败，中止部署"; exit 1; }

# 节假日休市日历导入：数据文件随代码走（root/database/market_calendar_holiday.json，由
# 离线工具 export_exchange_calendars.py 产出，不在本仓库），这里只把它灌进 market_calendar_holiday 表。
# 幂等（按 calendar_code + holiday_date upsert），重跑报 0 行改动，所以直接挂进常规部署流程。
# 只覆盖 source='exchange_calendars' 的行，运维在后台手工加的临时调休不会被冲掉。
# 覆盖体检读的是 market_data.calendar_code（源维度，2026-09-18 从 coin_list 迁来），
# 报「哪本日历有行情源跟着走、却一条假日都没有」。那一列由种子随代码走，无需回填任务。
# 退出码非 0 有两种可能：导入本身失败，或导入成功但体检发现假日数据快到期 / 已到期。
# 两种的后果相同（tradfi 标的节假日照常开盘），所以合并成一条提示，细节看上方输出。
# 不中止部署 —— 假日缺失不动现有交易（tradfi 标的还没有交易对）；但必须喊出来，
# 因为「节假日照常开盘」正是上游文档反复点名的、最难发现的那个方向。
"$PHP_BIN" think market:import_calendar \
    || echo "[Warn] 节假日日历导入或体检报告了问题（见上方输出）—— 放着不管会让 tradfi 标的节假日照常开盘"

# 本机 config/*.php 是模板复制出来的，模板升级改了推荐值不会自动跟进：列出本机与模板不一致的值给人核对。
# 只读、不计入失败 —— 按机器改的项（端口、密码、token）本来就该不同
echo "[Info] 本机配置与 *.sample.php 的差异（升级后逐项核对要不要跟进模板的新值）："
"$PHP_BIN" think market:config_check --diff
