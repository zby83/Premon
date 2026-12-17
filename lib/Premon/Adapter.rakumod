unit module Premon::Adapter;

# 框架适配层（Step 4）：
# 定义 Adapter 接口（请求映射 / 框架调用 / 响应映射 / 生命周期钩子），
# 并提供 auto-wrap 自动识别应用脚本返回值：
#   · Premon::App        → 原样使用
#   · Callable           → Premon::Adapter::Callable
#   · FireFly::App       → Premon::Adapter::FireFly（按需 require，不硬依赖 FireFly）
#   · 其它对象（有 handle/as-transform）→ FireFly 适配器

use Premon::App;
use Premon::HTTP;

role Adapter is export {
    #| 适配器名称（诊断/日志用）
    method framework-name(--> Str:D) { ... }

    #| Premon 请求 → 框架请求对象
    method to-framework-request(Request:D $req) { ... }

    #| 调用框架应用（参数由适配器定义），返回框架响应对象
    method handle-framework($framework-app, $framework-request) { ... }

    #| 框架响应 → Premon::HTTP::Response
    method to-premon-response(
        $framework-response,
        Request:D $req,
        --> Response:D
    ) { ... }

    #| 生命周期钩子：应用加载后 / 停止前（默认 no-op）
    method on-load($framework-app --> Nil) { Nil }
    method on-stop($framework-app --> Nil) { Nil }

    #| 默认实现：把框架应用包成 Premon::App（所有请求交给框架处理）
    method adapt($framework-app --> Premon::App:D) {
        my $app = Premon::App.new;
        my $adapter = self;
        $app.fallback(-> $req, %params {
            my $freq = $adapter.to-framework-request($req);
            my $fres = $adapter.handle-framework($framework-app, $freq);
            $adapter.to-premon-response($fres, $req);
        });
        $adapter.on-load($framework-app);
        $app;
    }
}

#| 把应用脚本返回值适配成 Premon::App。
our sub auto-wrap($obj --> Premon::App:D) is export {
    return $obj if $obj ~~ Premon::App;

    if $obj ~~ Callable {
        require Premon::Adapter::Callable;
        my &adapt = ::('&Premon::Adapter::Callable::adapt-callable');
        return adapt($obj);
    }

    my $name = $obj.defined ?? $obj.^name !! 'Nil';
    if $name eq 'FireFly::App::App'
       || ($obj.can('as-transform') && $obj.can('handle')) {
        require Premon::Adapter::FireFly;
        my &adapt = ::('&Premon::Adapter::FireFly::adapt-firefly');
        return adapt($obj);
    }

    die "无法适配应用对象（{$name}）：请返回 Premon::App / FireFly::App / Callable";
}
