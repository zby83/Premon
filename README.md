# Premon

**Preload + Daemon 的 Raku 自启开发服务器**，以 [Precache](../Precache) 的预加载 / precomp 快照 / 帧协议为底座，定位类似 Flask 自带开发服务器：一条命令启动、打印 URL、可选 `--reload` 自动重启。

当前为 **0.1.0 骨架版**：核心模块、CLI、最小可运行示例与测试已就绪。

## 快速开始

```powershell
# 进入 Premon 目录；本地开发时 bin/premon 会自动尝试加载 ../Precache/lib
cd C:\Users\Administrator\Premon

# 启动示例应用
C:/rakudo/bin/raku.exe bin/premon examples/app.raku --port=5000 --verbose

# 另开终端：
curl http://127.0.0.1:5000/
curl http://127.0.0.1:5000/api/hello/raku?x=1
curl -X POST -d "hi" http://127.0.0.1:5000/echo

# 自动重载
C:/rakudo/bin/raku.exe bin/premon examples/app.raku --port=5000 --reload
```

`--port=0` 可让系统分配随机端口，实际地址见终端输出及 `~/.premon/runtime.json`（`PREMON_HOME` 可覆盖）。

## 应用脚本约定

脚本最后返回一个 `Premon::App` 实例：

```raku
use Premon::App;

my $app = Premon::App.new;
$app.get('/', -> $req, %params { 'hello' });
$app.get('/users/:id', -> $req, %params { "user %params<id>" });
$app.post('/echo', -> $req, %params { %( body => $req.body ) });   # Associative → JSON
$app;
```

handler 返回值：`Premon::HTTP::Response` 原样使用；Associative 转 JSON；字符串按 `text/html; charset=utf-8` 返回；`Nil` 为 204。无路由返回 404，路径命中但方法不匹配返回 405，handler 抛异常返回 500。

## 复用 Precache 的能力

| Precache 模块 | Premon 里的用法 |
| :--- | :--- |
| `Precache::Preload` | `Premon::Warmup` 读取 `PRECACHE_PRELOAD` / `precache.json` 的 `preload` / `reku reach`，启动时 `require` 框架模块并注入 `-I` |
| `Precache::Snapshot` | 启动前尝试 `restore-snapshot`（三键匹配才铺开）；`premon snapshot ...` 子命令封装 create/restore/list/gc |
| `Precache::Proto` | 预留给后续 supervisor ↔ 预热 worker 的帧协议 IPC |
| `Precache::Proc` / `Metrics` / `Doctor` | 预留：RSS 观测、启动/重载指标、诊断 |

`precache.json` 示例（项目根）：

```json
{
  "include": ["lib"],
  "preload": ["FireFly", "FireFly::App"]
}
```

## 模块结构

```text
Premon/
├── bin/premon                     CLI 入口
├── examples/app.raku              最小示例应用
├── lib/Premon.rakumod             顶层元信息
└── lib/Premon/
    ├── CLI.rakumod                参数解析 / 启动流程 / snapshot 子命令
    ├── HTTP.rakumod               请求解析 + 响应序列化
    ├── App.rakumod                路由表与 handler 分发
    ├── Server.rakumod             同步 HTTP 开发服务器（accept → handle → close）
    ├── Warmup.rakumod             包装 Precache::Preload + Snapshot
    ├── Reloader.rakumod           源文件快照与差量
    ├── Supervisor.rakumod         --reload 子进程管理
    └── Paths.rakumod              ~/.premon 运行时布局（不占用 Precache 目录）
```

## 架构与边界

```text
premon app.raku [--reload]
  ├─ (无 reload) 当前进程：Warmup → EVALFILE app.raku → Premon::Server.serve
  └─ (--reload)  Supervisor 轮询源文件 → 杀掉并重启子进程（全新进程，隔离干净）
```

- 只面向**本地开发**：串行处理、`Connection: close`、无生产级并发/安全加固。
- Windows 没有 `fork()`，当前 `--reload` 采用“重启新子进程 + precomp 快照”方案；后续可在 `Supervisor` / `Server` 内接入预热 standby worker 做更低成本的热切换。
- 运行时文件在 `~/.premon/runtime.json`，与 Precache 的 `~/.precache/runtime.json` 隔离。

## 测试

```powershell
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/01-http.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/02-app.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/03-warmup.rakutest
```
