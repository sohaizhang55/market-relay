<?php

declare(strict_types=1);

namespace app\command;

use think\console\Command;
use think\console\Input;
use think\console\input\Option;
use think\console\Output;
use think\facade\Config;

/**
 * 行情链路配置自检：一屏列出本机实际生效的 market.* 配置并逐项判定
 *
 * 命令  market:config_check
 * 触发  手动；scripts/linux/market_health.sh 巡检时调用
 * 单例  无，只读
 *
 * 本机配置 config/*.php 由 config/*.sample.php 复制而来；缺 key 时框架启动即报错（app\lib\ConfigGuard），走不到本命令。
 * 本命令回答的是「key 都在，值配得对不对」，以及「本机与模板差了哪些值」（模板升级后本机副本不会跟着变）。
 *
 * 用法
 *   php think market:config_check            生效值 + 逐项判定，有 bad 项退出码 1
 *   php think market:config_check --verify   只给退出码
 *   php think market:config_check --diff     列出全部 config/*.php 与模板不一致的值（只读，退出码恒 0）
 *   php think market:config_check --get=KEY  打印一个配置的生效值，供 shell 脚本读取（KEY 如 cache.stores.redis.host）
 *
 * 影响面
 *   配置  market.inner_api · market.dispatch · market.debug_source_keys · market.kline_backfill ·
 *         market.rest_fallback · market.stale_seconds
 */
class MarketConfigCheck extends Command
{
    /** 仓库里公开过的 token，等同未配置 */
    private const COMPROMISED_TOKENS = ['d9cc1aebefd19991b9722445d7b7067b9'];

    protected function configure()
    {
        $this->setName('market:config_check')
            ->addOption('verify', null, Option::VALUE_NONE, '只给退出码，供部署脚本调用')
            ->addOption('diff', null, Option::VALUE_NONE, '列出本机 config/*.php 与 *.sample.php 不一致的值')
            ->addOption('get', null, Option::VALUE_REQUIRED, '打印一个配置的生效值（标量原样，true/false 为 1/0，数组为 JSON）')
            ->setDescription('列出本机生效的行情配置并逐项判定');
    }

    protected function execute(Input $input, Output $output)
    {
        $key = (string)$input->getOption('get');
        if ($key !== '') {
            return $this->printValue($output, $key);
        }
        if ($input->getOption('diff')) {
            $this->printDiff($output);
            return 0;
        }

        return $this->reportEffective($output, (bool)$input->getOption('verify')) > 0 ? 1 : 0;
    }

    /**
     * 列出实际生效的配置并逐项判定，一行一个，带判定与一句话原因
     *
     * @return int 有问题的项数
     */
    private function reportEffective(Output $output, bool $quiet): int
    {
        $rows = [];   // [级别, 键, 值, 说明]  级别: ok|warn|bad
        $add = function (string $lv, string $k, $v, string $note = '') use (&$rows) {
            $rows[] = [$lv, $k, is_bool($v) ? ($v ? 'true' : 'false') : (string)$v, $note];
        };
        $cfg = fn(string $k) => Config::get('market.' . $k);

        // ── inner_api 鉴权 ──────────────────────────────────────────────────
        $token = (string)$cfg('inner_api.token');
        if ($token === '') {
            $add('bad', 'inner_api.token', '(空)', '必填。与订阅方填同一个，空 = /inner_api/* 一律 403');
        } elseif (in_array($token, self::COMPROMISED_TOKENS, true)) {
            $add('bad', 'inner_api.token', '(仓库公开的历史默认值)', '必须改掉，等同未配置');
        } else {
            $add('ok', 'inner_api.token', '已配置(' . strlen($token) . ' 字符)', '与订阅方必须一致');
        }
        $ips = (string)$cfg('inner_api.allow_ips');
        $add($ips === '' ? 'warn' : 'ok', 'inner_api.allow_ips',
            $ips === '' ? '(空)' : $ips, $ips === '' ? '不限制来源 IP' : '');

        // ── 分发 ────────────────────────────────────────────────────────────
        $host = (string)$cfg('dispatch.host');
        $hostOk = in_array($host, ['0.0.0.0', '127.0.0.1', 'localhost'], true);
        $add($hostOk ? 'ok' : 'bad', 'dispatch.host', $host,
            $hostOk ? '' : '⚠️ 云主机的公网 IP 不在本机网卡上，bind 会失败；对外监听填 0.0.0.0');
        // 现货 / 合约各一个分发进程、各一个端口；两个端口相同时后起的那个会 bind 失败；填 0 时 market:dispatch 拒绝启动
        $spotPort = (int)$cfg('dispatch.ports.' . \app\enum\MarketDataTypeEnum::SPOT->value);
        $swapPort = (int)$cfg('dispatch.ports.' . \app\enum\MarketDataTypeEnum::SWAP->value);
        $unset = '未配置：config/market.php 的 dispatch.ports 为 0（推荐值见 market.sample.php），market:dispatch 会拒绝启动';
        $add($spotPort > 0 ? 'ok' : 'bad', 'dispatch.ports 现货', $spotPort, $spotPort > 0 ? '' : $unset);
        if ($swapPort <= 0) {
            $add('bad', 'dispatch.ports 合约', $swapPort, $unset);
        } else {
            $add($spotPort !== $swapPort ? 'ok' : 'bad', 'dispatch.ports 合约', $swapPort,
                $spotPort !== $swapPort ? '' : '⚠️ 与现货端口相同，两个分发进程只能起一个');
        }

        $add('ok', 'dispatch.tick_ms', (int)$cfg('dispatch.tick_ms'));

        // ── 其它 ────────────────────────────────────────────────────────────

        // 能同时砍掉采集 / 回补 / 心跳判活三处的开关，最该出现在这一屏上
        $dsk = array_filter((array)$cfg('debug_source_keys'));
        $add($dsk === [] ? 'ok' : 'warn', 'debug_source_keys',
            $dsk === [] ? '(空 -> 全部源)' : implode(',', $dsk),
            $dsk === [] ? '' : '⚠️ 其余源全部不采集 / 不回补 / 不判活 —— 心跳告警也被同一份配置关掉了');

        $kb = (bool)$cfg('kline_backfill.enable');
        $add($kb ? 'ok' : 'warn', 'kline_backfill.enable', $kb,
            $kb ? '' : '⚠️ 关着则缺口无人补，收盘蜡烛的 REST 复核也一并停');
        $rf = (bool)$cfg('rest_fallback.enable');
        $add($rf ? 'ok' : 'warn', 'rest_fallback.enable', $rf,
            $rf ? '' : '⚠️ 关着则 WS 断流期间价格完全停更');
        $stale = (int)$cfg('stale_seconds');
        $add('ok', 'stale_seconds', $stale,
            '共用：监控页 / 价格过期告警 / REST 兜底阈值');

        // 显示结果而不是输入：lead_seconds 是提前量不是绝对阈值，光看两个配置值推不出真实行为
        $lead   = (int)$cfg('rest_fallback.lead_seconds');
        $maxAge = max(1, $stale - $lead);
        $add($maxAge <= 5 ? 'bad' : 'ok', 'rest_fallback 触发阈值', $maxAge . 's',
            $maxAge <= 5
                ? "⚠️ = stale_seconds({$stale}) - lead_seconds({$lead})，已塌到 {$maxAge} 秒："
                  . '兜底每轮都会认为所有源都过期、持续打交易所 REST。调 stale_seconds 时必须同步调 lead_seconds'
                : "= stale_seconds({$stale}) - lead_seconds({$lead})；WS 静默这么久就开始 REST 兜底");

        $bad = 0;
        foreach ($rows as [$lv, , , ]) if ($lv === 'bad') $bad++;

        if ($quiet) return $bad;

        $output->writeln('<info>[生效配置]</info>');
        foreach ($rows as [$lv, $k, $v, $note]) {
            $mark = ['ok' => ' ', 'warn' => '<comment>!</comment>', 'bad' => '<error>x</error>'][$lv];
            $output->writeln(sprintf('  %s %-30s %-26s %s', $mark, $k, $v, $note));
        }
        $output->writeln($bad > 0
            ? sprintf('<error>[配置][FAIL]</error> %d 项必须修正（上面标 x 的）', $bad)
            : '<info>[配置][OK]</info> 生效配置没有问题');
        $output->writeln('');
        return $bad;
    }

    /**
     * 打印一个配置的生效值，一行，供 shell 脚本 $(...) 读取
     *
     * @return int 0 = 有这个 key；1 = 没有（输出为空）
     */
    private function printValue(Output $output, string $key): int
    {
        if (!Config::has($key)) {
            return 1;
        }
        $v = Config::get($key);
        $output->writeln(match (true) {
            is_bool($v)  => $v ? '1' : '0',
            is_array($v) => (string)json_encode($v, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES),
            default      => (string)$v,
        }, Output::OUTPUT_RAW);
        return 0;
    }

    /**
     * 列出本机副本与模板不一致的值：按机器改的（端口、密码、token）本来就该不同，
     * 要找的是模板升级改了推荐值、本机还停在旧值的项
     *
     * 密码 / 密钥类只标「不同」不打印值
     */
    private function printDiff(Output $output): void
    {
        $rows = \app\lib\ConfigGuard::diff(app()->getConfigPath());
        if ($rows === []) {
            $output->writeln('<info>[配置差异]</info> 本机 config/*.php 与模板完全一致');
            return;
        }

        $show = function (string $path, mixed $v): string {
            if ($v === \app\lib\ConfigGuard::class) return '(无此项)';
            if (preg_match('/password|token|secret|new_key/i', $path)) return '(已隐藏)';
            return is_string($v) ? var_export($v, true) : (string)json_encode($v, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES);
        };
        $output->writeln(sprintf('<info>[配置差异]</info> %d 项，格式：config/文件 key  模板值 -> 本机值', count($rows)));
        foreach ($rows as [$name, $path, $sample, $local]) {
            $output->writeln(sprintf('  config/%s.php  %-44s %s -> %s', $name, $path, $show($path, $sample), $show($path, $local)));
        }
        $output->writeln('按机器改的项（端口、密码、token 等）不同是正常的；其余的多半是模板升级改了推荐值，逐项决定要不要跟进。');
        $output->writeln('模板值为 (无此项) 的 key 已从模板删除，本机副本里可以删掉。');
    }
}
