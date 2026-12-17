# Premon

**Preload + Daemon 的 Raku 自启开发服务器**，以 [Precache](../Precache) 的预加载 / precomp 快照 / 帧协议为底座，定位类似 Flask 自带开发服务器：一条命令启动、打印 URL、可选 `--reload` 自动重启。

当前版本 **0.6.0**（Step 5：文档/打包/发布整理；已覆盖 Step 1–4 的稳定化、预热蓝绿热切换、运维诊断与框架适配层）。设计见 [`docs/DESIGN.md`](docs/DESIGN.md)，交接见 [`docs/HANDOFF.md`](docs/HANDOFF.md)，历史见 [`Changes`](Changes)。

## CI / 门禁

- 唯一本地入口：`bash tools/ci.sh`（Linux / WSL / Windows Git Bash）
- 门禁：`t/01` ~ `t/12` 套件 + **Reku**（`reku lint . --severity=error` + `reku fmt . --check`）
- 云端：`.github/workflows/ci.yml`（GitHub self-hosted runner）、`.workflow/premon-ci.yml`（Gitee Go 模板）
- 说明：`docs/CI.md`（状态、判据、依赖、Gitee Go 配方与 Reku `check` 规避说明）

```bash
bash tools/ci.sh
# 报告：tmp/ci-report.txt  套件日志：tmp/ci-runner.log  Reku 门禁：tmp/reku-gate.log
```

## 安装

```powershell
# 已发布到 zef 生态（42.zef.pm）
zef install Premon
```

本地仓库开发时 `bin/premon` 会自动尝试加载 `../Precache/lib`，也可直接用 `raku -Ilib -I../Precache/lib bin/premon ...`。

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

# FireFly 应用：直接返回 FireFly::App，自动适配，无需手写 Premon::App
cd examples\firefly
C:/rakudo/bin/raku.exe ..\..\bin\premon app.raku --port=5000 --static=public --debug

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
| `--static=DIR` | 开发静态文件服务（命中 DIR 内文件优先，否则回原应用） |
| `--debug` | 等价于 `--reload --verbose` |
| `--force` | 终止同一项目已有实例后再启动 |
| `--verbose` | 打印请求日志、standby 预热与启动细节 |
| `--no-preload` / `--no-snapshot` | 跳过 Precache 预加载 / 快照恢复 |

## 框架适配层（Step 4）

应用脚本最后返回以下任意一种对象，CLI/Worker 会自动 `Premon::Adapter::auto-wrap`：

- `Premon::App` 实例：直接使用
- `Callable`（`-> $req, %params { ... }` 或单参 `-> $req { ... }`）：经 `Premon::Adapter::Callable` 包装
- `FireFly::App` 实例：经 `Premon::Adapter::FireFly` 包装
- 其它带 `handle` + `as-transform` 的框架对象：按 FireFly/Cro 风格适配

### Premon::Adapter 接口

```raku
role Adapter {
    method framework-name(--> Str:D)
    method to-framework-request(Request:D $req)
    method handle-framework($framework-app, $framework-request)
    method to-premon-response($framework-response, Request:D $req --> Response:D)
    method on-load($framework-app --> Nil)     # 生命周期钩子
    method on-stop($framework-app --> Nil)     # 生命周期钩子
    method adapt($framework-app --> Premon::App:D)   # 默认：所有请求交给框架
}
```

`Premon::Adapter::FireFly`：
- 请求映射：`Premon::HTTP::Request` → `Cro::HTTP::Request` + body `Buf`（保留原始 target/query、headers）
- 响应映射：`Cro::HTTP::Response` → await body → `Premon::HTTP::Response`
- 保留多值响应头（如多个 `Set-Cookie`）
- 不硬依赖 FireFly/Cro：基础模块可独立加载，只有检测到 FireFly 应用时才 `require` 适配器与 `Cro::HTTP::Request`

### FireFly 示例

见 [`examples/firefly/`](examples/firefly/)：

```raku
use FireFly::App;

my $app = App.new;
$app.add('GET', '/api/hello/{name:alpha}', -> $ctx {
    $ctx.json({ message => "Hello, {$ctx.params<name>}!" });
});
$app;
```

配套 `precache.json`：

```json
{ "preload": ["FireFly::App"] }
```

### 开发体验

- `--static=DIR`：开发用静态文件服务（GET/HEAD；目录自动 `index.html`；拒绝 `..` 目录穿越；常见文本资源带 Content-Type）
- 富错误页：handler / fallback 抛异常时返回带 HTML 样式、转义后的错误消息与 backtrace 的 500 页面，同时把 traceback 输出到 stderr/终端
- `--debug`：等价 `--reload --verbose`

## 应用脚本约定

```raku
use Premon::App;

my $app = Premon::App.new;
$app.get('/', -> $req, %params { 'hello' });
$app.get('/users/:id', -> $req, %params { "user %params<id>" });
$app.post('/echo', -> $req, %params { %( body => $req.body ) });   # Associative → JSON
$app;
```

handler 返回值：`Premon::HTTP::Response` 原样使用；Associative 转 JSON；字符串按 `text/html; charset=utf-8` 返回；`Nil` 为 204。无路由返回 404，路径命中但方法不匹配返回 405，handler 抛异常返回 500 富错误页（自定义 `on-error` 优先）。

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

## 架构

```text
无 --reload：
  premon app.raku
    └─ 当前进程：claim 锁 → Warmup → EVALFILE app.raku → Adapter auto-wrap → Server.serve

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
├── examples/
│   ├── app.raku                   Premon::App 最小示例
│   └── firefly/                   FireFly 适配示例（app.raku / precache.json / public/）
├── lib/Premon.rakumod             顶层元信息
└── lib/Premon/
    ├── CLI.rakumod                参数解析 / 启动流程 / status / stop / doctor / snapshot
    ├── HTTP.rakumod               请求解析（保留 target）+ 响应序列化（多值头）
    ├── App.rakumod                路由表 / handler 分发 / 富错误页
    ├── Adapter.rakumod            Adapter 角色接口 + auto-wrap
    ├── Adapter/Callable.rakumod   Callable handler 适配器
    ├── Adapter/FireFly.rakumod    FireFly/Cro 适配器（按需 require）
    ├── Static.rakumod             开发静态文件服务 / wrap-static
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
- 静态文件当前面向开发文本资源（HTML/CSS/JS/JSON/SVG 等），未做生产缓存/ETag/压缩。
- FireFly 适配保留常规请求/响应、query/body/Set-Cookie；WebSocket/SSE/gRPC 等升级或流式长连接不在当前同步开发服务器范围内。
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
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/10-adapter.rakutest
C:/rakudo/bin/raku.exe -Ilib -I../Precache/lib t/11-firefly-e2e.rakutest
```
