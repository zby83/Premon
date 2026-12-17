unit module Premon::Static;

# 开发用静态文件服务（--static=DIR）：
#   · 只处理 GET / HEAD；其它方法交给原应用
#   · 防目录穿越（拒绝 .. / 绝对路径 / 空字节）
#   · 支持常见文本静态资源；目录自动尝试 index.html

use Premon::App;
use Premon::HTTP;

my %MIME =
    html => 'text/html; charset=utf-8',
    htm  => 'text/html; charset=utf-8',
    css  => 'text/css; charset=utf-8',
    js   => 'application/javascript; charset=utf-8',
    mjs  => 'application/javascript; charset=utf-8',
    json => 'application/json; charset=utf-8',
    txt  => 'text/plain; charset=utf-8',
    xml  => 'application/xml; charset=utf-8',
    svg  => 'image/svg+xml',
    ico  => 'image/x-icon',
    png  => 'image/png',
    jpg  => 'image/jpeg',
    jpeg => 'image/jpeg',
    gif  => 'image/gif',
    webp => 'image/webp',
    wasm => 'application/wasm',
;

my sub pct-decode(Str:D $s --> Str:D) {
    $s.subst(rx/ '%' (<[0..9A..Fa..f]> ** 2) /, -> $m {
        chr($m[0].Str.parse-base(16))
    }, :g);
}

my sub safe-relative-path(Str:D $path --> Str) {
    my $p = $path;
    $p = pct-decode($p);
    return '' if $p.contains("\0");
    my @segs;
    for $p.split('/') -> $seg {
        next if $seg.chars == 0 || $seg eq '.';
        return '' if $seg eq '..';
        @segs.push($seg);
    }
    @segs.join('/');
}

#| 尝试把请求映射为静态文件响应；不是静态资源/文件不存在返回 Nil。
our sub static-response(IO::Path:D $root, Request:D $req) is export {
    my $m = $req.method.uc;
    return Nil unless $m eq 'GET' || $m eq 'HEAD';
    my $rel = safe-relative-path($req.path);
    return Nil unless $rel.chars;
    my $file = $root.add($rel);
    if $file.d {
        $file = $file.add('index.html');
    }
    return Nil unless $file.f && $file.e;
    # 二次确认仍在 root 内（防符号链接/归一化逃逸）
    return Nil unless $file.absolute.Str.starts-with($root.absolute.Str);
    my $ext = $file.extension.Str.lc;
    my $ct = %MIME{$ext} // 'application/octet-stream';
    my $body = '';
    try {
        $body = $file.slurp(:bin).decode('utf-8');
    }
    CATCH { default { return Nil; } }
    Response.new(
        status => 200,
        body => ($m eq 'HEAD' ?? '' !! $body),
        headers => %('Content-Type' => $ct),
    );
}

#| 用静态文件服务包一层原应用：命中静态文件优先，否则回落原应用。
our sub wrap-static(
    Premon::App:D $app,
    IO::Path:D $root,
    --> Premon::App:D
) is export {
    my $wrapped = Premon::App.new;
    $wrapped.fallback(-> $req, %params {
        my $sr = static-response($root, $req);
        $sr.defined ?? $sr !! $app.handle($req);
    });
    $wrapped;
}
