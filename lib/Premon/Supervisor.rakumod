unit module Premon::Supervisor;

# Step 2：预热 standby worker + 蓝绿热切换。
#
# 架构（--reload 模式）：
#   supervisor（本模块，持锁/写 runtime/监听文件）
#     ├─ current worker：预热过 → prepare-app → listen → serve（独立进程）
#     └─ standby worker：提前起好并预加载框架模块，等待下一次变更
#
# 文件变化时：
#   1. standby 先 prepare-app（EVALFILE 新应用）→ 失败则旧服务继续跑
#   2. 成功后停旧 worker（等进程真正退出释放端口）
#   3. standby listen 同一端口 → ready → 成为 current
#   4. 后台再起一个新 standby 预热，供下次切换
#
# IPC 复用 Precache::Proto 帧协议（4B 长度 + JSON）。

use JSON::Fast;
use Precache::Proto;
use Premon;
use Premon::Instance;
use Premon::Metrics;
use Premon::Paths;
use Premon::Reloader;
use Premon::Server;
use Premon::Warmup;

my sub dbg(Str:D $s --> Nil) {
    if (%*ENV<PREMON_DEBUG> // '') eq '1' {
        err-note "[dbg] $s";
        $*ERR.flush;
    }
    Nil;
}

my sub err-note(Str:D $s --> Nil) {
    note $s;
    try $*ERR.flush;
    Nil;
}

#| --reload 模式 supervisor 主入口。
our sub run-supervisor(
    IO::Path:D $root,
    Str:D :$program!,
    Str:D :$app!,
    Str:D :$host = '127.0.0.1',
    Str:D :$port-opt = '5000',
    Bool:D :$verbose = False,
    Bool:D :$preload = True,
    Bool:D :$snapshot = True,
    Bool:D :$snapshot-auto = False,
    Bool:D :$force = False,
    Real:D :$debounce = 0.3,
    Real:D :$interval = 0.25,
    :@ignore = (),
    Str:D :$static = '',
    --> Int
) is export {
    my Bool $claimed = False;
    my $claimed-root;
    my %workers;
    my $ipc;
    LEAVE {
        for %workers.kv -> $id, $w {
            if $w<proc>.defined {
                try $w<proc>.kill unless ($w<exited> // False);
            }
        }
        release($claimed-root)
            if $claimed && $claimed-root.defined && $claimed-root ~~ IO::Path;
        try $ipc.close if $ipc.defined;
    }

    ensure-dirs($root);
    my $st = status($root);
    if $verbose && $st<stale> {
        say "[premon] 检测到残留 runtime/lock（pid {$st<pid>} 已不存在），自动清理";
    }
    my %claim = claim($root, :force($force));
    unless %claim<ok> {
        err-note "premon: {%claim<reason>}";
        return 1;
    }
    $claimed = True;
    $claimed-root = $root;

    my $port = Premon::Server.resolve-port($host, $port-opt);
    if $port <= 0 {
        err-note "premon: 无法解析端口 $port-opt";
        return 1;
    }
    dbg("claimed root, port=$port");

    $ipc = IO::Socket::INET.new(:listen, :localaddr<127.0.0.1>, :localport(0));
    my $ipc-port = $ipc.localport;
    my $token = (^32).map({ (0..255).pick.fmt('%02x') }).join;
    dbg("ipc listening port=$ipc-port");

    my $events = Channel.new;
    my $next-id = 0;
    my $reloads = 0;
    my $current-id;
    my $standby-id;
    my $stopping = False;

    my $dead = sub (Int $id --> Bool) {
        return True unless %workers{$id}:exists;
        my $w = %workers{$id};
        return True if ($w<exited> // False) || ($w<closed> // False);
        return True if ($w<state> // '') eq 'discarded';
        False;
    };

    my $handle-event = sub (%ev) {
        my $wid = (%ev<worker> // 0).Int;
        return unless $wid > 0;
        return unless %workers{$wid}:exists;
        my $kind = %ev<kind> // '';
        if $kind eq 'hello' {
            %workers{$wid}<event_connected> = True;
            %workers{$wid}<pid> = (%ev<pid> // 0).Int;
            if (%workers{$wid}<cmd_sock>.defined // False) {
                %workers{$wid}<connected> = True;
                %workers{$wid}<state> = 'connected';
            }
        }
        elsif $kind eq 'cmd-conn' {
            %workers{$wid}<cmd_sock> = %ev<sock>;
            if (%workers{$wid}<event_connected> // False) {
                %workers{$wid}<connected> = True;
                %workers{$wid}<state> = 'connected';
            }
        }
        elsif $kind eq 'closed' {
            %workers{$wid}<closed> = True;
        }
        elsif $kind eq 'exited' {
            %workers{$wid}<exited> = True;
            %workers{$wid}<exit_code> = (%ev<code> // -1).Int;
            %workers{$wid}<state> = 'exited';
        }
        elsif $kind eq 'msg' {
            my %m = %ev<msg>;
            my $op = %m<op> // '';
            dbg("handle msg worker=$wid op=$op");
            given $op {
                when 'preloaded' {
                    %workers{$wid}<preloaded> = True;
                    %workers{$wid}<preload_result> = %m;
                    %workers{$wid}<state> = 'preloaded';
                    if $verbose && $standby-id.defined && $wid == $standby-id {
                        say "[premon] standby 预热完成（pid {%workers{$wid}<pid> // '?'}）";
                        $*OUT.flush;
                    }
                }
                when 'prepared' {
                    %workers{$wid}<prepared> = True;
                    %workers{$wid}<prepared_msg> = %m;
                    %workers{$wid}<state> = 'prepared';
                }
                when 'ready' {
                    %workers{$wid}<ready> = True;
                    %workers{$wid}<ready_msg> = %m;
                    %workers{$wid}<state> = 'serving';
                }
                when 'error' {
                    %workers{$wid}<last_error> = %m;
                    %workers{$wid}<failure> = (%m<phase> // 'error').Str;
                }
                when 'log' {
                    say (%m<msg> // '').Str;
                    $*OUT.flush;
                }
                when 'request' {
                    Premon::Metrics::append($root, %(
                        op     => 'request',
                        method => (%m<method> // '').Str,
                        path   => (%m<path> // '').Str,
                        status => (%m<status> // 0).Int,
                        ms     => (%m<ms> // 0),
                        worker => $wid,
                    ));
                }
                when 'stopped' {
                    %workers{$wid}<stopped> = True;
                }
                default { }
            }
        }
    };

    my $pump = sub (Real $wait = 0 --> Nil) {
        my $ev = $events.poll;
        if $ev.defined {
            $handle-event.($ev);
            while my $more = $events.poll { $handle-event.($more) }
            return;
        }
        if $wait > 0 {
            sleep $wait;
            while my $more = $events.poll { $handle-event.($more) }
        }
    };

    my $wait-cond = sub (&cond, Real $timeout --> Bool) {
        my $t0 = now;
        while now - $t0 < $timeout {
            return True if &cond();
            my $ev = $events.poll;
            if $ev.defined {
                $handle-event.($ev);
                next;
            }
            sleep 0.02;
        }
        &cond();
    };

    my $send-cmd = sub (Int $wid, %msg --> Bool) {
        return False unless %workers{$wid}:exists;
        my $sock = %workers{$wid}<cmd_sock>;
        return False unless $sock.defined;
        my $ok = True;
        {
            $sock.write(encode-frame(%msg));
            CATCH { default { $ok = False; } }
        }
        $ok;
    };

    my $spawn-worker = sub (--> Int) {
        my $wid = ++$next-id;
        %workers{$wid} = %(
            id             => $wid,
            state          => 'spawned',
            connected      => False,
            preloaded      => False,
            preload_sent   => False,
            prepared       => False,
            ready          => False,
            exited         => False,
            closed         => False,
            stopped        => False,
        );
        my @cmd = ($*EXECUTABLE.Str, $program, '--worker',
                   $ipc-port.Str, $token, $wid.Str, $root.Str, $host, $*PID.Str);
        dbg("spawn worker $wid: " ~ @cmd.join(' '));
        my $proc;
        my $done;
        try {
            $proc = Proc::Async.new(|@cmd);
            $proc.stdout.tap(-> $s { print $s; $*OUT.flush });
            $proc.stderr.tap(-> $s { $*ERR.print($s); $*ERR.flush });
            $done = $proc.start;
        }
        CATCH {
            default {
                %workers{$wid}<exited> = True;
                %workers{$wid}<exit_code> = -1;
                %workers{$wid}<state> = 'exited';
                $events.send(%(kind => 'exited', worker => $wid, code => -1));
                return $wid;
            }
        }
        %workers{$wid}<proc> = $proc;
        %workers{$wid}<done> = $done;
        Thread.start({
            my $res = try { await $done };
            my $code = (try { $res.exitcode }) // -1;
            $events.send(%(kind => 'exited', worker => $wid, code => $code.Int));
        });
        $wid;
    };

    # --- IPC accept + 每 worker 读帧线程 ---
    dbg("starting accept thread");
    my $accept-thread = Thread.start({
        loop {
            my $conn = try $ipc.accept;
            unless $conn.defined {
                sleep 0.05;
                next;
            }
            my $rd = FrameReader.new(sock => $conn);
            my $hello = try $rd.next-frame;
            if !$hello.defined || ($hello<op> // '') ne 'hello'
               || ($hello<token> // '') ne $token {
                try $conn.close;
                next;
            }
            my $wid = ($hello<worker_id> // 0).Int;
            my $role = ($hello<role> // 'events').Str;
            if $role eq 'commands' {
                $events.send(%(
                    kind => 'cmd-conn', worker => $wid, sock => $conn,
                ));
                next;
            }
            $events.send(%(
                kind => 'hello', worker => $wid, reader => $rd,
                pid => ($hello<pid> // 0).Int,
            ));
            Thread.start({
                loop {
                    my $m = try $rd.next-frame;
                    last unless $m.defined;
                    $events.send(%(kind => 'msg', worker => $wid, msg => $m));
                }
                $events.send(%(kind => 'closed', worker => $wid));
            });
        }
    });

    my $print-preload = sub (Int $wid) {
        my $pr = %workers{$wid}<preload_result>;
        return unless $pr.defined;
        my $n = @($pr<loaded> // ()).elems;
        my $m = @($pr<modules> // ()).elems;
        my $line = "[premon] preload source={$pr<source>} loaded=$n/$m";
        my @failed = @($pr<failed> // ());
        $line ~= " failed={@failed.join(',')}" if @failed.elems;
        $line ~= " [退化: {$pr<reason>}]" if ($pr<fallback> // False) && ($pr<reason> // '').chars;
        $line ~= " ({$pr<preload_ms>}ms)";
        say $line;
        say '[premon] precomp 快照已铺开' if ($pr<snapshot_restored> // False);
    };

    my $enable-preload = sub (Int $wid) {
        dbg("send preload worker=$wid");
        %workers{$wid}<preload_sent> = True;
        %workers{$wid}<preloaded> = False;
        %workers{$wid}<preload_result> = Nil;
        $send-cmd.($wid, %(
            op => 'preload',
            enabled => $preload ?? True !! False,
            snapshot => $snapshot ?? True !! False,
        ));
    };

    my $wait-connected = sub (Int $wid, Real $timeout = 10 --> Bool) {
        my $ok = $wait-cond.(
            -> { (%workers{$wid}<connected> // False) || $dead.($wid) },
            $timeout,
        ) && (%workers{$wid}<connected> // False);
        dbg("wait connected worker=$wid -> {$ok ?? 'True' !! 'False'}");
        $ok;
    };

    my $wait-preloaded = sub (Int $wid, Real $timeout = 60 --> Bool) {
        dbg("wait preloaded worker=$wid");
        my $ok = $wait-cond.(
            -> { (%workers{$wid}<preloaded> // False) || $dead.($wid) },
            $timeout,
        ) && (%workers{$wid}<preloaded> // False);
        dbg("wait preloaded worker=$wid -> $ok");
        $ok;
    };

    my $wait-exited = sub (Int $wid, Real $timeout = 2 --> Bool) {
        return $wait-cond.(
            -> { (%workers{$wid}<exited> // False) },
            $timeout,
        ) && (%workers{$wid}<exited> // False);
    };

    my $stop-worker = sub (Int $wid, Real $timeout = 3 --> Nil) {
        return unless %workers{$wid}:exists;
        if !$dead.($wid) && %workers{$wid}<cmd_sock>.defined {
            %workers{$wid}<stopped> = False;
            $send-cmd.($wid, %(op => 'stop'));
            $wait-cond.(
                -> { (%workers{$wid}<stopped> // False)
                     || (%workers{$wid}<closed> // False)
                     || (%workers{$wid}<exited> // False) },
                $timeout,
            );
        }
        # 必须等进程真正退出（端口/文件句柄释放）再返回
        unless $wait-exited.($wid, 2) {
            my $proc = %workers{$wid}<proc>;
            try $proc.kill if $proc.defined;
            $wait-exited.($wid, 1.5);
        }
        %workers{$wid}<state> = 'exited';
    };

    my $discard-worker = sub (Int $wid --> Nil) {
        return unless %workers{$wid}:exists;
        if !$dead.($wid) && %workers{$wid}<cmd_sock>.defined {
            try $send-cmd.($wid, %(op => 'stop'));
        }
        unless $wait-exited.($wid, 0.5) {
            my $proc = %workers{$wid}<proc>;
            try $proc.kill if $proc.defined;
            $wait-exited.($wid, 1);
        }
        %workers{$wid}<state> = 'discarded';
    };

    my $prepare-worker = sub (Int $wid, Str $app --> Bool) {
        %workers{$wid}<prepared> = False;
        %workers{$wid}<prepared_msg> = Nil;
        %workers{$wid}<last_error> = Nil;
        %workers{$wid}<failure> = '';
        $send-cmd.($wid, %(op => 'prepare-app', app => $app, static => $static));
        $wait-cond.(
            -> { (%workers{$wid}<prepared> // False)
                 || (%workers{$wid}<last_error>.defined)
                 || $dead.($wid) },
            30,
        );
        (%workers{$wid}<prepared> // False) && !$dead.($wid);
    };

    my $listen-worker = sub (Int $wid --> Bool) {
        %workers{$wid}<ready> = False;
        %workers{$wid}<ready_msg> = Nil;
        %workers{$wid}<last_error> = Nil;
        %workers{$wid}<failure> = '';
        $send-cmd.($wid, %(
            op => 'listen', host => $host, port => $port, verbose => $verbose,
        ));
        $wait-cond.(
            -> { (%workers{$wid}<ready> // False)
                 || (%workers{$wid}<last_error>.defined)
                 || $dead.($wid) },
            15,
        );
        (%workers{$wid}<ready> // False) && !$dead.($wid);
    };

    my $worker-error-msg = sub (Int $wid --> Str) {
        my $err = %workers{$wid}<last_error>;
        return ($err<message> // '未知错误').Str if $err.defined;
        my $code = %workers{$wid}<exit_code>;
        return "worker 已退出（exit {$code}）" if $code.defined;
        'worker 连接中断';
    };

    my %runtime-start = started_at => DateTime.now.Str;

    my $write-runtime = sub (Int $wid, Int $reloads, :%timings = ()) {
        dbg("write-runtime begin wid=$wid reloads=$reloads");
        my $w = %workers{$wid};
        my $pr = $w<preload_result>;
        my $app-path = $app;
        my $url = "http://{$host}:{$port}/";
        my %info = %(
            pid            => $*PID,
            supervisor_pid => $*PID,
            worker_pid     => ($w<pid> // 0).Int,
            host           => $host,
            port           => $port,
            url            => $url,
            app            => $app-path,
            root           => $root.Str,
            preload        => ($pr.defined ?? ($pr<source> // 'none') !! 'none'),
            preload_modules => ($pr.defined ?? @($pr<modules> // ()).elems !! 0),
            preload_loaded  => ($pr.defined ?? @($pr<loaded> // ()).elems !! 0),
            preload_failed  => ($pr.defined ?? @($pr<failed> // ()) !! ()),
            premon_version => ($Premon::VERSION // '?').Str,
            raku_version   => $*RAKU.compiler.version.Str,
            started_at     => %runtime-start<started_at>,
            reloads        => $reloads,
            timings        => %(%timings),
        );
        dbg("write-runtime info built");
        if %timings<reload_ms>.defined {
            %info<last_reload_ms> = %timings<reload_ms>;
            %info<last_reload_at> = DateTime.now.Str;
        }
        my $json = to-json(%info, :sorted-keys);
        dbg("write-runtime json len={$json.chars}");
        try runtime-file($root).spurt($json, :enc('utf8'));
        dbg("write-runtime spurt done");
    };

    # 同步启动一个完整 serving worker：hello → preload → prepare → listen。
    my $start-worker = sub (Str $app-path, Bool $announce = False --> Int) {
        my $t0 = now;
        my $wid = $spawn-worker.();
        unless $wait-connected.($wid, 10) {
            err-note "[premon] worker 启动失败：{$worker-error-msg.($wid)}";
            $discard-worker.($wid);
            return -1;
        }
        $enable-preload.($wid);
        unless $wait-preloaded.($wid, 60) {
            err-note "[premon] worker 预加载失败：{$worker-error-msg.($wid)}";
            $discard-worker.($wid);
            return -1;
        }
        $print-preload.($wid) if $announce && $preload;
        unless $prepare-worker.($wid, $app-path) {
            my $msg = $worker-error-msg.($wid);
            err-note "[premon] 加载应用失败：{$msg}";
            Premon::Metrics::append($root, %(
                op => 'degrade', reason => 'prepare_failed', detail => $msg,
            ));
            $discard-worker.($wid);
            return -1;
        }
        unless $listen-worker.($wid) {
            my $msg = $worker-error-msg.($wid);
            err-note "[premon] 无法监听 {$host}:{$port}（{$msg}）";
            Premon::Metrics::append($root, %(
                op => 'degrade', reason => 'listen_failed', detail => $msg,
            ));
            $discard-worker.($wid);
            return -1;
        }
        my $pr = %workers{$wid}<preload_result>;
        my $pm = %workers{$wid}<prepared_msg>;
        my $rm = %workers{$wid}<ready_msg>;
        my $startup-ms = ((now - $t0) * 1000).round(1);
        my %timings = %(
            preload_ms  => ($pr.defined ?? ($pr<preload_ms> // 0) !! 0),
            app_load_ms => ($pm.defined ?? ($pm<app_load_ms> // 0) !! 0),
            listen_ms   => ($rm.defined ?? ($rm<listen_ms> // 0) !! 0),
            startup_ms  => $startup-ms,
        );
        %workers{$wid}<timings> = %timings;
        %workers{$wid}<print-preload> = $announce;
        dbg("start-worker ready wid=$wid timings=" ~ %timings.raku);
        $wid;
    };

    # 初始启动：失败直接退出（与旧行为一致，G5 风格）。
    my $first = $start-worker.($app, True);
    dbg("start-worker returned first=$first");
    if $first < 0 {
        return 1;
    }
    $current-id = $first;
    dbg("before init timings");
    my %init-timings = %();
    if %workers{$first}<timings>.defined {
        %init-timings = %(%workers{$first}<timings>);
    }
    dbg("before write-runtime call timings=" ~ %init-timings.raku);
    $write-runtime.($first, 0, :timings(%init-timings));
    dbg("runtime written");

    my $url = "http://{$host}:{$port}/";
    say "Premon dev server 已启动：$url";
    say "  app: {$app.IO.absolute}";
    say '  Ctrl-C 停止';
    if $host eq '0.0.0.0' {
        say '  注意：0.0.0.0 暴露到局域网，仅用于本地开发';
    }
    say "[premon] 启动完成（preload={%init-timings<preload_ms> // 0}ms, "
        ~ "app={%init-timings<app_load_ms> // 0}ms, listen={%init-timings<listen_ms> // 0}ms, "
        ~ "total={%init-timings<startup_ms> // 0}ms）";
    $*OUT.flush;

    {
        my $pr0 = %workers{$first}<preload_result>;
        Premon::Metrics::append($root, %(
            op          => 'start',
            mode        => 'reload-supervisor',
            startup_ms  => (%init-timings<startup_ms> // 0),
            preload_ms  => (%init-timings<preload_ms> // 0),
            app_load_ms => (%init-timings<app_load_ms> // 0),
            listen_ms   => (%init-timings<listen_ms> // 0),
            source      => ($pr0.defined ?? ($pr0<source> // 'none') !! 'none'),
            fallback    => ($pr0.defined && ($pr0<fallback> // False)) ?? True !! False,
            reason      => ($pr0.defined ?? ($pr0<reason> // '') !! ''),
            worker_pid  => (%workers{$first}<pid> // 0).Int,
        ));
    }

    spawn-auto-snapshot($root, :verbose($verbose)) if $snapshot-auto;

    # 预热 standby（后台异步：下一轮循环连接后发 preload）。
    $standby-id = $spawn-worker.();

    # 热切换：standby prepare-app → 失败保留旧服务；成功 → 停旧 → listen → 切换。
    my $reload-app = sub (Str $app-path --> Bool) {
        my $t0 = now;
        my $sid = $standby-id;
        my Str $mode = 'warm';

        if !$sid.defined || $dead.($sid) {
            $sid = $spawn-worker.();
            $standby-id = $sid;
            $mode = 'cold-standby';
        }

        unless $wait-connected.($sid, 10) {
            err-note "[premon] standby 启动失败：{$worker-error-msg.($sid)}";
            $discard-worker.($sid);
            $standby-id = Nil;
            return False;
        }
        unless (%workers{$sid}<preload_sent> // False) {
            $enable-preload.($sid);
            $mode = 'cold-standby' if $mode eq 'warm';
        }
        unless $wait-preloaded.($sid, 60) {
            err-note "[premon] standby 预加载失败：{$worker-error-msg.($sid)}";
            $discard-worker.($sid);
            $standby-id = Nil;
            return False;
        }

        # 先 prepare（旧服务仍在运行；失败不打断旧服务）
        unless $prepare-worker.($sid, $app-path) {
            my $msg = $worker-error-msg.($sid);
            err-note "[premon] 新代码加载失败：$msg（旧服务继续运行）";
            Premon::Metrics::append($root, %(
                op => 'degrade', reason => 'prepare_failed', detail => $msg,
            ));
            $discard-worker.($sid);
            $standby-id = Nil;
            return False;
        }

        my $prep = %workers{$sid}<prepared_msg>;
        my $pr = %workers{$sid}<preload_result>;
        my $prepare-ms = ($prep.defined ?? ($prep<app_load_ms> // 0) !! 0);
        my $preload-ms = ($pr.defined ?? ($pr<preload_ms> // 0) !! 0);

        # 停旧 worker，等进程真正退出释放端口
        my $t-swap = now;
        my $old = $current-id;
        $stop-worker.($old) if $old.defined;

        # 激活 standby：listen 同端口
        unless $listen-worker.($sid) {
            my $msg = $worker-error-msg.($sid);
            err-note "[premon] 新 worker 监听失败：$msg";
            Premon::Metrics::append($root, %(
                op => 'degrade', reason => 'listen_failed', detail => $msg,
            ));
            $discard-worker.($sid);
            $standby-id = Nil;
            $current-id = Nil;
            # 回退：冷启一个完整 worker（若仍失败则等下次文件变更重试）
            my $cold = $start-worker.($app-path, False);
            if $cold >= 0 {
                $current-id = $cold;
                my %ct = %workers{$cold}<timings> // %();
                $write-runtime.($cold, $reloads, :timings(%ct));
                Premon::Metrics::append($root, %(
                    op => 'degrade', reason => 'reload_fallback_cold',
                    detail => 'listen 失败后回退冷启 worker',
                ));
                say '[premon] 已回退冷启 worker';
                $standby-id = $spawn-worker.();
            }
            else {
                err-note '[premon] 服务暂停：等待下一次文件变更后重试';
            }
            $*OUT.flush;
            return False;
        }

        $current-id = $sid;
        $standby-id = Nil;
        $reloads++;
        my $rm = %workers{$sid}<ready_msg>;
        my $listen-ms = ($rm.defined ?? ($rm<listen_ms> // 0) !! 0);
        my $swap-ms = ((now - $t-swap) * 1000).round(1);
        my $total-ms = ((now - $t0) * 1000).round(1);
        my %timings = %(
            preload_ms  => $preload-ms,
            prepare_ms  => $prepare-ms,
            app_load_ms => $prepare-ms,
            listen_ms   => $listen-ms,
            swap_ms     => $swap-ms,
            reload_ms   => $total-ms,
            mode        => $mode,
        );
        $write-runtime.($sid, $reloads, :timings(%timings));
        Premon::Metrics::append($root, %(
            op          => 'reload',
            mode        => $mode,
            prepare_ms  => $prepare-ms,
            swap_ms     => $swap-ms,
            reload_ms   => $total-ms,
            listen_ms   => $listen-ms,
            reloads     => $reloads,
            worker_pid  => (%workers{$sid}<pid> // 0).Int,
        ));
        if $mode ne 'warm' {
            Premon::Metrics::append($root, %(
                op => 'degrade', reason => 'reload_fallback_cold',
                detail => "standby 未就绪，本次 reload 使用 {$mode}",
            ));
        }
        say "[premon] reload #{$reloads} 完成（mode={$mode}, prepare={$prepare-ms}ms, "
            ~ "swap={$swap-ms}ms, total={$total-ms}ms）";
        $*OUT.flush;

        # 立刻备好下一个 standby（异步预热）
        $standby-id = $spawn-worker.();
        True;
    };

    # 信号处理：杀 worker、释放 runtime/lock 后退出
    my $on-signal = -> $sig {
        $stopping = True;
        for %workers.kv -> $id, $w {
            try $w<proc>.kill if $w<proc>.defined;
        }
        release($root);
        $claimed = False;
        exit 0;
    };
    my @taps;
    try {
        my $sigint = signal(SIGINT);
        @taps.push($sigint.act($on-signal));
    }
    try {
        my $sigterm = signal(SIGTERM);
        @taps.push($sigterm.act($on-signal));
    }

    my %snap = watch-snapshot($root, :ignore(@ignore));

    until $stopping {
        # 处理积压 IPC 事件
        $pump.(0);

        # 当前 worker 意外死亡：尝试重新拉起
        if $current-id.defined && $dead.($current-id) {
            my $code = %workers{$current-id}<exit_code> // '?';
            err-note "[premon] 当前 worker 异常退出（exit {$code}）";
            Premon::Metrics::append($root, %(
                op => 'degrade', reason => 'worker_exited', detail => "exit {$code}",
            ));
            $current-id = Nil;
            my $new = $start-worker.($app, False);
            if $new >= 0 {
                $current-id = $new;
                my %t = %workers{$new}<timings> // %();
                $write-runtime.($new, $reloads, :timings(%t));
                say "[premon] 已重新拉起 serving worker（pid {%workers{$new}<pid> // '?'}）";
            }
            else {
                err-note '[premon] 重新拉起失败：等待下一次文件变更后重试';
            }
            $*OUT.flush;
        }

        # 管理 standby：死亡则清掉；没有则后台起一个；连上后立即发 preload 预热
        if $standby-id.defined && $dead.($standby-id) {
            $standby-id = Nil;
        }
        if !$standby-id.defined && $current-id.defined {
            $standby-id = $spawn-worker.();
        }
        elsif $standby-id.defined {
            my $sid = $standby-id;
            if (%workers{$sid}<connected> // False)
               && !(%workers{$sid}<preload_sent> // False) {
                $enable-preload.($sid);
                err-note "[premon] standby 预热中（pid {%workers{$sid}<pid> // '?'}）" if $verbose;
            }
        }

        sleep $interval;
        $pump.(0);

        my %new = watch-snapshot($root, :ignore(@ignore));
        my @changed = diff-snapshot(%snap, %new);
        next unless @changed.elems;

        if !$current-id.defined {
            # 服务暂停中：文件修好后重试拉起
            sleep $debounce;
            %snap = watch-snapshot($root, :ignore(@ignore));
            my $new-id = $start-worker.($app, False);
            if $new-id >= 0 {
                $current-id = $new-id;
                my %t = %workers{$new-id}<timings> // %();
                $write-runtime.($new-id, $reloads, :timings(%t));
                say "[premon] 已重新启动服务（pid {%workers{$new-id}<pid> // '?'}）";
                $standby-id = $spawn-worker.();
            }
            $*OUT.flush;
            next;
        }

        # 防抖：等编辑器落盘稳定
        sleep $debounce;
        my %stable = watch-snapshot($root, :ignore(@ignore));
        my @latest = diff-snapshot(%snap, %stable);
        @latest = @changed unless @latest.elems;
        say '[premon] 检测到变更：' ~ @latest.head(5).join(', ')
            ~ (@latest.elems > 5 ?? " 等 {@latest.elems} 个文件" !! '')
            ~ ' → 重启';
        $*OUT.flush;
        %snap = watch-snapshot($root, :ignore(@ignore));
        $reload-app.($app);
    }
    0;
}
