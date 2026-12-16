unit module Premon::Reloader;

# 文件监听：轮询项目目录里的 Raku 源文件 mtime/size，生成快照并做差。
# 骨架阶段用轮询（跨平台简单可靠），后续可换 OS 文件事件。

my constant SOURCE-EXT = <raku rakumod pm6 p6 pl6 t rakutest>;

my sub interesting(IO::Path:D $p --> Bool:D) {
    my $name = $p.basename.Str;
    return False if $name eq any(<.git .precomp node_modules .premon>);
    return True if $p.d;
    my $ext = $p.extension.Str.lc;
    $ext eq any(SOURCE-EXT);
}

my sub walk(IO::Path:D $dir, Str $prefix, %acc) {
    my @items = try $dir.dir.List // ();
    for @items -> $p {
        my $name = $p.basename.Str;
        next if $name eq any(<.git .precomp node_modules .premon>);
        my $rel = $prefix ?? "$prefix/$name" !! $name;
        if $p.d {
            walk($p, $rel, %acc);
        }
        elsif $p.extension.Str.lc eq any(SOURCE-EXT) {
            my $mtime = (try $p.modified.Str) // '';
            my $size = (try $p.s) // 0;
            %acc{$rel} = "$mtime:$size";
        }
    }
}

#| 采集项目源文件快照：相对路径 → "mtime:size"。
our sub watch-snapshot(IO::Path:D $root --> Hash) is export {
    my %snap;
    walk($root, '', %snap);
    %snap;
}

#| 比较两份快照，返回变更/新增/删除的相对路径列表。
our sub diff-snapshot(%old, %new --> List) is export {
    my @changed;
    my %keys;
    %keys{$_} = True for %old.keys;
    %keys{$_} = True for %new.keys;
    for %keys.keys.sort -> $k {
        @changed.push($k)
            unless (%old{$k} // '') eq (%new{$k} // '');
    }
    @changed.List;
}
