unit module Premon::Warmup;

# 复用 Precache 的预加载配置与 precomp 快照能力：
#   1. Precache::Preload::resolve  ── 三源预加载清单（env / precache.json preload / reku reach）
#   2. Precache::Snapshot::restore ── 启动前尝试铺开匹配的快照（失败不致命）
#   3. @*INC 注入 include 目录 + require 预加载模块
# 任何失败都降级为「不预加载」，绝不拦住开发服务器启动。

use Precache::Preload;
use Precache::Snapshot;

my sub add-include-dir(Str:D $dir) {
    state %added;
    return if %added{$dir};
    %added{$dir} = True;
    try {
        my $repo = CompUnit::Repository::FileSystem.new(:prefix($dir));
        CompUnit::RepositoryRegistry.use-repository($repo);
    }
}

our sub plan(IO::Path:D $cwd = $*CWD --> Hash) is export {
    my $p = try { Precache::Preload::resolve($cwd) };
    if $p.defined && $p ~~ Hash {
        return $p;
    }
    %(
        modules  => (),
        source   => 'none',
        fallback => True,
        reason   => 'Precache::Preload::resolve 失败，按不预加载处理',
        include  => (),
        reach    => Nil,
    );
}

our sub warmup(
    IO::Path:D :$cwd = $*CWD,
    Bool:D :$enabled = True,
    Bool:D :$restore-snapshot = True,
    --> Hash
) is export {
    my %out = (
        source           => 'none',
        modules          => (),
        loaded           => (),
        failed           => (),
        include          => (),
        fallback         => False,
        reason           => '',
        snapshot_restored => False,
    );

    if $restore-snapshot {
        my $ok = try { Precache::Snapshot::restore-snapshot($cwd) } // False;
        %out<snapshot_restored> = $ok ?? True !! False;
    }

    return %out unless $enabled;

    my %p = plan($cwd);
    %out<source>   = %p<source>   // 'none';
    %out<fallback> = (%p<fallback> // False) ?? True !! False;
    %out<reason>   = %p<reason>   // '';
    %out<include>  = @(%p<include> // ()).map(*.Str).List;

    for @(%p<include> // ()) -> $dir {
        add-include-dir($dir.Str);
    }

    my @mods = @(%p<modules> // ()).map(*.Str).List;
    my @loaded;
    my @failed;
    for @mods -> $m {
        my $ok = True;
        {
            require ::($m);
            CATCH { default { $ok = False } }
        }
        if $ok { @loaded.push($m) } else { @failed.push($m) }
    }
    %out<modules> = @mods.List;
    %out<loaded>  = @loaded.List;
    %out<failed>  = @failed.List;
    %out;
}

#| 后台创建 precomp 快照（--snapshot-auto 用；不阻塞服务器启动，失败不影响主流程）。
our sub spawn-auto-snapshot(IO::Path:D $cwd = $*CWD, Bool:D :$verbose = False --> Nil) is export {
    Thread.start({
        try {
            my @dirs = Precache::Snapshot::precomp-dirs($cwd);
            if @dirs {
                my %m = Precache::Snapshot::create-snapshot($cwd, :source<premon-auto>);
                if $verbose {
                    note "[premon] 后台已创建 precomp 快照（files={%m<file_count> // 0}, source=premon-auto）";
                    $*ERR.flush;
                }
            }
            elsif $verbose {
                note '[premon] 快照自动创建跳过：项目下没有 .precomp 目录';
                $*ERR.flush;
            }
        }
        CATCH {
            default {
                note "[premon] 后台快照创建失败：{.message}" if $verbose;
                $*ERR.flush if $verbose;
            }
        }
    });
    Nil;
}
