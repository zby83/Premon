unit module Premon::Paths;

# Premon 运行时目录布局（不占用 Precache 的 runtime.json）：
#   ~/.premon/
#     └── projects/<key>/            按项目根目录绝对路径哈希隔离
#           ├── runtime.json          当前开发服务器 pid / port / url / app / preload
#           ├── server.lock           单实例锁（pid / started_at）
#           └── logs/                 （预留）
# PREMON_HOME 环境变量可覆盖根目录（测试隔离 / 调试用）。

use nqp;

our sub premon-root(--> IO::Path:D) is export {
    my $env = %*ENV<PREMON_HOME>;
    return $env.IO.absolute.IO if $env.defined && $env.chars;
    $*HOME.add('.premon');
}

#| 项目键：项目根目录绝对路径（Windows 下小写归一）的 sha1 前 12 位。
our sub project-key(IO::Path:D $root --> Str:D) is export {
    my $abs = $root.absolute.IO.cleanup.Str;
    $abs = $abs.lc if $*VM.osname.lc.contains('win');
    nqp::sha1($abs).lc.substr(0, 12);
}

our sub projects-dir(--> IO::Path:D) is export { premon-root.add('projects') }
our sub project-dir(IO::Path:D $root = $*CWD --> IO::Path:D) is export {
    projects-dir.add(project-key($root));
}
our sub runtime-file(IO::Path:D $root = $*CWD --> IO::Path:D) is export {
    project-dir($root).add('runtime.json');
}
our sub lock-file(IO::Path:D $root = $*CWD --> IO::Path:D) is export {
    project-dir($root).add('server.lock');
}
our sub logs-dir(IO::Path:D $root = $*CWD --> IO::Path:D) is export {
    project-dir($root).add('logs');
}
our sub metrics-file(IO::Path:D $root = $*CWD --> IO::Path:D) is export {
    project-dir($root).add('metrics.jsonl');
}

our sub ensure-dirs(IO::Path:D $root = $*CWD --> Nil) is export {
    projects-dir.mkdir unless projects-dir.e;
    project-dir($root).mkdir unless project-dir($root).e;
    logs-dir($root).mkdir unless logs-dir($root).e;
}
