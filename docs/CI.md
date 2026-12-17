# 持续集成（CI）

> 参考 Rakuish `docs/CI.md` 与 `.github/workflows/ci.yml` 的四条纪律：
> 入口只有一条 `bash tools/ci.sh`、云端不另写一套命令、依赖装不上就失败、
> 自建 runner 只跑仓库主分支代码。
>
> 远端：Gitee（`origin`）+ GitHub 镜像（`github`，https://github.com/zby83/Premon.git）。
> GitHub Actions 使用 **GitHub 托管 `ubuntu-latest`**，自行下载官方 Rakudo 预编译包
> 并安装依赖，不依赖自建 runner；Gitee Go 模板见 `.workflow/premon-ci.yml`，
> 首次启用需在仓库网页端开通流水线。

## 1. 门禁组成

唯一入口：`bash tools/ci.sh`（Linux / WSL / Windows Git Bash 通用）。

两层门禁，任一失败即 FAIL：

| 层 | 内容 | 判据 |
| :--- | :--- | :--- |
| 套件 | `t/01` ~ `t/12`，逐个 `raku -Ilib t/<name>.rakutest` | 退出码非 0、输出出现 `not ok` / `# Failed test` / `Result: FAIL`、`suites=0` 或 `assertions=0`（防空跑） |
| Reku 门禁 | `reku lint . --severity=error` + `reku fmt . --check` | 任一退出码非 0、`reku_files=0`（防空跑）、找不到 Reku |

另有前提检查：Rakudo 编译器版本必须 `>= 2025.12`（`raku_version_check_exit=0`）。

### 为什么不用单条 `reku check`

Reku 的 `check` 口径就是「lint 硬错误 + fmt --check」。但当前 Reku 1.5.2 / 1.5.4 的
`cmd-check` 把 `@changed = elems` 的计数绑定成数组做布尔判断（`!@changed` 恒假），
即使 `fmt=0 文件待格式化` 也会误报「不通过」并返回 1。因此本仓库 CI 把同一口径拆成
两条命令分别跑并分别检查退出码；Reku 修复后可切回 `reku check .`。

### Reku 配置（`.reku.json`）

```json
{
  "severity": "error",
  "fmt": { "indent": 4, "width": 80 }
}
```

- `severity: error`：`reku lint` 只报 error 级（`parse-error` / `E-*`）；`missing-type` /
  `prefer-bind` 等 warning/info 建议不阻断门禁。
- `fmt.indent/width`：与 Reku 默认值一致；`tools/ci.sh` 调用 `reku fmt --check` 时
  以实际文件为准。
- Reku 的 lint/fmt 子进程默认只带自身 `-I`，不自动包含项目 `lib`；`tools/ci.sh`
  会把 `$PWD/lib` 放到 `RAKULIB` 最前（逗号分隔），确保 `use Premon::*` 与
  Precache 依赖可解析。Precache 通过 zef 安装到默认 site 时无需额外配置。

## 2. 用法

```bash
# 依赖已装好时（Rakudo >= 2025.12 / Precache >= 0.8.0 / Reku / FireFly / JSON::Fast）
bash tools/ci.sh
```

可选环境变量：`RAKU=/path/to/raku`、`REKU=/path/to/reku`（或 `reku.raku` 脚本路径）、
`RAKULIB=...`（追加库路径，项目 `lib` 自动放最前）。

产物：

- `tmp/ci-report.txt`：`key=value` 机器可读报告
- `tmp/ci-runner.log`：套件原始输出；各套件另存 `tmp/suite-<name>.out`
- `tmp/reku-gate.log`：Reku lint/fmt 门禁输出

`tmp/` 已加入 `.gitignore`，不提交。

报告字段：

```text
ci_entry=tools/ci.sh
version=0.6.0
platform=linux
raku=Welcome to Rakudo™ v2026.11.
raku_version_check_exit=0
suites=12
assertions=...
not_ok=0
suite_failures=0
suite_exit=0
reku_version=reku 1.5.4
reku_files=...
reku_lint_exit=0
reku_fmt_exit=0
result=PASS
```

## 3. 前置与依赖

构建机需预装：

- Rakudo >= 2025.12（带 `raku` / `zef`）
- `JSON::Fast`
- `Precache:ver<0.8.0+>`（Premon 的核心底座依赖）
- `Reku`（门禁：lint / fmt）
- `FireFly:ver<1.17.1+>`（`t/10`、`t/11` 的适配/e2e 测试依赖）

依赖缺失时如实 FAIL，不用 `|| true` 兜底。`tools/ci.sh` 不负责安装 Rakudo。

## 4. 云端触发

### GitHub Actions（`.github/workflows/ci.yml`）

- 运行在 GitHub 托管 runner：`runs-on: ubuntu-latest`（不需要预注册自建 runner）。
- 触发：push 到 `master` / `main`、pull_request、workflow_dispatch；`permissions: contents: read`。
- 并发：`concurrency` 同 ref 自动取消旧 run。
- 步骤：
  1. 下载官方 Rakudo 2026.11 Linux 预编译包（`rakudo.org`），写入 `GITHUB_PATH`
  2. 校验 `raku >= 2025.12` 与 `zef`
  3. `zef install`：`JSON::Fast`、`Precache>=0.8.0`、`Reku`、`FireFly>=1.17.1`
     （`--force-test` 只跳过上游依赖自测；Premon 自己的套件照常跑）
  4. `bash tools/ci.sh`
  5. 上传 `tmp/ci-report.txt` / `tmp/ci-runner.log` / `tmp/reku-gate.log` / `tmp/suite-*.out`
- 首次在 GitHub 仓库 Settings → Actions 确认 Actions 已启用即可随 push 触发。

### Gitee Go（`.workflow/premon-ci.yml`）

- Gitee 仓库页面 → 流水线 / Gitee Go → 新建流水线 → 自定义/空白，粘贴或读取
  `.workflow/premon-ci.yml`。
- 使用 `build@gcc`（Ubuntu 20.04）构建机；脚本下载 Rakudo 2026.11 官方 Linux
  tarball 到 `/opt/rakudo`，`set-env.sh` 后 `zef install` 依赖，最后仍只跑
  `bash tools/ci.sh`。
- 首次需在网页端开通/确认构建机与触发分支；本地已验证的是 `tools/ci.sh` 本身，
  Gitee Go 托管侧是否能调度取决于仓库网页配置。

### 本地无 TTY / 容器依赖安装（参考 Rakuish §5.1）

```bash
zef install JSON::Fast
zef install --force-test 'Precache:ver<0.8.0+>'
zef install Reku
zef install --force-test 'FireFly:ver<1.17.1+>'
bash tools/ci.sh
```

`--force-test` 只跳过上游依赖自测（Precache 上游测试含本机耗时断言，CI 机不稳时
会偶发失败；FireFly 依赖树较重）；Premon 自己的套件照常全量运行。

## 5. 平台注意事项

- **Windows 本地**：可在 WSL 或 Git Bash 运行 `bash tools/ci.sh`；`RAKULIB` 中路径
  使用逗号分隔。Reku 子进程解析项目 `lib` 需要 `RAKULIB`，脚本已自动处理。
- **WSL / 容器僵尸进程**：`Premon::Instance::pid-alive` 在类 Unix 下会读取
  `/proc/<pid>/stat`，把 `Z`（zombie）视作已退出，避免容器 PID 1 不回收导致
  `worker self-exits` 误报。
- **worker 父进程看门狗**：`Premon::Worker` 接收 supervisor pid 并每 0.5s 检查；
  supervisor 消失后 worker 主动退出（Linux 上子进程可能继承兄弟 socket 句柄，
  仅靠连接 EOF 不够可靠）。
- **停止命令**：类 Unix 下 `terminate` 先发 SIGTERM，等待 2s 未退出兜底 SIGKILL；
  Windows 下 `taskkill /T /F`。`premon stop` 之后仍会清理残留 runtime/lock。

## 6. 当前状态 / 明确未验证

- 本地入口 `bash tools/ci.sh`：已在 WSL（Linux + Rakudo 2026.11 + Reku 1.5.4）实测
  通过，报告 `result=PASS`（套件 + Reku 门禁）。
- GitHub Actions：workflow 已改为 GitHub 托管 `ubuntu-latest` 并已推到
  `github` 远端（`zby83/Premon`）；首次绿跑以仓库 Actions 页面为准。
- Gitee Go：模板已入库；托管侧真实运行需仓库网页端开通并确认构建机，不在本地
  可验证范围内。
- Gitee 远端不会触发 GitHub Actions；GitHub 镜像需同步到同一提交后才会触发对应 run。
