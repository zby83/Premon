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
has Int $.bound-port = 0;
has $!socket;

my sub find-header-end(Buf:D $b --> Int) {
    return -1 if $b.elems < 4;
    loop (my $i = 0; $i <= $b.elems - 4; $i++) {
        return $i if $b[$i] == 13 && $b[$i+1] == 10
                   && $b[$i+2] == 13 && $b[$i+3] == 10;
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
    {
        my $req = parse-request-bytes($raw);
        my $t0 = now;
        $res = self.app.handle($req);
        if $!verbose {
            my $ms = ((now - $t0) * 1000).round(1);
            say "[premon] {$req.method} {$req.path} → {$res.status} ({$ms} ms)";
            $*OUT.flush;
        }
        CATCH {
            default {
                my $msg = .message;
                $res = Response.new(status => 400, body => "400 Bad Request\n$msg\n");
            }
        }
    }
    my $out = serialize-response($res);
    $conn.write($out.encode('utf-8'));
}

method serve(--> Nil) {
    $!socket //= self.listen;
    loop {
        my $conn = try $!socket.accept;
        next unless $conn.defined;
        {
            self.handle-connection($conn);
            CATCH {
                default {
                    note "[premon] connection error: {.message}" if $!verbose;
                }
            }
        }
        try $conn.close;
    }
}
