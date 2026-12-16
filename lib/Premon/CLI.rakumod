unit module Premon::CLI;

use JSON::Fast;
use Precache::Snapshot;
use Premon::App;
use Premon::Paths;
use Premon::Server;
use Premon::Warmup;
use Premon::Supervisor;

my sub usage(--> Nil) {
    say q:to/USAGE/;
    Premon — Preload + Daemon 的 Raku 自启开发服务器

    用法：
      premon <app.raku> [选项]
      premon snapshot create|restore|list|gc [项目目录] [--keep=N] [--max-mb=N]
      premon --version
      premon --help

    选项：
      --host=HOST        监听地址（默认 127.0.0.1）
      --port=PORT        监听端口（默认 5000；0 = 系统随机分配）
      --reload           监视项目源文件，变更后自动重启
      --verbose          打印每个请求日志
      --no-preload       跳过 Precache::Preload 预加载
      --no-snapshot      跳过 Precache::Snapshot 快照恢复

    应用脚本约定：
      脚本最后返回一个 Premon::App 实例（见 examples/app.raku）。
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

#| CLI 主入口：返回进程退出码。
our sub run-cli(@args, Str :$program = $*PROGRAM.Str --> Int) is export {
    my @argv = @args.map(*.Str).List;

    if @argv.elems == 0 {
        usage();
        return 0;
    }
    if @argv[0] eq any(<help --help -h>) {
        usage();
        return 0;
    }
    if @argv[0] eq any(<version --version>) {
        say "Premon 0.1.0";
        return 0;
    }
    if @argv[0] eq 'snapshot' {
        return run-snapshot(@argv.skip(1).List);
    }

    my %opt = (
        host       => '127.0.0.1',
        port       => '5000',
        reload     => False,
        verbose    => False,
        preload    => True,
        snapshot   => True,
    );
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
        elsif $a eq '--no-preload' {
            %opt<preload> = False;
        }
        elsif $a eq '--no-snapshot' {
            %opt<snapshot> = False;
        }
        elsif $a eq any(<--help -h>) {
            usage();
            return 0;
        }
        elsif $a eq '--version' {
            say 'Premon 0.1.0';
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
    my $port = parse-port(%opt<port>);
    unless $port.defined {
        note "premon: 非法端口 {%opt<port>}";
        return 2;
    }
    my $root = $*CWD.absolute.IO;

    # --reload：supervisor 拉起子进程（子进程不带 --reload），监视变更并重启。
    if %opt<reload> {
        my $child-program = $program.IO.absolute.Str;
        my @child = ($*EXECUTABLE.Str, $child-program, $app-path.Str,
                     '--host=' ~ %opt<host>, '--port=' ~ %opt<port>);
        @child.push('--verbose') if %opt<verbose>;
        @child.push('--no-preload') unless %opt<preload>;
        @child.push('--no-snapshot') unless %opt<snapshot>;
        return Premon::Supervisor::run-supervisor(
            $root, @child, :verbose(%opt<verbose>)
        );
    }

    ensure-dirs();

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
    unless $app-obj ~~ Premon::App {
        note '[premon] 应用脚本必须返回 Premon::App 实例（见 examples/app.raku）';
        return 1;
    }

    my $server = Premon::Server.new(
        :app($app-obj),
        :host(%opt<host>),
        :port($port),
        :verbose(%opt<verbose>),
    );
    my $listen-err = '';
    {
        $server.listen;
        CATCH {
            default { $listen-err = .message; }
        }
    }
    if $listen-err.chars {
        note "[premon] 无法监听 {%opt<host>}:$port：$listen-err";
        return 1;
    }

    my $runtime = runtime-file;
    LEAVE {
        if $runtime.defined && $runtime.e {
            my $txt = try $runtime.slurp(:enc('utf8')) // '';
            try $runtime.unlink if $txt.contains($*PID.Str);
        }
    }

    my $url = "http://{%opt<host>}:{$server.bound-port}/";
    try $runtime.spurt(
        to-json(%(
            pid        => $*PID,
            host       => %opt<host>,
            port       => $server.bound-port,
            url        => $url,
            app        => $app-path.Str,
            preload    => %warm<source>,
            started_at => DateTime.now.Str,
        ), :sorted-keys),
        :enc('utf8'),
    );

    say "Premon dev server 已启动：$url";
    say "  app: $app-path";
    say '  Ctrl-C 停止';
    $*OUT.flush;
    $server.serve;
    0;
}
