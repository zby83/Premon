unit module Premon::Paths;

# Premon 自己的运行时目录（不占用 Precache 的 runtime.json）：
#   ~/.premon/
#     ├── runtime.json    当前开发服务器 pid / port / url / app / preload
#     └── logs/           （预留）
# PREMON_HOME 环境变量可覆盖根目录（测试隔离 / 调试用）。

our sub premon-root(--> IO::Path:D) is export {
    my $env = %*ENV<PREMON_HOME>;
    return $env.IO.absolute.IO if $env.defined && $env.chars;
    $*HOME.add('.premon');
}

our sub runtime-file(--> IO::Path:D) is export { premon-root.add('runtime.json') }
our sub logs-dir(--> IO::Path:D) is export { premon-root.add('logs') }

our sub ensure-dirs(--> Nil) is export {
    premon-root.mkdir unless premon-root.e;
    logs-dir.mkdir unless logs-dir.e;
}
