# development-plan M13 · 主程序自动更新与受控重启（16–27 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [应用根目录契约](../../proposals/sebas-home.md) ｜ [插件先验后换先例](../../spec/12-plugin-layer.md)
> 契约：[self-update.md](../../proposals/self-update.md)；
> Proposal [#1112](https://github.com/ShiningRay/sebas/issues/1112) 已 accepted-design 并排入 M13。
> 期子卡：[#1140](https://github.com/ShiningRay/sebas/issues/1140)；工作包 #1141–#1145。

## 1. 范围与裁决

M13 新建为 `M13 · v0.11.0 主程序自动更新与受控重启`，`order: 13`、`track: main`，排在 M12
之后，不改变当前 active 主线，不压缩既有范围。五个实现包串行，合计 16–27 pd；期子卡不计实现包数
或 pd。

- Q1=A：常驻 `sebas supervisor` + OS 服务管理器统一承载 pending/current、退出码 75 与 ready。
- Q2=A：Release 发布签名更新清单，客户端内嵌信任公钥环；WP1 先做 Crystal + OpenSSL 可行性验证。
- Q3=A：仅支持显式登记的用户级受管安装；系统级目录、提权安装与服务注册不做。
- Q4=A：自动检查默认开、自动应用默认关；opt-in 后仅 stable、空闲与维护窗口执行；major/prerelease
  需另行确认。
- Q5=A：清单携带 `db.target_schema` 与 `db.rollback_ok_to`；仅明确兼容才自动回退，否则停下告警。
- Q6=B：固定监督器协议，首期只自动更新 gateway 版本目录；监督器自更新作为后续提案。

必要落实点写入契约而非留作隐含假设：受管资格逐条拒绝码、清单验签先于解析、六类崩溃注入点、
ready 前不接收入站、Windows 整包（EXE + `sqlite3.dll`）切换与 macOS 明确 unsupported。

非目标：安装器与系统服务注册、系统级安装与提权、自动恢复 SQLite 备份、监督器自更新、外部 apply
helper、把更新能力注册为 Agent 工具或聊天斜杠命令、Web 写侧、恢复 macOS 发布腿。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| 应用根契约（M5.0-WP3） | 已交付 | `HomeResolver` / `PathContext` 解析 `~/.sebas` / `SEBAS_HOME`；复用基座，不建边 |
| 插件先验后换与迁移边界（§12.5/§12.8） | 已交付 | staged/activate 语义与「禁止代码回滚而数据留在不兼容新 schema」口径；不建边 |
| `SchemaMigrator` 与 `PRAGMA user_version` | 已交付 | `db.target_schema` 的单一事实源；不建边 |
| admin IPC hello token 认证 | 已交付 | 排空控制命令与 `update.status` 复用认证闸；不建边 |
| 签名算法可行性 | WP1 内 | Ed25519 不可行时按契约 §5.4 回落 ECDSA P-256，不得取消验签 |
| 真实 GitHub Release 发布源 | WP5 验收前 | 需真实 Release 资产与签名清单；WP2 可用注入 URL 与夹具开发 |
| Windows 实机文件锁/进程回收 | WP3 / WP5 | EXE 与 DLL 整包切换须实机留证；不要求额外服务管理器接入 |

M13 成为 active 主线的前置是 M12 清零；这只是排期顺序，不为 M13-WP1 新增跨期代码依赖边。

## 3. 工作包

### M13-WP1 受管安装与更新协议模型：布局、current/pending 状态与清单验签（3–5 pd，#1141）

- 目标：可判定「受管安装」并把 current/pending/launch 状态与清单验签收敛为唯一原语，后续包只消费
  不另写文件。
- 范围：`SEBAS_MANAGED_ROOT` / `<home>/managed` 解析与 `install.json` 用户级标记；资格检查与
  拒绝码；`updates/` 布局、原子写、`updates/lock`、损坏 fail-closed；平台矩阵；清单字段闭集与
  SemVer/渠道/降级规则；内嵌信任公钥环与验签（先做 Crystal + OpenSSL 可行性验证）；`update` 配置
  块 schema/Loader 校验；不实现下载、解包、监督器与 CLI。
- 交付物：`src/platform/update/` 状态与清单模型、`update` 配置 schema/loader、正负样例与失败原子性
  spec、配置文档样例与回写。
- 依赖：无本期前置。
- 验收：契约 §12 的 E1、E2（消费侧）、E3、E6 静态/单测部分；未写 `update` 块的旧配置对照组不回归。
- Automation scope：`src/platform/update/`、`src/platform/config/`、`spec/platform/`、`docs/`。

### M13-WP2 更新获取与暂存：验签下载、安全解包、version 冒烟与 staging（3–5 pd，#1142）

- 目标：从发布源取得签名清单并校验，下载/校验/解包到 staging，冒烟通过后落 `versions/<semver>`
  并写 `pending.json`（`phase=staged`）；失败不触碰 `current.json` 且无可用半成品。
- 范围：发布源读取（默认 GitHub Release 最新非 prerelease，URL 可注入）；HTTPS/重定向/大小/超时
  限额；先验签后解析，再核 size/sha256；流式安全解包（路径穿越、链接逃逸、大小写重名、压缩炸弹）；
  Windows 整包保留 EXE + `sqlite3.dll`；`version` 冒烟；幂等落盘与冲突拒绝；staging 清理；原子写
  `pending.json`（`phase=staged`）。
- 交付物：获取/校验/解包/冒烟/暂存编排、夹具归档与负例、失败注入 spec、文档回写。
- 依赖：M13-WP1（#1141）。
- 验收：契约 §12 的 E2 全链、E4、E5；各负例拒绝且不写 pending；旧 current 不变。
- Automation scope：`src/platform/update/`、`spec/platform/`、`docs/`。

### M13-WP3 监督器与受控重启：退出码 75、排空、ready 提交与有界回滚（5–8 pd，#1143）

- 目标：落地常驻监督器与受控重启协议：固定入口启动版本目录 gateway 并保留参数；仅退出码 75 触发
  切版本；新版 ready 后才提交 current；失败按是否触碰数据与 schema 兼容边界有界回滚或停下告警。
- 范围：`sebas supervisor` 参数白名单与 `launch.json` 受控元数据；启动 `versions/<version>/`
  gateway、退出码分类与信号转发；认证 IPC 排空命令与退出码 75；停止新入站/触发与有界等待；pending
  阶段推进、尝试上限、重启/崩溃恢复；ready 判定（DB 打开+迁移成功、IPC 响应且版本一致、HTTP 监听
  就绪）与 current 提交；ready 前不接收入站；verifying 前后失败分类、`rollback_ok_to` 自动回滚与
  `blocked_schema_incompatible` 停告警；版本目录留存/清理。
- 交付物：supervisor 与恢复状态机、IPC 排空控制命令、gateway ready 闸、退出码 75 接线、故障注入
  spec 与文档回写。
- 依赖：M13-WP2（#1142）。
- 验收：契约 §12 的 E6 跨进程、E7–E14；原参数与 cwd 保留、普通终止仍 0、非 75 不切版本、ready 前
  不接收入站、schema 兼容才回滚、不兼容停下告警、六类崩溃注入点均有界。
- Automation scope：`src/platform/update/`、`src/platform/cli/`、`src/admin/ipc/`、`spec/platform/`、
  `spec/admin/`、`docs/`。

### M13-WP4 管理入口与自动更新策略：update 命令、只读投影与空闲/窗口闸（3–5 pd，#1144）

- 目标：提供 `sebas update status/check/apply` 与自动更新策略；自动应用默认关，opt-in 后受
  stable、空闲与维护窗口约束；更新能力不暴露给外部文本入口。
- 范围：CLI 三命令与输出/退出码（status 本地投影、check 不落盘、apply 复用 WP2 暂存并在受监督
  gateway 可及时请求排空）；gateway 自动检查 fiber 与自动应用策略（major/prerelease 显式开关）；
  `update.status` 只读共享服务与 IPC/HTTP 适配；排空控制仅认证 IPC；不注册 Agent 工具或斜杠命令；
  日志/状态脱敏。
- 交付物：CLI 子命令、策略评估、只读投影与适配、策略矩阵 spec、文档与 CHANGELOG。
- 依赖：M13-WP3（#1143）。
- 验收：契约 §12 的 E15，并复核 E9 触发端；各闸正反例齐全、未认证拒绝、不泄露凭据。
- Automation scope：`src/platform/update/`、`src/platform/cli/`、`src/admin/`、`spec/platform/`、
  `spec/admin/`、`docs/`。

### M13-WP5 Release 签名清单、跨平台全链验收与 m13-gate（2–4 pd，#1145）

- 目标：Release 产出可验证的签名清单，并在两平台真实 Release 包上完成全链验收与故障注入留证，
  证据归 `docs/design/review/m13-gate.md`。
- 范围：`.github/workflows/release.yml` 生成并签名清单（版本交叉核对、stable 渠道、资产
  URL/size/sha256、`db.target_schema` 读构建产物、`rollback_ok_to` 默认空）；私钥仅 CI secret，
  公钥轮换文档；夹具密钥验签回归；Linux 真实 Release 包全链；Windows EXE + `sqlite3.dll` 整包
  切换与文件锁验证；六类崩溃注入矩阵；schema 兼容回退与不兼容停告警；E1–E16 证据与未实测清单。
- 交付物：Release 清单/签名流水线、签名与轮换文档、两平台真实包验收记录、故障注入证据、
  `m13-gate.md` 与文档回写。
- 依赖：M13-WP4（#1144）。
- 验收：契约 §12 的 E16 并复核 E1–E15；WP5 未过不得打 v0.11.0 tag。
- Automation scope：`.github/workflows/`、`src/platform/update/`、`spec/platform/`、`docs/`、
  `scripts/`。

## 4. DAG 与开工三闸

```text
#1141（WP1）→ #1142（WP2）→ #1143（WP3）→ #1144（WP4）→ #1145（WP5，M13 收口）
```

- 四条边均使用 GitHub 原生 `blocked_by`；正文「依赖」只供人读核对，Automation 不写
  depends_on/kind。
- 六卡挂同一 M13 期子卡 #1140，期子卡挂 Proposal #1112；父卡只聚合，不能替代依赖边。
- WP1 与 WP2 同改 `src/platform/update/`，WP2 与 WP3 同改该目录与 gateway，WP3 与 WP4 同改
  `src/platform/cli/` / `src/admin/`，按链串行；在途 scope 重叠只作额外并行限制，不改边绕过。
- 只有 active milestone、WP 前置完成证据、外部依赖三项均满足时才可认领；本文件不指令 Implementer 开工。

## 5. 期级门禁与发版

- 标准四条：`make format-check` + `make spec` + `make lint` + `make release`；另跑
  `ruby tools/check_docs.rb` FAIL=0、verify docs 与 anchors；两平台 CI 全过。
- WP5 把 E1–E16 逐项映射到证据并进入 `docs/design/review/m13-gate.md`；允许明确「未实测」，
  不许编证据；WP5 未过不得打 v0.11.0 tag。
- 任一「schema 不兼容仍自动回退」「验签失败仍落 pending」「ready 前接收入站」「六类崩溃注入任一
  无限重启」「日志/状态泄露 env 值或凭据」复现即 No-Go。
- v0.11.0 使用 manual minor；M13 五包全部清零、m13-gate 通过后发布，并完成两平台资产、sha256 与
  裸 ubuntu:24.04 容器冒烟；未实测项进入发版说明。

## 6. 风险

- **算法可行性**：Crystal + OpenSSL 的 Ed25519 支持未实测；WP1 先验证并按契约 §5.4 决定算法，不得
  取消验签。
- **发布源与真实包**：GitHub Release API/重定向/限流与真实包全链未实测；WP5 以真实 Release 验证，
  夹具不冒充真实兼容性。
- **Windows 文件锁与进程语义**：运行中 EXE/DLL 锁、信号与子进程回收需实机留证；POSIX 信号口径不能
  直接外推。
- **schema 回退边界**：`rollback_ok_to` 误报会让旧代码读新 schema；默认空数组 + 发布评审兜底，逐版本
  核对真实迁移组合。
- **崩溃与断电**：六类进程级注入覆盖；真实掉电与磁盘写缓存语义未实测，依赖原子 rename 与 fsync 契约。
- **空闲/窗口判定**：真实负载下的误触发/漏触发未实测，由 WP5 记录未验证项。
