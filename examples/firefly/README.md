# Premon + FireFly 示例

```powershell
cd C:\Users\Administrator\Premon\examples\firefly
C:/rakudo/bin/raku.exe ../../bin/premon app.raku --port=5000 --static=public --debug
```

- `app.raku` 直接返回 `FireFly::App` 实例，Premon 通过 `Premon::Adapter::FireFly` 自动适配，无需手写 `Premon::App` 路由
- `precache.json` 让 worker 启动时预加载 `FireFly::App`（`--reload` 的 standby worker 会复用）
- `public/style.css` 由 `--static=public` 提供；`/`、`/api/hello/:name`、`/echo` 等路由交给 FireFly 处理
- `--debug` 等价于 `--reload --verbose`
