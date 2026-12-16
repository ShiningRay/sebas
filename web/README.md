# Sebas Web Console (`web/`)

Frontend subproject for the Sebas web admin console — see
[web-agent-console.md](../docs/design/proposals/web-agent-console.md) (proposal #650).

Stack: React 19 + Vite 8 + TypeScript 7 + Tailwind CSS 4, package manager pnpm.

## Commands

```sh
pnpm install
pnpm dev      # dev server at http://localhost:5173
pnpm build    # type-check (tsc -b) + production build to dist/
pnpm lint     # oxlint
```

## Run locally (dev)

React 版目前只能以 Vite dev 方式运行（dist 嵌入 `src/admin/web/` 的接线是后续工作）。

```sh
# 1) 编译并启动网关（任意有效配置；token 必须经环境变量，缺省 fail-closed）
crystal build -o bin/sebas src/main.cr
SEBAS_HTTP_TOKEN=<token> ./bin/sebas gateway --config config.yaml   # 默认 http 127.0.0.1:18790

# 2) 启动 React 控制台（/api 代理到网关；网关端口非 18790 时用 env 覆盖）
SEBAS_GATEWAY_TARGET=http://127.0.0.1:18890 pnpm -C web dev

# 3) 浏览器打开 http://localhost:5173/ ，在「设置」页录入同一个 token
```

网关自带的零构建面板（M9.1 编译期嵌入）无需 Node：gateway 起来后直接开
`http://127.0.0.1:18790/`。原型在 `prototypes/web-console/`，静态服务或双击
`index.html` 即可。

中文要点：token 只存页面内存（刷新重填）；`SEBAS_HTTP_TOKEN` 是网关侧唯一
token 来源；`SEBAS_GATEWAY_TARGET` 只影响 dev 代理，生产同源无 CORS。

## Notes

- Build output (`dist/`) is planned to feed the compile-time embedded static assets
  served by `src/admin/http/static_routes.cr` (same-origin, Bearer token, SSE).
- 中文要点：本目录是 Sebas Web 管理台前端子项目；构建产物后续接入 Crystal 侧编译期嵌入，
  权威状态走持久快照，SSE 仅作低延迟提示。
