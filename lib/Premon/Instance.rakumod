unit module Premon::Instance;

# 项目级单实例管理：
#   · runtime.json / server.lock 都放在 ~/.premon/projects/<key>/ 下
#   · 启动前检查已有实例：存活 → 拒绝（--force 可终止旧实例）；pid 不存在 → 清残留
#   · 进程存活检测：Windows 走 tasklist，类 Unix 走 kill -0

use JSON::Fast;
use Premon::Paths;

our sub pid-alive(Int:D $pid --> Bool:D) is export {
    return False if $pid <= 0;
    if $*VM.osname.lc.contains('win') {
        my $out = '';
        try {
            my $p = run('tasklist', '/FI', "PID eq $pid", '/FO', 'CSV', '/NH', :out, :err);
            $out = $p.out.slurp(:close);
            $p.err.slurp(:close);
        }
        return False unless $out.chars;
        return $out.contains('"' ~ $pid ~ '"');
    }
    else {
        # 容器 / WSL 里 PID 1 不一定回收僵尸进程；`kill -0` 对 Z 状态也返回 0。
        my $procf = "/proc/$pid/stat".IO;
        if $procf.e {
            my $stat = try $procf.slurp // '';
            my $idx = $stat.index(')');
            if $idx.defined {
                my @fields = $stat.substr($idx + 1).trim.split(/\s+/, 2);
                return False if (@fields[0] // '') eq 'Z';
            }
        }
        my $ok = False;
        try {
            my $p = run('kill', '-0', $pid.Str, :out, :err);
            $p.out.slurp(:close);
            $p.err.slurp(:close);
            $ok = $p.exitcode == 0;
        }
        $ok;
    }
}

our sub read-json-file(IO::Path:D $f --> Hash) is export {
    return %() unless $f.e;
    my $j = try from-json($f.slurp(:enc('utf8')));
    return %() unless $j.defined && $j ~~ Hash;
    %($j);
}

our sub read-runtime(IO::Path:D $root = $*CWD --> Hash) is export {
    read-json-file(runtime-file($root));
}

our sub read-lock(IO::Path:D $root = $*CWD --> Hash) is export {
    read-json-file(lock-file($root));
}

#| 当前项目实例状态：
#|   running=True  → 有存活实例（pid 来自 lock 或 runtime）
#|   stale=True    → 磁盘上有残留文件但 pid 已不存在（由调用方清理）
our sub status(IO::Path:D $root = $*CWD --> Hash) is export {
    my %lock = read-lock($root);
    my %rt = read-runtime($root);
    my $lock-pid = (%lock<pid> // 0).Int;
    my $rt-pid = (%rt<pid> // 0).Int;
    my $pid = $lock-pid > 0 ?? $lock-pid !! $rt-pid;
    my $has-files = lock-file($root).e || runtime-file($root).e;

    if $pid > 0 && pid-alive($pid) {
        my $url = (%rt<url> // '').Str;
        $url = "http://{%rt<host> // '127.0.0.1'}:{%rt<port> // '?'}/" unless $url.chars;
        return %(
            running => True,
            stale   => False,
            pid     => $pid,
            port    => (%rt<port> // 0).Int,
            url     => $url,
            runtime => %rt,
        );
    }
    %(
        running => False,
        stale   => $has-files && $pid > 0,
        pid     => $pid,
        port    => (%rt<port> // 0).Int,
        url     => '',
        runtime => %rt,
    );
}

#| 清理残留的 lock/runtime（只在确认无存活实例时调用）。
our sub cleanup-stale(IO::Path:D $root = $*CWD --> Nil) is export {
    my $st = status($root);
    return if $st<running>;
    try lock-file($root).unlink if lock-file($root).e;
    try runtime-file($root).unlink if runtime-file($root).e;
    Nil;
}

#| 终止进程（--force / stop 用；Windows 下连同子进程树）。
our sub terminate(Int:D $pid --> Bool:D) is export {
    return False if $pid <= 0;
    return False unless pid-alive($pid);
    try {
        if $*VM.osname.lc.contains('win') {
            my $p = run('taskkill', '/PID', $pid.Str, '/T', '/F', :out, :err);
            $p.out.slurp(:close);
            $p.err.slurp(:close);
        }
        else {
            my $p = run('kill', '-TERM', $pid.Str, :out, :err);
            $p.out.slurp(:close);
            $p.err.slurp(:close);
        }
    }
    # 等待最多 2 秒确认退出；类 Unix 下 SIGTERM 未生效则兜底 SIGKILL
    for ^20 {
        return True unless pid-alive($pid);
        sleep 0.1;
    }
    unless $*VM.osname.lc.contains('win') {
        try {
            my $p2 = run('kill', '-KILL', $pid.Str, :out, :err);
            $p2.out.slurp(:close);
            $p2.err.slurp(:close);
        }
        for ^20 {
            return True unless pid-alive($pid);
            sleep 0.1;
        }
    }
    !pid-alive($pid);
}

#| 尝试获取项目实例锁：
#|   ok=True  → 当前进程成为唯一实例（已写 server.lock）
#|   ok=False → running=True 表示已有存活实例；reason 说明原因
our sub claim(
    IO::Path:D $root = $*CWD,
    Bool:D :$force = False,
    --> Hash
) is export {
    ensure-dirs($root);
    my $st = status($root);

    if $st<running> {
        unless $force {
            return %(
                ok      => False,
                running => True,
                pid     => $st<pid>,
                url     => $st<url>,
                reason  => "项目已在运行（pid {$st<pid>}{$st<url>.chars ?? ', ' ~ $st<url> !! ''}）",
            );
        }
        terminate($st<pid>);
        # 旧实例可能延迟一小会儿才释放文件/端口
        sleep 0.2;
        my $st2 = status($root);
        if $st2<running> {
            return %(
                ok      => False,
                running => True,
                pid     => $st2<pid>,
                url     => $st2<url>,
                reason  => "无法终止已有实例（pid {$st2<pid>}）",
            );
        }
    }

    try lock-file($root).unlink if lock-file($root).e;
    try runtime-file($root).unlink if runtime-file($root).e;

    my $payload = to-json(%(
        pid        => $*PID,
        root       => $root.absolute.Str,
        started_at => DateTime.now.Str,
    ), :sorted-keys);
    try {
        lock-file($root).parent.mkdir unless lock-file($root).parent.e;
        lock-file($root).spurt($payload, :enc('utf8'));
        CATCH {
            default {
                return %(ok => False, running => False, reason => '无法写单实例锁：' ~ .message);
            }
        }
    }
    %(ok => True, running => False, pid => $*PID, url => '');
}

#| runtime.started_at 到现在的秒数（解析失败返回 0）。
our sub uptime-seconds(%rt --> Int:D) is export {
    my $s = (%rt<started_at> // '').Str;
    return 0 unless $s.chars;
    my $dt = try DateTime.new($s);
    return 0 unless $dt.defined;
    my $d = DateTime.now.Instant - $dt.Instant;
    $d > 0 ?? $d.Int !! 0;
}

#| 秒数格式化为 1h 2m 3s。
our sub format-duration(Int:D $secs --> Str:D) is export {
    my $s = $secs < 0 ?? 0 !! $secs;
    my $h = $s div 3600;
    my $m = ($s % 3600) div 60;
    my $r = $s % 60;
    return "{$h}h {$m}m {$r}s" if $h > 0;
    return "{$m}m {$r}s" if $m > 0;
    "{$r}s";
}

#| 当前进程退出时释放锁（仅当文件里的 pid 是自己才删）。
our sub release(IO::Path:D $root = $*CWD --> Nil) is export {
    my $lf = lock-file($root);
    if $lf.e {
        my %l = read-json-file($lf);
        try $lf.unlink if (%l<pid> // 0).Int == $*PID;
    }
    my $rf = runtime-file($root);
    if $rf.e {
        my %r = read-json-file($rf);
        try $rf.unlink if (%r<pid> // 0).Int == $*PID;
    }
    Nil;
}
