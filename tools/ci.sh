#!/usr/bin/env bash
# tools/ci.sh —— Premon 本地 CI 入口（参考 Rakuish tools/ci.sh 口径）
#
# 目标：一条命令复核「套件 + Reku 门禁」，本地怎么跑、云端就怎么跑。
#   Linux / WSL : bash tools/ci.sh
#   Windows Git Bash : bash tools/ci.sh
# 产出：
#   tmp/ci-report.txt    key=value 机器可读报告
#   tmp/ci-runner.log    套件原始输出
#   tmp/reku-gate.log    Reku 门禁输出
#   tmp/suite-<name>.out 各套件原始输出
#
# 门禁组成（任一 FAIL 即 FAIL）：
#   ① Rakudo 版本 >= 2025.12
#   ② t/01 ~ t/11 全部套件：退出码 0、输出无 not ok / Failed test、
#      suites > 0 且 assertions > 0（防空跑）
#   ③ Reku 门禁：
#        reku lint . --severity=error    （lint 硬错误：parse-error / E-*）
#        reku fmt . --check              （格式检查，双刃：check 不改文件）
#      等价于 Reku `check` 的口径（lint 硬错误 + fmt），但拆成两条单独跑：
#      Reku 1.5.2/1.5.4 的 `cmd-check` 把 `@changed = elems` 计数当数组做布尔，
#      fmt 已格式化时也会误报「不通过」；拆开后退出码语义才可信。
#
# 纪律：
#   · 依赖装不上 / 找不到 reku / 找不到 raku → 如实 FAIL，绝不 `|| true` 跳过
#   · 门禁源码文件数 / 断言数为 0 → FAIL（防空跑）
#   · 本脚本不安装 Rakudo；构建机需预装 Rakudo ≥ 2025.12 与依赖
#     （JSON::Fast / Precache ≥ 0.8.0 / Reku / FireFly 测试依赖）。
#   · Reku 能力子进程默认只带 Reku 自身 -I；通过 RAKULIB 把项目 lib 放最前，
#     确保 `use Premon::*` 与 Precache 模块可解析（RAKULIB 逗号分隔）。
#
# 外部环境变量（可选）：
#   RAKU=/path/to/raku    指定 Rakudo
#   REKU=/path/to/reku    指定 Reku 命令或 reku.raku 脚本
#   RAKULIB=...           追加模块库；脚本会自动把项目 $PWD/lib 放最前

set -u
set -o pipefail

_here="$(cd "$(dirname "$0")" && pwd)"
cd "$_here/.." || exit 3

mkdir -p tmp
report=tmp/ci-report.txt
runner_log=tmp/ci-runner.log
reku_log=tmp/reku-gate.log
rm -f tmp/suite-*.out
: > "$report"
: > "$runner_log"
: > "$reku_log"

case "$(uname -s | tr '[:upper:]' '[:lower:]')" in
    mingw*|msys*|cygwin*) platform=windows ;;
    linux*)               platform=linux   ;;
    *)                    platform=other   ;;
esac

# ── 定位 Rakudo ───────────────────────────────────────────────────
RAKU_BIN=()
if [ -n "${RAKU:-}" ]; then
    RAKU_BIN=("$RAKU")
elif command -v raku >/dev/null 2>&1; then
    RAKU_BIN=(raku)
elif [ -x /c/rakudo/bin/raku.exe ]; then
    RAKU_BIN=(/c/rakudo/bin/raku.exe)
elif [ -x C:/rakudo/bin/raku.exe ]; then
    RAKU_BIN=(C:/rakudo/bin/raku.exe)
fi

version="$(grep -m1 '"version"' META6.json 2>/dev/null | sed 's/.*: *"\([0-9][^"]*\)".*/\1/')"
[ -n "$version" ] || version=unknown

raku_ver=unknown
raku_ok=127
if [ "${#RAKU_BIN[@]}" -gt 0 ]; then
    if command -v "${RAKU_BIN[0]}" >/dev/null 2>&1 ||
       [ -x "${RAKU_BIN[0]}" ]; then
        raku_ver="$("${RAKU_BIN[@]}" -v 2>&1 | head -1)"
        [ -n "$raku_ver" ] || raku_ver=unknown
        "${RAKU_BIN[@]}" -e 'exit 2 unless $*RAKU.compiler.version >= v2025.12' >/dev/null 2>&1
        raku_ok=$?
    fi
fi

# 项目 lib 放 RAKULIB 最前（Reku 子进程不带 -Ilib）；保留已配置的库（如 Precache）
if [ -n "${RAKULIB:-}" ]; then
    export RAKULIB="$PWD/lib,$RAKULIB"
else
    export RAKULIB="$PWD/lib"
fi

# ── ① 套件 ────────────────────────────────────────────────────────
suites=0
assertions=0
suite_failures=0
suite_exit=0
not_ok=0

if [ "${#RAKU_BIN[@]}" -gt 0 ]; then
    for f in t/*.rakutest; do
        [ -e "$f" ] || continue
        suites=$((suites + 1))
        name="$(basename "$f" .rakutest)"
        out="tmp/suite-$name.out"
        echo "=== $f ===" >> "$runner_log"
        "${RAKU_BIN[@]}" -Ilib "$f" > "$out" 2>&1
        rc=$?
        cat "$out" >> "$runner_log"
        if [ "$rc" -ne 0 ]; then
            suite_failures=$((suite_failures + 1))
            suite_exit=1
        fi
        n_ok="$(grep -cE '^ok ' "$out" 2>/dev/null || true)"
        [ -n "$n_ok" ] || n_ok=0
        assertions=$((assertions + n_ok))
    done
else
    echo "FAIL: 找不到 raku（可用 RAKU=/path/to/raku 指定）" >> "$runner_log"
    suite_exit=127
fi

not_ok="$(grep -cE '^not ok|^# Failed test|Result: FAIL' "$runner_log" 2>/dev/null || true)"
[ -n "$not_ok" ] || not_ok=0

# ── ② Reku 门禁 ───────────────────────────────────────────────────
REKU_CMD=()
resolve_reku() {
    if [ -n "${REKU:-}" ]; then
        if [ -f "$REKU" ] && [[ "$REKU" == *.raku ]]; then
            REKU_CMD=("${RAKU_BIN[@]}" "$REKU")
        else
            REKU_CMD=("$REKU")
        fi
        return 0
    fi
    local cmd
    cmd="$(command -v reku 2>/dev/null || true)"
    [ -n "$cmd" ] || return 1
    # raku-pm 的 bash 启动器会把 inst#<site> 前缀塞到 RAKULIB 最前，
    # 在本机实测会让项目 lib 被遮蔽；直接抽 SRC='.../reku.raku' 走 raku 执行。
    if [ -f "$cmd" ] && head -n 1 "$cmd" 2>/dev/null | grep -q 'bash'; then
        local src
        src="$(sed -n "s/^SRC='\([^']*\)'.*/\1/p" "$cmd" 2>/dev/null | head -n 1)"
        if [ -n "$src" ] && [ -f "$src" ]; then
            REKU_CMD=("${RAKU_BIN[@]}" "$src")
            return 0
        fi
    fi
    REKU_CMD=("$cmd")
    return 0
}

reku_files="$(find lib bin t examples -type f \
    \( -name '*.rakumod' -o -name '*.raku' -o -name '*.rakutest' \) \
    2>/dev/null | wc -l | tr -d ' ')"
[ -n "$reku_files" ] || reku_files=0

reku_lint_rc=127
reku_fmt_rc=127
reku_ver=unknown

if [ "${#RAKU_BIN[@]}" -gt 0 ] && resolve_reku; then
    reku_ver="$("${REKU_CMD[@]}" --version 2>/dev/null | head -1)"
    [ -n "$reku_ver" ] || reku_ver=unknown
    echo "=== reku lint . --severity=error ===" >> "$reku_log"
    "${REKU_CMD[@]}" lint . --severity=error >> "$reku_log" 2>&1
    reku_lint_rc=$?
    echo "=== reku fmt . --check ===" >> "$reku_log"
    "${REKU_CMD[@]}" fmt . --check >> "$reku_log" 2>&1
    reku_fmt_rc=$?
else
    echo "FAIL: 找不到 Reku（可用 REKU=/path/to/reku 指定）" >> "$reku_log"
fi

# ── ③ 判定 ────────────────────────────────────────────────────────
result=PASS
[ "$raku_ok" -ne 0 ]         && result=FAIL
[ "$suites" -eq 0 ]          && result=FAIL
[ "$assertions" -eq 0 ]      && result=FAIL
[ "$not_ok" -gt 0 ]          && result=FAIL
[ "$suite_failures" -gt 0 ]  && result=FAIL
[ "$suite_exit" -ne 0 ]      && result=FAIL
[ "$reku_files" -eq 0 ]      && result=FAIL
[ "$reku_lint_rc" -ne 0 ]    && result=FAIL
[ "$reku_fmt_rc" -ne 0 ]     && result=FAIL

{
    echo "ci_entry=tools/ci.sh"
    echo "version=$version"
    echo "platform=$platform"
    echo "raku=$raku_ver"
    echo "raku_version_check_exit=$raku_ok"
    echo "suites=$suites"
    echo "assertions=$assertions"
    echo "not_ok=$not_ok"
    echo "suite_failures=$suite_failures"
    echo "suite_exit=$suite_exit"
    echo "reku_version=$reku_ver"
    echo "reku_files=$reku_files"
    echo "reku_lint_exit=$reku_lint_rc"
    echo "reku_fmt_exit=$reku_fmt_rc"
    echo "result=$result"
} >> "$report"

cat "$report"
echo "-----------------------------------------"
if [ "$result" != PASS ]; then
    echo "CI FAIL：套件见 $runner_log，Reku 门禁见 $reku_log" >&2
    echo "--- reku-gate 末尾 ---" >&2
    tail -25 "$reku_log" >&2
    echo "--- runner 末尾 ---" >&2
    tail -25 "$runner_log" >&2
    exit 1
fi
echo "CI PASS：报告 $report / 套件 $runner_log / Reku $reku_log"
exit 0
