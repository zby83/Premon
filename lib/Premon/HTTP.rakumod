unit module Premon::HTTP;

# 极简 HTTP/1.1 请求/响应模型（开发服务器骨架够用）：
#   · 单请求串行处理，Connection: close
#   · 解析请求行 / query / headers / body（Content-Length）
#   · 响应体统一按 UTF-8 计算 Content-Length

class Request is export {
    has Str $.method = 'GET';
    has Str $.path = '/';
    has Str $.target = '';
    has %.query;
    has %.headers;
    has Str $.body = '';
    has Str $.version = 'HTTP/1.1';

    method header(Str:D $name --> Str) {
        %!headers{$name.lc} // '';
    }

    method query-param(Str:D $name --> Str) {
        %!query{$name} // '';
    }
}

class Response is export {
    has Int $.status = 200;
    has Str $.body = '';
    has %.headers;

    method header(Str:D $name --> Str) {
        my $want = $name.lc;
        for %!headers.kv -> $k, $v {
            if $k.lc eq $want {
                return $v ~~ Positional ?? $v.list.first.Str !! $v.Str;
            }
        }
        '';
    }
}

my sub pct-decode(Str:D $s --> Str:D) {
    my $t = $s.subst('+', ' ', :g);
    $t.subst(rx/ '%' (<[0..9A..Fa..f]> ** 2) /, -> $m {
        chr($m[0].Str.parse-base(16))
    }, :g);
}

my sub parse-query(Str:D $qs --> Hash) {
    my %q;
    for $qs.split('&').grep(*.chars) -> $pair {
        my @kv = $pair.split('=', 2);
        my $k = pct-decode(@kv[0] // '');
        my $v = pct-decode(@kv[1] // '');
        %q{$k} = $v;
    }
    %q;
}

my sub parse-head-text(Str:D $head --> Hash) {
    my %h;
    my @lines = $head.split("\r\n");
    @lines.shift;   # request line
    for @lines -> $line {
        next unless $line.chars;
        my @kv = $line.split(':', 2);
        next unless @kv.elems == 2;
        %h{@kv[0].trim.lc} = @kv[1].trim;
    }
    %h;
}

my sub parse-bytes-core(Buf:D $bytes --> Request) {
    my $needle = Buf.new(13, 10, 13, 10);
    my $idx = -1;
    loop (my $i = 0; $i <= $bytes.elems - 4; $i++) {
        if $bytes[$i] == 13 && $bytes[$i + 1] == 10
           && $bytes[$i + 2] == 13 && $bytes[$i + 3] == 10 {
            $idx = $i;
            last;
        }
    }
    die 'malformed request: missing header terminator' if $idx < 0;

    my $head = $bytes.subbuf(0, $idx).decode('iso-8859-1');
    my @lines = $head.split("\r\n");
    my $request-line = @lines[0] // '';
    my @parts = $request-line.split(' ');
    die 'malformed request line' unless @parts.elems >= 2;

    my $method = @parts[0].uc;
    my $target = @parts[1];
    my $version = @parts[2] // 'HTTP/1.1';

    my @t = $target.split('?', 2);
    my $path = @t[0] // '/';
    my $qs = @t[1] // '';
    my %headers = parse-head-text($head);

    my $body-bytes = $bytes.subbuf($idx + 4);
    my $body = '';
    if $body-bytes.elems {
        $body = try { $body-bytes.decode('utf-8') } // $body-bytes.decode('iso-8859-1');
    }

    Request.new(
        :$method, :$path, :$target, :query(parse-query($qs)),
        :headers(%headers), :$body, :$version,
    );
}

#| 解析一条完整 HTTP 请求（字符串形态；服务器内部用 Buf 重载）。
our sub parse-request(Str:D $raw --> Request) is export {
    parse-bytes-core($raw.encode('utf-8').Buf);
}

our sub parse-request-bytes(Buf:D $bytes --> Request) is export {
    parse-bytes-core($bytes);
}

my sub reason-phrase(Int:D $code --> Str:D) {
    given $code {
        when 200 { 'OK' }
        when 201 { 'Created' }
        when 204 { 'No Content' }
        when 301 { 'Moved Permanently' }
        when 302 { 'Found' }
        when 400 { 'Bad Request' }
        when 404 { 'Not Found' }
        when 405 { 'Method Not Allowed' }
        when 500 { 'Internal Server Error' }
        default  { 'OK' }
    }
}

#| 序列化响应（返回完整 HTTP 文本；调用方按 UTF-8 写回 socket）。
our sub serialize-response(Response:D $res --> Str:D) is export {
    my %h = %($res.headers);
    my Bool $has-ct = False;
    my Bool $has-cl = False;
    my Bool $has-conn = False;
    for %h.keys -> $k {
        given $k.lc {
            when 'content-type'   { $has-ct = True }
            when 'content-length' { $has-cl = True }
            when 'connection'     { $has-conn = True }
        }
    }
    my $body = $res.body // '';
    my $len = $body.encode('utf-8').bytes;
    %h{'Content-Type'} = 'text/html; charset=utf-8' unless $has-ct;
    %h{'Content-Length'} = $len.Str unless $has-cl;
    %h{'Connection'} = 'close' unless $has-conn;

    my @out;
    @out.push("HTTP/1.1 {$res.status} {reason-phrase($res.status)}");
    @out.push('Server: Premon/0.1');
    for %h.kv -> $k, $v {
        if $v ~~ Positional {
            for $v.list -> $one {
                @out.push("$k: $one");
            }
        }
        else {
            @out.push("$k: $v");
        }
    }
    @out.join("\r\n") ~ "\r\n\r\n" ~ $body;
}
