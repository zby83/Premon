use Premon::HTTP;
use JSON::Fast;

unit class Premon::App is export;

# 最小应用对象：路由表 + handler 调用约定。
# 应用脚本最后返回一个 Premon::App 实例：
#
#   use Premon::App;
#   my $app = Premon::App.new;
#   $app.get('/', -> $req, %params { 'hello' });
#   $app.get('/users/:id', -> $req, %params { "user %params<id>" });
#   $app;
#
# handler 返回值：
#   Premon::HTTP::Response → 原样使用
#   Associative            → JSON 响应
#   Str / 其它定义值        → 200 text/html
#   Nil                    → 204

has @!routes;
has &!fallback;
has &.error-handler;

    my sub norm-path(Str:D $p --> Str:D) {
        my $t = $p.trim;
        $t = '/' if $t.chars == 0;
        $t = $t.subst(rx/ '/'+ $ /, '');
        $t = '/' if $t.chars == 0;
        $t;
    }

    my sub compile-pattern(Str:D $pattern --> List) {
        norm-path($pattern).split('/', :skip-empty).map(-> $s {
            $s.starts-with(':')
                ?? %( kind => 'param', name => $s.substr(1) )
                !! %( kind => 'literal', value => $s )
        }).List;
    }

    my sub match-segments(@segments, Str:D $path) {
        my @ps = norm-path($path).split('/', :skip-empty);
        return Nil unless @ps.elems == @segments.elems;
        my %params;
        for @segments.kv -> $i, %seg {
            if %seg<kind> eq 'literal' {
                return Nil unless @ps[$i] eq %seg<value>;
            }
            else {
                %params{%seg<name>} = @ps[$i];
            }
        }
        %params;
    }

    my sub html-escape(Str:D $s --> Str:D) {
        $s.subst('&', '&amp;', :g)
          .subst('<', '&lt;', :g)
          .subst('>', '&gt;', :g)
          .subst('"', '&quot;', :g)
          .subst("'", '&#39;', :g)
    }

    my sub dev-error-page(Str:D $title, Str:D $message, Str:D $backtrace --> Str:D) {
        qq:to/HTML/;
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <title>{$title} — Premon dev server</title>
          <style>
            body \{ font-family: ui-monospace, Consolas, monospace; margin: 2rem; color: #2b2b2b; }
            .box \{ border: 1px solid #e0b4b4; background: #fff6f6; padding: 1rem 1.25rem; border-radius: 6px; }
            h1 \{ color: #b03030; margin-top: 0; font-size: 1.3rem; }
            pre \{ white-space: pre-wrap; word-break: break-word; background: #fff; padding: .75rem; border-radius: 4px; }
            .hint \{ color: #666; font-size: .85rem; margin-top: 1rem; }
          </style>
        </head>
        <body>
          <div class="box">
            <h1>{$title}</h1>
            <pre>{html-escape($message)}</pre>
            <pre>{html-escape($backtrace)}</pre>
          </div>
          <p class="hint">Premon dev server 错误页（仅开发环境）</p>
        </body>
        </html>
        HTML
    }

    my sub to-response($res --> Response:D) {
        return $res if $res ~~ Response;
        if $res ~~ Associative {
            return Response.new(
                status  => 200,
                body    => to-json($res, :!pretty),
                headers => %('Content-Type' => 'application/json; charset=utf-8'),
            );
        }
        return Response.new(status => 204, body => '') unless $res.defined;
        Response.new(status => 200, body => $res.Str);
    }

    method get(Str:D $pattern, &cb --> Premon::App:D)  { self.add('GET', $pattern, &cb) }
    method post(Str:D $pattern, &cb --> Premon::App:D) { self.add('POST', $pattern, &cb) }
    method put(Str:D $pattern, &cb --> Premon::App:D)  { self.add('PUT', $pattern, &cb) }
    method delete(Str:D $pattern, &cb --> Premon::App:D) { self.add('DELETE', $pattern, &cb) }
    method any(Str:D $pattern, &cb --> Premon::App:D)  { self.add('*', $pattern, &cb) }

    method add(Str:D $method, Str:D $pattern, &cb --> Premon::App:D) {
        @!routes.push: %(
            method   => $method.uc,
            pattern  => $pattern,
            segments => compile-pattern($pattern),
            handler  => &cb,
        );
        self;
    }

    method fallback(&cb --> Premon::App:D) {
        &!fallback = &cb;
        self;
    }

    method on-error(&cb --> Premon::App:D) {
        &!error-handler = &cb;
        self;
    }

    method routes(--> List) { @!routes.List }

    method handle(Request:D $req --> Response:D) {
        my Bool $path-matched = False;
        for @!routes -> %r {
            next unless %r<method> eq '*' || %r<method> eq $req.method;
            my $params = match-segments(%r<segments>, $req.path);
            next unless $params.defined;
            return self.invoke(%r<handler>, $req, $params);
        }
        # 方法不匹配但路径命中 → 405
        for @!routes -> %r {
            my $params = match-segments(%r<segments>, $req.path);
            $path-matched = True if $params.defined;
        }
        if $path-matched {
            return Response.new(status => 405, body => "405 Method Not Allowed\n");
        }
        if &!fallback.defined {
            my $out;
            {
                my $res = &!fallback($req, %());
                $out = to-response($res);
                CATCH {
                    default {
                        my $ex = $_;
                        try note "[premon] 500 {$ex.message}\n" ~ $ex.backtrace.Str;
                        $out = Response.new(status => 500,
                            body => dev-error-page('500 Internal Server Error',
                                $ex.message.Str, $ex.backtrace.Str),
                            headers => %('Content-Type' => 'text/html; charset=utf-8'));
                    }
                }
            }
            return $out;
        }
        Response.new(status => 404, body => "404 Not Found: {$req.path}\n");
    }

    method invoke(&cb, Request:D $req, Hash $params --> Response:D) {
        my $out;
        {
            my $res = &cb($req, $params);
            $out = to-response($res);
            CATCH {
                default {
                    my $ex = $_;
                    my $handled = Nil;
                    if &!error-handler.defined {
                        $handled = try { &!error-handler($req, $ex) };
                    }
                    if $handled.defined {
                        $out = to-response($handled);
                    }
                    else {
                        try note "[premon] 500 {$ex.message}\n" ~ $ex.backtrace.Str;
                        $out = Response.new(status => 500,
                            body => dev-error-page('500 Internal Server Error',
                                $ex.message.Str, $ex.backtrace.Str),
                            headers => %('Content-Type' => 'text/html; charset=utf-8'));
                    }
                }
            }
        }
        $out;
    }
