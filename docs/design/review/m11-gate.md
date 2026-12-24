# M11 门禁记录（external-conversation-session-model.md §6；design.md §14 M11）

> 期：M11 · v0.9.0（milestone order 11 / track main）。本文件由 M11-WP7（#933）按卡面交付物起草，
> 承载 M11 主线七包（#927–#933）证据勾稽与 §6 E1–E17 对照。**执行与验收分离**：本记录是自动化
> 证据汇编草稿，不是独立验收结论；终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。
> 行版口径：写于 2026-12-24，`feat/933` 分支（base 7b165af）。
> 范围：M11 主线七包段（#927–#933）与 M11.2 段（#936–#941）；M11.3–M11.8 仍在进行，其验收段完成后并入
> 本文件，本文件不宣称这些未并入子期或 v0.9.0 已通过。

## 门禁执行记录（2026-12-24，本机 Windows lane）

| 门禁 | 结果 |
|---|---|
| M11 标签 spec（`crystal spec -e "M11"`，`SEBAS_FIXTURE_HITS=advisory`） | 33 examples, 0 failures, 0 errors, 0 pending |
| 全量 spec（`crystal spec`，lane v） | 2988 examples, 1 failures, 2 errors, 11 pending；3 项均为 `spec/plugins/` 既有本机 Windows 环境失败（`runner_wp5_spec.cr:37`、`plugin_lifecycle_spec.cr:216/360`）；CI ubuntu/windows 全绿 |
| `crystal tool format --check` | exit 0 |
| ameba（`./bin/ameba.exe`） | 833 inspected, 0 failures |
| release build（`crystal build --release -o bin/sebas.exe src/main.cr`） | exit 0，158.3s，产物 10,644,480 字节；`bin/sebas.exe version` → `sebas 0.8.0 (7b165af73d76)` |
| `ruby tools/check_docs.rb` | FAIL 0，WARN 63（既有存档/体量告警） |
| Web 探针 | group 27/27；group DOM 7/7；write 19/19；layout exit 0；acceptance 4/4；submission exit 0；reconnect exit 0 |
| main CI（base 7b165af） | CI run 51449288578 全绿：spec ubuntu/windows、ameba、verify、docs、e2e static、changes；Verify PR 的 verifier/final-verdict 绿；release build 在 PR/main CI skipped（既有口径，本卡 local release 另行验证） |

## 包一览（M11 主线七包）

| 工作包 | issue | PR | squash |
|---|---|---|---|
| WP1 统一 ConversationTarget 与全渠道入站规范化 | #927 | #1173 | 3d82882 |
| WP2 群绑定独占与出站回复原群 | #928 | #1174 | 0b0af16 |
| WP3 管理面来源投影 | #929 | #1176 | a143414 |
| WP4 账号 display_name / 平台名称查询 / memo 缓存 | #930 | #1177 | 8745e99 |
| WP5 面板分组视图 / 来源只读提示 / 群聊发送者前缀 | #931 | #1178 | dc8b363 |
| WP6 契约与文档回写 | #932 | #1179 | 7b165af |
| WP7 独立验收证据汇编 / m11-gate | #933 | 本 PR | 本 PR squash |

## §6 E1–E17 验收口径对照

| 条目 | 证据（用例 / 命令 / 探针） | 状态 |
|---|---|---|
| E1 全部 IM Channel 输出统一 `ConversationTarget`，不支持线程时 `thread_id: null` | `spec/platform/conversation_target_spec.cr`（classify / normalize / from_message / to_inbound / JSON 往返）；渠道入站：`spec/channels/lark_spec.cr:87`、`lark_ws_spec.cr:179`、`wecom_aibot_spec.cr:155-166`、`wecom_spec.cr:105`、`telegram_store_spec.cr:68`、`slack_socket_mode_spec.cr:199`、`email_spec.cr:143`、`weixin_runtime_spec.cr`、`qqbot_gateway_spec.cr:103`、`dingtalk_stream_spec.cr:32`、`spec/platform/cli/tui_channel_spec.cr`；全量 spec 除 3 项既有插件失败外绿 | 实测通过（自动化）；真机未验 |
| E2 同一发送者进两个 Lark 群 → 两个 Session（`oc_A` / `oc_B`） | `spec/platform/cli/conversation_session_e2e_spec.cr:70`（E2/E3）；`lark_ws_spec.cr:179`；全量 spec | 实测通过 |
| E3 同一 Lark 群内两个发送者共用一个 Session，转录行带各自 `sender_id` | `conversation_session_e2e_spec.cr:70`（E2/E3）；`lark_spec.cr:87`；全量 spec | 实测通过 |
| E4 同一 Telegram chat 多发送者共用一个 Session；不同 chat 隔离 | `telegram_store_spec.cr:68`（private→p2p / supergroup→group、恢复保真）；`conversation_target_spec.cr`；会话键由 `ConversationTarget.conversation_id`（chat.id）推导 | 实测通过（字段与键推导；未单独多发送者 e2e） |
| E5 同一 Slack channel 多发送者共用一个 Session；`thread_ts` 携带且不进键 | `slack_socket_mode_spec.cr:199`（D→p2p、C/G→group）；`conversation_target_spec.cr`；`thread_id` 只入来源元数据 | 实测通过（字段与键推导；未单独多发送者 e2e） |
| E6 WeCom AIBot 群聊按 `chatid` 共用、私聊按用户隔离；App 无会话标识 → `unknown` | `wecom_aibot_spec.cr:155-166`（chatid→group / 无 chatid→p2p，sender userid）；`wecom_spec.cr:105`（无会话标识 `conversation_type: unknown`） | 实测通过（App 群消息形态未实测） |
| E7 同一 `conversation_id` 在两个账号下仍是两个 Session | `conversation_session_e2e_spec.cr:93`（E7/E9）；`binding_spec.cr:21`（同 peer 跨账号隔离） | 实测通过 |
| E8 Lark 群聊回复发回原群（`receive_id_type=chat_id`、`receive_id=oc_…`），不投发送者私聊 | `lark_ws_spec.cr:270`（`ou_`→open_id、`oc_`→chat_id）；`lark_spec.cr:87`（群聊目的地取 chat_id）；`conversation_session_e2e_spec.cr:121`（回调入站群聊目的地）；全量 spec | 实测通过（自动化）；真机往返未验 |
| E9 存量 Lark 私聊 / Telegram / Slack / WeCom AIBot 键不变，升级前后私聊同键 | `conversation_session_e2e_spec.cr:93`（E7/E9 私聊仍 `ou_` 键）；全量 spec | 实测通过 |
| E10 通配 Binding 不匹配 `group`；同一 Agent 混绑群与私聊装载失败；写命令/热更新同拒 | `spec/routing/binding_spec.cr:66-85`；`spec/platform/config/loader_spec.cr:935-968`；`reload_spec.cr:103`；`spec/admin/bindings_writer_spec.cr:112`；`conversation_session_e2e_spec.cr:147`（无群显式绑定 fail-closed） | 实测通过 |
| E11 `sessions.list.entries[].source` IPC 与 HTTP 同形；非外部会话 `source: null` | `spec/admin/sessions_source_projection_spec.cr:27`（E11）；`spec/admin/service_spec.cr:39`（E11/E12 IPC+HTTP 一致） | 实测通过 |
| E12 群聊转录可显示发送者：`sessions.read` 行带 `sender`，显示名缺失回退 ID | `sessions_source_projection_spec.cr:164`（E12）；`service_spec.cr:39`；`name_lookup_spec.cr:184`；`web_console_group_probe.mjs` 27/27；`web_console_group_dom_probe.mjs` 7/7 | 实测通过（自动化；真机平台名称未验） |
| E13 名称缓存：命中给名称；未命中/过期回退 ID；查询失败不阻塞；凭据不进缓存与回执 | `spec/channels/name_lookup_spec.cr:30-227`（TTL 24h、异步刷新、同键合并、10 分钟退避、异常不泄露凭据文本、E13 接入）；全量 spec | 实测通过（注入 fetcher/clock；真实平台接口未真机联调） |
| E14 Web 查看外部渠道会话保持只读：composer 禁用，对话提交面不扩大 | `tools/web_console_group_probe.mjs` 27/27；`tools/web_console_group_dom_probe.mjs` 7/7（点击外部会话 composer disabled、零 POST、tui 提交面不回归）；`acceptance_probe.mjs` 4/4；`layout_probe` exit 0；`submission_probe` exit 0；`write_probe` 19/19；`reconnect_probe` exit 0 | 实测通过（自动化） |
| E15 历史会话：升级前 Lark 群消息留原会话、投影 `unknown`、无自动合并 | `sessions_source_projection_spec.cr:74`（E15）；`spec/platform/store/session_conversation_type_migration_spec.cr`（v22 列迁移，存量 unknown，不推断不回填）；全量 spec | 实测通过（迁移/投影自动化） |
| E16 不新增 SubChannel 配置项或适配器注册维度 | `docs/design/spec/05-multi-account.md` §5.11 E16 配置树对照；`git grep -n SubChannel -- src/platform/config src/channels` 0 命中；`src/platform/config/schema.cr` 未新增字段；全量 spec | 实测通过（文档与配置树对照） |
| E17 接入检查表五项落 `spec/05`，现有渠道逐项对照有结论 | `docs/design/spec/05-multi-account.md` §5.11：五项检查表 + 10 渠道规范化/逐项结论表；`verify docs` 通过 | 实测通过（文档对照） |

## No-Go 红线复核

| 红线 | 证据 | 结论 |
|---|---|---|
| 同群多发送者拆成多个 Session | `conversation_session_e2e_spec.cr:70`（E2/E3）；`lark_spec.cr:87`；全量 spec | 自动化未复现 |
| 群回复投到发送者私聊 | `lark_ws_spec.cr:270`（`receive_id_type=chat_id` / `ou_`→open_id）；`lark_spec.cr:87`；`conversation_session_e2e_spec.cr:121` | 自动化未复现；真机往返未验 |
| 同一 Agent 同时服务群与私聊 | `loader_spec.cr:935-968`；`reload_spec.cr:103`；`bindings_writer_spec.cr:112`；`binding_spec.cr:66` | 自动化未复现（装载/热更新/写命令均 fail-loud） |
| Web 代发外部渠道消息 | `web_console_group_dom_probe.mjs` 7/7（外部会话点击期间 `state.writes.length === 0`、composer disabled）；`acceptance_probe.mjs` 4/4 | 自动化未复现 |

## 对照组回归

- 私聊路由与会话键：`conversation_session_e2e_spec.cr:93`（E7/E9）；`binding_spec.cr`；全量 spec。
- email / TUI：`spec/channels/email_spec.cr`、`spec/platform/cli/tui_channel_spec.cr` 等全量 spec；`layout_probe` 的 tui 提交面、`acceptance_probe` 4/4。
- `sessions.lifecycle` 形状：`spec/admin/http_spec.cr:216` 及全量 spec；本卡不改产品源码。
- 旧客户端读 `entries[]`：`spec/admin/ipc_spec.cr` 的 sessions.list/read 过滤矩阵；`service_spec.cr:39`（E11/E12）；`web_console_views_spec.cr`；全量 spec。

## 标准四条与 CI

- `make` 等价命令（本机无 make，逐条实跑）：`crystal tool format --check` exit 0；`crystal spec` 见上；`./bin/ameba.exe` 0 issues；`crystal build --release -o bin/sebas.exe src/main.cr` 见上。
- main `7b165af` 的 CI run `51449288578` 全绿（spec ubuntu/windows、ameba、verify、docs、e2e static、changes）；Verify PR 的 verifier/final-verdict 绿；release build 在 PR/main CI skipped 属既有口径。
- `check_docs`：FAIL 0（WARN 63，既有存档/体量告警）；本卡新增/改动文档另行 `verify docs` 与 anchors 核验。

## 未验证（诚实记录）

- **平台名称查询**：仅 Lark（群信息 / 通讯录用户）、Slack（conversations.info / users.info）、Telegram（getChat）实现，未真机联调；其余渠道与查询失败回退 ID。不得在 release notes 中宣称平台名称可取。
- **Lark 群聊真机往返**：E8 仅以假平台事件与 `receive_id_type` 前缀断言证明；真机未验，未跑通前不得宣称 Lark 群聊可用。
- **WeCom App 回调群消息形态**：仅覆盖无会话标识时 `unknown` 与字段归一；真实群消息形态未实测。
- **Telegram 论坛话题事件**：`thread_id` 来源字段有自动化测试；真实话题事件未实测。
- **Lark 线程**：`thread_id` 当前 `null`（未携带；线程另案），不宣称线程回复可用。
- **sebas-web**：React 面板未消费 `source` / `last_message` / `sender` 与分组视图；只读核对见 [m11-wp5-sebas-web-consumption.md](m11-wp5-sebas-web-consumption.md)，待该仓跟进；主仓零构建面板已验。
- **独立验收与子期**：本记录为 WP7 自动化证据汇编草稿，独立 Verifier 终验与 Maintainer Go/No-Go 未做；M11.2–M11.8 仍在进行，未并入本段。
- **发布产物**：v0.9.0 tag、sha256、裸容器 `sebas version` 等随发版流程执行，本 gate 不预支。
- 本机 Windows 3 项 `spec/plugins/` 失败为既有环境限制（进程树清理 / symlink 权限）；CI ubuntu/windows 全绿，不计入本卡回归。

## 发版口径与检查清单

- [x] M11 主线七包 #927–#932 全部 `CLOSED + COMPLETED`；#933 本 PR 提交验收证据。
- [x] 标准四条（本机等价命令）+ main CI 绿；`check_docs` FAIL 0；本卡文档 `verify docs`/anchors 通过。
- [x] 4 条 No-Go 红线自动化未复现；E1–E17 逐项有证据或未验证标注。
- [ ] 独立 Verifier 终验 / Maintainer Go-No-Go。
- [ ] M11.2–M11.8 各自验收段并入 `m11-gate.md` 且完成；v0.9.0 仍以 M11 清零为准。
- [ ] 未验证项在 release notes 披露；真机未跑通不得宣称 Lark 群聊可用或平台名称可取。
- [ ] v0.9.0 发版产物校验（sha256、裸容器 `sebas version`）随 release 流程执行。

## 判定

Implementer 侧自动化证据齐备：WP1–WP6 已合入，WP7 本 PR 汇总 E1–E17、对照组、No-Go 红线与未验证清单；
四条 No-Go 红线自动化未复现，E1–E17 逐项有证据或明确标注未验证。**本记录不替代独立 Verifier 终验，
也不构成 Maintainer 的 Go 裁决**；建议进入独立 Verifier 核验，M11.2–M11.8 与 v0.9.0 发版仍待其清零。

---

# M11.2 Agent Manifest Format（AMF）与批量导入验收段（WP6 #941 自动化证据汇编，2026-12-24）

> 期：M11 · v0.9.0；子期：M11.2；契约：[agent-manifest-format.md](../proposals/agent-manifest-format.md) §6、§7、§11。
> **执行与验收分离**：本段是 Implementer 侧独立验收证据汇编（隔离实例 + spec + CI），不是独立 Verifier 终验结论；
> 终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。
> 行版口径：写于 2026-12-24，`feat/941` 分支（base `f89b394`）。
> 范围：本段覆盖 M11.2 六包（#936–#941）、契约 §6 E1–E15、对照组与四条 No-Go 红线；M11.3–M11.8 仍未并入。

## M11.2 包一览（六包）

| 工作包 | issue | PR | squash |
|---|---|---|---|
| WP1 AMF 规范与解析器 | #936 | #1181 | 91d5502 |
| WP2 `agents.d/` 装载、覆盖与热更新 | #937 | #1182 | f4687b5 |
| WP3 批量导入通路 | #938 | #1189 | 22e5aef |
| WP4 模板格式折回 AMF | #939 | #1183 | d687d8d |
| WP5 契约与文档回写 | #940 | #1190 | 67b2249 |
| WP6 独立验收 | #941 | 本 PR | 本 PR squash |

## 隔离实例验收环境与结果（2026-12-24，本机 Windows lane）

- 构建：`crystal build --release -o bin/sebas.exe src/main.cr`（Crystal 1.22.3）exit 0，产物 10,797,568 字节；
  `bin/sebas.exe version` → `sebas 0.8.0 (f89b39465a23)`；编译告警 3 条（既有 `process_tree_ffi_windows`
  宏展开与 `Time.monotonic` 弃用告警，非本卡引入）。
- 隔离根：独立 `SEBAS_HOME` 临时目录，`config.yaml` 只声明占位 provider `testprov`（`base_url` 指向本地
  不可达端口，不发起真实 LLM 请求）、`main` agent 与 `channels.tui.accounts: [local]`；
  `gateway.http 127.0.0.1:18990 auth=token`、`gateway.ipc mode=tcp 18991`（discovery token）、`data_dir: data`。
- 驱动：一次性 Ruby 脚本（未入库）用 `Net::HTTP` 走 HTTP、裸 TCP NDJSON（`hello` + token）走 IPC、
  `sebas.exe agents import ...` 走真实 CLI；用 Python `sqlite3` 直读 `data/sebas.db` 的 `ledger` 表；
  逐项核对 `config.yaml` / `agents.d/` / `data/agents/` / `data/templates/` / 网关日志。
- 结果：**106 项检查全过（failures=0）**；覆盖 E1–E15、对照组与四条 No-Go 红线。

## 契约 §6 E1–E15 验收口径对照

| # | 条目 | 状态 | 证据（隔离实例 / spec / 命令输出摘要） |
|---|---|---|---|
| E1 | 形态 A：目录内 N 份 AMF 一次导入 N 个 Agent，文件名即 id | 实测通过 | CLI `agents import <dir> --dry-run` exit 0、`count=2` 且不落盘；正式导入 exit 0，落 `agents.d/{writer.yml,helper.yaml→helper.yml}` 与 `data/agents/{writer,helper}/SOUL.md`（inline/persona_file 正文一致），主配置无节点，规范化文件无 persona 字段且 helper `model` 回退 `main`；`agents.list` IPC 与 HTTP 载荷逐字段相等；`spec/agents/agent_import_spec.cr` |
| E2 | 形态 B：单 manifest 内 N 份 AMF 一次导入，每份带 id | 实测通过 | CLI path 形态 B 导入 `planner`/`ops`（`persona_file` 相对 manifest 目录）exit 0；HTTP 内联 manifest 导入 `http-a`/`http-b` 200 并落盘；IPC 与 HTTP 回执顶层键与条目键集合相同；HTTP 传 `path` 返回 400 `agents.import over HTTP only accepts inline manifest`；无 token 401；`spec/agents/agent_import_spec.cr`、`spec/admin/http_spec.cr` |
| E3 | 版本键：缺 `amf` 或非 `v1` → 整批拒绝 | 实测通过 | HTTP 缺 `amf` → 400 `<manifest>#<manifest>.amf: is required in import mode (must be v1)`；`amf: v2` → 400 `amf: must be v1`；CLI 形态 A `amf: v0` exit 1 `old.yml#old.amf: must be v1`；三者均零落盘；`spec/platform/config/agent_manifest_parser_spec.cr` |
| E4 | 原子批次：任一 Agent 非法 → 整批拒绝、零文件落盘，回执列出全部错误并定位 | 实测通过 | CLI 形态 A `good`+`broken1`(未知键)+`broken2`(`api_key`) → exit 1，错误逐条 `file#id.field` 且全部列出、零文件零目录零账本；HTTP 内联 manifest 同；**reload 阶段失败**（`rbgood`+`rbghost` provider 悬空）→ 400 且整批回滚（`rbgood` 文件/目录均不存在、无 `agent.imported` 账本、旧配置仍生效）；`spec/agents/agent_import_spec.cr`（forced rejection 回滚） |
| E5 | 凭据：AMF 含 `api_key` 或 `provider_ref` → 整批拒绝；账本与回执不含凭据 | 实测通过 | HTTP `api_key` + `provider_ref` → 400 两条错误，回执不含 secret 值；零落盘；扫描 `config.yaml`、`agents.d/`、`data/agents/`、`data/`（DB 与网关日志）无测试 secret 字样；账本 payload 无 `api_key`/`provider_ref`；`spec/platform/config/agent_manifest_parser_spec.cr`、`spec/agents/agent_import_spec.cr` |
| E6 | 人格四选一各自产出预期 SOUL.md；两种并存 → 拒绝 | 实测通过 | `template`+`persona_patch` 克隆 SOUL 含模板正文与 `## Persona Patch`、产物剥离 `template.yml`、`model` 继承模板；`persona`（writer）、`persona_file`（helper/ops）、全缺默认 SOUL（plain = `# plain` + `You are agent plain`）；`persona`+`persona_file` 冲突 400 定位双字段；`persona_patch` 单独出现 400 `requires template`；`spec/platform/config/agent_manifest_parser_spec.cr`、`spec/agents/agent_import_spec.cr` |
| E7 | 落点：导入后 `agents.d/<id>.yml` 为配置真相，主配置无该节点，`agents.list` 可见且 `origin: agents.d` | 实测通过 | 导入的 `writer`/`helper`/`planner`/`ops`/`http-a`/`http-b`/`clone`/`plain` 均落 `agents.d/<id>.yml`，`config.yaml` 无对应节点；`agents.list` 各条 `origin: "agents.d"`；`spec/agents/agent_import_spec.cr`、`spec/admin/web_console_views_spec.cr` |
| E8 | 覆盖优先级：主配置与 `agents.d` 同名并存 → 主配置节点级覆盖，日志可见 | 实测通过 | 主配置写 `writer`（不同 model/display_name）后 reload accepted；`agents.list` 为 `origin: "config"`、model/display_name 均取主配置、tags 回落默认 `[]`（证明整节点覆盖不字段合并）；`agents.d/writer.yml` 未被改写；网关 info 日志 `agents.d entry 'agents.d/writer.yml' overridden by main config agents.writer`；移除主配置覆盖后回落 `agents.d`；`spec/platform/config/agents_d_spec.cr` |
| E9 | 装载校验：`agents.d` 条目 provider 悬空等错误装载期 fail-loud，错误路径带来源 | 实测通过 | `agents.d/bad-provider.yml`（provider ghost）与 `bad-key.yml`（未知键）→ `config.reload` `accepted=false`，errors 含 `agents.d/bad-provider.yml#bad-provider.provider 'ghost' references an undefined providers entry` 与 `agents.d/bad-key.yml#bad-key.mystery: unknown field`；旧配置继续生效；移除后 reload 通过；`spec/platform/config/agents_d_spec.cr` |
| E10 | 热更新：`agents.d/` 增、改、删文件触发先验后换；非法内容被拒且旧配置继续生效 | 实测通过（Windows 本机） | 不显式 reload：新增 `hot.yml` → 免重启出现（`origin: agents.d`、`m-hot1`）；改 model → 生效 `m-hot2`；写非法内容 → 拒绝且旧配置 `m-hot2` 保持、日志 `config reload rejected, keeping old config: agents.d/hot.yml#hot.mystery: unknown field`；删文件 → 免重启消失。本实例 gateway 启动时 `agents.d/` 不存在，导入创建目录后热更新与轮询兜底均生效；`spec/platform/config/agents_d_spec.cr`（增改删/非法保旧）。Linux/macOS 见未验证 |
| E11 | 导入后免重启可用：配 Binding 后可路由，可作 fork / subagent 目标 | 实测通过（路由）；fork/subagent 目标未单独 e2e | 主配置加 `channel: tui / account: local / peer: operator -> writer` 后 reload accepted；IPC `sessions.ensure` 返回 `agent:writer:local:tui:operator`；`tui.input` 受理并落 submission；`sessions.list agent_id=writer` 出现该会话行（`agent_id: writer`）；导入时已写 `data/agents/writer/SOUL.md` 并注册 registry；`spec/agents/collaboration_spec.cr`（`SubagentManager` 任意 `agent_id` + `registry.get_or_create`）与 `spec/agents/agent_import_spec.cr`。fork/subagent 独立 e2e 见未验证 5 |
| E12 | `agents.update` 修改 `agents.d` 条目后改动落在 `agents.d/<id>.yml`，主配置不新增节点 | 实测通过 | IPC `agents.update` writer `display_name` → 成功 `changed=["display_name"]`；`config.yaml` 字节不变；`agents.d/writer.yml` 含 `display_name: Renamed Writer`；`agents.list` 仍 `origin: agents.d` 且新值可见；`spec/agents/agent_import_spec.cr` |
| E13 | 撞名：导入与 `agents.create` 均拒绝与主配置、`agents.d`、`agents_root` 已有 id 撞名 | 实测通过 | import 与 `agents.create` 对主配置（`main`）、`agents.d`（`writer`）、`agents_root`（`ghost-dir`）、模板库（`base`）四类均 400 `agent_id already exists: <id>`；撞名后主配置无新增；`spec/agents/agent_import_spec.cr` |
| E14 | 模板折回：`template.yml` 以 AMF 语法解析并与导入共用解析器；`templates.list` 回执形状不变 | 实测通过 | `templates.list` 回执 `{templates, entries}` 形状不变，合法 `base` 带三治理字段（`v1` / `base template` / `false`）；含内联 `persona` 的非法条目被剔除并记 warn `template.yml invalid: ... entry skipped`；`examples/amf/` 形态 A/B 经 `agents import --dry-run` 各 exit 0、`count=2`（`reviewer/writer`、`ops/planner`）；`spec/agents/template_spec.cr` E14 |
| E15 | 账本：每个导入 Agent 一条 `agent.imported`，载荷含来源、批次 id、amf 版本与 sha256 | 实测通过 | `ledger` 表 writer 恰一条 `agent.imported`，payload 含 `agent_id/source/origin/batch_id/amf=v1/sha256`（sha256 与输入文件字节一致）；8 个成功导入 Agent 各一条；失败/回滚批次无 `agent.imported`；`spec/agents/agent_import_spec.cr` |

## 对照组回归

- 无 `agents.d/` 存量配置：`spec/platform/config/agents_d_spec.cr` 首例断言目录不存在时 `agents.keys == ["main"]`；
  全量 spec 与隔离实例均未出现装载行为变化。
- `agents.create` 主配置路径：隔离实例 `agents.create` 成功写 `config.yaml`、`agents.list` `origin: "config"`；
  `spec/agents/agent_admin_spec.cr` 覆盖 create/update 与回滚。
- M10.5 模板实例化：隔离实例 `agents.create(template: base, provider: testprov)` 成功（`source: library`、
  `template_version: v1`、剥离 `template.yml`、SOUL 克隆、写主配置 `origin: config`）；`spec/agents/template_spec.cr`
  与 `spec/agents/agent_admin_spec.cr` 不回归。
- 相关 spec 集合（13 个文件）：`163 examples, 0 failures, 0 errors, 0 pending`。

## No-Go 红线复核

| 红线 | 证据 | 结论 |
|---|---|---|
| 批次部分落盘 | E4：解析失败零文件/零目录/零账本；reload 阶段 provider 悬空整批回滚（`rbgood` 文件与目录均不存在、无账本、旧配置仍生效）；`spec/agents/agent_import_spec.cr` forced rejection 回滚 | 未复现 |
| `api_key` 进配置或账本 | E5：解析期拒绝 `api_key`/`provider_ref`；扫描配置、`agents.d/`、`agents_root/`、DB 与网关日志无测试 secret；账本 payload 无凭据字段；`spec/platform/config/agent_manifest_parser_spec.cr`、`spec/agents/agent_import_spec.cr` | 未复现 |
| 同名并存静默覆盖 | E8 主配置整节点覆盖 + info 日志 + `origin: config`；E13 导入与 `agents.create` 双向四类撞名拒绝；`spec/platform/config/agents_d_spec.cr`、`spec/agents/agent_import_spec.cr` | 未复现 |
| `agents.update` 后 `agents.d` 条目失效 | E12：写回 `agents.d/writer.yml`、主配置字节不变、`agents.list` 仍 `origin: agents.d` 且更新可见；`spec/agents/agent_import_spec.cr` | 未复现 |

## 标准四条与 CI

- `crystal tool format --check`：exit 0。
- 相关 spec 集合（13 个文件）：`163 examples, 0 failures, 0 errors, 0 pending`（4.7s）。
- 全量 `crystal spec`（本机 Windows lane）：`3074 examples, 1 failures, 2 errors, 10 pending`；3 项均为
  `spec/plugins/` 既有本机 Windows 环境失败（`runner_wp5_spec.cr:37`、`plugin_lifecycle_spec.cr:216/360`，
  进程树清理 / symlink 权限），与 main 段记录一致；CI ubuntu/windows 全绿。
- ameba（`./bin/ameba.exe`）：`861 inspected, 0 failures`，exit 0。
- release build：`crystal build --release -o bin/sebas.exe src/main.cr` exit 0，10,797,568 字节。
- `ruby tools/check_docs.rb`：`检查 216 个 Markdown 文件：FAIL 0，WARN 64`（WARN 均为存量存档行号锚与长行/体量告警）。
- `verify docs`（本卡改动四份文档）：`conclusion=通过`、`ok=true`（0 blocker / 0 must_fix）；
  `anchors_extract` + `verify anchors`（全部 216 份 docs）：157 条锚点、跳过 72 条外部引用，`conclusion=通过`、`ok=true`。
- main CI（base `f89b394`）：CI run `51509654188` 全绿（changes / docs / verify / e2e static /
  spec ubuntu / spec windows / ameba / release build ubuntu / release build windows 全部 success）。
- M11.2 实现 PR #1181 / #1182 / #1183 / #1189 / #1190 的 CI 均全绿（spec ubuntu+windows、ameba、verify、
  docs、final-verdict success；release build 在 PR CI skipped 属既有口径，本地 release 另行验证）。
- macOS 自托管腿自 2026-12-22 起暂停（`ci.yml` 矩阵仅保留 ubuntu/windows），三平台口径按两平台执行并披露。

## 未验证（诚实记录）

1. **macOS `agents.d/` 目录 watch 与 Linux 本机运行时 watch**：本机 Windows 实测通过（增改删 + 非法保旧 +
   启动时目录不存在场景）；Linux 由 CI `spec/platform/config/agents_d_spec.cr`（ubuntu-latest）覆盖；
   macOS 自托管腿暂停、未实测，恢复三平台口径后须补跑。
2. **三平台 file_watcher 事件粒度**：本机仅验证 Windows 下 `agents.d/` 增改删与目录指纹轮询兜底；
   Linux/macOS 的 Created/Modified/Renamed/Deleted 合并与目录新建后内部事件粒度未单独实测。
3. **百级 Agent 导入的 reload 耗时**：未实测（本次验收为 1–2 个 Agent 的小批次；契约 §10 已登记）。
   建议后续用 100+ AMF 合成目录压测并记录 reload 耗时、内存与 watch 抖动。
4. **并发与强杀窗口**：导入/更新/热更新并发竞态、publish 中途进程被杀留下的半写文件/目录未实测；
   本次覆盖串行路径与 reload 拒绝回滚，`AgentAdmin` 锁为进程内 mutex。
5. **fork / subagent 以导入 Agent 为目标的独立 e2e**：未在隔离实例单独调用；现有证据为导入后
   `Config.agents` 与 `data/agents/<id>/SOUL.md` 就位、`tui.input` 路由到导入 Agent 会话、
   `SubagentManager#spawn_subtask` 按 `agent_id` 调 `registry.get_or_create` 的代码路径与
   `spec/agents/collaboration_spec.cr` 覆盖（fork 执行器同样按 `agent_id` 派生成员会话键）。
6. **`dry_run` 校验边界**：契约 §11 已记录 dry-run 不执行 reload，provider 存在性等装载级校验只在真实导入
   的 reload 阶段触发并整批回滚；本次 E4 验证了 reload 拒绝回滚，不视为缺陷。
7. **真实 LLM provider 调用**：未发起（占位 provider 指向本地不可达端口，不编造模型调用结果）；M11.2
   验收不依赖真实 provider。
8. **`sebas-web` / TUI 面板对 `agents.list.origin` 的消费**：不在本卡范围，未实测（管理面 JSON 已核）。

## 可留观察（不阻断，非 M11.2 引入）

- `agents.create` 省略 `provider` 且模型为裸名时，reload apply 报
  `unknown provider '<model>' for model '<model>'`（provider 解析回退 legacy `<provider>/<model>` 推断）；
  对照组已显式传 `provider` 验证通过。这是既有 M10.5/M7.3 配置/模板继承口径，非 M11.2 回归；
  后续统一模板/主配置继承链时再评估。
- TUI 显式 Binding 的 `account: local` 须在 `channels.tui.accounts` 声明（`TuiBindings` 的报错示例未提该
  声明）；既有 M6.5/M7.3 口径，非 M11.2 范围。

## 发版口径与检查清单（M11.2）

- [x] M11.2 实现与文档 #936–#940 全部 `CLOSED + COMPLETED`；#941 本 PR 提交验收证据。
- [x] 契约 §6 E1–E15 逐项有证据或明确标注未验证；四条 No-Go 红线未复现。
- [x] 标准四条（本机等价命令）+ main CI（run `51509654188`，ubuntu/windows）绿；`check_docs` FAIL=0；
  本卡文档 `verify docs` / `anchors` 通过。
- [ ] 独立 Verifier 终验 / Maintainer Go-No-Go。
- [ ] M11.2–M11.8 各自验收段全部并入 `m11-gate.md`；v0.9.0 仍以 M11 清零为准。
- [ ] 未验证项在 release notes 披露（三平台 watch 粒度、百级导入耗时、并发/强杀窗口、fork/subagent
  独立 e2e 等）；不得宣称未实测项已验。
- [ ] v0.9.0 发版产物校验（sha256、裸容器 `sebas version`）随 release 流程执行。

## 判定

Implementer 侧自动化证据齐备：M11.2 六包实现与文档已合入，WP6 隔离实例 106 项检查全过（E1–E15 +
对照组），四条 No-Go 红线未复现，标准四条与 main CI 绿。未验证项已如实列出；**本记录不替代独立
Verifier 终验，也不构成 Maintainer 的 Go 裁决**；M11.3–M11.8 与 v0.9.0 发版仍待其清零。
