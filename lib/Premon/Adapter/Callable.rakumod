unit module Premon::Adapter::Callable;

# handler 风格适配器：把一个 Callable（通常是 -> $req, %params { ... }）
# 包装成 Premon::App。返回值沿用 Premon::App 约定：
#   Response / Associative（JSON）/ Str / Nil（204）。

use JSON::Fast;
use Premon::Adapter;
use Premon::App;
use Premon::HTTP;

class CallableAdapter does Adapter is export {
    has &.handler;

    submethod BUILD(:&!handler) { }

    method framework-name(--> Str:D) { 'callable' }

    method to-framework-request(Request:D $req) { $req }

    method handle-framework($framework-app, $framework-request) {
        my &fh = $framework-app;
        my $arity = (try { &fh.arity }) // 2;
        $arity >= 2 ?? &fh($framework-request, %()) !! &fh($framework-request);
    }

    method to-premon-response(
        $framework-response,
        Request:D $req,
        --> Response:D
    ) {
        return $framework-response if $framework-response ~~ Response;
        my $res = $framework-response;
        if $res.defined && $res ~~ Associative {
            return Response.new(
                status => 200,
                body => to-json($res, :!pretty),
                headers => %('Content-Type' => 'application/json; charset=utf-8'),
            );
        }
        return Response.new(status => 204, body => '') unless $res.defined;
        Response.new(status => 200, body => $res.Str);
    }

    # 直接复用 Premon::App 的 fallback 转换（支持 callable 返回任意约定值）
    method adapt($framework-app --> Premon::App:D) {
        my $app = Premon::App.new;
        $app.fallback(-> $req, %params {
            my &fh = $framework-app;
            my $arity = (try { &fh.arity }) // 2;
            $arity >= 2 ?? &fh($req, %params) !! &fh($req);
        });
        $app;
    }
}

our sub adapt-callable($cb --> Premon::App:D) is export {
    die 'Premon::Adapter::Callable: 需要 Callable 对象'
        unless $cb.defined && $cb ~~ Callable;
    CallableAdapter.new(handler => $cb).adapt($cb);
}
