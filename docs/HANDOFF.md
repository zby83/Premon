# HANDOFF —— Premon 交接

**当前版本：0.6.0** · 2026-12-16

## 项目是什么

Premon = Preload + Daemon 的 Raku 自启开发服务器。以 Precache 的预加载（`Precache::Preload`）、precomp 快照（`Precache::Snapshot`）、帧协议（`Precache::Proto`）为底座；定位类似 Flask 自带开发服务器。

- 仓库：`C:\Users\Administrator\Premon`（Gitee：`https://gitee.com/skyter10086/premon.git`）
- 首个框架适配目标：`C:\Users\Administrator\fire-fly`（FireFly 1.17.1，Cro 风格）
- 相关底座：`C:\Users\Administrator\Precache`（v0.8.0）
- 命名来源：Preload + Daemon → Premon（zef 无重名；auth `zef:skyter10086`）

## 当前状态（v0.6.0）

| 里程碑 | 内容 | 状态 |
| :--- | :--- | :--- |
| 0.1.0 | 骨架：CLI / HTTP / App / Server / Warmup / Reloader / Supervisor / snapshot 子命令 | ✅ |
| 0.2.0 | Step 1 稳定化：项目级锁/runtime 隔离、残留清理、端口冲突/auto、优雅清理、reload 防抖/ignore | ✅ |
| 0.3.0 | Step 2：预热 standby worker + Precache::Proto 蓝绿热切换 + 耗时记录 | ✅ |
| 0.4.0 | Step 3：status/stop/doctor/why/gc、Premon::Metrics、--snapshot-auto、Reku reach 验证 | ✅ |
| 0.5.0 | Step 4：Premon::Adapter + Callable/FireFly 适配、--static、--debug、富错误页、FireFly 示例 | ✅ |
| 0.6.0 | Step 5：文档（DESIGN/HANDOFF/Changes）、META6 约束、raku-pm check、发布准备 | ✅ |
| CI | `tools/ci.sh` 门禁（套件 + Reku lint/fmt）、`.github/workflows/ci.yml`、`.workflow/premon-ci.yml`、`docs/CI.md` | ✅ 本地 WSL 实测通过；云端待首次跑 |

测试：12 套测试、**302 条断言**（`t/01` ~ `t/12`），CI 门禁同时跑 Reku `lint --severity=error` + `fmt --check`。

## 运行入口速查

```powershell
cd C:\Users\Administrator\Premon
C:/rakudo/bin/raku.exe bin/premon examples/app.raku --port=5000 --debug
C:/rakudo/bin/raku.exe bin/premon examples/app.raku --port=5000 --reload
C:/rakudo/bin/raku.exe bin/premon status
C:/rakudo/bin/raku.exe bin/premon doctor
C:/rakudo/bin/raku.exe bin/premon doctor --why
C:/rakudo/bin/raku.exe bin/premon stop
C:/rakudo/bin/raku.exe bin/premon snapshot create|restore|list|gc .
```

FireFly 示例：

```powershell
cd C:\Users\Administrator\Premon\examples\firefly
C:/rakudo/bin/raku.exe ..\..\bin\premon app.raku --port=5000 --static=public --debug
```

## 关键实现决定与踩坑

1. **Windows 无 fork**：`--reload` 使用独立 `raku` worker 进程 + Precache::Preload 预热模块；standby worker 提前就绪，切换时先停旧 worker 等进程真正退出释放端口，再让 standby 绑定同端口。
2. **Raku 同一 socket 跨线程并发读写会互锁**（Windows 实测）：worker IPC 拆成 events / commands 两条单向 loopback TCP 连接；supervisor 侧 accept 线程读 hello + events 读帧线程，主线程只写 commands。
3. **`require` 作用域坑**：在 `try { require Foo; }` 内加载的模块符号不是全局可见；需要动态调用时在顶层 `require` 后使用 `::('&Pkg::symbol')`（导出 `sub` 的符号槽必须带 `&`）。
4. **stderr 缓冲**：supervisor 的 `note` 在重定向/管道下可能缓冲；关键错误统一走 `err-note`（`note` + `$*ERR.flush`）。
5. **`Proc::Async` 的 cwd 本版 Rakudo 不生效**：worker 继承 supervisor 的 cwd（项目根），include 路径通过 Precache::Preload 的 include 注入。
6. **Heredoc/字符串模板**：`dev-error-page` 内 CSS 花括号需转义 `\{`；Rich error page 在 App 层生成，`on-error` 自定义优先。
7. **静态文件**：`Premon::Static` 走 `App.fallback` 包装；`return` 在 fallback 闭包里会报 “outside of any Routine”，改用三元表达式。
8. **FireFly 适配**：`FireFly::App.handle` 需要 `Cro::HTTP::Request` + body `Buf`；响应 body 是 Promise，需 `await`，JSON 响应可能已是 Hash/Array 需重新 `to-json`；不硬依赖 FireFly（动态 require）。
9. **测试隔离**：`PREMON_HOME` / `PRECACHE_HOME` 指向临时目录；Windows 上 `pid-alive` 用 tasklist 解析；测试清理递归删临时目录，避免 `.premon-test-*` 残留。
10. **版本断言**：`t/09` 动态读 `$Premon::VERSION`，避免 bump 版本时改测试。

## 未决 / 后续候选

- 蓝绿切换仍有“停旧→绑新”的短暂窗口；后续可探索端口复用或平滑 drain。
- WebSocket / SSE / gRPC-Web / 流式响应尚未支持（`Premon::Server` 为同步单请求模型）。
- 静态文件仅文本资源（无 ETag/缓存/压缩/大文件流式）。
- 可进一步把 `Premon::Adapter` 生命周期钩子接入 worker `on-stop` / reload 替换流程。
- `premon stop` 在 Windows 下是任务树终止（taskkill /T /F）；worker 依赖 IPC 断开自清理；Unix 走 SIGTERM supervisor 清理路径。
- M6 外部项：FireFly 源码 Tier 1 减重仍属外部项目，不影响 Premon 自身。

## 发布记录

- 2026-12-16：v0.6.0 收尾完成（文档 / META6 约束 / `raku-pm check . --remote` 通过 / 发布前 dry-run 通过）。
- 2026-12-16：**已发 zef**：`raku-pm publish . --remote` 成功（服务端响应 `{"success": true}`），上传到 `42.zef.pm`；索引为 `Premon:ver<0.6.0>:auth<zef:skyter10086>`。
