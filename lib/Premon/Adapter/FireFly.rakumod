unit module Premon::Adapter::FireFly;

# FireFly 适配器：把 FireFly::App 包成 Premon::App。
# 不硬依赖 FireFly/Cro：只在运行时 require Cro::HTTP::Request，
# 其余通过 FireFly::App 的公开方法 handle(Cro::HTTP::Request, :$body) 调用。
#
# 请求映射：Premon::HTTP::Request → Cro::HTTP::Request + body Buf
# 响应映射：Cro::HTTP::Response → await body → Premon::HTTP::Response
# 保留 query 原始 target、常用 headers、多值 Set-Cookie。

use JSON::Fast;
use Premon::Adapter;
use Premon::App;
use Premon::HTTP;

my sub cro-request-class() {
    state $cls;
    unless $cls.defined {
        require Cro::HTTP::Request;
        $cls = ::('Cro::HTTP::Request');
    }
    $cls;
}

class FireFlyAdapter does Adapter is export {
    method framework-name(--> Str:D) { 'firefly' }

    method to-framework-request(Request:D $req) {
        my $cls = cro-request-class();
        my $target = $req.target.chars ?? $req.target !! $req.path;
        my $creq = $cls.new(method => $req.method, target => $target);
        for $req.headers.kv -> $k, $v {
            next if $k.lc eq any(<content-length connection>);
            try $creq.append-header($k, $v);
        }
        my $body-buf = $req.body.chars
            ?? $req.body.encode('utf-8').Buf
            !! Buf.new;
        %( cro => $creq, body => $body-buf );
    }

    method handle-framework($framework-app, $framework-request) {
        $framework-app.handle($framework-request<cro>, :body($framework-request<body>));
    }

    method to-premon-response($cres, Request:D $req --> Response:D) {
        my $status = ($cres.status // 200).Int;
        my %headers;
        my $header-list = $cres.?headers;
        if $header-list.defined {
            for $header-list.list -> $h {
                my $k = $h.name.Str;
                my $v = $h.value.Str;
                if %headers{$k}:exists {
                    my $cur = %headers{$k};
                    %headers{$k} = $cur ~~ Positional
                        ?? ($cur.list.push($v).List)
                        !! ($cur, $v).List;
                }
                else {
                    %headers{$k} = $v;
                }
            }
        }

        my $raw = '';
        try {
            my $body = $cres.body;
            $body = await $body if $body ~~ Promise;
            $raw = $body // '';
        }
        CATCH { default { $raw = ''; } }

        my Str $body-str;
        if !$raw.defined {
            $body-str = '';
        }
        elsif $raw ~~ Str {
            $body-str = $raw;
        }
        elsif $raw ~~ Blob {
            $body-str = (try { $raw.decode('utf-8') } // $raw.decode('iso-8859-1'));
        }
        elsif $raw ~~ Associative || $raw ~~ Positional {
            $body-str = to-json($raw, :!pretty);
        }
        else {
            $body-str = $raw.Str;
        }

        my $bodyless = $status == 204 || $status == 304 || $req.method.uc eq 'HEAD';
        $body-str = '' if $bodyless;
        Response.new(status => $status, body => $body-str, headers => %headers);
    }
}

our sub adapt-firefly($framework-app --> Premon::App:D) is export {
    FireFlyAdapter.new.adapt($framework-app);
}
