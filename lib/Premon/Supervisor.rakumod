unit module Premon::Supervisor;

use Premon::Reloader;

# --reload 模式的 supervisor：拉起子进程（真正的 Server），轮询源文件，
# 变化后杀子进程并重启。骨架阶段采用「全新子进程重启」保证隔离；
# 后续可接 Precache::Proto + 预热 standby worker 做零冷启切换。

my sub spawn-child(@argv, Bool:D $verbose) {
    my $proc = Proc::Async.new(|@argv);
    $proc.stdout.tap(-> $s { print $s; $*OUT.flush });
    $proc.stderr.tap(-> $s { $*ERR.print($s); $*ERR.flush });
    my $done = $proc.start;
    %( proc => $proc, done => $done );
}

my sub stop-child(%child) {
    try { %child<proc>.kill };
    await Promise.anyof(%child<done>, Promise.in(2));
}

my sub install-signal-cleanup(@state) {
    try {
        Thread.start({
            react {
                whenever signal(SIGINT) {
                    stop-child(@state[0]) if @state[0].defined;
                    exit 0;
                }
                whenever signal(SIGTERM) {
                    stop-child(@state[0]) if @state[0].defined;
                    exit 0;
                }
            }
        });
    }
}

#| 启动并监视子进程。@argv 是重启时要执行的完整命令行（raku + bin/premon + args）。
our sub run-supervisor(
    IO::Path:D $root,
    @argv,
    Bool:D :$verbose = False,
    Real:D :$interval = 0.5,
    --> Int
) is export {
    note "[premon] reload: 监视 {$root}（每 {$interval}s 轮询）" if $verbose;
    my $child = spawn-child(@argv, $verbose);
    my @state = ($child,);
    install-signal-cleanup(@state);
    my %snap = watch-snapshot($root);

    loop {
        sleep $interval;

        if $child<done>.status !~~ Planned {
            my $res = try { await $child<done> };
            my $code = (try { $res.exitcode }) // 1;
            return $code.Int;
        }

        my %new = watch-snapshot($root);
        my @changed = diff-snapshot(%snap, %new);
        if @changed.elems {
            say "[premon] 检测到变更：" ~ @changed.head(5).join(', ')
                ~ (@changed.elems > 5 ?? " 等 {@changed.elems} 个文件" !! '')
                ~ " → 重启";
            stop-child($child);
            $child = spawn-child(@argv, $verbose);
            @state[0] = $child;
            %snap = %new;
        }
    }
    Nil;
}
