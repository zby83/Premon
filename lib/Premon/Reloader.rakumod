unit module Premon::Reloader;

# 文件监听：轮询项目目录里的 Raku 源文件 mtime/size，生成快照并做差。
# 骨架阶段用轮询（跨平台简单可靠），后续可换 OS 文件事件。
# ignore 支持名字（如 .git）或相对路径（如 examples/generated）。

my constant DEFAULT-IGNORE = <.git .precomp node_modules .premon>;

my sub ignored(
    Str:D $name,
    Str:D $rel,
    Set:D $ignore,
    Set:D $ignore-paths,
    --> Bool:D
) {
    return True if $name eq any(DEFAULT-IGNORE.List);
    return True if $ignore{$name} || $ignore-paths{$rel};
    for $ignore-paths.keys -> $ig {
        return True if $ig.chars && ($rel eq $ig || $rel.starts-with($ig ~ '/'));
    }
    False;
}

my sub walk(
    IO::Path:D $dir,
    Str $prefix,
    %acc,
    Set:D $ignore,
    Set:D $ignore-paths,
) {
    my @items = try $dir.dir.List // ();
    for @items -> $p {
        my $name = $p.basename.Str;
        my $rel = $prefix ?? "$prefix/$name" !! $name;
        next if ignored($name, $rel, $ignore, $ignore-paths);
        if $p.d {
            walk($p, $rel, %acc, $ignore, $ignore-paths);
        }
        elsif $p.extension.Str.lc eq any(<raku rakumod pm6 p6 pl6 t rakutest>) {
            my $mtime = (try $p.modified.Str) // '';
            my $size = (try $p.s) // 0;
            %acc{$rel} = "$mtime:$size";
        }
    }
}

#| 采集项目源文件快照：相对路径 → "mtime:size"。ignore 可传名字或相对路径。
our sub watch-snapshot(IO::Path:D $root, :@ignore = () --> Hash) is export {
    my %snap;
    my Set $ignore = set(@ignore.grep(*.chars).map(*.Str));
    my Set $ignore-paths = set(@ignore.grep({ $_.contains('/') || $_.contains('\\') })
        .map({ $_.subst('\\', '/', :g).subst(rx/ ^ '/'+ /, '').subst(rx/ '/'+ $ /, '') }));
    walk($root, '', %snap, $ignore, $ignore-paths);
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
