# Premon 设计文档

> 版本：0.6.0（2026-12-16）  
> 定位：Preload + Daemon 的 Raku 自启开发服务器，以 Precache 的预加载 / precomp 快照 / 帧协议为底座。

## 1. 目标

- 一条命令启动 Raku Web 应用开发服务器（类似 Flask 自带开发服务器）：`premon app.raku [options]`
- 复用 Precache 的固定成本摊销能力：模块预加载、precomp 快照、常驻进程帧协议
- 支持 `--reload` 热重载：预热 standby worker + 蓝绿切换，坏代码不打断旧服务
- 框架无关：`Premon::App` / Callable / FireFly（以及同风格 Cro 框架）自动适配
- 开发体验：静态文件服务、富错误页、日志/请求指标、诊断命令（status / stop / doctor）

## 2. 非目标

- 不是生产级 HTTP 服务器：单线程串行处理、`Connection: close`、无 TLS/限流/连接池
- 不处理 WebSocket / SSE / gRPC-Web 等升级或流式长连接（同步开发服务器范围外）
- 不替代 Precache daemon：Premon 有自己的项目级运行时目录与 supervisor

## 3. 总体架构

```text
                   ┌──────────────────────── 无 --reload ────────────────────────┐
premon app.raku ──▶│ 当前进程：claim 锁 → Warmup → EVALFILE app → Adapter → Server │
                   └──────────────────────────────────────────────────────────────┘

                   ┌──────────────────────── --reload ────────────────────────────┐
                   │ supervisor（持锁 / runtime / 文件监听 / 计时 / 指标）          │
                   │   ├─ current worker：preload → prepare-app → listen → serve  │
                   │   └─ standby worker：预热模块，等待下一次切换                  │
                   └──────────────────────────────────────────────────────────────┘
```

### 3.1 模块划分

| 模块 | 职责 |
| :--- | :--- |
| `Premon::CLI` | 参数解析；start / status / stop / doctor / snapshot 子命令；信号清理 |
| `Premon::HTTP` | 极简 HTTP 请求解析（含原始 target）与响应序列化（支持多值头） |
| `Premon::App` | 路由表、handler 分发、JSON/字符串/Response 转换、富错误页 |
| `Premon::Adapter` | Adapter 角色接口 + `auto-wrap` 自动识别应用返回对象 |
| `Premon::Adapter::Callable` | Callable handler 适配 |
| `Premon::Adapter::FireFly` | FireFly/Cro 适配（运行时 require，不硬依赖） |
| `Premon::Static` | 开发静态文件服务与 `wrap-static` |
| `Premon::Server` | 同步 HTTP 服务器：listen / accept / handle / close；log/request 回调 |
| `Premon::Warmup` | 包装 `Precache::Preload` + `Precache::Snapshot`；后台自动快照 |
| `Premon::Reloader` | 轮询源文件快照/差量/ignore |
| `Premon::Supervisor` | Step 2：预热 standby、蓝绿热切换、IPC、耗时、指标 |
| `Premon::Worker` | 常驻 worker 进程：Precache::Proto IPC + serve 线程 |
| `Premon::Instance` | 项目级单实例锁、pid 存活检测、残留清理、uptime |
| `Premon::Metrics` | 项目级 metrics.jsonl：start / reload / request / degrade |
| `Premon::Doctor` | check 盘点 / why 归因 |
| `Premon::Paths` | `~/.premon/projects/<key>/` 运行时布局 |

## 4. 运行时布局

```text
~/.premon/
└── projects/<project-key>/        key = 项目根绝对路径 sha1 前 12 位（Windows 小写归一）
    ├── runtime.json               pid / supervisor_pid / worker_pid / host / port / url / app
    │                              preload / preload_modules / preload_loaded / preload_failed
    │                              reloads / timings / premon_version / raku_version / started_at
    ├── server.lock                单实例锁（pid / root / started_at）
    ├── metrics.jsonl              项目级指标
    └── logs/                      预留
```

- `PREMON_HOME` 可覆盖 `~/.premon`（测试隔离）。
- precomp 快照存放在 `Precache::Paths::precache-root/snapshots`（受 `PRECACHE_HOME` 控制）。

## 5. 启动与热切换

### 5.1 直接模式

1. `ensure-dirs`；检查残留 runtime/lock（verbose 提示）
2. `claim` 单实例锁（`--force` 可终止旧实例）
3. 解析端口（数字 / `0` 随机 / `auto` 从 5000 递增）
4. `Warmup::warmup`：可选 restore precomp 快照；`Precache::Preload::resolve` 三源清单；注入 include 仓库并 `require` 模块
5. `EVALFILE app.raku` → `Premon::Adapter::auto-wrap` → 可选 `Static::wrap-static`
6. `Server.listen`；写 runtime；安装 SIGINT/SIGTERM 清理；启动 metrics/auto-snapshot；serve

### 5.2 `--reload` 蓝绿模式

supervisor 启动 IPC listener 后：

1. 同步启动 current worker：`hello → preload → prepare-app → listen → ready`
2. 写 runtime、打印启动耗时、记录 start 指标；可选后台自动快照
3. 后台启动 standby worker 并发送 `preload`（异步预热）
4. 主循环轮询 IPC 事件与文件快照；变更时：
   - 防抖 + 取稳定快照
   - standby `prepare-app`（旧服务继续运行）；失败 → 记 `prepare_failed`、丢弃 standby、旧服务不中断
   - 成功 → 停旧 worker 并等待进程真正退出释放端口 → standby `listen` 同端口
   - ready → 成为 current，记录 timings/reload 指标；spawn 新 standby
5. `listen` 失败时回退冷启 worker；当前 worker 异常退出时尝试自动重拉

### 5.3 双单向 IPC

窗口实测：Raku 同一 socket 在不同线程并发读写在 Windows 上会互锁，因此每个 worker 建立两条单向 loopback TCP 连接：

- **events（W→S）**：`hello` / `preloaded` / `prepared` / `ready` / `log` / `request` / `error` / `stopped` / `status`
- **commands（S→W）**：`preload` / `prepare-app` / `listen` / `stop` / `status` / `ping`

帧编解码复用 `Precache::Proto`（4 字节大端长度 + UTF-8 JSON）。supervisor 侧 accept 线程按 hello 的 role 分派：events 启动读帧线程，commands 只保存写句柄。

## 6. 适配层

- `Adapter` 角色定义请求映射、框架调用、响应映射、`adapt` 与 `on-load` / `on-stop` 生命周期钩子；默认 `adapt` 把框架应用包成 `Premon::App`（全部请求走 fallback）。
- `auto-wrap` 规则：`Premon::App` 原样；`Callable` → Callable 适配器；`FireFly::App::App` 或带 `handle`+`as-transform` → FireFly 适配器；未知对象 die。
- FireFly 适配：动态 `require Cro::HTTP::Request`；构造 Cro 请求并附 body `Buf`；`FireFly::App.handle` 返回 `Cro::HTTP::Response`，await body 后转 `Premon::HTTP::Response`；多值头（Set-Cookie）支持。

## 7. 指标与诊断

- metrics 行：`start` / `reload` / `request` / `degrade`，写失败静默吞掉。
- `doctor` 检查：home / project / 实例状态 / 端口监听 / worker 存活 / 版本漂移 / preload 计划与 fallback / snapshot 命中 / metrics 汇总。
- `doctor --why` 归因顺序：stale runtime → preload fallback → degrade 分组（附修复建议）→ 最近 start fallback → 5xx 请求；无证据明确说明。

## 8. 错误处理与降级原则

- 开发服务器必须能启动：预加载/snapshot/auto-snapshot 失败都降级，不阻断主流程。
- `--reload` 下新代码 prepare 失败保留旧服务（开发体验优先）。
- 单实例失败给出明确消息；失败路径清理 lock/runtime（LEAVE/显式清理）。
- 诊断结论必须基于证据（metrics/runtime/文件），不臆测。

## 9. 测试策略

12 套测试、302 条断言（CI 另加 Reku lint/fmt 门禁，见 `docs/CI.md`）：

- 单元：HTTP、App 路由/富错误页、Warmup（含 fake reku reach）、Reloader、Instance、Metrics/Doctor、Adapter/Static/FireFly 映射
- 端到端：CLI 生命周期/端口/单实例；reload 蓝绿（warm 切换、坏代码保留旧服务、worker 自清理）；ops（status/doctor/why/stop/snapshot-auto）；FireFly e2e（preload、static、debug、warm reload、stop）
