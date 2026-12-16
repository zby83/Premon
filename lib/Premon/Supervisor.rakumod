unit module Premon::Supervisor;

use Premon::Reloader;

# --reload 模式的 supervisor：拉起子进程（真正的 Server），轮询源文件，
# 变化后防抖、杀子进程并重启。骨架阶段采用「全新子进程重启」保证隔离；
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
    my $done = %child<done>;
    await Promise.anyof($done, Promise.in(3));
    # kill 后确认退出（最多再等 1s），避免旧进程未退出就重启抢端口
    for ^10 {
        last if $done.status !~~ Planned;
        sleep 0.1;
    }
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
    Real:D :$debounce = 0.3,
    :@ignore = (),
    --> Int
) is export {
    note "[premon] reload: 监视 {$root}（每 {$interval}s 轮询，防抖 {$debounce}s）" if $verbose;
    my $child = spawn-child(@argv, $verbose);
    my @state = ($child,);
    install-signal-cleanup(@state);
    my %snap = watch-snapshot($root, :ignore(@ignore));

    loop {
        sleep $interval;

        if $child<done>.status !~~ Planned {
            my $res = try { await $child<done> };
            my $code = (try { $res.exitcode }) // 1;
            note "[premon] 子进程已退出（exit {$code}）";
            return $code.Int;
        }

        my %new = watch-snapshot($root, :ignore(@ignore));
        my @changed = diff-snapshot(%snap, %new);
        if @changed.elems {
            # 防抖：编辑器保存可能触发多次事件/多个文件，等一小段让变更落盘稳定
            sleep $debounce;
            my %stable = watch-snapshot($root, :ignore(@ignore));
            my @latest = diff-snapshot(%snap, %stable);
            @latest = @changed unless @latest.elems;
            say "[premon] 检测到变更：" ~ @latest.head(5).join(', ')
                ~ (@latest.elems > 5 ?? " 等 {@latest.elems} 个文件" !! '')
                ~ " → 重启";
            $*OUT.flush;
            stop-child($child);
            $child = spawn-child(@argv, $verbose);
            @state[0] = $child;
            %snap = watch-snapshot($root, :ignore(@ignore));
        }
    }
    Nil;
}
