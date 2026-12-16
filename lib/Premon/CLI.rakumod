unit module Premon::CLI;

use JSON::Fast;
use Precache::Snapshot;
use Premon;
use Premon::Adapter;
use Premon::App;
use Premon::Doctor;
use Premon::Instance;
use Premon::Metrics;
use Premon::Paths;
use Premon::Server;
use Premon::Static;
use Premon::Warmup;
use Premon::Supervisor;
use Premon::Worker;

my sub usage(--> Nil) {
    say q:to/USAGE/;
    Premon — Preload + Daemon 的 Raku 自启开发服务器

    用法：
      premon <app.raku> [选项]
      premon status [项目目录]
      premon stop [项目目录]
      premon doctor [--why] [项目目录]
      premon doctor --gc [--keep=N] [--max-mb=N]
      premon snapshot create|restore|list|gc [项目目录] [--keep=N] [--max-mb=N]
      premon --version
      premon --help

    选项：
      --host=HOST        监听地址（默认 127.0.0.1）
      --port=PORT        监听端口（默认 5000；0 = 系统随机分配；auto = 从 5000 自动递增找空闲端口）
      --reload           监视项目源文件，变更后自动重启
      --verbose          打印每个请求日志与启动细节
      --force            终止同一项目的已有实例后再启动
      --ignore=PATTERN   忽略监视的文件/目录（可逗号分隔或重复指定，如 --ignore=dist,tmp）
      --debounce-ms=N    reload 防抖毫秒数（默认 300）
      --snapshot-auto    首次成功启动后在后台创建 precomp 快照
      --static=DIR       启用开发静态文件服务（命中 DIR 内文件优先，否则回原应用）
      --debug            等价于 --reload --verbose（开发调试模式 + 富错误页）
      --no-preload       跳过 Precache::Preload 预加载
      --no-snapshot      跳过 Precache::Snapshot 快照恢复

    应用脚本约定：
      脚本最后返回 Premon::App / FireFly::App / Callable（见 examples/app.raku、examples/firefly/）。
      预加载配置可放在项目根 precache.json（Precache::Preload 口径）。
    USAGE
}

my sub snapshot-arg-named(@rest, Str:D $name, Int:D $default --> Int) {
    for @rest -> $a {
        if $a.starts-with("--$name=") {
            return $a.substr($name.chars + 3).Int;
        }
    }
    $default;
}

my sub snapshot-arg-dir(@rest --> IO::Path:D) {
    for @rest -> $a {
        next if $a.starts-with('--');
        return $a.IO.absolute.IO;
    }
    $*CWD.absolute.IO;
}

my sub run-snapshot(@rest --> Int) {
    my @args = @rest.map(*.Str).List;
    my $cmd = @args.elems ?? @args.shift.Str !! 'help';
    given $cmd {
        when 'create' {
            my $dir = snapshot-arg-dir(@args);
            my %m = Precache::Snapshot::create-snapshot($dir, :source<premon-cli>);
            my $mb = ((%m<size_bytes> // 0) / 1048576).round(0.1);
            say "已生成快照 " ~ Precache::Snapshot::snapshot-id($dir)
              ~ "  files={%m<file_count>}  size={$mb}MB";
            return 0;
        }
        when 'restore' {
            my $dir = snapshot-arg-dir(@args);
            if Precache::Snapshot::restore-snapshot($dir) {
                say "已铺开快照 " ~ Precache::Snapshot::snapshot-id($dir);
                return 0;
            }
            say "没有匹配的快照（内容 / 路径键 / 版本 不匹配）";
            return 1;
        }
        when 'list' {
            my @all = Precache::Snapshot::list-snapshots();
            if @all.elems == 0 { say '（无快照）'; }
            for @all -> $s {
                my $mb = (($s<size_bytes> // 0) / 1048576).round(0.1);
                say "{$s<id>}  {$s<created_at> // '?'}  {$s<file_count> // 0} files  {$mb}MB  last_hit={$s<last_hit_at> // 'never'}";
            }
            return 0;
        }
        when 'gc' {
            my @removed = Precache::Snapshot::gc-snapshots(
                :keep(snapshot-arg-named(@args, 'keep', 3)),
                :max-mb(snapshot-arg-named(@args, 'max-mb', 100)),
            );
            say @removed.elems
                ?? "已删除 {@removed.elems} 个快照：{@removed.join(', ')}"
                !! '无需清理';
            return 0;
        }
        default {
            usage();
            return 0;
        }
    }
}

my sub parse-port(Str $s) {
    return Nil unless $s ~~ /^ \d+ $/;
    my $p = $s.Int;
    return Nil if $p < 0 || $p > 65535;
    $p;
}

my sub subcommand-dir(@rest --> IO::Path:D) {
    for @rest -> $a {
        next if $a.starts-with('--');
        return $a.IO.absolute.IO;
    }
    $*CWD.absolute.IO;
}

my sub run-status(@rest --> Int) {
    my $root = subcommand-dir(@rest);
    my %st = status($root);
    my %rt = %st<runtime> // %();
    unless %st<running> {
        if %st<stale> {
            say "premon: not running (stale runtime/lock from pid {%st<pid>}；可运行 premon stop 或直接启动自动清理)";
        }
        else {
            say 'premon: not running';
        }
        return 1;
    }
    say 'premon: running';
    say "  project: {$root.absolute}";
    say "  pid: {%st<pid>}";
    if %rt<supervisor_pid>.defined {
        say "  supervisor_pid: {%rt<supervisor_pid>}";
    }
    if %rt<worker_pid>.defined {
        my $wp = (%rt<worker_pid> // 0).Int;
        say "  worker_pid: {$wp} " ~ (pid-alive($wp) ?? 'alive' !! 'DEAD(WARN)');
    }
    say "  url: {%st<url>}";
    say "  app: {%rt<app>}" if %rt<app>.defined;
    say "  preload: {%rt<preload> // 'none'}";
    if %rt<reloads>.defined {
        say "  reloads: {%rt<reloads> // 0}";
    }
    if %rt<started_at>.defined {
        say "  started_at: {%rt<started_at>}";
        say "  uptime: {format-duration(uptime-seconds(%rt))}";
    }
    my %sum = summarize($root);
    if (%sum<count> // 0) > 0 {
        say "  metrics: requests={%sum<requests>} errors={%sum<errors>} startups={%sum<startups>} "
            ~ "reloads={%sum<reloads>} avg_startup={%sum<avg_startup_ms>}ms";
    }
    0;
}

my sub run-stop(@rest --> Int) {
    my $root = subcommand-dir(@rest);
    my %st = status($root);
    unless %st<running> {
        if %st<stale> {
            cleanup-stale($root);
            say 'premon: 未在运行；已清理残留 runtime/lock';
        }
        else {
            say 'premon: 未在运行';
        }
        return 0;
    }
    my $pid = (%st<pid> // 0).Int;
    my %rt = %st<runtime> // %();
    my $worker-pid = (%rt<worker_pid> // 0).Int;
    my $ok = terminate($pid);
    if !$ok && $worker-pid > 0 {
        terminate($worker-pid);
        $ok = !pid-alive($pid) && !pid-alive($worker-pid);
    }
    if $worker-pid > 0 && $worker-pid != $pid && pid-alive($worker-pid) {
        terminate($worker-pid);
    }
    cleanup-stale($root);
    if $ok || !status($root)<running> {
        say "premon: 已停止（pid {$pid}）";
        return 0;
    }
    say "premon: 停止失败（pid {$pid} 仍在运行）";
    1;
}

my sub run-doctor(@rest --> Int) {
    my @args = @rest.map(*.Str).List;
    my Bool $why = False;
    my Bool $gc = False;
    my $keep = 3;
    my $max-mb = 100;
    my IO::Path $root = $*CWD.absolute.IO;
    for @args -> $a {
        if $a eq '--why' { $why = True }
        elsif $a eq '--gc' { $gc = True }
        elsif $a.starts-with('--check') { $why = False }
        elsif $a.starts-with('--keep=') { $keep = $a.substr(7).Int }
        elsif $a.starts-with('--max-mb=') { $max-mb = $a.substr(9).Int }
        elsif $a.starts-with('-') {
            note "premon doctor: 未知选项 $a";
            return 2;
        }
        else { $root = $a.IO.absolute.IO }
    }
    if $gc {
        my @removed = Precache::Snapshot::gc-snapshots(:$keep, :$max-mb);
        say @removed.elems
            ?? "已删除 {@removed.elems} 个快照：{@removed.join(', ')}"
            !! '无需清理';
        return 0;
    }
    my @lines = $why ?? Premon::Doctor::why($root) !! Premon::Doctor::check($root);
    .say for @lines;
    0;
}

#| CLI 主入口：返回进程退出码。
our sub run-cli(@args, Str :$program = $*PROGRAM.Str --> Int) is export {
    my Bool $claimed = False;
    my $claimed-root;
    LEAVE {
        release($claimed-root)
            if $claimed && $claimed-root.defined && $claimed-root ~~ IO::Path;
    }
    my @argv = @args.map(*.Str).List;

    if @argv.elems && @argv[0] eq '--worker' {
        return Premon::Worker::run-worker(@argv.skip(1).List);
    }

    if @argv.elems == 0 {
        usage();
        return 0;
    }
    if @argv[0] eq any(<help --help -h>) {
        usage();
        return 0;
    }
    if @argv[0] eq any(<version --version>) {
        say 'Premon 0.5.0';
        return 0;
    }
    if @argv[0] eq 'snapshot' {
        return run-snapshot(@argv.skip(1).List);
    }
    if @argv[0] eq 'status' {
        return run-status(@argv.skip(1).List);
    }
    if @argv[0] eq 'stop' {
        return run-stop(@argv.skip(1).List);
    }
    if @argv[0] eq 'doctor' {
        return run-doctor(@argv.skip(1).List);
    }

    my %opt = (
        host        => '127.0.0.1',
        port        => '5000',
        reload      => False,
        verbose     => False,
        force       => False,
        preload       => True,
        snapshot      => True,
        snapshot-auto => False,
        debounce-ms   => '300',
        static        => '',
    );
    my @ignore;
    my @pos;
    my @rest = @argv.List;
    while @rest {
        my $a = @rest.shift;
        if $a eq '--host' {
            my $v = @rest.shift;
            unless $v.defined { note 'premon: --host 缺少参数'; return 2; }
            %opt<host> = $v;
        }
        elsif $a.starts-with('--host=') {
            %opt<host> = $a.substr(7);
        }
        elsif $a eq '--port' {
            my $v = @rest.shift;
            unless $v.defined { note 'premon: --port 缺少参数'; return 2; }
            %opt<port> = $v;
        }
        elsif $a.starts-with('--port=') {
            %opt<port> = $a.substr(7);
        }
        elsif $a eq '--reload' {
            %opt<reload> = True;
        }
        elsif $a eq '--no-reload' {
            %opt<reload> = False;
        }
        elsif $a eq any(<--verbose -v>) {
            %opt<verbose> = True;
        }
        elsif $a eq '--force' {
            %opt<force> = True;
        }
        elsif $a eq '--ignore' {
            my $v = @rest.shift;
            unless $v.defined { note 'premon: --ignore 缺少参数'; return 2; }
            @ignore.append($v.split(',').map(*.trim).grep(*.chars));
        }
        elsif $a.starts-with('--ignore=') {
            @ignore.append($a.substr(9).split(',').map(*.trim).grep(*.chars));
        }
        elsif $a eq '--debounce-ms' {
            my $v = @rest.shift;
            unless $v.defined { note 'premon: --debounce-ms 缺少参数'; return 2; }
            %opt<debounce-ms> = $v;
        }
        elsif $a.starts-with('--debounce-ms=') {
            %opt<debounce-ms> = $a.substr(14);
        }
        elsif $a eq '--no-preload' {
            %opt<preload> = False;
        }
        elsif $a eq '--no-snapshot' {
            %opt<snapshot> = False;
        }
        elsif $a eq '--snapshot-auto' {
            %opt<snapshot-auto> = True;
        }
        elsif $a eq '--debug' {
            %opt<reload> = True;
            %opt<verbose> = True;
        }
        elsif $a eq '--static' {
            my $v = @rest.shift;
            unless $v.defined { note 'premon: --static 缺少参数'; return 2; }
            %opt<static> = $v;
        }
        elsif $a.starts-with('--static=') {
            %opt<static> = $a.substr(9);
        }
        elsif $a eq any(<--help -h>) {
            usage();
            return 0;
        }
        elsif $a eq '--version' {
            say 'Premon 0.5.0';
            return 0;
        }
        elsif $a.starts-with('-') {
            note "premon: 未知选项 $a";
            return 2;
        }
        else {
            @pos.push($a);
        }
    }

    unless @pos.elems == 1 {
        note 'premon: 需要且只能指定一个应用脚本（如 premon app.raku）';
        return 2;
    }
    my $app-arg = @pos[0];
    my $app-path = $app-arg.IO.absolute.IO;
    unless $app-path.f {
        note "premon: 找不到应用脚本 $app-arg";
        return 2;
    }

    my $debounce-ms = parse-port(%opt<debounce-ms>);
    unless $debounce-ms.defined {
        note "premon: 非法防抖毫秒数 {%opt<debounce-ms>}";
        return 2;
    }

    my $root = $*CWD.absolute.IO;
    my $host = %opt<host>;
    my $port-opt = %opt<port>;

    unless $port-opt eq 'auto' || $port-opt eq '0' || parse-port($port-opt).defined {
        note "premon: 非法端口 $port-opt";
        return 2;
    }

    my $static-dir = '';
    if (%opt<static> // '').chars {
        my $sd = %opt<static>.IO.absolute.IO;
        unless $sd.d {
            note "premon: --static 目录不存在：{%opt<static>}";
            return 2;
        }
        $static-dir = $sd.Str;
    }

    # --reload：supervisor 持锁 + 预热 standby worker + 蓝绿热切换。
    if %opt<reload> {
        return Premon::Supervisor::run-supervisor(
            $root,
            :program($program.IO.absolute.Str),
            :app($app-path.Str),
            :host($host),
            :port-opt($port-opt),
            :verbose(%opt<verbose>),
            :preload(%opt<preload>),
            :snapshot(%opt<snapshot>),
            :snapshot-auto(%opt<snapshot-auto>),
            :force(%opt<force>),
            :debounce($debounce-ms / 1000),
            :ignore(@ignore),
            :static($static-dir),
        );
    }

    my $t-start = now;
    ensure-dirs($root);
    my $st = status($root);
    if %opt<verbose> && $st<stale> {
        say "[premon] 检测到残留 runtime/lock（pid {$st<pid>} 已不存在），自动清理";
    }
    my %claim = claim($root, :force(%opt<force>));
    unless %claim<ok> {
        note "premon: {%claim<reason>}";
        return 1;
    }
    $claimed = True;
    $claimed-root = $root;

    my $port;
    if $port-opt eq 'auto' {
        $port = Premon::Server.free-port($host, 5000, 100);
        if $port < 0 {
            note "premon: 在 {$host}:5000..5099 找不到空闲端口";
            return 1;
        }
    }
    else {
        $port = parse-port($port-opt);
        unless $port.defined {
            note "premon: 非法端口 $port-opt";
            return 2;
        }
    }

    my %warm = (
        source            => 'none',
        modules           => (),
        loaded            => (),
        failed            => (),
        include           => (),
        fallback          => False,
        reason            => '',
        snapshot_restored => False,
    );
    if %opt<preload> || %opt<snapshot> {
        %warm = warmup(
            :cwd($root),
            :enabled(%opt<preload> ?? True !! False),
            :restore-snapshot(%opt<snapshot> ?? True !! False),
        );
    }

    if %opt<preload> {
        my $n = @(%warm<loaded>).elems;
        my $m = @(%warm<modules>).elems;
        my $line = "[premon] preload source={%warm<source>} loaded=$n/$m";
        my @failed = @(%warm<failed>);
        $line ~= " failed={@failed.join(',')}" if @failed.elems;
        $line ~= " [退化: {%warm<reason>}]" if %warm<fallback> && (%warm<reason> // '').chars;
        say $line;
        say "[premon] precomp 快照已铺开" if %warm<snapshot_restored>;
    }

    my $load-err = '';
    my $app-obj;
    {
        $app-obj = EVALFILE $app-path.Str;
        CATCH {
            default {
                $load-err = .message;
            }
        }
    }
    if $load-err.chars {
        note "[premon] 加载应用失败：$load-err";
        return 1;
    }
    my $premon-app;
    my $wrap-err = '';
    {
        $premon-app = Premon::Adapter::auto-wrap($app-obj);
        CATCH { default { $wrap-err = .message; } }
    }
    if $wrap-err.chars {
        note "[premon] 适配应用失败：$wrap-err";
        return 1;
    }
    if $static-dir.chars {
        $premon-app = Premon::Static::wrap-static($premon-app, $static-dir.IO);
    }

    my $server = Premon::Server.new(
        :app($premon-app),
        :host($host),
        :port($port),
        :verbose(%opt<verbose>),
        :on-request(-> %r {
            my %row = %r;
            %row<op> = 'request';
            Premon::Metrics::append($root, %row);
        }),
    );
    my $listen-err = '';
    {
        $server.listen;
        CATCH {
            default { $listen-err = .message; }
        }
    }
    if $listen-err.chars {
        note "[premon] 无法监听 {$host}:{$port}（端口可能已被占用或地址不可用）";
        note "[premon] 可用 --port=auto 自动找空闲端口，或 --port=0 使用随机端口";
        Premon::Metrics::append($root, %(
            op => 'degrade', reason => 'listen_failed', detail => $listen-err,
        ));
        return 1;
    }

    my $runtime = runtime-file($root);
    my $url = "http://{$host}:{$server.bound-port}/";
    try $runtime.spurt(
        to-json(%(
            pid             => $*PID,
            host            => $host,
            port            => $server.bound-port,
            url             => $url,
            app             => $app-path.Str,
            root            => $root.Str,
            preload         => %warm<source>,
            preload_modules => @(%warm<modules>).elems,
            preload_loaded  => @(%warm<loaded>).elems,
            preload_failed  => @(%warm<failed>),
            premon_version  => ($Premon::VERSION // '?').Str,
            raku_version    => $*RAKU.compiler.version.Str,
            started_at      => DateTime.now.Str,
        ), :sorted-keys),
        :enc('utf8'),
    );

    # Ctrl-C / SIGTERM：同步 accept 可能阻塞，信号线程里先清理 runtime/lock 再退出；
    # 进程退出后 OS 自动关闭监听 socket/释放端口。
    my @taps;
    my $on-signal = -> $sig {
        try $server.stop;
        release($root);
        $claimed = False;
        exit 0;
    };
    try {
        my $sigint = signal(SIGINT);
        @taps.push($sigint.act($on-signal));
    }
    try {
        my $sigterm = signal(SIGTERM);
        @taps.push($sigterm.act($on-signal));
    }

    say "Premon dev server 已启动：$url";
    say "  app: $app-path";
    say '  Ctrl-C 停止';
    if $host eq '0.0.0.0' {
        say '  注意：0.0.0.0 暴露到局域网，仅用于本地开发';
    }
    $*OUT.flush;

    my $startup-ms = ((now - $t-start) * 1000).round(1);
    Premon::Metrics::append($root, %(
        op          => 'start',
        mode        => 'direct',
        startup_ms  => $startup-ms,
        preload_ms  => (%warm<preload_ms> // 0),
        source      => (%warm<source> // 'none'),
        fallback    => (%warm<fallback> // False) ?? True !! False,
        reason      => (%warm<reason> // ''),
        pid         => $*PID,
    ));
    say "[premon] 启动耗时 {$startup-ms}ms" if %opt<verbose>;
    $*OUT.flush if %opt<verbose>;
    spawn-auto-snapshot($root, :verbose(%opt<verbose>)) if %opt<snapshot-auto>;
    $server.serve;
    0;
}
