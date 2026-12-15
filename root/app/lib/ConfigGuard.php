<?php

declare(strict_types=1);

namespace app\lib;

use think\Service;

/**
 * 本机配置守卫：每个 config/{name}.sample.php 都必须有本机副本 config/{name}.php，且模板里的 key 一个不少
 *
 * 背景  按机器不同的配置走「入库模板 cp 成本机副本」：模板入库，副本 gitignore。代码读配置不带默认值，
 *       副本少一个 key 时 config() 静默返回 null，经 (int) / (bool) 转换后变成看似合法的 0 / false，所以要在启动时拦
 * 拦截  注册在 app/service.php，App::load() 加载完 config 后调 register()，一次性抛出全部问题（web 与 php think 都拦）
 * 判据  只比 key 不比值：关联数组逐层往下比，列表与空数组整体算一个值（[] 与 ['a','b'] 都合法）
 * 漂移  值不一致不拦 —— 副本本来就是要改的。升级后模板改了推荐值，用 php think market:config_check --diff 看
 * 范围  OPTIONAL 里的模板只在装机时用一次（admin：AddAdminUser 种子用完建议删除），不要求副本存在
 */
final class ConfigGuard extends Service
{
    /** 只在装机时用、用完可以删的模板 */
    private const OPTIONAL = ['admin'];

    /**
     * 比对模板与本机副本，有缺失就中断启动：web 抛异常，命令行写 stderr 并以 1 退出
     *
     * @throws \RuntimeException web 请求下配置不完整
     */
    public function register(): void
    {
        $problems = self::problems($this->app->getConfigPath());
        if ($problems === []) return;

        $msg = sprintf(
            '本机配置不完整（%d 项）：%s —— 按对应的 config/*.sample.php 补齐（模板里的值即推荐值）',
            count($problems),
            implode('；', $problems)
        );
        // 命令行不能抛：ThinkAdmin 的 RuntimeService::doConsoleInit 会吞掉异常、把消息打到 stdout 并以 0 退出，
        // 部署脚本判不出失败，$(php think ... --get=KEY) 还会把这条消息当成配置值读走
        if (PHP_SAPI === 'cli') {
            fwrite(STDERR, '[ConfigGuard] ' . $msg . PHP_EOL);
            exit(1);
        }
        throw new \RuntimeException($msg);
    }

    /**
     * 列出缺失的副本与缺失的 key
     *
     * @param string $configDir config 目录，带结尾分隔符
     * @return list<string> 每项一句话，例：「config/market.php 缺 dispatch.tick_ms」
     */
    public static function problems(string $configDir): array
    {
        $out = [];
        foreach (self::pairs($configDir) as $name => [$sample, $local]) {
            if ($local === null) {
                if (!in_array($name, self::OPTIONAL, true)) {
                    $out[] = "config/{$name}.php 不存在（cp config/{$name}.sample.php config/{$name}.php 后按机器修改）";
                }
                continue;
            }
            $missing = self::missingKeys($sample, $local);
            if ($missing !== []) {
                $out[] = "config/{$name}.php 缺 " . implode(', ', $missing);
            }
        }
        return $out;
    }

    /**
     * 本机副本与模板的值差异，供升级后核对漂移
     *
     * @param string $configDir config 目录，带结尾分隔符
     * @return list<array{0: string, 1: string, 2: mixed, 3: mixed}> [配置名, key 路径, 模板值, 本机值]；
     *         本机值为 self::class 表示副本缺这个 key，模板值为 self::class 表示模板里已没有这个 key（多半已废弃）
     */
    public static function diff(string $configDir): array
    {
        $out = [];
        foreach (self::pairs($configDir) as $name => [$sample, $local]) {
            if ($local === null) continue;
            self::walkDiff($name, '', $sample, $local, $out);
        }
        return $out;
    }

    /**
     * 每个模板及其本机副本的内容
     *
     * @return array<string, array{0: array, 1: ?array}> 配置名 => [模板, 副本]，副本不存在为 null
     */
    private static function pairs(string $configDir): array
    {
        $out = [];
        foreach (glob($configDir . '*.sample.php') ?: [] as $file) {
            $name = basename($file, '.sample.php');
            $localFile = $configDir . $name . '.php';
            $out[$name] = [
                (array)include $file,
                is_file($localFile) ? (array)include $localFile : null,
            ];
        }
        return $out;
    }

    /** 关联数组才逐层比 key；列表、空数组整体算一个值 */
    private static function isNode(mixed $v): bool
    {
        return is_array($v) && $v !== [] && !array_is_list($v);
    }

    /**
     * @return list<string> 缺失的 key 路径，用 . 连接
     */
    private static function missingKeys(array $sample, array $local, string $prefix = ''): array
    {
        $out = [];
        foreach ($sample as $k => $v) {
            $path = $prefix . $k;
            if (!array_key_exists($k, $local)) {
                $out[] = $path;
            } elseif (self::isNode($v) && is_array($local[$k])) {
                array_push($out, ...self::missingKeys($v, $local[$k], $path . '.'));
            }
        }
        return $out;
    }

    private static function walkDiff(string $name, string $prefix, array $sample, array $local, array &$out): void
    {
        foreach ($sample as $k => $v) {
            $path = $prefix . $k;
            if (!array_key_exists($k, $local)) {
                $out[] = [$name, $path, $v, self::class];
            } elseif (self::isNode($v) && self::isNode($local[$k])) {
                self::walkDiff($name, $path . '.', $v, $local[$k], $out);
            } elseif ($v !== $local[$k]) {
                $out[] = [$name, $path, $v, $local[$k]];
            }
        }
        foreach (array_diff_key($local, $sample) as $k => $v) {
            $out[] = [$name, $prefix . $k, self::class, $v];
        }
    }
}
