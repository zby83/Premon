# Premon

**Preload + Daemon 的 Raku 自启开发服务器**，以 [Precache](../Precache) 的预加载 / precomp 快照 / 帧协议为底座，定位类似 Flask 自带开发服务器：一条命令启动、打印 URL、可选 `--reload` 自动重启。

当前版本 **0.4.0**（Step 3：`status` / `stop` / `doctor`、项目级 metrics、`--snapshot-auto`、Reku reach 验证）。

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

# 预热 standby + 热切换（防抖 300ms；忽略 dist/tmp 目录）
C:/rakudo/bin/raku.exe bin/premon examples/app.raku --port=5000 --reload --ignore=dist,tmp

# 运维/诊断
C:/rakudo/bin/raku.exe bin/premon status
C:/rakudo/bin/raku.exe bin/premon doctor
C:/rakudo/bin/raku.exe bin/premon doctor --why
C:/rakudo/bin/raku.exe bin/premon stop
```

常用选项：

| 选项 | 说明 |
| :--- | :--- |
| `--host=HOST` | 监听地址，默认 `127.0.0.1` |
| `--port=PORT` | 端口，默认 `5000`；`0` 随机分配，`auto` 从 5000 起找空闲端口 |
| `--reload` | 启用 supervisor + 预热 standby worker + 文件监听热切换 |
| `--ignore=PATTERN` | 忽略监视的目录名或相对路径，可逗号分隔或重复指定 |
| `--debounce-ms=N` | reload 防抖毫秒数，默认 `300` |
| `--snapshot-auto` | 首次成功启动后在后台创建 precomp 快照（source=premon-auto） |
| `--force` | 终止同一项目已有实例后再启动 |
| `--verbose` | 打印请求日志、standby 预热与启动细节 |
| `--no-preload` / `--no-snapshot` | 跳过 Precache 预加载 / 快照恢复 |

## 运维命令（Step 3）

```text
premon status [项目目录]      显示 pid/worker_pid/url/preload/reloads/uptime/metrics
premon stop [项目目录]        停止当前项目实例，清理 runtime/lock；残留文件也会被清理
premon doctor [项目目录]      盘点：实例 / 端口 / 版本漂移 / preload / 快照 / metrics
premon doctor --why           归因：stale / preload fallback / degrade / 5xx 请求
premon doctor --gc [--keep=N] [--max-mb=N]   清理 precomp 快照
premon snapshot create|restore|list|gc ...
```

- `status` 运行中返回 0，未运行返回 1。
- `stop` 幂等：未运行时返回 0；存在残留 runtime/lock 时自动清理。
- `doctor --why` 遵守证据纪律：没有负面证据时明确输出“没有发现降级/异常证据”。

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

## 架构

```text
无 --reload：
  premon app.raku
    └─ 当前进程：claim 锁 → Warmup → EVALFILE app.raku → Premon::Server.serve

--reload（Step 2 蓝绿热切换）：
  supervisor（持锁 / 写 runtime / 轮询文件 / 管理 IPC）
    ├─ current worker：preload → prepare-app → listen → serve（独立进程）
    └─ standby worker：提前起好并预加载框架模块，等待下一次变更

  文件变化时：
    1. standby 在旧服务继续运行时 prepare-app（EVALFILE 新应用）
       └─ 失败：报“新代码加载失败”，旧服务继续跑，standby 丢弃重建
    2. 成功：停旧 worker 并等进程退出释放端口 → standby listen 同端口
    3. ready 后成为 current，记录 timings；后台再起一个新 standby 预热
```

### worker IPC（复用 Precache::Proto）

supervisor 为每个 worker 开两个单向 loopback TCP 连接：
- **events 连接**（W→S）：`hello` / `preloaded` / `prepared` / `ready` / `log` / `request` / `error` / `stopped`
- **commands 连接**（S→W）：`preload` / `prepare-app` / `listen` / `stop` / `status` / `ping`

两个单向连接避免同一 socket 并发读写在 Windows 上互锁；日志帧通过 Server 的 `on-log` 回调回传，请求指标通过 `on-request` 回调回传。

### 耗时与指标

启动和每次 reload 都会把耗时写进 `runtime.json` 的 `timings` 字段并在终端打印：
- 启动：`preload_ms` / `app_load_ms` / `listen_ms` / `startup_ms`
- 热切换：`mode`（`warm` / `cold-standby`）、`prepare_ms`、`swap_ms`、`reload_ms`
- 另有 `reloads`、`last_reload_ms`、`last_reload_at`、`worker_pid`

项目级指标追加写入 `~/.premon/projects/<key>/metrics.jsonl`（`Premon::Metrics`）：

```json
{"op":"start","mode":"direct","startup_ms":151,"fallback":false}
{"op":"reload","mode":"warm","reload_ms":242,"prepare_ms":115,"swap_ms":93}
{"op":"request","method":"GET","path":"/","status":200,"ms":3}
{"op":"degrade","reason":"prepare_failed","detail":"..."}
```

## 单实例与运行时布局

```text
~/.premon/
└── projects/<project-key>/
    ├── runtime.json     pid(supervisor) / supervisor_pid / worker_pid / host / port / url / app / root / preload / reloads / timings / premon_version / raku_version / started_at
    ├── server.lock      单实例锁（pid / root / started_at）
    ├── metrics.jsonl    项目级指标（start / reload / request / degrade）
    └── logs/            （预留）
```

- 同一项目重复启动会提示已在运行并退出（exit 1）；加 `--force` 会终止旧实例后接管。
- 进程被硬杀后残留的 runtime/lock 会在下次启动时自动识别清理；`premon stop` 也会清理。
- Ctrl-C / SIGTERM 会清理 runtime/lock、终止 worker 并释放端口后退出。
- `PREMON_HOME` 可覆盖 `~/.premon`（测试隔离用）。

## 复用 Precache 的能力

| Precache 模块 | Premon 里的用法 |
| :--- | :--- |
| `Precache::Preload` | `Premon::Warmup` 读取 `PRECACHE_PRELOAD` / `precache.json` 的 `preload` / `reku reach`；`confidence != certain` 退化并保留原因；doctor 展示 |
| `Precache::Snapshot` | 启动前尝试 `restore-snapshot`；`--snapshot-auto` 后台 `create-snapshot`；`premon snapshot` / `doctor --gc` 管理 |
| `Precache::Proto` | supervisor ↔ worker 的 events/commands 帧协议 IPC（4 字节长度 + JSON） |
| `Precache::Proc` / `Metrics` / `Doctor` | 能力思路参考：Premon 用项目级 `Metrics` / `Doctor` 实现（metrics.jsonl / check / --why） |

`precache.json` 示例（项目根）：

```json
{
  "include": ["lib"],
  "preload": ["FireFly", "FireFly::App"]
}
```

也支持 Reku 可达集：

```json
{
  "include": ["lib"],
  "reach": { "entry": "app.raku", "mode": "eval", "reku": "reku" }
}
```

## 模块结构

```text
Premon/
├── bin/premon                     CLI 入口
├── examples/app.raku              最小示例应用
├── lib/Premon.rakumod             顶层元信息
└── lib/Premon/
    ├── CLI.rakumod                参数解析 / 启动流程 / status / stop / doctor / snapshot
    ├── HTTP.rakumod               请求解析 + 响应序列化
    ├── App.rakumod                路由表与 handler 分发
    ├── Server.rakumod             同步 HTTP 开发服务器 + log/request 回调 + 端口解析
    ├── Warmup.rakumod             包装 Precache::Preload + Snapshot + 后台自动快照
    ├── Reloader.rakumod           源文件快照、差量、ignore
    ├── Supervisor.rakumod         Step 2：预热 standby / 蓝绿切换 / 计时 / 锁 / 指标
    ├── Worker.rakumod             常驻 worker 进程（Precache::Proto IPC + serve 线程）
    ├── Instance.rakumod           项目级单实例锁、pid 存活检测、残留清理、uptime
    ├── Metrics.rakumod            项目级 metrics.jsonl 追加/读取/汇总
    ├── Doctor.rakumod             诊断 check / why 归因
    └── Paths.rakumod              ~/.premon/projects/<key> 运行时布局
```

## 边界

- 只面向**本地开发**：HTTP 单线程串行处理、`Connection: close`、无生产级并发/安全加固。
- 蓝绿切换会先停旧 worker 再让 standby 绑定同端口，中间有短暂切换窗口（通常几十毫秒）；后续可探索端口复用/平滑切换。
- `premon stop` 在 Windows 下用 taskkill 树终止（worker 依赖 IPC 断开自清理）；Unix 下发 SIGTERM 走 supervisor 信号清理路径。
- `--host=0.0.0.0` 会暴露到局域网，仅用于本地开发。

## 测试

```powershell
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/01-http.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/02-app.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/03-warmup.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/04-reloader.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/05-instance.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/06-cli-e2e.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/07-reload-e2e.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/08-metrics-doctor.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/09-ops-e2e.rakutest
```
