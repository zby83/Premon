unit module Premon::Doctor;

# Step 3：诊断。
#   check($root)  盘点：实例 / 端口 / 版本 / preload / 快照 / metrics
#   why($root)    归因：stale / preload fallback / degrade 记录 / 5xx 请求等

use JSON::Fast;
use Precache::Proto;
use Precache::Snapshot;
use Premon;
use Premon::Instance;
use Premon::Metrics;
use Premon::Paths;
use Premon::Warmup;

my sub port-listening(Str:D $host, Int:D $port --> Bool:D) {
    return False if $port <= 0;
    my $h = ($host eq '0.0.0.0' || $host eq '::') ?? '127.0.0.1' !! $host;
    my $sock;
    my Bool $ok = False;
    try {
        $sock = IO::Socket::INET.new(:host($h), :port($port));
        $ok = $sock.defined;
        CATCH { default { $ok = False; } }
    }
    try $sock.close if $sock.defined;
    $ok;
}

my sub matching-snapshot(IO::Path:D $root --> Hash) {
    my $sid = '';
    my @snaps = Precache::Snapshot::list-snapshots();
    try { $sid = Precache::Snapshot::snapshot-id($root) }
    my $match = $sid.chars
        && @snaps.grep({ ($_<id> // '') eq $sid }).elems > 0;
    %( id => $sid, total => +@snaps, match => $match, latest => @snaps.tail );
}

#| 全量检查项盘点。
our sub check(IO::Path:D $root = $*CWD --> List) is export {
    my @lines;
    my $home = premon-root;
    @lines.push: "premon home: {$home.absolute} " ~ ($home.d ?? 'exists' !! 'missing');
    @lines.push: "project: {$root.absolute} (key " ~ project-key($root) ~ ')';

    my %st = status($root);
    my %rt = %st<runtime> // %();
    if %st<running> {
        my $pid = (%st<pid> // 0).Int;
        my $up = format-duration(uptime-seconds(%rt));
        my $extra = '';
        if %rt<supervisor_pid>.defined {
            $extra ~= ", supervisor_pid {%rt<supervisor_pid>}";
        }
        if %rt<worker_pid>.defined {
            my $wp = (%rt<worker_pid> // 0).Int;
            $extra ~= ", worker_pid {$wp} " ~ (pid-alive($wp) ?? 'alive' !! 'DEAD(WARN)');
        }
        my $url = (%rt<url> // %st<url> // '').Str;
        @lines.push: "instance: running (pid {$pid}{$extra}"
            ~ ($url.chars ?? ", url {$url}" !! '') ~ ", uptime {$up})";

        my $port = (%st<port> // 0).Int;
        if $port > 0 {
            my $host = (%rt<host> // '127.0.0.1').Str;
            my $ok = port-listening($host, $port);
            @lines.push: "port: {$host}:{$port} " ~ ($ok ?? 'listening' !! 'NOT listening(WARN)');
        }
        else {
            @lines.push: 'port: unknown (runtime 缺 port)';
        }
        if %rt<reloads>.defined || %rt<timings>.defined {
            my %t = %(%rt<timings> // ());
            @lines.push: "runtime: reloads={%rt<reloads> // 0}, last_reload_ms={%rt<last_reload_ms> // '-'}, "
                ~ "preload={%t<preload_ms> // '-'}ms app={%t<app_load_ms> // '-'}ms listen={%t<listen_ms> // '-'}ms";
        }
    }
    elsif %st<stale> {
        @lines.push: "instance: stale runtime/lock (pid {%st<pid>} not running) — 下次启动会自动清理，或运行 premon stop";
    }
    else {
        @lines.push: 'instance: not running';
    }

    my $pv = ($Premon::VERSION // '?').Str;
    my $rv = $*RAKU.compiler.version.Str;
    @lines.push: "version: Premon {$pv}, Rakudo {$rv}, Precache proto " ~ PROTO-VERSION;
    if %st<running> {
        my $rtv = (%rt<premon_version> // '').Str;
        if $rtv.chars && $rtv ne $pv {
            @lines.push: "version: runtime 由 Premon {$rtv} 启动 (WARN: 与当前 {$pv} 不一致，建议重启)";
        }
        my $rkr = (%rt<raku_version> // '').Str;
        if $rkr.chars && $rkr ne $rv {
            @lines.push: "version: runtime Rakudo {$rkr} (WARN: 与当前 {$rv} 不一致)";
        }
    }

    my %plan = plan($root);
    my $mods = @(%plan<modules> // ()).elems;
    my @inc = @(%plan<include> // ()).map(*.Str);
    my $pline = "preload: source={%plan<source> // 'none'} modules={$mods} include=[" ~ @inc.join(', ') ~ ']';
    @lines.push: $pline;
    if (%plan<fallback> // False) {
        @lines.push: "preload: fallback=true reason={%plan<reason> // ''} (WARN)";
    }
    if %st<running> && %rt<preload>.defined {
        @lines.push: "preload: runtime 实际使用 source={%rt<preload>}"
            ~ (%rt<preload_loaded>.defined ?? ", loaded={%rt<preload_loaded>}/{%rt<preload_modules> // '?'}" !! '')
            ~ ((%rt<preload_failed> // ()).elems ?? ", failed=[" ~ @(%rt<preload_failed>).join(', ') ~ ']' !! '');
    }

    my %snap = matching-snapshot($root);
    @lines.push: "snapshots: total={%snap<total>} match=" ~ (%snap<match> ?? 'yes' !! 'no')
        ~ (%snap<id>.chars ?? " (id {%snap<id>})" !! '');
    if %snap<latest>.defined {
        my %l = %(%snap<latest>);
        @lines.push: "snapshots: latest={%l<id>} created={%l<created_at> // '?'} "
            ~ "files={%l<file_count> // 0} source={%l<source> // '?'}";
    }
    unless %snap<match> {
        @lines.push: 'snapshots: 未命中当前源码快照；可运行 premon snapshot create .';
    }

    my %sum = summarize($root);
    if (%sum<count> // 0) > 0 {
        @lines.push: "metrics: rows={%sum<count>} startups={%sum<startups>} reloads={%sum<reloads>} "
            ~ "requests={%sum<requests>} errors={%sum<errors>} degraded={%sum<degraded>} "
            ~ "avg_startup={%sum<avg_startup_ms>}ms p95_startup={%sum<p95_startup_ms>}ms "
            ~ "avg_reload={%sum<avg_reload_ms>}ms last_reason={%sum<last_reason> // ''}";
    }
    else {
        @lines.push: 'metrics: 无记录';
    }
    @lines.push: 'metrics file: ' ~ metrics-file($root).Str;
    @lines.List;
}

#| 归因：--why。遵守证据纪律：没有负面证据就明确说没有。
our sub why(IO::Path:D $root = $*CWD --> List) is export {
    my @lines;
    my @issues;
    my %st = status($root);
    my @rows = read($root);

    if %st<stale> {
        @issues.push: "残留 runtime/lock：pid {%st<pid>} 已不存在 — 启动新实例会自动清理，或运行 premon stop";
    }

    my %plan = plan($root);
    if (%plan<fallback> // False) {
        my $reason = (%plan<reason> // '').Str;
        my $fix = '检查 PRECACHE_PRELOAD / precache.json / reku reach 配置';
        if $reason.contains('置信度') {
            $fix = 'Reku 可达集 confidence 不足 → 在 precache.json 显式写 preload 清单，或消除动态 require';
        }
        elsif $reason.contains('reku reach 失败') || $reason.contains('找不到') {
            $fix = '检查 precache.json 的 reach.reku / PRECACHE_REKU / PATH 里的 reku';
        }
        elsif $reason.contains('解析失败') {
            $fix = '修复项目根 precache.json 的 JSON 语法';
        }
        @issues.push: "预加载退化（source={%plan<source> // ''}）：{$reason} — {$fix}";
    }

    my @degr = @rows.grep({ ($_<op> // '') eq 'degrade' }).List;
    my %counts;
    my %last-detail;
    for @degr -> $r {
        my $reason = ($r<reason> // 'unknown').Str;
        %counts{$reason}++;
        my $d = ($r<detail> // '').Str;
        %last-detail{$reason} = $d if $d.chars;
    }
    my %fixes = (
        prepare_failed       => '新应用 EVALFILE 失败（语法/运行时异常）；旧服务会继续运行，修复后保存即可',
        listen_failed        => '监听端口失败（多半被占用/地址不可用）；换 --port=auto 或检查端口占用',
        preload_fallback     => 'Precache::Preload 退化；检查 precache.json / PRECACHE_PRELOAD / reku reach',
        reload_fallback_cold => '预热 standby 不可用，回退冷启；查看终端日志里的 standby 失败原因',
        worker_exited        => 'worker 异常退出；查看终端/日志里的异常信息与内存占用',
        worker_start_failed  => 'worker 启动失败；检查 rakudo 路径、应用脚本与端口占用',
        spawn_failed         => 'worker 进程启动失败；检查 rakudo 路径与权限',
        port_in_use          => '端口被占用；使用 --port=auto 或 --port=0',
        unknown              => '查看最近 degrade 指标详情',
    );
    for %counts.keys.sort -> $reason {
        my $fix = %fixes{$reason} // '查看最近 degrade 指标详情';
        my $msg = "降级 {$reason} × {%counts{$reason}}";
        my $d = %last-detail{$reason} // '';
        $msg ~= "（最近：{$d}）" if $d.chars;
        $msg ~= " — {$fix}";
        @issues.push: $msg;
    }

    my @starts = @rows.grep({ ($_<op> // '') eq 'start' }).List;
    my $ls = @starts.tail;
    if $ls.defined && ($ls<fallback> // False) {
        my $reason = ($ls<reason> // '').Str;
        @issues.push: '最近启动 preload fallback=true'
            ~ ($reason.chars ?? "：{$reason}" !! '')
            ~ ' — 检查预加载配置';
    }

    my @reqs = @rows.grep({ ($_<op> // '') eq 'request' }).List;
    my @err5 = @reqs.grep({ ($_<status> // 0).Int >= 500 }).List;
    if @err5.elems {
        @issues.push: "5xx 响应 {@err5.elems} 次 — 应用 handler 抛异常；用 --verbose 看请求日志或检查 metrics requests";
    }

    if !@issues.elems {
        @lines.push: "没有发现降级/异常证据（最近 {+@rows} 条指标中没有 degrade / preload fallback / stale runtime）";
    }
    else {
        @lines.push: "发现 {@issues.elems} 类可能原因：";
        my $i = 0;
        for @issues -> $s {
            $i++;
            @lines.push: "  {$i}. {$s}";
        }
    }

    my %snap = matching-snapshot($root);
    unless %snap<match> {
        @lines.push: '补充：当前源码未命中 precomp 快照；如需加速冷启动：premon snapshot create .';
    }
    if @rows.elems == 0 {
        @lines.push: '指标为空：可能从未通过 Premon 启动过，或 metrics.jsonl 已被清理';
    }
    @lines.List;
}
