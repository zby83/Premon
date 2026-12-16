# Premon

**Preload + Daemon 的 Raku 自启开发服务器**，以 [Precache](../Precache) 的预加载 / precomp 快照 / 帧协议为底座，定位类似 Flask 自带开发服务器：一条命令启动、打印 URL、可选 `--reload` 自动重启。

当前版本 **0.2.0**（Step 1 稳定化：项目级单实例、端口冲突处理、优雅退出、reload 防抖/忽略、live e2e 测试）。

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

# 自动重载（防抖 300ms；忽略 dist/tmp 目录）
C:/rakudo/bin/raku.exe bin/premon examples/app.raku --port=5000 --reload --ignore=dist,tmp
```

常用选项：

| 选项 | 说明 |
| :--- | :--- |
| `--host=HOST` | 监听地址，默认 `127.0.0.1` |
| `--port=PORT` | 端口，默认 `5000`；`0` 随机分配，`auto` 从 5000 起找空闲端口 |
| `--reload` | 监视项目源文件，变更后自动重启 |
| `--ignore=PATTERN` | 忽略监视的目录名或相对路径，可逗号分隔或重复指定 |
| `--debounce-ms=N` | reload 防抖毫秒数，默认 `300` |
| `--force` | 终止同一项目已有实例后再启动 |
| `--verbose` | 打印请求日志与启动细节 |
| `--no-preload` / `--no-snapshot` | 跳过 Precache 预加载 / 快照恢复 |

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

## 单实例与运行时布局

运行时目录不再全局共用，而是按项目根目录绝对路径哈希隔离：

```text
~/.premon/
└── projects/<project-key>/
    ├── runtime.json     pid / host / port / url / app / root / preload / started_at
    ├── server.lock      单实例锁（pid / root / started_at）
    └── logs/            （预留）
```

- 同一项目重复启动会提示已在运行并退出（exit 1）；加 `--force` 会终止旧实例后接管。
- 进程被硬杀后残留的 runtime/lock 会在下次启动时自动识别清理。
- Ctrl-C / SIGTERM 会清理 runtime/lock 并释放端口后退出。
- `PREMON_HOME` 可覆盖 `~/.premon`（测试隔离用）。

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
    ├── Reloader.rakumod           源文件快照、差量、ignore
    ├── Supervisor.rakumod         --reload 子进程管理（防抖 / 崩溃回显）
    ├── Instance.rakumod           项目级单实例锁、pid 存活检测、残留清理
    └── Paths.rakumod              ~/.premon/projects/<key> 运行时布局
```

## 架构与边界

```text
premon app.raku [--reload]
  ├─ (无 reload) 当前进程：claim 锁 → Warmup → EVALFILE app.raku → Premon::Server.serve
  └─ (--reload)  Supervisor 轮询源文件（防抖/ignore） → 杀掉并重启子进程
```

- 只面向**本地开发**：串行处理、`Connection: close`、无生产级并发/安全加固。
- Windows 没有 `fork()`，当前 `--reload` 采用“重启新子进程 + precomp 快照”方案；Step 2 会接入预热 standby worker 做更低成本切换。
- `--host=0.0.0.0` 会暴露到局域网，仅用于本地开发。

## 测试

```powershell
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/01-http.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/02-app.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/03-warmup.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/04-reloader.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/05-instance.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/06-cli-e2e.rakutest
```
