use Premon::HTTP;
use Premon::App;

# 单进程同步 HTTP 开发服务器（Flask 自带服务器那种定位）：
#   · listen → accept → 读一条请求 → app.handle → 写回 → close
#   · 串行处理，不支持 keep-alive（Connection: close）
#   · 只面向本地开发，不做生产级并发/安全加固

unit class Premon::Server is export;

has $.app;
has Str $.host = '127.0.0.1';
has Int $.port = 5000;
has Bool $.verbose = False;
has &.on-log;
has &.on-request;
has Int $.bound-port = 0;
has $!socket;
has Bool $!stopping = False;

#| 在 host 上从 start 开始找一个可绑定的端口（--port=auto 用）。
method free-port(
    Str:D $host = '127.0.0.1',
    Int:D $start = 5000,
    Int:D $tries = 100,
    --> Int
) {
    for $start ..^ ($start + $tries) -> $p {
        my $probe;
        try {
            $probe = IO::Socket::INET.new(
                :listen, :localaddr($host), :localport($p)
            );
            $probe.close;
            return $p;
        }
        CATCH { default { try $probe.close if $probe.defined; } }
    }
    -1;
}

#| 解析 --port 选项为具体端口：'auto' 从 5000 递增找空闲，'0' 随机分配，其余按数字。
method resolve-port(
    Str:D $host = '127.0.0.1',
    Str:D $opt = '5000',
    Int:D $tries = 100,
    --> Int
) {
    return self.free-port($host, 5000, $tries) if $opt eq 'auto';
    if $opt eq '0' {
        my $sock;
        try {
            $sock = IO::Socket::INET.new(
                :listen, :localaddr($host), :localport(0)
            );
            my $p = $sock.localport;
            $sock.close;
            return $p;
        }
        CATCH { default { try $sock.close if $sock.defined; return -1; } }
    }
    return -1 unless $opt ~~ /^ \d+ $/;
    my $p = $opt.Int;
    return -1 if $p < 0 || $p > 65535;
    $p;
}

method emit-log(Str:D $line --> Nil) {
    if &!on-log.defined {
        &!on-log($line);
    }
    else {
        say $line;
        $*OUT.flush;
    }
    Nil;
}

my sub find-header-end(Buf:D $b --> Int) {
    return -1 if $b.elems < 4;
    loop (my $i = 0; $i <= $b.elems - 4; $i++) {
        return $i if $b[$i] == 13 && $b[$i + 1] == 10
                   && $b[$i + 2] == 13 && $b[$i + 3] == 10;
    }
    -1;
}

my sub content-length-of(Buf:D $b, Int:D $head-end --> Int) {
    my $head = $b.subbuf(0, $head-end).decode('iso-8859-1');
    for $head.split("\r\n") -> $line {
        if $line ~~ /:i ^ 'content-length:' \s* (\d+) / {
            return $0.Int;
        }
    }
    0;
}

method listen(--> Premon::Server:D) {
    $!socket = IO::Socket::INET.new(
        :listen, :localaddr($!host), :localport($!port)
    );
    $!bound-port = $!socket.localport;
    self;
}

method read-request-raw($conn --> Buf) {
    my $buf = Buf.new;
    my $head-end = -1;
    my $need = 0;
    loop {
        if $head-end < 0 && $buf.elems >= 4 {
            $head-end = find-header-end($buf);
            if $head-end >= 0 {
                $need = $head-end + 4 + content-length-of($buf, $head-end);
            }
        }
        if $head-end >= 0 && $buf.elems >= $need {
            return $buf.subbuf(0, $need);
        }
        die 'request too large' if $buf.elems > 8 * 1024 * 1024;
        my $chunk = $conn.recv(8192, :bin);
        return Buf.new unless $chunk.defined && $chunk.elems;
        $buf.append($chunk);
    }
}

method handle-connection($conn --> Nil) {
    my $raw = self.read-request-raw($conn);
    return if $raw.elems == 0;

    my $res;
    my %req-info;
    my $t0 = now;
    {
        my $req = parse-request-bytes($raw);
        $res = self.app.handle($req);
        my $ms = ((now - $t0) * 1000).round(1);
        %req-info = %(
            method => $req.method, path => $req.path,
            status => $res.status, ms => $ms,
        );
        if $!verbose {
            self.emit-log("[premon] {$req.method} {$req.path} → {$res.status} ({$ms} ms)");
        }
        CATCH {
            default {
                my $msg = .message;
                $res = Response.new(status => 400, body => "400 Bad Request\n$msg\n");
                %req-info = %(method => '', path => '', status => 400,
                              ms => ((now - $t0) * 1000).round(1));
            }
        }
    }
    if &!on-request.defined && %req-info.elems {
        try { &!on-request(%req-info) };
    }
    my $out = serialize-response($res);
    $conn.write($out.encode('utf-8'));
}

#| 请求优雅停止：关闭监听 socket，让 serve 循环退出（信号处理用）。
method stop(--> Nil) {
    $!stopping = True;
    try $!socket.close if $!socket.defined;
    Nil;
}

method serve(--> Nil) {
    $!socket //= self.listen;
    until $!stopping {
        my $conn = try $!socket.accept;
        last if $!stopping;
        unless $conn.defined {
            sleep 0.05;
            next;
        }
        {
            self.handle-connection($conn);
            CATCH {
                default {
                    self.emit-log("[premon] connection error: {.message}") if $!verbose;
                }
            }
        }
        try $conn.close;
    }
}
