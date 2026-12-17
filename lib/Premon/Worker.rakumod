unit module Premon::Worker;

# 常驻 worker（Step 2）：
#   · 启动后连 supervisor 的 loopback IPC，走 Precache::Proto 帧协议
#   · hello → preload → prepare-app → listen → 进入 serving；主线程继续读控制帧
#   · HTTP Server 跑在独立线程；请求日志通过 log 帧实时回传 supervisor
#   · supervisor 断开 / 收到 stop → 退出进程，释放端口
#
# 协议帧（JSON）：
#   W→S: hello{worker_id,pid,token,proto}
#        preloaded{source,modules,loaded,failed,include,fallback,reason,snapshot_restored,preload_ms}
#        prepared{app,app_load_ms}
#        ready{port,host,listen_ms,worker_pid}
#        log{msg}
#        error{phase,message}
#        stopped{}
#        status{...}
#   S→W: preload{enabled,snapshot}
#        prepare-app{app}
#        listen{host,port,verbose}
#        stop{}
#        status{}
#        ping{id}

use JSON::Fast;
use Precache::Proto;
use Premon::Adapter;
use Premon::App;
use Premon::Instance;
use Premon::Server;
use Premon::Static;
use Premon::Warmup;

#| worker 进程入口。@args = ipc_port token worker_id root host [supervisor_pid]
our sub run-worker(@args --> Int) is export {
    return 2 unless @args.elems >= 5;
    my $ipc-port = @args[0].Int;
    my $token = @args[1].Str;
    my $worker-id = @args[2].Int;
    my $root = @args[3].Str.IO.absolute.IO;
    my $host = @args[4].Str;
    my $supervisor-pid = (@args[5] // 0).Int;

    # 两个单向连接：events（W→S 事件/日志） + commands（S→W 命令）。
    # 避免 Raku 同一 socket 并发读写在 Windows 上互锁。
    my ($event-sock, $cmd-sock);
    try {
        $event-sock = IO::Socket::INET.new(:host<127.0.0.1>, :port($ipc-port));
        $cmd-sock = IO::Socket::INET.new(:host<127.0.0.1>, :port($ipc-port));
        CATCH {
            default {
                note "[premon-worker] 连接 supervisor 失败：{.message}";
                return 1;
            }
        }
    }
    my $write-lock = Lock.new;
    my $send = sub (%msg --> Nil) {
        $write-lock.protect({
            try $event-sock.write(encode-frame(%msg));
        });
        Nil;
    };

    $send.(%(
        op => 'hello', role => 'events', worker_id => $worker-id, pid => $*PID,
        token => $token, proto => PROTO-VERSION,
    ));
    try $cmd-sock.write(encode-frame(%(
        op => 'hello', role => 'commands', worker_id => $worker-id, pid => $*PID,
        token => $token, proto => PROTO-VERSION,
    )));

    my $rd = FrameReader.new(sock => $cmd-sock);

    # 父进程（supervisor）看门狗：Linux 上子进程可能继承兄弟 worker 的 socket 句柄，
    # 导致 supervisor 死后命令连接不会 EOF；直接监视 supervisor pid，消失即退出。
    if $supervisor-pid > 0 && !$*VM.osname.lc.contains('win') {
        Thread.start({
            loop {
                sleep 0.5;
                exit 0 unless pid-alive($supervisor-pid);
            }
        });
    }

    my $app-obj;
    my $app-path = '';
    my $server;
    my %preloaded;
    my Str $state = 'idle';
    my %status-info;

    loop {
        my $msg = $rd.next-frame;
        last unless $msg.defined;
        my $op = $msg<op> // '';
        note "[worker dbg] got op=$op" if (%*ENV<PREMON_DEBUG> // '') eq '1';

        given $op {
            when 'ping' {
                $send.(%(op => 'pong', id => ($msg<id> // 0)));
            }
            when 'preload' {
                my $t0 = now;
                my %w = warmup(
                    :cwd($root),
                    :enabled(($msg<enabled> // True) ?? True !! False),
                    :restore-snapshot(($msg<snapshot> // True) ?? True !! False),
                );
                my $ms = ((now - $t0) * 1000).round(1);
                %preloaded = %w;
                $state = 'preloaded';
                $send.(%(
                    op => 'preloaded',
                    source => (%w<source> // 'none'),
                    modules => @(%w<modules> // ()),
                    loaded => @(%w<loaded> // ()),
                    failed => @(%w<failed> // ()),
                    include => @(%w<include> // ()),
                    fallback => (%w<fallback> // False) ?? True !! False,
                    reason => (%w<reason> // ''),
                    snapshot_restored => (%w<snapshot_restored> // False) ?? True !! False,
                    preload_ms => $ms,
                ));
            }
            when 'prepare-app' {
                my $t0 = now;
                $app-path = ($msg<app> // '').Str;
                my $path-io = $app-path.IO.absolute.IO;
                my $static-dir = ($msg<static> // '').Str;
                my $err = '';
                $app-obj = Nil;
                {
                    if $path-io.f {
                        my $raw-obj = EVALFILE $path-io.Str;
                        $app-obj = auto-wrap($raw-obj);
                        if $static-dir.chars {
                            $app-obj = wrap-static($app-obj, $static-dir.IO);
                        }
                        CATCH { default { $err = .message; } }
                    }
                    else {
                        $err = "找不到应用脚本 $app-path";
                    }
                }
                if $err.chars {
                    $send.(%(op => 'error', phase => 'prepare-app', message => $err));
                    $state = 'idle';
                    next;
                }
                my $ms = ((now - $t0) * 1000).round(1);
                $state = 'prepared';
                $send.(%(op => 'prepared', app => $app-path, app_load_ms => $ms));
            }
            when 'listen' {
                my $t0 = now;
                my $err = '';
                my $use-host = ($msg<host> // $host).Str;
                my $use-port = ($msg<port> // 0).Int;
                my $verbose = ($msg<verbose> // False) ?? True !! False;
                $server = Nil;
                {
                    $server = Premon::Server.new(
                        :app($app-obj), :host($use-host), :port($use-port),
                        :verbose($verbose),
                        :on-log(-> $line { $send.(%(op => 'log', msg => $line)); }),
                        :on-request(-> %r {
                            $send.(%(
                                op => 'request',
                                method => (%r<method> // ''),
                                path => (%r<path> // ''),
                                status => (%r<status> // 0).Int,
                                ms => (%r<ms> // 0),
                            ));
                        }),
                    );
                    $server.listen;
                    CATCH { default { $err = .message; } }
                }
                if $err.chars || !$server.defined || $server.bound-port == 0 {
                    $send.(%(op => 'error', phase => 'listen', message => ($err.chars ?? $err !! 'listen failed')));
                    $state = 'prepared';
                    next;
                }
                my $ms = ((now - $t0) * 1000).round(1);
                $state = 'serving';
                $send.(%(
                    op => 'ready',
                    host => $use-host,
                    port => $server.bound-port,
                    listen_ms => $ms,
                    worker_pid => $*PID,
                ));
                my $srv = $server;
                Thread.start({
                    my $ok = True;
                    {
                        $srv.serve;
                        CATCH { default { $ok = False; } }
                    }
                });
            }
            when 'stop' {
                $send.(%(op => 'stopped'));
                last;
            }
            when 'status' {
                $send.(%(
                    op => 'status',
                    state => $state,
                    worker_pid => $*PID,
                    app => $app-path,
                    preloaded => %preloaded<source> // 'none',
                ));
            }
            default {
                $send.(%(op => 'error', phase => 'unknown-op', message => "未知 op: $op"));
            }
        }
    }
    $state = 'exiting';
    try $cmd-sock.close;
    try $event-sock.close;
    return 0;
}
