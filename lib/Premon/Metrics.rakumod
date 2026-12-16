unit module Premon::Metrics;

# 项目级指标（jsonl，每行一条；口径参考 Precache::Metrics，但按项目目录隔离）：
#   {"ts":"...","op":"start","mode":"direct|reload-supervisor","startup_ms":...,"fallback":false,...}
#   {"ts":"...","op":"reload","mode":"warm|cold-standby","reload_ms":...,"prepare_ms":...,"swap_ms":...}
#   {"ts":"...","op":"request","method":"GET","path":"/","status":200,"ms":3}
#   {"ts":"...","op":"degrade","reason":"prepare_failed","detail":"..."}
# 写失败静默吞掉：指标是附属品，不能反过来弄坏开发服务器。

use JSON::Fast;
use Premon::Paths;

our sub append(IO::Path:D $root, %row --> Nil) is export {
    my %r = %row;
    %r<ts> = DateTime.now.Str unless %r<ts>.defined;
    try {
        my $f = metrics-file($root);
        $f.parent.mkdir unless $f.parent.e;
        $f.spurt(to-json(%r, :sorted-keys, :!pretty) ~ "\n", :append, :enc('utf8'));
    }
    Nil;
}

our sub read(IO::Path:D $root --> List) is export {
    my @rows;
    my $f = metrics-file($root);
    return @rows.List unless $f.e;
    my $text = try $f.slurp(:enc('utf8')) // '';
    return @rows.List unless $text.defined;
    for $text.lines -> $line {
        next unless $line.chars;
        my $j = try from-json($line);
        @rows.push(%($j)) if $j.defined && $j ~~ Associative;
    }
    @rows.List;
}

my sub p95(@nums) {
    return 0 unless @nums;
    my @s = @nums.sort;
    my $idx = ceiling((+@s - 1) * 0.95);
    $idx = +@s - 1 if $idx >= +@s;
    @s[$idx].Int;
}

#| 汇总：startups / reloads / requests / errors / degraded / 平均耗时 / last_reason。
our sub summarize(IO::Path:D $root --> Hash) is export {
    my @rows = read($root);
    my @starts = @rows.grep({ ($_<op> // '') eq 'start' }).List;
    my @reloads = @rows.grep({ ($_<op> // '') eq 'reload' }).List;
    my @reqs = @rows.grep({ ($_<op> // '') eq 'request' }).List;
    my @degr = @rows.grep({ ($_<op> // '') eq 'degrade' }).List;
    my @start-ms = @starts.map({ $_<startup_ms> }).grep({ $_.defined && $_ >= 0 }).List;
    my @reload-ms = @reloads.map({ $_<reload_ms> }).grep({ $_.defined && $_ >= 0 }).List;
    my @errs = @reqs.grep({ ($_<status> // 0).Int >= 400 }).List;
    my $last = @rows.tail;
    %(
        count            => +@rows,
        startups         => +@starts,
        reloads          => +@reloads,
        requests         => +@reqs,
        errors           => +@errs,
        degraded         => +@degr,
        avg_startup_ms   => +@start-ms ?? (@start-ms.sum / +@start-ms).round(1) !! 0,
        p95_startup_ms   => p95(@start-ms),
        avg_reload_ms    => +@reload-ms ?? (@reload-ms.sum / +@reload-ms).round(1) !! 0,
        p95_reload_ms    => p95(@reload-ms),
        last_reason      => ($last.defined
            ?? (($last<reason> // $last<op> // '')).Str
            !! ''),
    );
}
