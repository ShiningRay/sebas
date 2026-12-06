# `.env` 环境变量来源：加载、覆盖层与热更新

> 状态：**accepted**（2026-12-06 定稿）；实现排期 M7 · v0.5.0。
> Tracking：[#223](https://github.com/ShiningRay/sebas/issues/223)；
> [裁决评论](https://github.com/ShiningRay/sebas/issues/223#issuecomment-7459676215)。
> 修订记录：2026-11-26 提案（Proposal issue #223）；2026-11-27 路径基准随 #274 改为
> `<home>/.env`；2026-12-06 Maintainer 裁决 accepted-design 并排期 M7，本文按已落地的实现
> （PR #575）回写。
> 本文职责：定义 `.env` 的查找位置、解析规则、优先级、覆盖层与热更新语义、未展开占位符的
> fail-closed 口径与 vault 边界；不写工作包拆分，不改变 #274 的路径契约。

## 1. 背景与问题

配置里的 `${VAR}` 只从**进程 ENV** 展开（`src/platform/config/loader.cr` 的
`expand_env_vars`）。sebas 从不读 `.env`：`.gitignore` 已忽略 `.env`、§11.4 写着
「dotenv 不新增依赖」，但实现并不存在——文档承诺了没有的能力。

实测后果（2026-12-06）：用户把 `LLM_API_KEY` 写进 `.env` 后直接启动，配置里留下字面量
`${LLM_API_KEY}`，被当作真密钥发给 provider（`provider HTTP 401`），并经 vault 迁移永久存成
密文。这不是「配置写错」的普通报错，而是**错误凭据被固化**，只能手工清理 vault。

## 2. 目标与非目标

**目标**

1. 启动时自动读取 `<home>/.env`；显式 `--env-file PATH` 覆盖位置，`--no-env-file` 关闭。
2. 优先级固定为**真实进程 ENV > `.env`**，与 12-factor / docker compose / direnv 惯例一致。
3. 解析规则可预测，坏行带行号拒启，值不进日志与报错。
4. `.env` 与 `config.yaml` 同管线热更新：先验后换，失败整体保旧。
5. 未展开的 `${VAR}` fail-closed 并点名变量，绝不把占位符当密钥发出或存入 vault。
6. 文档回写：§11.4、README、示例配置、CHANGELOG。

**非目标**

- 不引入 dotenv shard（解析器约 60 行，够用且可控）。
- 首版不支持 `.env` 内 `${VAR}` 嵌套展开、多行值、行内注释剥离。
- 不改 `home` / `data_dir` 基线：`SEBAS_HOME` 只从真实进程 ENV 读取，`.env` 不参与。
- 不改变 vault 的加密与 keyring 口径，只加占位符拒绝与历史清理。

## 3. 查找位置与优先级

| 顺序 | 来源 | 说明 |
|---|---|---|
| 1 | `--env-file PATH` | 显式路径，相对 CWD 绝对化；永不回退 |
| 2 | `SEBAS_ENV_FILE` | 同上；空串表示禁用（`--no-env-file` 等价） |
| 3 | `<home>/.env` | `home` 解析见 #274：非空 `SEBAS_HOME` > `~/.sebas` |
| 4 | 配置文件同目录 `.env` | 仅当 3 不存在且未显式指定；legacy 项目目录场景 |

第 4 条与 #274 §4 的配置回退同口径：项目根放 `config.yaml` 与 `.env`、直接
`sebas gateway` 启动时也能生效。显式路径与显式禁用**永不回退**（含空串，`paths.cr`
有回归锁定）。`.env` 不存在不是错误。

键级优先级：进程 ENV 已存在的键，`.env` 既不覆盖也不撤销；只有 `.env` 独有的键才注入。

## 4. 解析规则

`src/platform/config/env.cr` 的 `Env.parse`（纯函数）：

- `KEY=VALUE`，可选 `export ` 前缀；空行与 `#` 整行注释跳过。
- 单/双引号成对剥离；引号外的 `#` 是值的一部分（首版不做行内注释）。
- CRLF 与 UTF-8 BOM 容忍；重复键后者胜（shell `source` 语义）。
- 坏行记入 `problems` 并附行号，值不进 `problems`；调用方（启动与热更新）据此拒启。
- 键名 `[A-Za-z_][A-Za-z0-9_]*`，与展开正则的取值域一致。

POSIX 下权限宽于 `0600` 时 WARN（不阻断）；Windows 不做等价 ACL 校验。

## 5. 覆盖层（Overlay）

直接 `ENV[k] = v` 不可回滚：删键后旧值残留，会破坏热更新「整根替换、失败保旧」的语义。
`Env::Overlay` 是取值层，规则只有三条：

1. 首次装载记录真实 ENV 基线；shell 已有的键不注入、不覆盖、不删除。
2. 换层时，上一轮注入过、本轮消失且 shell 原本没有的键 → 删除。
3. 上一轮注入过、本轮存在的键 → 设为本轮值；shell 原本有的键 → 恢复 shell 值。

`lookup(entries)` 给校验期用：真实 ENV > 候选 `.env`，且**不提前改进程环境**——校验失败时
进程内连 ENV 都不该变动。

## 6. 启动与热更新

**启动顺序**：解析路径上下文（含 `home`）→ 读 `.env` 并注入 → 加载并校验 `config.yaml`。
坏 `.env` 拒启（`ConfigError`，带行号）；缺文件不报错。`gateway` / `tui` / `plugin` 三处
入口共用同一读取函数，避免「gateway 能起、tui 报 unresolved」的误判。

**热更新**：`ReloadManager` 的 watch 目标扩为 `{config.yaml, .env}`（同目录合并一次 watch，
不同目录各 watch 父目录）。重载顺序：

```text
解析候选 .env → 用候选层校验 config（不写 ENV）→ 全部通过
  → overlay.swap(候选) → CURRENT.set → on_apply
任一步失败 → 回滚 overlay 与 CURRENT，保留旧配置与旧 ENV
```

坏 `.env` 返回 `accepted=false` 的 `ReloadResult` 而非抛出（自动重载路径必须保旧不崩）。
组件装配失败时 ENV 层与配置引用一起回滚。

**生效边界（必须明示）**：启动期直读 ENV 的入口（`SEBAS_HTTP_TOKEN`、`LOG_LEVEL`）只在下次
进程启动时重读；热更新只覆盖 next-turn 读取的配置值。

## 7. 未展开占位符与 vault 边界

- **loader fail-closed**：配置里 `${VAR}` 查不到值时拒启，错误为
  `unresolved environment reference(s): <VAR>`，只点名变量、不回显值。
- **只查值不查注释**：守卫在 YAML AST 上遍历标量。注释不进 AST，`examples/config.example.yaml`
  注释里的 `${ENV}` 示例不误拦启动（真机踩到过）。`$VAR` 匹配带词边界，`$FOO` 不误命中
  `$FOOBAR`。
- **装配层兜底**：`GatewaySecrets` 拒绝把整串占位符（`${VAR}` / `$VAR`，含引号包裹）迁入
  vault，防绕过 loader 的调用方。
- **历史清理**：启动时扫描 `provider` / `agent` 两个命名空间的 vault 条目，删除占位符密文，
  只报键名不打印值。

## 8. 测试矩阵

| 面 | 覆盖 |
|---|---|
| 解析器 | 引号、`export`、注释、空值、CRLF/BOM、重复键、坏行行号、值不泄漏 |
| 优先级 | shell 键不被 `.env` 覆盖；`.env` 独有键注入 |
| 换层 | 删键、改值、新增键；shell 键恢复而非删除 |
| 定位 | 显式 > `SEBAS_ENV_FILE` > `<home>/.env` > 配置目录回退；显式与空串不回退 |
| 热更新 | 改 `.env` 触发一次 reload；坏 `.env` 保旧；候选层校验不动进程 ENV |
| 守卫 | 未解析占位符拒启并点名；注释不误拦；`$FOO`/`$FOOBAR` 边界 |
| vault | 占位符不迁移；历史占位符启动时清除 |

## 9. 已知限制

- 不支持 `.env` 内嵌套展开与多行值；需要时另开 Proposal。
- `.env` 只按文件内容读取，不跟随「符号链接指向仓库外」做硬拒（WARN 口径不覆盖此项）。
- 热更新不会重读 `SEBAS_HOME` / `data_dir` 基线，也不重读启动期直读 ENV 的入口。
