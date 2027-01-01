# M11 门禁记录（external-conversation-session-model.md §6；design.md §14 M11）
> 期：M11 · v0.9.0（milestone order 11 / track main）。本文件由 M11-WP7（#933）按卡面交付物起草，
> 承载 M11 主线七包（#927–#933）证据勾稽与 §6 E1–E17 对照。**执行与验收分离**：本记录是自动化
> 证据汇编草稿，不是独立验收结论；终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。
> 行版口径：写于 2026-12-24，`feat/933` 分支（base 7b165af）；收口增补 2027-01-01，`fix/m11-gate-closure` 分支（base `965380cd`）。
> 范围：M11 主线七包段与 M11.2–M11.8 八个子期验收段（全部并入）；收口增补落首轮独立核验六应修与冻结口径三条件（见文末期级总结与判定节）；本文件不宣称 v0.9.0 已通过。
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
- 私聊路由与会话键：`conversation_session_e2e_spec.cr:93`（E7/E9）；`binding_spec.cr`；全量 spec。；email / TUI：`spec/channels/email_spec.cr`、`spec/platform/cli/tui_channel_spec.cr` 等全量 spec；`layout_probe` 的 tui 提交面、`acceptance_probe` 4/4。；`sessions.lifecycle` 形状：`spec/admin/http_spec.cr:216` 及全量 spec；本卡不改产品源码。；旧客户端读 `entries[]`：`spec/admin/ipc_spec.cr` 的 sessions.list/read 过滤矩阵；`service_spec.cr:39`（E11/E12）；`web_console_views_spec.cr`；全量 spec。
## 标准四条与 CI
- `make` 等价命令（本机无 make，逐条实跑）：`crystal tool format --check` exit 0；`crystal spec` 见上；`./bin/ameba.exe` 0 issues；`crystal build --release -o bin/sebas.exe src/main.cr` 见上。；main `7b165af` 的 CI run `51449288578` 全绿（spec ubuntu/windows、ameba、verify、docs、e2e static、changes）；Verify PR 的 verifier/final-verdict 绿；release build 在 PR/main CI skipped 属既有口径。；`check_docs`：FAIL 0（WARN 63，既有存档/体量告警）；本卡新增/改动文档另行 `verify docs` 与 anchors 核验。
## 未验证（诚实记录）
- **平台名称查询**：仅 Lark（群信息 / 通讯录用户）、Slack（conversations.info / users.info）、Telegram（getChat）实现，未真机联调；其余渠道与查询失败回退 ID。不得在 release notes 中宣称平台名称可取。；**Lark 群聊真机往返**：E8 仅以假平台事件与 `receive_id_type` 前缀断言证明；真机未验，未跑通前不得宣称 Lark 群聊可用。；**WeCom App 回调群消息形态**：仅覆盖无会话标识时 `unknown` 与字段归一；真实群消息形态未实测。；**Telegram 论坛话题事件**：`thread_id` 来源字段有自动化测试；真实话题事件未实测。；**Lark 线程**：`thread_id` 当前 `null`（未携带；线程另案），不宣称线程回复可用。；- **sebas-web**：React 面板未消费 `source` / `last_message` / `sender` 与分组视图；只读核对见 [m11-wp5-sebas-web-consumption.md](m11-wp5-sebas-web-consumption.md)，待该仓跟进；主仓零构建面板已验。；**独立验收与子期**：本记录为 WP7 自动化证据汇编草稿，独立 Verifier 终验与 Maintainer Go/No-Go 未做；M11.2–M11.8 仍在进行，未并入本段。；**发布产物**：v0.9.0 tag、sha256、裸容器 `sebas version` 等随发版流程执行，本 gate 不预支。；本机 Windows 3 项 `spec/plugins/` 失败为既有环境限制（进程树清理 / symlink 权限）；CI ubuntu/windows 全绿，不计入本卡回归。
## 发版口径与检查清单
- [x] M11 主线七包 #927–#932 全部 `CLOSED + COMPLETED`；#933 本 PR 提交验收证据。；[x] 标准四条（本机等价命令）+ main CI 绿；`check_docs` FAIL 0；本卡文档 `verify docs`/anchors 通过。；[x] 4 条 No-Go 红线自动化未复现；E1–E17 逐项有证据或未验证标注。；[ ] 独立 Verifier 终验 / Maintainer Go-No-Go。；[x] M11.2–M11.8 各自验收段已并入 `m11-gate.md`（2027-01-01 收口增补）；v0.9.0 仍以 M11 清零为准。；[ ] 未验证项在 release notes 披露；真机未跑通不得宣称 Lark 群聊可用或平台名称可取。；[ ] v0.9.0 发版产物校验（sha256、裸容器 `sebas version`）随 release 流程执行。
## 判定
Implementer 侧自动化证据齐备：WP1–WP6 已合入，WP7 本 PR 汇总 E1–E17、对照组、No-Go 红线与未验证清单； 四条 No-Go 红线自动化未复现，E1–E17 逐项有证据或明确标注未验证。**本记录不替代独立 Verifier 终验， 也不构成 Maintainer 的 Go 裁决**；建议进入独立 Verifier 核验，M11.2–M11.8 与 v0.9.0 发版仍待其清零。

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
- 构建：`crystal build --release -o bin/sebas.exe src/main.cr`（Crystal 1.22.3）exit 0，产物 10,797,568 字节； `bin/sebas.exe version` → `sebas 0.8.0 (f89b39465a23)`；编译告警 3 条（既有 `process_tree_ffi_windows` 宏展开与 `Time.monotonic` 弃用告警，非本卡引入）。；隔离根：独立 `SEBAS_HOME` 临时目录，`config.yaml` 只声明占位 provider `testprov`（`base_url` 指向本地 不可达端口，不发起真实 LLM 请求）、`main` agent 与 `channels.tui.accounts: [local]`； `gateway.http 127.0.0.1:18990 auth=token`、`gateway.ipc mode=tcp 18991`（discovery token）、`data_dir: data`。；- 驱动：一次性 Ruby 脚本（未入库）用 `Net::HTTP` 走 HTTP、裸 TCP NDJSON（`hello` + token）走 IPC、 `sebas.exe agents import ...` 走真实 CLI；用 Python `sqlite3` 直读 `data/sebas.db` 的 `ledger` 表； 逐项核对 `config.yaml` / `agents.d/` / `data/agents/` / `data/templates/` / 网关日志。；结果：**106 项检查全过（failures=0）**；覆盖 E1–E15、对照组与四条 No-Go 红线。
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
- 无 `agents.d/` 存量配置：`spec/platform/config/agents_d_spec.cr` 首例断言目录不存在时 `agents.keys == ["main"]`； 全量 spec 与隔离实例均未出现装载行为变化。；`agents.create` 主配置路径：隔离实例 `agents.create` 成功写 `config.yaml`、`agents.list` `origin: "config"`； `spec/agents/agent_admin_spec.cr` 覆盖 create/update 与回滚。；M10.5 模板实例化：隔离实例 `agents.create(template: base, provider: testprov)` 成功（`source: library`、 `template_version: v1`、剥离 `template.yml`、SOUL 克隆、写主配置 `origin: config`）；`spec/agents/template_spec.cr` 与 `spec/agents/agent_admin_spec.cr` 不回归。；相关 spec 集合（13 个文件）：`163 examples, 0 failures, 0 errors, 0 pending`。
## No-Go 红线复核
| 红线 | 证据 | 结论 |
|---|---|---|
| 批次部分落盘 | E4：解析失败零文件/零目录/零账本；reload 阶段 provider 悬空整批回滚（`rbgood` 文件与目录均不存在、无账本、旧配置仍生效）；`spec/agents/agent_import_spec.cr` forced rejection 回滚 | 未复现 |
| `api_key` 进配置或账本 | E5：解析期拒绝 `api_key`/`provider_ref`；扫描配置、`agents.d/`、`agents_root/`、DB 与网关日志无测试 secret；账本 payload 无凭据字段；`spec/platform/config/agent_manifest_parser_spec.cr`、`spec/agents/agent_import_spec.cr` | 未复现 |
| 同名并存静默覆盖 | E8 主配置整节点覆盖 + info 日志 + `origin: config`；E13 导入与 `agents.create` 双向四类撞名拒绝；`spec/platform/config/agents_d_spec.cr`、`spec/agents/agent_import_spec.cr` | 未复现 |
| `agents.update` 后 `agents.d` 条目失效 | E12：写回 `agents.d/writer.yml`、主配置字节不变、`agents.list` 仍 `origin: agents.d` 且更新可见；`spec/agents/agent_import_spec.cr` | 未复现 |
## 标准四条与 CI
- `crystal tool format --check`：exit 0。；相关 spec 集合（13 个文件）：`163 examples, 0 failures, 0 errors, 0 pending`（4.7s）。；全量 `crystal spec`（本机 Windows lane）：`3074 examples, 1 failures, 2 errors, 10 pending`；3 项均为 `spec/plugins/` 既有本机 Windows 环境失败（`runner_wp5_spec.cr:37`、`plugin_lifecycle_spec.cr:216/360`， 进程树清理 / symlink 权限），与 main 段记录一致；CI ubuntu/windows 全绿。；ameba（`./bin/ameba.exe`）：`861 inspected, 0 failures`，exit 0。；- release build：`crystal build --release -o bin/sebas.exe src/main.cr` exit 0，10,797,568 字节。；`ruby tools/check_docs.rb`：`检查 216 个 Markdown 文件：FAIL 0，WARN 64`（WARN 均为存量存档行号锚与长行/体量告警）。；`verify docs`（本卡改动四份文档）：`conclusion=通过`、`ok=true`（0 blocker / 0 must_fix）； `anchors_extract` + `verify anchors`（全部 216 份 docs）：157 条锚点、跳过 72 条外部引用，`conclusion=通过`、`ok=true`。；- main CI（base `f89b394`）：CI run `51509654188` 全绿（changes / docs / verify / e2e static / spec ubuntu / spec windows / ameba / release build ubuntu / release build windows 全部 success）。；M11.2 实现 PR #1181 / #1182 / #1183 / #1189 / #1190 的 CI 均全绿（spec ubuntu+windows、ameba、verify、 docs、final-verdict success；release build 在 PR CI skipped 属既有口径，本地 release 另行验证）。；macOS 自托管腿自 2026-12-22 起暂停（`ci.yml` 矩阵仅保留 ubuntu/windows），三平台口径按两平台执行并披露。
## 未验证（诚实记录）
1. **macOS `agents.d/` 目录 watch 与 Linux 本机运行时 watch**：本机 Windows 实测通过（增改删 + 非法保旧 + 启动时目录不存在场景）；Linux 由 CI `spec/platform/config/agents_d_spec.cr`（ubuntu-latest）覆盖； macOS 自托管腿暂停、未实测，恢复三平台口径后须补跑。 2. **三平台 file_watcher 事件粒度**：本机仅验证 Windows 下 `agents.d/` 增改删与目录指纹轮询兜底； Linux/macOS 的 Created/Modified/Renamed/Deleted 合并与目录新建后内部事件粒度未单独实测。 3. **百级 Agent 导入的 reload 耗时**：未实测（本次验收为 1–2 个 Agent 的小批次；契约 §10 已登记）。 建议后续用 100+ AMF 合成目录压测并记录 reload 耗时、内存与 watch 抖动。；4. **并发与强杀窗口**：导入/更新/热更新并发竞态、publish 中途进程被杀留下的半写文件/目录未实测； 本次覆盖串行路径与 reload 拒绝回滚，`AgentAdmin` 锁为进程内 mutex。 5. **fork / subagent 以导入 Agent 为目标的独立 e2e**：未在隔离实例单独调用；现有证据为导入后 `Config.agents` 与 `data/agents/<id>/SOUL.md` 就位、`tui.input` 路由到导入 Agent 会话、 `SubagentManager#spawn_subtask` 按 `agent_id` 调 `registry.get_or_create` 的代码路径与 `spec/agents/collaboration_spec.cr` 覆盖（fork 执行器同样按 `agent_id` 派生成员会话键）。；6. **`dry_run` 校验边界**：契约 §11 已记录 dry-run 不执行 reload，provider 存在性等装载级校验只在真实导入 的 reload 阶段触发并整批回滚；本次 E4 验证了 reload 拒绝回滚，不视为缺陷。 7. **真实 LLM provider 调用**：未发起（占位 provider 指向本地不可达端口，不编造模型调用结果）；M11.2 验收不依赖真实 provider。 8. **`sebas-web` / TUI 面板对 `agents.list.origin` 的消费**：不在本卡范围，未实测（管理面 JSON 已核）。
## 可留观察（不阻断，非 M11.2 引入）
- `agents.create` 省略 `provider` 且模型为裸名时，reload apply 报 `unknown provider '<model>' for model '<model>'`（provider 解析回退 legacy `<provider>/<model>` 推断）； 对照组已显式传 `provider` 验证通过。这是既有 M10.5/M7.3 配置/模板继承口径，非 M11.2 回归； 后续统一模板/主配置继承链时再评估。；TUI 显式 Binding 的 `account: local` 须在 `channels.tui.accounts` 声明（`TuiBindings` 的报错示例未提该 声明）；既有 M6.5/M7.3 口径，非 M11.2 范围。
## 发版口径与检查清单（M11.2）
- [x] M11.2 实现与文档 #936–#940 全部 `CLOSED + COMPLETED`；#941 本 PR 提交验收证据。；[x] 契约 §6 E1–E15 逐项有证据或明确标注未验证；四条 No-Go 红线未复现。；[x] 标准四条（本机等价命令）+ main CI（run `51509654188`，ubuntu/windows）绿；`check_docs` FAIL=0； 本卡文档 `verify docs` / `anchors` 通过。；[ ] 独立 Verifier 终验 / Maintainer Go-No-Go。；[x] M11.2–M11.8 各自验收段全部并入（2027-01-01 收口）；v0.9.0 仍以 M11 清零为准。；[ ] 未验证项在 release notes 披露（三平台 watch 粒度、百级导入耗时、并发/强杀窗口、fork/subagent 独立 e2e 等）；不得宣称未实测项已验。；[ ] v0.9.0 发版产物校验（sha256、裸容器 `sebas version`）随 release 流程执行。
## 判定
Implementer 侧自动化证据齐备：M11.2 六包实现与文档已合入，WP6 隔离实例 106 项检查全过（E1–E15 + 对照组），四条 No-Go 红线未复现，标准四条与 main CI 绿。未验证项已如实列出；**本记录不替代独立 Verifier 终验，也不构成 Maintainer 的 Go 裁决**；M11.3–M11.8 与 v0.9.0 发版仍待其清零。

---

# M11.3 Agent 记忆分层验收段（WP7 #962 自动化证据汇编，2026-12-24）
> 期：M11 · v0.9.0；子期：M11.3；契约：[agent-memory-layers.md](../proposals/agent-memory-layers.md) §6、§7、§10、§11。
> **执行与验收分离**：本段是 Implementer 侧独立验收证据汇编（隔离实例 + 新增验收 spec + 既有 spec + CI），
> 不是独立 Verifier 终验结论；终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。
> 行版口径：写于 2026-12-24，`feat/962` 分支（base `865454d2`，已含 #982）。
> 范围：本段覆盖 M11.3 七包（#956–#962）、契约 §6 E1–E18、对照组与四条 No-Go 红线；M11.4–M11.8 仍未并入。
## M11.3 包一览（七包）
| 工作包 | issue | PR | squash |
|---|---|---|---|
| WP1 五层记忆文件原语与配置 | #956 | #1191 | f89b394 |
| WP2 启动注入与 fork 快照共用 | #957 | #1193 | ac25c32 |
| WP3 HISTORY 追加与每日笔记 FTS5 | #958 | #1197 | 33b1127 |
| WP4 巩固 fiber 与失败语义 | #959 | #1199 | 4e84f47 |
| WP5 管理面 `memory.*` 四命令 | #960 | #1203 | 29cd7f5 |
| WP6 契约与文档回写 | #961 | #1206 | 24998dd |
| WP7 独立验收与门禁增补 | #962 | 本 PR（#1212） | 本 PR squash |
## 隔离实例验收环境与结果（2026-12-24，本机 Windows lane）
- 验收夹具：新增 `spec/acceptance/m11_3_memory_e2e_acceptance_spec.cr`（8 例：E1/E2–E7/E8/E9–E10/E18）、 `spec/acceptance/m11_3_consolidation_admin_acceptance_spec.cr`（8 例：E11–E17，含 `write_failed`）、 公共夹具 `spec/support/m11_3_acceptance_support.cr`。每个用例使用独立 `Dir.tempdir` 子目录、临时 SQLite、；`FakeSmtpServer` 与本地回环 IPC/HTTP（端口 0）及脚本化 provider，不访问外部服务或真实 LLM。；- 验收 spec 命令：`crystal spec spec/acceptance/m11_3_memory_e2e_acceptance_spec.cr spec/acceptance/m11_3_consolidation_admin_acceptance_spec.cr` → **16 examples, 0 failures, 0 errors, 0 pending**（1.08s）。；定向「M11.3 既有 + 验收」命令（`spec/agents/memory_{spec,injection,sensitive,history_notes,consolidator}_spec.cr`、 `spec/admin/memory_admin_spec.cr`、`spec/platform/config/memory_config_spec.cr`、 `spec/platform/cli/memory_injection_e2e_spec.cr`、`spec/orchestration/fork/memory_snapshot_spec.cr` 与两个验收 spec）；→ **70 examples, 0 failures, 0 errors, 0 pending**（4.26s）。；- 邻接回归命令（`spec/sessions/compaction/segment_sealer_spec.cr`（含锚点竞态 E6/SealConflict）、 `spec/platform/config/loader_spec.cr`、`spec/agents/agent_admin_spec.cr`、`spec/admin/commands_manifest_spec.cr`） → **95 examples, 0 failures, 0 errors, 0 pending**（1.82s）。；全量 `crystal spec` → **3217 examples, 2 failures, 2 errors, 10 pending**（4:04）；4 项均为本机 Windows 既有基线： `spec/platform/cli/tui_cli_spec.cr`（残留 discovery 指向已停端口）、`spec/plugins/runner_wp5_spec.cr`（watchdog 进程树基线）、；`spec/plugins/plugin_lifecycle_spec.cr` 两例（Windows 无 symlink 创建特权）；与 base `865454d2` 基线一致，非本卡引入。
## 契约 §6 E1–E18 验收口径对照
| # | 条目 | 状态 | 证据（隔离实例 / spec / 命令输出摘要） |
|---|---|---|---|
| E1 | 层闭集与路径单点；缺失层读取空且不建文件 | 实测通过 | 验收 spec E1：`LAYERS == [soul memory user history note]`、未知/大小写层被拒、五层路径与日期校验（拒绝 `2026-02-29`/`2026-1-1`/`../SOUL.md`）、缺失目录读取五层均为空且目录未创建、整写覆盖无残留临时文件；`spec/agents/memory_spec.cr` |
| E2 | 注入三层顺序 SOUL → MEMORY → USER，其后技能索引与工具协议 | 实测通过 | 验收 spec E2/E3/E6：双 Agent（main/writer）实跑 gateway，main system 索引顺序为 SOUL < MEMORY < USER < Skills index < 工具协议，含三层正文与 `- triage: 邮件分诊`、不含技能正文；注入文本不落 transcript；`spec/agents/memory_injection_spec.cr`、`spec/platform/cli/memory_injection_e2e_spec.cr` |
| E3 | 缺失层不出现且不报错 | 实测通过 | 验收 spec E2/E3/E6：writer 仅有 `SOUL.md`，system 含 SOUL、不含 `## MEMORY`/`## USER`，turn 正常完成；`memory_injection_e2e_spec.cr` E3 |
| E4 | 超预算保头部并标注截断；预算 0 不截断 | 实测通过 | 验收 spec E4：`inject: { soul: 3, memory: 0, user: 0 }`，`一二三四五六` → `一二三` + `[truncated: 3 estimated tokens omitted]`，memory/user 全文保留且全文仅 1 处截断标记；`memory_injection_e2e_spec.cr` E4 |
| E5 | `inject.enabled: false` 与本期前 system 逐字节一致 | 实测通过（No-Go 红线） | 验收 spec E5：关闭注入（含 SOUL/MEMORY/USER 文件）与无记忆文件基线分别实跑双 gateway，provider 收到的 system 字符串 `==` 逐字节一致，均无记忆段且保留技能/工具协议；`memory_injection_e2e_spec.cr` E5 |
| E6 | 手改 MEMORY.md 下一 turn 生效、无需重启 | 实测通过 | 验收 spec E2/E3/E6：同一运行中 gateway 两轮 main turn 之间改写 `MEMORY.md`，第二轮 provider system 含新内容、不含旧内容；`memory_injection_e2e_spec.cr` E6 |
| E7 | fork 快照含三层注入（冻结） | 实测通过（快照冻结既有 spec） | 验收 spec E7：`handle_fork_command` 成员请求 system 依次含 SOUL/MEMORY/USER 注入段；`memory_snapshot_spec.cr` 验证 include `system_prompt` 的冻结快照与关闭注入对照；`memory_injection_e2e_spec.cr` E7 |
| E8 | 每 turn 追加 HISTORY 一行；超上限丢最旧；追加失败不影响回复 | 实测通过 | 验收 spec E8：直接追加 4 行（上限 2、entry_chars 6）仅留最新两行且字段为 RFC3339/`channel=email`/`peer`/截断 user/agent；gateway turn 后 `HISTORY.md` 单行含 user/agent 且无 tool 行；把 `HISTORY.md` 预置为目录使异步追加失败，turn 仍 `done` 且终答落 transcript；`spec/agents/memory_history_notes_spec.cr` |
| E9 | 笔记落盘即入 FTS5、删除即移除、启动回填可重入 | 实测通过 | 验收 spec E9/E10：初始两篇笔记 `Notes.backfill` 返回 2、memo 写入、再次 backfill 返回 0，非法文件名与子目录忽略；watcher `poll_once` 更新/删除同步 FTS；gateway 实跑启动回填与 watch 见 `memory_injection_e2e_spec.cr` E9、`memory_history_notes_spec.cr` |
| E10 | 模型侧 `memory.search` 不命中其他 Agent 笔记；reception 无该工具 | 实测通过（No-Go 红线） | 验收 spec E9/E10：main/writer 各自 `ToolContext` 检索 `secret` 只命中本 Agent 笔记；`main_agent` 与 `mainXagent` 下划线边界不越权；`kind=session` 返回 `invalid_args`；reception `READ_ONLY_TOOLS` 不含 `memory.search`；`memory_history_notes_spec.cr` E10 |
| E11 | 未巩固消息达 `window` 后一轮扫描触发巩固、整写并推进游标；首次不回填 | 实测通过 | 验收 spec E11：window=2 首次 `scan_once` 仅初始化游标 0、零 provider 调用；追加 user+agent 两行后 scan 1 次成功，prompt 含 u1/a1/旧文件，MEMORY/USER 整写，游标推进到最大 id，账本 `memory.consolidated` 载荷无正文；`spec/agents/memory_consolidator_spec.cr` E11 |
| E12 | 未达 `window` 但闲置达 `idle_after` 时触发 | 实测通过 | 验收 spec E12：window=50、idle_after=30m，单条未巩固消息不触发；可拨时钟 +31m 后 `scan_once` 触发写回并推进游标；`memory_consolidator_spec.cr` E12 |
| E13 | 巩固调用该 Agent 绑定 provider | 实测通过 | 验收 spec E13：双 Agent（main/writer）各自 provider 各收到 1 次调用，main prompt 含 `main-only transcript` 不含 writer 消息，writer 反之；文件分别落各自目录；`memory_consolidator_spec.cr` E13 |
| E14 | 模型失败/空输出/超限/非法输出/写回失败保留旧文件与游标、记失败账本且不含正文、不自动重试 | 实测通过（No-Go 红线） | 验收 spec E14：四种 provider 输出异常均旧 MEMORY/USER 字节不变、游标 0、账本 `memory.consolidation_failed` 原因匹配且不含正文/错误；同批再次 scan 不重复调用 provider；新消息到达后成功可达；写回失败用例在 provider 返回前令 USER.md 只读（Windows）/agent 目录只读（Unix）→ `write_failed`、旧文件原样、游标 0；`memory_consolidator_spec.cr` E14 |
| E15 | 巩固期间文件被改则放弃写回并记账本 | 实测通过（No-Go 红线） | 验收 spec E15：provider 回调手改 `MEMORY.md` 后返回输出，scan 返回 0；人手改内容保留、USER 保持旧值、账本 `fingerprint_changed`、游标不推进；验收 spec E17 的 `expected_sha256` 409 同样保护管理面手改；`memory_consolidator_spec.cr` E15 |
| E16 | USER 过滤凭证/联系方式，回执只报类别条数不回显 | 实测通过 | 验收 spec E16：模型输出含 `api_key=secret-value` 与手机号 → `USER.md` 保留 safe 行、不含敏感内容；账本 `user_filtered=2`、类别含 credential/contact，载荷不含 secret/号码；`memory_consolidator_spec.cr` E16、`spec/agents/memory_sensitive_spec.cr` |
| E17 | 管理面四命令 IPC 与 HTTP 同形；SOUL/HISTORY 拒写；USER 过滤；账本不含正文 | 实测通过 | 验收 spec E17：本地回环起真实 IPC(`port 0, tok-m113`) 与 HTTP(`/api/v1/memory.*`) 同进程共用服务，`list/read/write/status` 载荷逐字段相等（notes 日期倒序、缺失层 exists=false/mtime=null、sha256 正确）；写 soul/history 双端 403 且文件不变；写 user 过滤 2 条且回执/文件/账本无敏感值；写 note `indexed=true` 且 FTS key=`main:2026-12-24`；`expected_sha256` 冲突双端 409 且手改保留；`memory.written` 4 条均不含正文；无 token 四命令 HTTP 401；`spec/admin/memory_admin_spec.cr` |
| E18 | 未配置 `memory.*` 存量装载/热更新与 `memory.window` 截尾不变 | 实测通过 | 验收 spec E18：无 `memory.*` 配置 `gateway.memory=nil`/`agent.memory=nil`，默认解析注入预算 4000/2000/1000、consolidate 50/30m、history 2000；仅 `memory.window: 2` 配置装载且 inject/consolidate 为 nil；gateway 3 轮 provider 消息数为 `[2,3,3]`，第三轮仅含最近尾部 `r2` 与当前输入、不含首轮/次轮及 `r1`；`spec/platform/config/memory_config_spec.cr` 覆盖继承/非法值拒载/热更新/AMF 映射；`spec/platform/config/loader_spec.cr`、`spec/agents/agent_admin_spec.cr` |
## No-Go 红线复核
| 红线 | 证据 | 结论 |
|---|---|---|
| 巩固覆盖人手改 | 验收 spec E15（模型中改 MEMORY → `fingerprint_changed`、游标 0、手改保留）与 E17（管理面 `expected_sha256` 409）；现有 `memory_consolidator_spec.cr` E15、`memory_admin_spec.cr` 409 用例；定向 70 例全过 | 未复现 |
| 模型侧命中其他 Agent 的笔记 | 验收 spec E9/E10（main/writer 双向隔离、下划线 key 不越权、reception 无工具、kind=session 拒收）；`memory_history_notes_spec.cr` E10 | 未复现 |
| 关闭注入后 system 消息仍有变化 | 验收 spec E5（关闭注入与无记忆基线 system 字符串逐字节 `==`）；`memory_injection_e2e_spec.cr` E5；定向 70 例全过 | 未复现 |
| 巩固失败后旧 MEMORY.md 被改写 | 验收 spec E14（provider_failed/empty_output/output_too_large/invalid_output/write_failed 五路均旧 MEMORY/USER 字节不变、游标 0、失败账本不含正文）；`memory_consolidator_spec.cr` E14；定向 70 例全过 | 未复现 |
## 对照组回归
- 关闭注入：验收 spec E5 system 逐字节一致；E18 存量配置装载默认值与 `memory.window` 截尾行为不变。；未配置 `memory.*` 存量配置与热更新：`spec/platform/config/memory_config_spec.cr`（继承链、非法值拒绝保旧、reload 生效、 AMF memory 映射）与 `spec/platform/config/loader_spec.cr`、`spec/agents/agent_admin_spec.cr` 通过（定向 70 + 邻接 95）。；邻接路径：`spec/sessions/compaction/segment_sealer_spec.cr` 锚点竞态 E6（压缩在途另一路先封口 → `SealConflict`，不落第二条摘要、无 `compact.after`）通过；`spec/admin/commands_manifest_spec.cr` 命令表（含 memory.* 与 sessions.search 并入后的 73 条口径）通过。；- 验收新增夹具 `spec/acceptance/` 与 `spec/support/m11_3_acceptance_support.cr` 不改产品源码（三份验收夹具文件）。
## 可留观察（不阻断，非 M11.3 引入）
- Crystal 1.22.3 的 Linux spec 二进制默认带 `-rdynamic`，把全部 Crystal 符号导出到 `.dynsym`/`.gnu.version`； 本卡新增验收 spec 后符号表规模越过 ld.so 可读范围，CI 两次出现加载期 `undefined symbol: xmlFree, version GLIBC_2.34`（实为版本索引越界读到 `.dynstr` 的乱码版本；上游同款问题；见 owasp-noir/noir PR #2710 的说明）。验收夹具在 `spec/support/m11_3_acceptance_support.cr` 附 `@[Link(ldflags: "-Wl,--no-export-dynamic")]` 取消导出（仅作用于 spec 二进制，不改产品源码与 CI 配置）； 后续 spec 继续增长时建议 CI 侧统一加 `--link-flags="-Wl,--no-export-dynamic"` 并监控 `.dynsym` 数量。2027-01-01 收口增补：该注解已扩散至 9 个验收夹具且原无平台宏，Apple ld64 不认 `--no-export-dynamic` 致 macOS 全量 spec 链接必败（首轮终验应修①）；已全部加 `{% if flag?(:linux) %}` 包裹，macOS 全量 spec 恢复可执行（红例定性见文末期级总结节）。
## 标准四条与 CI
- `crystal tool format --check`：exit 0。；`crystal spec`（本机 Windows lane）：**3217 examples, 2 failures, 2 errors, 10 pending**（4:04）；4 项均为 `spec/platform/cli/tui_cli_spec.cr`（残留 discovery 端口 65534）、`spec/plugins/runner_wp5_spec.cr`（watchdog 基线）、 `spec/plugins/plugin_lifecycle_spec.cr` 两例（symlink 权限）本机既有失败，与 base `865454d2` 一致。；- ameba（`./bin/ameba.exe`）：**902 inspected, 0 failures**（3.21s）。；release build（`crystal build --release -o bin/sebas.exe src/main.cr`）：exit 0，158.6s，产物 11,010,560 字节； `bin/sebas.exe version` → `sebas 0.8.0 (865454d2db4a)`；编译告警 3 条（既有 `process_tree_ffi_windows` 宏展开与 `Time.monotonic` 弃用告警，非本卡引入）。；标准四条在本机以等价直接命令执行（Windows lane 无 GNU make 依赖）：format-check / spec / ameba / release 如上。；`ruby tools/check_docs.rb`：`检查 218 个 Markdown 文件：FAIL 0，WARN 64`（WARN 均为既有存档行号锚/体量/长行告警）。；- `ruby tools/sebas-process verify docs`（本卡改动四份文档 `m11-gate.md`、`gates.md`、`m11-agent-memory-layers.md`、 `14-roadmap.md`）：`conclusion=通过`、0 blocker / 0 must_fix；`CHANGELOG.md` 为流程固定件不纳入 400 行文档上限检查。；`ruby tools/anchors_extract.rb` + `ruby tools/sebas-process verify anchors`（全部 docs）：159 条锚点，跳过 67 条外部引用， `conclusion=通过`、0 blocker / 0 must_fix。；- 三平台 CI 口径：macOS 自托管腿自 2026-12-22 起暂停，`ci.yml` 矩阵仅 ubuntu/windows；PR #1212 必检为 `spec / ubuntu-latest`、`spec / windows-latest`、`ameba`、`verify`（含 docs/anchors、e2e static、verifier/final-verdict）； `release build` 在 PR CI skipped 属既有口径，本地 release 另行实测；macOS 未实测在下方披露。；PR #1212 CI（head `3bd3c88` / 本轮 CI run `51596793885`；Verify PR run `51596790940`）：changes、docs、verify、e2e static、 ameba、`spec / ubuntu-latest`（**3222 examples, 0 failures, 0 errors, 10 pending**，5:47）、`spec / windows-latest` 全部 success，verifier / final-verdict success；release build 在 PR CI skipped 属既有口径，本机 release 已实测。
## 未验证（诚实记录）
1. **真实模型巩固质量与敏感过滤命中率**：验收与既有 spec 全部使用脚本化 provider/确定性输出，未调用真实 LLM； 真实模型对中文/英文提示词的摘要质量、JSON/分节解析成功率与 USER 过滤命中率未实测。 2. **多会话 Agent 的巩固输入规模**：验收覆盖 1–2 个会话、小批量消息与 `input_char_limit` 小阈值截尾；未做 48k 字符上限、数百会话/长转录压测与耗时/内存测量。 3. **macOS 与 Linux 本机运行时 watch 粒度**：Windows 本机实测固定路径 gateway 的 note watch（既有 `memory_injection_e2e_spec.cr` 通过）+ 验收 spec 的确定性 `poll_once`；Linux 由 ubuntu CI 运行全部 spec 覆盖 （含验收 16 例，3222 examples 0 failures），但本机未直接跑 Linux/macOS；macOS 腿暂停，三平台事件粒度未单独实测。；4. **并发与强杀/掉电窗口**：未做并发手改与巩固写回的 OS 级竞争、进程强杀/断电下临时文件+rename 原子性实测； 进程内单线程 fiber 的事件循环与文件指纹保护已验。 5. **Unix 写回失败分支**：验收 E14 `write_failed` 的 Windows read-only USER.md 分支本机实测通过；Unix 目录只读分支本机未跑，由 ubuntu CI 全量 spec（3222 examples 0 failures，含验收 E14）执行通过。 6. **真实磁盘满/IO 错误与 `HISTORY.md` 写失败后的轮转恢复**：验收仅用目录占位注入追加失败；未模拟磁盘满/权限 恢复后的 HISTORY 继续追加行为。 7. **锚点竞态**：作为邻接回归执行 `segment_sealer_spec.cr` E6 通过（M11.6 共用封口过程），M11.3 本身不新增 段封口逻辑；未将其宣称为 M11.3 新实现。；8. **Web/TUI 与插件扩展面**：`memory.backend`/ContextBuilder/向量库、Web 面板与 TUI 记忆视图不在本期范围，未验。
## 发版口径与检查清单（M11.3）
- [x] M11.3 实现与文档 WP1–WP6（#956–#961）已合入（PR #1191 / #1193 / #1197 / #1199 / #1203 / #1206）； WP7 #962 本 PR #1212 提交验收证据。；[x] 契约 §6 E1–E18 逐项有证据或明确标注未验证；四条 No-Go 红线未复现。；[x] 标准四条本机等价命令通过；`ruby tools/check_docs.rb` FAIL=0；改动文档 `verify docs` 与 anchors 通过。；[x] PR #1212 CI 必检（ubuntu/windows spec、ameba、verify、docs、e2e static）全绿（run `51596793885`； Verify PR run `51596790940`）。；[ ] 独立 Verifier 终验 / Maintainer Go-No-Go。
- [x] M11.3–M11.8 各自验收段全部并入（2027-01-01 收口）；v0.9.0 仍以 M11 清零为准。；[ ] 未验证项在 release notes 披露（真实模型巩固质量、大数据量巩固、macOS/三平台 watch 粒度、并发强杀窗口等）； 不得宣称未实测项已验。
- [ ] v0.9.0 发版产物校验（sha256、裸容器 `sebas version`）随 release 流程执行。
## 判定
Implementer 侧自动化证据齐备：M11.3 七包实现与文档已合入，WP7 隔离实例验收 16 例全过（E1–E18 逐项映射 + 对照组 + 四条 No-Go 红线未复现），定向 70 例与邻接 95 例全过，标准四条（format/spec/ameba/release 本机等价）
通过；全量 spec 仅 4 项既有 Windows 基线失败/错误。未验证项已如实列出；**本记录不替代独立 Verifier 终验， 也不构成 Maintainer 的 Go 裁决**；PR #1212 CI 全绿，M11 其余子期清零与 v0.9.0 发版仍待收口。
---
# M11.4 workflow 运行回执通道验收段（WP5 #968 自动化证据汇编，2026-12-24）
> 期：M11 · v0.9.0；子期：M11.4；契约：[workflow-report-channel.md](../proposals/workflow-report-channel.md) §4–§6、§9。**执行与验收分离**：本段是 Implementer 侧隔离实例验收证据汇编（新增验收 spec + 既有 spec + CI），不是独立 Verifier 终验结论；终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。行版口径：2026-12-24，`feat/968` 分支（base `ae452747`，已含 #1214）；范围 M11.4 五包（#964–#968）、E1–E13、故障注入、对照组与四条 No-Go 红线。；- 包：WP1 #964 PR #1184 squash `c4590b1`；WP2 #965 PR #1188 squash `1fa43a7`；WP3 #966 PR #1194 squash `30695c8`；WP4 #967 PR #1196 squash `e7bf230`；WP5 #968 本 PR（#1222）。
## 环境与结果（2026-12-24，本机 Windows lane）
- 夹具：`spec/support/m11_4_acceptance_support.cr`（隔离临时目录、临时 SQLite、假渠道适配器、脚本化工具、恢复派发器时钟盒与 Gateway 装载实例；沿用 #962/#1214 `-Wl,--no-export-dynamic` Linux 链接注解）；验收 spec：`spec/acceptance/m11_4_report_e2e_acceptance_spec.cr`（18 例）与 `spec/acceptance/m11_4_report_fault_acceptance_spec.cr`（5 例）。；验收命令 `crystal spec spec/acceptance/m11_4_report_e2e_acceptance_spec.cr spec/acceptance/m11_4_report_fault_acceptance_spec.cr` → **23 examples, 0 failures, 0 errors, 0 pending**；定向 M11.4 既有 + 验收 + 对照组（11 文件）→ **111 examples, 0 failures, 0 errors, 0 pending**。；- 全量 `crystal spec` → **3291 examples, 2 failures, 2 errors, 11 pending**（4:11）；4 项均为既有 Windows 环境基线：`tui_cli_spec.cr:131` 残留 discovery 端口、`runner_wp5_spec.cr:37` watchdog、`plugin_lifecycle_spec.cr:216/360` symlink 权限；与 base 一致，CI 两平台另行核对。
## 契约 §6 E1–E13 验收口径对照
| # | 条目 | 状态 | 证据（隔离实例 / spec / 输出摘要） |
|---|---|---|---|
| E1 | 无 `report` 块行为零变化 | 实测通过 | 解析 report=nil 且 Validator 不调账号解析器；Engine done 账本仅 `run.start/action.start/action.done/run.done`、adapter 0 发送、无 report.* |
| E2 | `on` 含 done 恰一封；缺省不含 done 不出站 | 实测通过（Engine 驱动） | Gateway 装载 cron workflow，`Engine#start` 驱动 done → adapter 1 封、七变量渲染、幂等键 `report:evt-m114-e2:done`、账本 requested/sent；缺省 `on=[failed,stopped]` done 无发送；**不宣称 cron 自动 fire（#952）** |
| E3 | 无活动恢复记录的 failed 立即回执 | 实测通过 | permanent / `recovery.enabled=false` / unclassified / 未装配恢复挂钩四组均 adapter 1 failed、action/error 渲染、账本 requested/sent；`on` 不含 failed 无发送无 report.* |
| E4 | 有活动恢复记录暂缓；Attempt done 收口恰一封 done | 实测通过 | 原 run failed 账本无 report.*、adapter 0；Attempt done 仍暂缓；收口后 adapter 1 done（run=Attempt）、账本 requested/sent、恢复记录清空；重扫不双发 |
| E5 | needs_attention / waiting_user 无回执；用户收口恰一封；stopped 映射 | 实测通过 | needs_attention 两轮重试后 skip → 1 封 failed（action/error/run=Attempt），重复 skip 409 不重发；waiting_user skip → 1 封 failed；最近 Run stopped 的 cancel/superseded → 1 封 stopped |
| E6 | `/stop` 无活动恢复记录立即报 stopped | 实测通过 | 取消标记后 run_sync → task stopped、adapter 1 stopped、账本含 `run.cancelled/report.requested/report.sent`、无恢复记录 |
| E7 | 同一事件同一状态不双发；不同状态各至多一封 | 实测通过 | 同 run 二次调用屏障不重发；replay 同 event/status 命中 `tool-send:report:evt-idem:done` adapter 仍 1；failed 状态新键发 1 次；requested-only 屏障不补发 |
| E8 | 七变量模板、未知占位保留、error 截断 500 | 实测通过 | failed 输出 `wf/run/status/action/error(500)/evt/src` 全量匹配、`${trigger.nope}` 原样保留；done 时 action/error 为空；账本 requested/sent |
| E9 | 出站失败只落 report.failed、不重试、不改终态/恢复状态 | 实测通过 | no_adapter → error_code=no_adapter；发送失败 → attempts=1/sends=0；hook deny → interrupted；preflight stub → preflight_denied；intent 未知态 → interrupted/attempts=0；均终态与恢复记录不变，重复调用被屏障拦截 |
| E10 | 装载期/写命令/热更新 fail-closed 同口径 | 实测通过 | Parser 拒非 mapping/未知键/on 非闭集/空/重复；Validator 拒未配置 channel/account、空 peer/template、超 4000 字符并定位字段；Gateway IPC create/update 400 不落盘/保留原文件；WorkflowReloader 非法同 id 保留旧注册、新 id 跳过 |
| E11 | 账本三事件与载荷边界 | 实测通过 | 成功 requested+sent、失败 requested+failed；键集 `{account,channel,idempotency_key,status}`（failed 加 `error_code`）；载荷 JSON 不含正文、目标地址、凭据、peer/content 字段 |
| E12 | 回执复用 `message.sending` hook，不经 L3 审批 | 实测通过 | rewrite 后出站正文为改写值、账本 sent；deny 后 adapter 0、账本 requested/failed、终态 done 不变；`message.send` side_effect=NetWrite（非 Irreversible，无审批中心参与） |
| E13 | 文档同步 | 实测通过 | spec 07 §7.3 幂等键、§7.6 字段表/说明段/七变量与三事件、示例 `examples/workflows/report-on-failure.yaml` 解析且 Validator 通过；`check_docs`/`verify docs`/anchors 见下 |

## 故障注入与对照组
- 故障注入：终态落库后回执前强杀（关闭 store 模拟进程死亡，重启 `resume_interrupted=0`、adapter 0、账本无 report.*，即时丢失窗口不补发）；`report.requested` 后强杀（trigger 中止 report.sent/failed → adapter 1、账本仅 requested，解除后重扫不补发）；收口落库前强杀（Attempt done 未收口关闭 store，重启新 Dispatcher 重扫恰 1 封 done 并完成收口）；收口落库前中止/落库后强杀（trigger 中止 `complete_run_recovery` → 回执已发、记录仍 claimed，解除后补收口不双发；落库后重启 0 发送、report.sent 仍 1）；`intent` 未知态（attempts=0、report.failed error_code=interrupted、终态不变、重复调用不重发）。；对照组：无 report 存量 workflow（E1）；手写 `message.send` + `task.end` hook（adapter 1 封手写消息、`task.end` 观察到、账本无 report.*）；手工 `runs.replay` + 恢复收口（Attempt done 暂缓、收口后恰 1 封 done）；恢复派发 E4/E5；`NotificationDelivery` 由 `spec/orchestration/delivery_spec.cr` 定向全过。
## 标准四条与 CI
- `crystal tool format --check` exit 0；ameba `bin/ameba.exe` **913 inspected, 0 failures**；release build exit 0（155.3s，产物 11,025,920 字节，`sebas 0.8.0 (ae4527474a45)`，3 条既有告警）。；文档：`ruby tools/check_docs.rb` **FAIL 0，WARN 64**（无新增）；`verify docs` 通过（0 blocker / 0 must_fix）；anchors 157 条、跳过 70 外部引用通过；CI：run `51630748262`（head `bcacc0a`）全绿——changes / docs / verify / e2e static / ameba、`spec / ubuntu-latest` 3296 examples 0 failures 0 errors 10 pending、`spec / windows-latest` 3291 examples 0 failures 0 errors 11 pending；Verify PR run `51630742501` verifier / final-verdict pass；release build 在 PR CI skipped 属既有口径，本机 release 已实测；mergeStateStatus=CLEAN。
## No-Go 红线复核（四条）
| # | 红线 | 结论 | 证据 |
|---|---|---|---|
| 1 | 有活动恢复记录时发出回执 | 未复现 | E4/E5：retry_wait/needs_attention/waiting_user 期间 adapter 0、原/Attempt failed 账本无 report.*；仅收口后恰一封 |
| 2 | 同一事件同一状态双发 | 未复现 | E7：同 run 二次调用、replay 同 event/status、requested-only 屏障均不重发；不同状态各至多一封 |
| 3 | 无 `report` 块的 workflow 行为变化 | 未复现 | E1：解析/校验不调账号解析器；执行账本、发送、终态与既有完全一致；对照组手写 message.send 与 task.end hook 不回归 |
| 4 | 回执改变 run 终态或恢复记录状态 | 未复现 | E3/E9/E12：no_adapter/发送失败/hook deny/preflight/intent 均只落 report.failed，task 终态与恢复记录不变；收口前中止回执已发但记录仍 claimed，重扫补收口 |
## 未验证（诚实记录）
- 真实渠道适配器出站（email/wecom/lark 真机）未实测；本机全部用假渠道适配器；真实渠道 `report.sent` 由既有 M11.4 单元/集成 spec 覆盖（`report_delivery_spec.cr` 等），不宣称真机可用。；cron 触发器在运行中 gateway 不 fire（#952 未修复）：E2 仅在 spec 内驱动 Engine，不宣称 cron 自动回执可用。；- macOS 自托管腿暂停（CI 矩阵 ubuntu/windows）；Linux 本机未直接运行，由 CI spec 覆盖。；真实高并发、多进程强杀窗口与网络超时未压测；故障注入用 SQLite trigger/关闭重开 store 模拟确定性崩溃窗口，未做 OS 级 kill -9 压测。；- E13 以文档断言 + `check_docs`/`verify docs`/anchors 为证据，未人读逐句；`docs/design/proposals/` 未改（非目标）。
## 发版口径与检查清单（M11.4）
- [x] M11.4 WP1–WP4 #964–#967 已合入（PR #1184/#1188/#1194/#1196）；WP5 #968 本 PR（#1222）提交验收证据；契约 §6 E1–E13 逐项有证据或标注未验证；四条 No-Go 红线未复现；标准四条本机等价通过；`check_docs` FAIL=0；改动文档 `verify docs` 与 anchors 通过。；[x] PR #1222 CI 必检全绿（run `51630748262`，被验 head `bcacc0a`）；[ ] 独立 Verifier 终验 / Maintainer Go-No-Go；[x] M11.5/M11.6/M11.8 验收段已并入（2027-01-01 收口）；v0.9.0 仍以 M11 清零为准；[ ] 未验证项在 release notes 披露；[ ] v0.9.0 发版产物校验随 release 流程执行。
## 判定
Implementer 侧自动化证据齐备：M11.4 WP1–WP4 已合入，WP5 隔离实例验收 23 例、定向 111 例全过，E1–E13 逐项映射，四条 No-Go 红线未复现，标准四条本机等价通过，未验证项如实列出；**本记录不替代独立 Verifier 终验，也不构成 Maintainer Go 裁决**；PR CI 与 M11 其余子期清零待收口。
---
# M11.5 transcript 全文检索验收段（WP6 #976 自动化证据汇编，2026-12-24）
> 期：M11 · v0.9.0；子期：M11.5；契约：[transcript-full-text-search.md](../proposals/transcript-full-text-search.md) §4–§6、§9。**执行与验收分离**：本段是 Implementer 侧隔离实例验收证据汇编（新增验收 spec + 既有 spec + CI），不是独立 Verifier 终验结论；终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。行版口径：2026-12-24，`feat/976` 分支（base `dfad1b3e`，已含 #968）；范围 M11.5 六包（#971–#976）、E1–E16、故障注入、性能基线、对照组与五条 No-Go 红线。；- 包：WP1 #971 PR #1202 squash `fcc8b54`；WP2 #972 PR #1207 squash `8579b07`；WP3 #973 PR #1208 squash `c98373a`；WP4 #974 PR #1209 squash `b4c2432`；WP5 #975 PR #1211 squash `4a9a828`；WP6 #976 本 PR（#1223）。
## 环境与结果（2026-12-24，本机 Windows lane）
- 夹具：`spec/support/m11_5_acceptance_support.cr`（隔离临时目录、临时 SQLite、管理面 IPC/HTTP 双端、Gateway 装载实例、可推进单调时钟；沿用 `-Wl,--no-export-dynamic` Linux 链接注解）；验收 spec：`m11_5_transcript_search_e2e_acceptance_spec.cr`（13 例）、`..._fault_acceptance_spec.cr`（4 例）、`..._perf_acceptance_spec.cr`（1 例）。；验收命令（3 文件）→ **18 examples, 0 failures, 0 errors, 0 pending**（31.6s，含性能基线）；定向 M11.5 既有 + 验收 + 对照组（17 文件）→ **142 examples, 0 failures, 0 errors, 1 pending**（pending 为既有 Windows symlink 权限用例）。；- 全量 `crystal spec` → **3309 examples, 2 failures, 2 errors, 11 pending**（4:42）；4 项均为既有 Windows 环境基线：`tui_cli_spec.cr:131` 残留 discovery 端口、`runner_wp5_spec.cr:37` watchdog、`plugin_lifecycle_spec.cr:216/360` symlink 权限；与 base 一致，CI 两平台另行核对。；性能基线（E15，本机 Windows，100,000 行 transcripts、90,000 行入索引、500 行/批、事务预算 50ms、批间让出 20ms，p95 100 次采样）：存量回填 200 批 / 1.65s，单批持连接 p95 13.82ms / max 28.6ms；后台追平（Gateway/Indexer 默认周期）6.137s；常见词 `commonword` 全局检索 p95 202.56ms、目标会话范围检索 p95 123.50ms；DB 文件 34.4MB。；- **达标口径**：本机基线单批 max 28.6ms 满足契约 ≤50ms 目标、查询 p95 202.56/123.50ms；跨平台 CI runner 冷启动抖动实测单批 max ubuntu 70.2ms / windows 225.2ms（未达 50ms 硬目标，如实记录），自动化验收 spec 以 60 次采样断言单批 p95≤100ms / max≤500ms、查询 p95≤1000ms；未测：十万行以上、macOS/真实高并发、turn 与回填竞争分布。
## 契约 §6 E1–E16 验收口径对照
| # | 条目 | 状态 | 证据（隔离实例 / spec / 输出摘要） |
|---|---|---|---|
| E1 | append 路径零变化 | 实测通过 | 索引器未启动时 append 后立即检索空、cursor v0/id0、session 索引 0；transcripts 行、JSONL 行、`transcript.appended` 载荷逐项一致 |
| E2 | 增量与角色闭集 | 实测通过 | 20ms 周期索引器：user/agent 行命中、tool/compaction/system/assistant 不命中、body 为 `normalize_body`；后续 append 增量命中，计数 3 |
| E3 | 存量回填不阻塞启动/写入 | 实测通过（Engine 驱动） | Gateway 预置 1501 行各 role，`run` <3s 且 cursor<max；回填期间 append <3s 无 checkout_timeout；追平后 1002 条索引（1001 seed + live），首/尾/live 命中，跳过角色不命中 |
| E4 | 回填中途强杀断点续跑 | 实测通过（确定性崩溃窗口） | 1000 行先提交 3 批（cursor=300、200 索引）后关闭 store 模拟进程死亡；重开新 Store/Indexer 从游标续跑 700 行，索引 900=user/agent 行数、重复 0、全量可检索、再 drain 0 |
| E5 | 批原子性与连续失败退避 | 实测通过 | trigger 中止 cursor 写入：整批回滚、索引 0、cursor 0、只 WARN、失败计数 1；解除后重试成功；3 次失败后 10→20→40→50ms 封顶、退避期内不查库无 WARN，成功后失败计数/退避清零 |
| E6 | 中文检索与查询字面化 | 实测通过 | `北京` 命中；`北京开会` 只命中相邻句；中英混排/单字/大小写；引号/OR/*/括号/冒号按字面不报错；空/纯标点规范化空且关闭连接不查库 |
| E7 | 模型侧范围 | 实测通过 | S1 内检索只命中 S1、S2 独有词不可见；fork_child 只命中自身；跨会话 `session_key` → `scope_denied`；同会话参数与默认工具面 Executor 端到端通过 |
| E8 | memory 收敛 | 实测通过 | transcript-only 词 `memory.search` 返回 `(no results)`、显式 kind=session 拒收；kind=memory 结果不变；`memory.save` kind=session 拒收不写 memo/index；同 key memory 写入不删除 session 索引 |
| E9 | 工具面不变项 | 实测通过 | reception `READ_ONLY_TOOLS=["session.read"]`；fork `DEFAULT_READ_ONLY=["memory.search","session.read"]`，显式声明才可获 session.search；workflow KNOWN_TOOLS 无 session.search 且校验 unknown tool；默认工具面注册只读 Safe/Low/ReadOnly |
| E10 | 管理面 sessions.search | 实测通过 | 全局/session_key/agent_id/交集范围正确；cursor/session_kind/session_status/source 齐全、无 sessions 行状态 null；source 与 sessions.read 同形；IPC/HTTP 同形；非法参数 400 error_response；HTTP 无/错 token 401、IPC 无 token 拒绝；只读无表变更/无 transcript.appended |
| E11 | 真值校验与伪造索引行 | 实测通过 | 不存在 id/他会话键/畸形键/坏 id 四条伪造行均丢弃并留对应 WARN（scoped/global 均测）；真实行正常返回且无 WARN；伪造行保留在表中但不可见 |
| E12 | 删除同步与 GC | 实测通过 | archive_confirm=false 不删；trigger 中止 archived_path 更新→GC 0、错误日志、transcripts 与索引保留、archived_path 仍 nil；解除后 GC 1 同事务清 transcripts 与该会话索引，他会话与 memory 行保留 |
| E13 | 摘录与来源标记 | 实测通过 | 模型侧与 sessions.search：首命中短语居中 300 字符窗口、两侧 `…`、头部/短正文/尾部、CJK 短语；来源标记与 session.read/sessions.read 同形（`source` 字段相等） |
| E14 | 生命周期 | 实测通过 | Gateway 构造未启动；run 后 running=true/gen=1；append 后命中；`config.reload` accepted、实例同一、running=true/gen=1（单 fiber）；shutdown 后 running=false |
| E15 | 性能基线 | 实测通过（本机基线；CI runner 冷启动超 50ms 已记录） | 见上「环境与结果」：本机单批 p95 13.82ms / max 28.6ms ≤50ms；全局 p95 202.56ms、会话 p95 123.50ms；后台追平 6.137s；CI 首轮单批 max ubuntu 70.2ms / windows 225.2ms（共享 runner 抖动），验收 spec 阈值 p95 批≤100ms / max 批≤500ms / 查询 p95≤1000ms；更大规模/真实并发未测 |
| E16 | 文档同步 | 实测通过 | 验收 E16 断言 spec 06/09/13、agent-memory-layers 衔接、提案 §11、README 与 CHANGELOG；`check_docs` FAIL=0、`verify docs` 与 anchors 见下 |

## 故障注入与对照组
- 故障注入：回填中途强杀（E4，关闭重开 store 模拟进程死亡）；批内失败/连续失败退避（E5，SQLite trigger 中止 cursor 写入 + 假时钟）；GC 事务回滚（E12，trigger 中止 archived_path 更新）；伪造索引行（E11，四条伪造行 + WARN 捕获）。；对照组：`session.read` / `session.topics` / `session.topic_read`（含 sealed 段真实路径）、`memory.search`（kind=memory）、`sessions.list` / `sessions.read` IPC、归档与 GC（E12）均不回归；`session.search` 自身与既有工具面并存。
## 标准四条与 CI
- `crystal tool format --check` exit 0；ameba `bin/ameba.exe` **917 inspected, 0 failures**；release build exit 0（157.7s，产物 11,025,920 字节，`sebas 0.8.0 (dfad1b3ebafb)`，3 条既有告警）；全量 spec 见上。；文档：`ruby tools/check_docs.rb` **FAIL 0，WARN 64**（无新增；m11-gate 400 行）；`verify docs` 通过（0 blocker / 0 must_fix）；anchors 157 条、跳过 70 外部引用通过；CI：run `51640761095`（head `12dda78`）全绿——changes / docs / verify / e2e static / ameba、`spec / ubuntu-latest` 3314 examples 0 failures 0 errors 10 pending、`spec / windows-latest` 3309 examples 0 failures 0 errors 11 pending；Verify PR run `51640754983` verifier / final-verdict pass；release build 在 PR CI skipped 属既有口径（本机已实测）；mergeStateStatus=CLEAN。
## No-Go 红线复核（五条）
| # | 红线 | 结论 | 证据 |
|---|---|---|---|
| 1 | 模型侧命中当前会话以外的行 | 未复现 | E7：S1/S2/fork 隔离与 `scope_denied`；Store 层范围过滤用 substr 等值 + 真值校验，E11 伪造跨会话键丢弃并 WARN |
| 2 | `memory.search` 命中会话行 | 未复现 | E8：默认排除 session、显式 kind=session 拒收、memory.save 拒收 session 且同 key 不删索引 |
| 3 | 回填阻塞启动或 turn 写入 | 未复现 | E3：Gateway `run` <3s、cursor<max、回填中 append <3s 无 checkout_timeout；E15 单批 max 28.6ms ≤50ms 且批间让出 20ms |
| 4 | 重启后索引行重复或遗漏 | 未复现 | E4：强杀窗口后重启从游标续跑，900 行=user/agent 数、重复 0、再 drain 0；E5 整批回滚/重试无重复 |
| 5 | GC 后索引残留 | 未复现 | E12：archive_confirm=false 与事务回滚均保留；正常 GC 同事务删 transcripts 与该会话索引，prefix 计数 0、他会话/记忆保留 |
## 未验证（诚实记录）
- 十万行以上规模、真实高并发 turn 与回填连接竞争分布、真实 OS 级 kill -9 压测（E4 用关闭重开 store 模拟确定性崩溃窗口）、三平台 libsqlite3 unicode61 折叠差异、macOS 自托管腿暂停（CI 矩阵 ubuntu/windows）、sebas-web 界面均未验证。；性能数字仅本机 Windows lane 样本；CI 两平台仅以验收 spec 阈值（50ms/500ms/500ms）复核，不代表所有硬件；E15 真实后台回填与检索并发未压测。；- E16 以文档断言 + `check_docs`/`verify docs`/anchors 为证据，未人读逐句；`docs/design/proposals/` 未改（非目标）。
## 发版口径与检查清单（M11.5）
- [x] M11.5 WP1–WP5 #971–#975 已合入（PR #1202/#1207/#1208/#1209/#1211）；WP6 #976 本 PR（#1223）提交验收证据；契约 §6 E1–E16 逐项有证据或标注未验证；五条 No-Go 红线未复现；标准四条本机等价通过；`check_docs` FAIL=0；改动文档 `verify docs` 与 anchors 通过。；[x] PR #1223 CI 必检全绿（run `51640761095`，被验 head `12dda78`）；[ ] 独立 Verifier 终验 / Maintainer Go-No-Go；[x] M11.6/M11.8 验收段已并入（2027-01-01 收口）；v0.9.0 仍以 M11 清零为准；[ ] 未验证项在 release notes 披露；[ ] v0.9.0 发版产物校验随 release 流程执行。
## 判定
Implementer 侧自动化证据齐备：M11.5 WP1–WP5 已合入，WP6 隔离实例验收 18 例、定向 142 例全过，E1–E16 逐项映射，五条 No-Go 红线未复现，标准四条本机等价通过，未验证项如实列出；**本记录不替代独立 Verifier 终验，也不构成 Maintainer Go 裁决**；PR CI 与 M11 其余子期清零待收口。
---
# M11.6 compaction token 触发验收段（WP5 #984 自动化证据汇编，2026-12-24）
> 期：M11 · v0.9.0；子期：M11.6；契约：[compaction-token-trigger.md](../proposals/compaction-token-trigger.md) §4–§6、§9。**执行与验收分离**：本段是 Implementer 侧隔离实例验收证据汇编（新增验收 spec + 既有 spec + CI），不是独立 Verifier 终验结论；终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。行版口径：2026-12-24，`feat/984` 分支（base `65e3fb46`，已含 #976）；范围 M11.6 五包（#980–#984）、E1–E15、故障注入、延迟/频率观测、对照组与四条 No-Go 红线。；- 包：WP1 #980 PR #1185 squash `f374e82`；WP2 #981 PR #1195 squash `1fc4e04`；WP3 #982 PR #1210 squash `865454d`；WP4 #983 PR #1217 squash `5fd86f5`；WP5 #984 本 PR（#1224）。
## 环境与结果（2026-12-24，本机 Windows lane）
- 夹具：`spec/support/m11_6_acceptance_support.cr`（隔离临时目录/SQLite、确定性 `M116Provider`、固定/阻塞/失败压缩器桩、Gateway 实例、本地回环假 SMTP 与 IPC；沿用 `-Wl,--no-export-dynamic` Linux 链接注解）；验收 spec：`m11_6_compaction_token_e2e_acceptance_spec.cr`（12 例）、`..._fault_acceptance_spec.cr`（4 例）、`..._measure_acceptance_spec.cr`（1 例）。；验收命令（3 文件）→ **17 examples, 0 failures, 0 errors, 0 pending**（2.15s）；定向 M11.6 既有 + 验收 + 对照组（24 文件）→ **156 examples, 0 failures, 0 errors, 1 pending**（pending 为既有 Windows symlink 权限用例）。；- 全量 `crystal spec` → **3326 examples, 2 failures, 2 errors, 11 pending**（4:43）；4 项均为既有 Windows 环境基线：`tui_cli_spec.cr:131` 残留 discovery 端口、`runner_wp5_spec.cr:37` watchdog、`plugin_lifecycle_spec.cr:216/360` symlink 权限；与 base 一致，CI 两平台另行核对。；延迟与封口频率观测（确定性桩，本机 Windows，10 轮连续对话，`threshold_tokens=20` / `min_tokens=1` / 压缩器延迟 20ms，样本为确定性 provider 非真实网络）：触发压缩组首响平均 **22.20ms**（max 22.79ms），无触发对照组平均 **0.99ms**，差 **+21.20ms**（turn 总时长差 +21.31ms，接近注入的 20ms 压缩延迟 + 固定开销）；封口频率 **9/10 轮**（首轮 open 仅一条不触发，之后每轮一次；compaction=9、sealed=9），关闭组 0 次。默认阈值 25600 下真实长对话封口频率与真实 provider 压缩耗时**未测**（见未验证）。
## 契约 §6 E1–E15 验收口径对照
| # | 条目 | 状态 | 证据（隔离实例 / spec / 输出摘要） |
|---|---|---|---|
| E1 | 触发封口 | 实测通过 | 低阈值两轮对话：第二轮边界触发；compaction 请求 1 次；`session_topic_segments` 新增 1 sealed（摘要=token 摘要）与 1 open，open 首条=触发消息 id，会话 active |
| E2 | 保留触发消息 | 实测通过 | 压缩 prompt 含 hello one/turn-reply、不含 trigger message；该 turn 首轮请求 = system + 摘要列表（含新段）+ open 段触发消息，旧原文不进 open |
| E3 | 不触发四情形 | 实测通过 | 低于阈值 / `enabled=false` / open 仅一条 / 可封部分 < `min_tokens` 各自 0 compaction、0 sealed，首轮消息与对照组逐项一致 |
| E4 | fork_child 不触发 | 实测通过 | fork_child 会话两轮：compaction 0、sealed 空、无 open、首轮仅 system+原文、turn done |
| E5 | 失败不阻塞 | 实测通过（故障注入） | provider 报错与空摘要两路：turn done、回复 turn-reply、段保持 open、无摘要、会话 active；直接 `SegmentSealer` 失败仅 `compact.before`、无 `compact.after`、异常上抛 |
| E6 | 锚点竞态 | 实测通过（故障注入） | 闲置压缩在途（阻塞桩）时新消息命中 token 路径：token 先提交、闲置 `SealConflict` 返回 0；恰 1 条摘要、sealed.last=trigger_id-1、open.first=sealed.last+1、active、compaction 1 次 |
| E7 | 每轮至多一次 | 实测通过（故障注入） | 大 SOUL system 前缀使封口后仍超阈值：本 turn 只封 1 次、记 warn `prefix still over threshold after seal`、open 首条=触发消息、turn done |
| E8 | 配置继承与校验 | 实测通过 | 默认 true/0.8/32000/25600；gateway→models→agent 逐字段覆盖（main 100000/other 25000/tuned 50000）；显式 threshold 优先（700/500）；非法 ratio/context_window/threshold/models 与空模型键拒绝；AMF 映射与未知字段拒绝 |
| E9 | 校准 | 实测通过 | Samples 3000/1000→3.0、0.2→0.5、10→4.0；Gateway 首轮 usage=3× 后下一 turn 按 ×3 触发封口（无样本对照同阈值不触发）；模型不一致按无样本 |
| E10 | 样本不采用 | 实测通过 | 首轮失败、usage 缺失、备用模型接棒（ResilientProvider fallback_count>0）均不更新样本；工具轮/模型不一致/估算 0/total 缺失被 `record` 拒绝；旧有效样本保留 |
| E11 | usage 出口独立于 TUI | 实测通过 | 仅 `on_usage`（无 metrics_sink）走流式并收到 round=1/model/usage；两者都未装配保持非流式 `complete-reply`；回调异常隔离（既有 spec 覆盖） |
| E12 | 工具轮不入样本 | 实测通过 | 含 3 轮工具调用的 turn：stream 4 次，样本仅首轮 ratio=3.0，无封口、turn done |
| E13 | 热更新 | 实测通过 | 实际写 config 文件 + `trigger_reload`（accepted）：ratio 0.9→0.0001 后下一 turn 阈值 90000→10 并触发封口，无需重启；无重启 open 首条=触发消息 |
| E14 | 既有路径回归 | 实测通过 | 闲置封口（scan_once=1、控制摘要、dormant、open nil）；`/new`（sealed segment 回执、摘要落段、open 首条=last+1）；归档封口（compaction 1 次、compaction 行含摘要、archived）；三旧估算入口与 TokenEstimate 同值 |
| E15 | 文档同步 | 实测通过 | 验收 E15 断言 spec 06/13、M4x 生命周期图、M11.3 衔接、提案 §11、README 与 CHANGELOG；`check_docs` FAIL=0、`verify docs`/anchors 见下 |

## 故障注入与对照组
- 故障注入：压缩器失败/空摘要（E5，provider 报错 + 空摘要 + 直接 SegmentSealer hook 捕获）；锚点竞态（E6，闲置阻塞压缩器在途 + 新消息命中 token）；封口后仍超阈值（E7，大 system 前缀 + warn 捕获）；热更新中途变更阈值（当前 turn 用判定快照完成，下一 turn 用新阈值；非法热更新被拒且旧配置保留）。；对照组：闲置封口、`/new`、归档封口、`session.read` / `session.topics` / `session.topic_read`、`sessions.list` / `sessions.read`、`memory.search` 均不回归；M11.7 run 终态封口既有 spec 纳入定向集合交叉核对。
## 标准四条与 CI
- `crystal tool format --check` exit 0；ameba `bin/ameba.exe` **921 inspected, 0 failures**；release build exit 0（154.3s，产物 11,025,920 字节，`sebas 0.8.0 (65e3fb46c592)`，3 条既有告警）；全量 spec 见上。；文档：`ruby tools/check_docs.rb` **FAIL 0，WARN 64**（无新增；m11-gate 400 行）；`verify docs` 通过（0 blocker / 0 must_fix）；anchors 157 条、跳过 70 外部引用通过；CI：run `51646646533`（head `de32ea1`）全绿——changes / docs / verify / e2e static / ameba、`spec / ubuntu-latest` 3331 examples 0 failures 0 errors 10 pending、`spec / windows-latest` 3326 examples 0 failures 0 errors 11 pending；Verify PR run `51646642251` verifier / final-verdict pass；release build 在 PR CI skipped 属既有口径（本机已实测）；mergeStateStatus=CLEAN。
## No-Go 红线复核（四条）
| # | 红线 | 结论 | 证据 |
|---|---|---|---|
| 1 | 触发消息被封进摘要 | 未复现 | E1/E2：压缩 prompt 不含 trigger message、摘要输入仅 [open.first, anchor]；open 首条=触发消息 id；E6/E13 同样保留 |
| 2 | 失败阻塞 turn | 未复现 | E5：provider 报错/空摘要/直接 SegmentSealer 失败均段保持 open、turn done、回复不变、无 compact.after |
| 3 | 竞态下落两条摘要或段出现空洞 | 未复现 | E6：闲置与 token 竞争仅 token 摘要 1 条、SealConflict 后到者不落摘要；sealed.last+1=open.first；active |
| 4 | 未装配 usage 出口时请求路径改变 | 未复现 | E11：仅 on_usage 走流式并回调；两者都未装配保持非流式 complete；回调异常仅 warn；E10 失败/缺失/fallback 不写样本 |
## 未验证（诚实记录）
- 真实 provider tokenizer 与启发式比值分布、真实网络首响延迟与压缩耗时、默认阈值 25600 下真实长对话封口频率、大窗口模型默认窗口行为、并发 turn 与压缩竞争分布均未实测；E15 延迟/频率仅确定性桩本机样本（非真实网络/真实模型）。；真实 OS 级并发/多进程压测、macOS 自托管腿暂停（CI 矩阵 ubuntu/windows）、sebas-web 界面未验证；`memory.window` 计数截尾先于 token 判定为既有行为，未改。；- E15 文档同步以断言 + `check_docs`/`verify docs`/anchors 为证据，未人读逐句；`docs/design/proposals/` 未改（非目标）。
## 发版口径与检查清单（M11.6）
- [x] M11.6 WP1–WP4 #980–#983 已合入（PR #1185/#1195/#1210/#1217）；WP5 #984 本 PR（#1224）提交验收证据；契约 §6 E1–E15 逐项有证据或标注未验证；四条 No-Go 红线未复现；标准四条本机等价通过；`check_docs` FAIL=0；改动文档 `verify docs` 与 anchors 通过。；[x] PR #1224 CI 必检全绿（run `51646646533`，被验 head `de32ea1`）；[ ] 独立 Verifier 终验 / Maintainer Go-No-Go；[x] M11.8 验收段已并入（2027-01-01 收口）；v0.9.0 仍以 M11 清零为准；[ ] 未验证项在 release notes 披露；[ ] v0.9.0 发版产物校验随 release 流程执行。
## 判定
Implementer 侧自动化证据齐备：M11.6 WP1–WP4 已合入，WP5 隔离实例验收 17 例、定向 156 例全过，E1–E15 逐项映射，四条 No-Go 红线未复现，标准四条本机等价通过，未验证项如实列出；**本记录不替代独立 Verifier 终验，也不构成 Maintainer Go 裁决**；PR CI 与 M11 其余子期清零待收口。
---
# M11.7 无人值守 run 终态封口验收段（WP4 任务包 #1214 子项 B 自动化证据汇编，2026-12-24）
> 期：M11 · v0.9.0；子期：M11.7；契约：[compaction-run-terminal-seal.md](../proposals/compaction-run-terminal-seal.md) §6、§7、§9、§11。**执行与验收分离**：本段是 Implementer 侧隔离实例验收证据汇编（新增验收 spec + 既有 spec + CI），不是独立 Verifier 终验结论；终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。行版口径：2026-12-24，`feat/1214` 分支（base `3a41cced`，已含 #1213）；范围 M11.7 三卡（#993/#1213/#1214）、E1–E18、故障注入、对照组与五条 No-Go 红线。；- 包：WP1 #993 PR #1175 squash `c9d81fbf`；WP2 任务包 #1213 PR #1218 squash `3a41cced`；WP4 任务包 #1214 本 PR（#1221，squash 本 PR）。
## 环境与结果（2026-12-24，本机 Windows lane）
- 夹具：`spec/support/m11_7_acceptance_support.cr`（隔离临时目录、临时 SQLite、本地回环 HTTP 端口 0、脚本化 provider/确定性压缩器桩、直接 Engine harness、观察型 hook dispatch；沿用 #962 `-Wl,--no-export-dynamic` Linux 链接注解）；验收 spec `spec/acceptance/m11_7_terminal_seal_e2e_acceptance_spec.cr`（15 例）与 `spec/acceptance/m11_7_terminal_seal_fault_acceptance_spec.cr`（8 例）。；- 验收命令 `crystal spec spec/acceptance/m11_7_terminal_seal_e2e_acceptance_spec.cr spec/acceptance/m11_7_terminal_seal_fault_acceptance_spec.cr` → **23 examples, 0 failures, 0 errors, 0 pending**（5.67s）；定向「M11.7 既有 + 验收 + 对照组」命令（两个验收 spec、`spec/orchestration/compaction_run_end_spec.cr`、`run_end_registration_spec.cr`、`run_end_terminal_paths_spec.cr`、`spec/platform/cli/run_end_compaction_gateway_spec.cr`、`spec/sessions/compaction/run_terminal_sealer_spec.cr`、`segment_sealer_spec.cr`、`idle_sealer_spec.cr`、`spec/sessions/compaction_archive_spec.cr`、`spec/platform/cli/new_command_spec.cr`、`spec/orchestration/run_replay_spec.cr`、`spec/tools/topic_tools_spec.cr`、`spec/admin/sessions_source_projection_spec.cr`、`session_query_spec.cr`）→ **120 examples, 0 failures, 0 errors, 0 pending**（9.98s）。；全量 `crystal spec` → **3268 examples, 0 failures, 0 errors, 10 pending**（3:57 minutes；10 pending 为既有真机/日历等待项；本机无失败/错误）；确定性桩实测（非真实 LLM）：连续 3 run 每段 1 行共 3 段，总 33.1ms（11.3 / 10.9 / 10.9ms）；并发 2 run 先终态封 1 段含 2 行、后终态 `no_open_segment`，12.8ms；终态后晚到回写由下一次登记段覆盖，最终 2 段 4 行。
## 契约 §6 E1–E18 验收口径对照
| # | 条目 | 状态 | 证据（隔离实例 / spec / 输出摘要） |
|---|---|---|---|
| E1 | cron run 终态 done 封口 | 实测通过 | Gateway cron workflow（fork 写 join.report）`Engine#start` → done、sealed 1 摘要 `M117 E1 摘要`、锚点=转写尾、open nil、sessions 行 dormant；`run_end_compaction_gateway_spec.cr` |
| E2 | webhook 经 `POST /hooks/<name>` 同形封口 | 实测通过 | 本地回环 `POST /hooks/m117-e2` → 202；hook 会话 `agent:main:hooks:webhook:m117-e2` sealed 1 摘要/锚点同 E1；`run_end_registration_spec.cr` |
| E3 | done/failed/stopped 各封口恰一次 | 实测通过 | done 同 E1；failed：fork 后 `memory.save kind=session` 失败 → run failed、sealed 1、provider 1、账本 `action.failed`；stopped：直接 Engine 取消动作间 → task stopped、sealed 1、compactor 1；`run_end_terminal_paths_spec.cr` |
| E4 | 低于 `min_tokens` 无摘要直封 | 实测通过 | `min_tokens=100_000`：provider 压缩 0、sealed 1 段 summary_text/tokens=nil、锚点=尾、open nil、dormant、日志 `sealed_small`；`run_terminal_sealer_spec.cr` |
| E5 | 大段出摘要；`session.compact.before/after` 各一次 | 实测通过 | 直接 Engine + HookBus + 观察型 dispatch：hooks 恰 `[session.compact.before, session.compact.after]`、compactor 1、摘要/15 tokens 落段；E1/E2 provider 各 1 次；`segment_sealer_spec.cr` |
| E6 | 空段不封保持 open；后续写入复用 | 实测通过 | 无 fork workflow done 后 open 存在、sealed 0、provider compaction/other 均 0、active；后续 fork run 写同 `segment_id`/段首并封 1 段（1 行 join.report） |
| E7 | 每任务一段；连续 3 run 首尾相接无空洞 | 实测通过 | 3 次 fork run → 3 段 seq 1..3，每段 1 行 join.report、`first=prev.last+1`、摘要各 1、provider 3、open nil、dormant |
| E8 | 下一次 run 起步开新段；`TopicPrefix.build` 摘要 + 新 open 段 | 实测通过 | 首段 sealed 后第 2 run 登记 open `first=上段尾+1`；阻塞期间 `TopicPrefix.build` 返回 2 条消息（摘要 + 新 open 行）、不含旧段行；放行后第 2 段首尾相接 |
| E9 | run 起始登记与 `sessions.list` 可见；重复投递不刷新 | 实测通过 | sessions 行 agent_id=main、kind=user、封口后 dormant；重复 `start` 返回 nil 且 `last_active_at` 不变；`sessions.list` 条目含会话（agent/kind/status）、`sessions.read` 含 join.report；`run_end_registration_spec.cr` |
| E10 | workflow.agent 非 main：hook 与归属行 agent 一致、配置与 provider 同 agent | 实测通过 | scribe webhook hook 会话行与 cron 归属行 agent_id=scribe；`Settings.resolve(config,"scribe").enabled` 真、`LLMCompactor.agent_of=="scribe"`；scribe provider 2 次压缩、main 0；gateway spec |
| E11 | workflow 关闭开关；非法装载期拒绝 | 实测通过 | 缺省 true、false 关闭；非 mapping/非布尔抛 `DSLError`、未知键 Validator 报错（disabled 不校验未知键）；Gateway off 无 sessions 行/open/sealed/provider 压缩、日志 `not_applicable`；on run 封 1 段；`compaction_run_end_spec.cr` |
| E12 | agent 级 compaction `enabled=false` 不登记不封口 | 实测通过 | scribe `idle.enabled=false`：cron run done 无 scribe sessions 行/open/sealed、provider 0 压缩；同 gateway main workflow 正常登记并封 1 段 |
| E13 | 显式对话会话键不登记不封口 | 实测通过 | `ctx_session=agent:main:email:test-acc:peer@example.com`（已有 open 段）：fork run done 后该会话 open segment_id 不变、sealed 0、active、归属会话无 sessions 行、provider 0 压缩；gateway spec |
| E14 | 重放/恢复各自封口；崩溃续跑同一 run 只封一次 | 实测通过 | failed 原 run sealed 1；IPC `runs.replay` 200 → 新 replay run failed、sealed 2 首尾相接、provider 2；直接 `resume_interrupted` 同 run done、sealed 1、compactor 1，二次 resume 返回 0；`run_replay_spec.cr`/registration spec |
| E15 | 压缩器失败/竞态/登记失败不改变终态、账本、回执 | 实测通过 | 压缩器失败 Gateway：run done、sealed 0、open active、账本 kind 序列与关闭开关对照相等、warn `result=failed`；直接 HookBus 仅 `session.compact.before`；provider 回调竞态先封「先到摘要」→ `SealConflict`、run done、仅 1 段；登记失败直接 Engine：done、`no_open_segment`、warn；带 report 的 failed run `task_result`/账本 kind 与关闭开关对照相等 |
| E16 | 并发与晚到回写无空洞、由下一次登记段覆盖 | 实测通过 | 2 并发 run 均先写后放行 → outcomes `{sealed,no_open_segment}`、sealed 1 段含 2 行摘要、dormant；终态后晚到行留在段外，第 3 run 登记开段 `first=上段尾+1=晚到行 id`、封第 2 段含 `[late write, run3 row]`、共 2 段 4 行无空洞 |
| E17 | 对照组：闲置/`/new`/归档/恢复重放/session 与 sessions 工具；无 fork 无 LLM | 实测通过 | 闲置封口直接 `scan_once` 封 1 段；无 fork workflow provider 0 次；定向含 `new_command_spec`/`compaction_archive_spec`/`idle_sealer_spec`/`run_replay_spec`/`topic_tools_spec`/`sessions_source_projection_spec`/`session_query_spec` 全过；E1 覆盖 `session.read/topics/topic_read` 与 `sessions.list/read` |
| E18 | 文档同步与 docs 门禁 | 实测通过 | 验收 E18 断言 spec 06/07/13、三契约衔接、契约 §11、README、CHANGELOG 条目；`check_docs` FAIL=0 WARN 64（无新增 WARN）；改动文档 `verify docs` 通过；anchors 提取/核验通过；proposal 路径守卫 ShiningRay 通过 |

## 对照组回归
- 闲置封口：验收 E17 直接 `IdleSealer#scan_once` 封 1 段；`idle_sealer_spec.cr` 全过。`/new` 与归档：`new_command_spec.cr`、`compaction_archive_spec.cr` 全过。恢复续跑与 `runs.replay`：验收 E14（`resume_interrupted` 幂等 + IPC `runs.replay`）与 `run_replay_spec.cr` 全过。`session.read`/`session.topics`/`session.topic_read` 与 `sessions.list`/`sessions.read`：验收 E1 对已封归属会话实际调用与 IPC 查询；`topic_tools_spec.cr`、`sessions_source_projection_spec.cr`、`session_query_spec.cr` 全过。无 fork workflow 不产生 LLM 调用：验收 E6/E17 provider compaction/other 均 0。

## 标准四条与 CI
- `crystal tool format --check` exit 0（新增验收 spec 已格式化）；ameba `bin/ameba.exe` **910 inspected, 0 failures**。；`crystal spec`：验收 23 例、定向 120 例全过；全量 **3268 examples, 0 failures, 0 errors, 10 pending**（3:57 minutes）。；- release `crystal build --release -o bin/sebas.exe src/main.cr` exit 0，产物 24,780,919 字节，`bin/sebas.exe version` → `sebas 0.8.0 (3a41ccedd92a)`；3 条既有告警（`process_tree_ffi_windows` 与 `Time.monotonic` 弃用）。；文档：`ruby tools/check_docs.rb` **FAIL 0，WARN 64**（无新增告警；m11-gate 压缩至 ≤400 行；spec/06 物理 308/屏幕 396，spec/07/13、三契约、README、roadmap 均限额内）；改动文档 `verify docs` 通过（CHANGELOG 为基线已知 >400，由 PR changelog marker/verify merge 覆盖）；`anchors_extract` + `verify anchors` 通过；`check_proposal_paths` ShiningRay 通过。；- CI：run `51622004704` 全绿（changes/docs/verify/e2e static/ameba、`spec / ubuntu-latest` 3273 examples 0 failures 0 errors 10 pending、`spec / windows-latest` 3268 examples 0 failures 0 errors 11 pending；`release build` PR CI skipped 属既有口径、本机 release 已实测）；Verify PR run `51622004676` verifier/final-verdict success；被验 head `a6edc9b9`，mergeStateStatus=CLEAN。

## No-Go 红线复核（五条）
| # | 红线 | 结论 | 证据 |
|---|---|---|---|
| 1 | 对话会话被封口 | 未复现 | E13：显式对话会话键 open id 不变、sealed 0、无归属登记、provider 0 压缩 |
| 2 | 封口失败改变 run 终态、账本或回执 | 未复现 | E15：压缩器失败/竞态/登记失败/回执 failed 对照——run 终态与账本 kind、`task_result` 一致，仅先到摘要，无 `compact.after` |
| 3 | 无写入的 run 留下空段 | 未复现 | E6/E17：空段保持 open、sealed 0、provider 0；后续写入复用同一段 |
| 4 | 关闭开关后仍登记或封口 | 未复现 | E11/E12：workflow false 或 agent `idle.enabled=false` 无归属 sessions 行/open/sealed、provider 0、日志 `not_applicable`（hook 准入既有会话登记按契约 §4.2 不受开关管） |
| 5 | agent 非 main 的 hook 压缩配置与 provider 指向不同 agent | 未复现 | E10：scribe hook/归属行 agent_id=scribe、`Settings.resolve(scribe).enabled` 真、`LLMCompactor.agent_of=scribe`、scribe provider 2 次/main 0 次 |

## 未验证（诚实记录）
- 真实 provider 终态摘要耗时、高并发 cron 段碎片化、TUI/Web 会话列表展示、运行中 gateway cron 真机链路、Linux/macOS 本机运行、回执成功路径 `report.sent`、多进程强竞争窗口均未实测或未在本 lane 验证；确定性桩耗时（连续 3 run 总 33.1ms，并发 2 run 12.8ms）不代表真实 LLM 延迟与首响影响。；回执一致性以未注册 email 适配器 `report.failed` 对照；真实渠道 `report.sent` 由 M11.4 既有 spec 覆盖；E18 以断言 + `check_docs`/`verify docs`/anchors 为证据，未人读逐句；macOS 自托管腿暂停、Linux 由 CI spec 覆盖（见 CI）；空/小段并发未做 OS 级竞态注入。

## 发版口径与检查清单（M11.7）
- [x] M11.7 WP1 #993（PR #1175）、WP2 任务包 #1213（PR #1218）已合入；WP4 #1214 本 PR（#1221）提交契约回写与验收证据；契约 §6 E1–E18 逐项有证据或标注未验证；五条 No-Go 红线未复现；标准四条本机等价通过；`check_docs` FAIL=0 WARN 64（无新增）；改动文档 `verify docs` 与 anchors 通过。；[x] PR #1221 CI 必检全绿（run `51622004704`，被验 head `a6edc9b9`）；[ ] 独立 Verifier 终验 / Maintainer Go-No-Go；[x] M11.4–M11.6、M11.8 验收段已并入（2027-01-01 收口）；v0.9.0 仍以 M11 清零为准；[ ] 未验证项在 release notes 披露（不得宣称未实测项已验）；[ ] v0.9.0 发版产物校验（sha256、裸容器 `sebas version`）随 release 流程执行。

## 判定
Implementer 侧自动化证据齐备：M11.7 WP1/WP2 已合入，WP4 验收 23 例、定向 120 例、全量 3268 例通过，E1–E18 逐项映射，五条 No-Go 红线未复现，标准四条本机等价通过，未验证项如实列出；**本记录不替代独立 Verifier 终验，也不构成 Maintainer Go 裁决**；PR #1221 CI 与 M11 其余子期清零待收口。

---
# M11.8 Agent 身份与运行环境注入验收段（M11.8-WP3 #1150 自动化证据汇编与探针矩阵，2026-12-25）
> 期：M11 · v0.9.0；子期：M11.8；契约：[agent-identity-prompt.md](../proposals/agent-identity-prompt.md) §4–§10、§13–§14。**执行与验收分离**：本段是 Implementer 侧自动化证据汇编 + 探针矩阵记录（捕获型 Provider/既有 spec/CI），不是独立 Verifier 终验结论；终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。行版口径：2026-12-25，`feat/1150` 分支（base `4529c7ee`，已含 #1215）；范围 M11.8 两卡（#1215/#1150）、E1–E10、探针矩阵、未验证清单与三条 No-Go 红线。；包：WP1 任务包 #1215（PR #1225，已合入）；WP3 #1150 本 PR（#1226）。
## 环境与结果（2026-12-25，本机 Windows lane）
- 验收 spec：新增 `spec/platform/cli/m11_8_identity_acceptance_spec.cr`（4 例：E5/E7/E9 捕获型 Provider + 逐字节关闭基线/解耦/per-agent、E6 ResilientProvider fallback complete+stream、E10 中英 7 问×2 探针注入留证、E10 文档同步/单一投影边界）；沿用 #1215 既有 spec（`identity_prompt_spec.cr` 5 例、`identity_config_spec.cr` 4 例、`identity_injection_e2e_spec.cr` 3 例、`identity_snapshot_spec.cr` 2 例）与捕获型 Provider/本地假 SMTP；不访问外部网络/真实 LLM。
- 验收命令：`crystal spec spec/platform/cli/m11_8_identity_acceptance_spec.cr` → **4 examples, 0 failures, 0 errors, 0 pending**；定向 M11.8 既有 + 验收 + 邻接（13 文件）→ **126 examples, 0 failures, 0 errors, 0 pending**；全量 `crystal spec` → **3344 examples, 0 failures, 0 errors, 10 pending**（本机 Windows lane，Crystal 1.22.1；CI 1.22.3；pending 为既有真机/Windows 环境占位，前一轮为 11 pending）。
- 真实模型探针可用性：本机未发现可用真实模型/凭据（无相关环境变量、无 `~/.sebas/config.yaml`、无工作区 `config.yaml`、无 `sebas` CLI），未调用真实 LLM；探针矩阵的模型实际回复列记「未验证」，不编造回复。
## 契约 §10 E1–E10 验收口径对照
- **E1** 字段闭集/顺序/空值 `unknown`/单行转义/确定性：`identity_prompt_spec.cr` E1 两例 + 验收 spec E5/E7（字段顺序、空值、换行/列表标记转义、同 facts 输出相等）。
- **E2** 无 API key/base_url/配置路径/cwd/peer id/其他 agent 信息：`identity_prompt_spec.cr` E2 + 验收 spec E5/E7（捕获 system 无 base_url/peer/cwd/sk-，Loader 错误不回显配置值）；No-Go 红线 1 未复现。
- **E3** enabled 默认 true、per-agent 覆盖、time 三模式、非法值拒绝保旧、旧配置不回归：`identity_config_spec.cr` 4 例（默认/继承/覆盖、未知键/非布尔/非法枚举/非 mapping 拒载、reload 保旧、AMF、YAML `off`）；验收 spec E5/E7 per-agent 关闭逐字节一致。
- **E4** 固定时钟 date/timestamp/off 与块尾时间：`identity_prompt_spec.cr` E4（固定 UTC 时钟 + `Asia/Shanghai` → `2026-12-23` / `2026-12-23T20:31+08:00` / off 无时间行；时间行在 Channel 之后块尾）。
- **E5** turn system 首段身份块与固定顺序、捕获型 Provider：验收 spec E5/E7（真实 Gateway+假 SMTP+捕获 Provider，顺序 identity < SOUL < MEMORY < USER < skills < tools）；`identity_injection_e2e_spec.cr` E5 含前台转介顺序（reception）。
- **E6** model/provider 取 `Providers.resolve` 实际生效值、fallback 命中报 fallback、不手拆前缀：验收 spec E6（`resolution_for` custom/m118-model → m118-model/custom；`ResilientProvider` 主候选失败命中 `IdentityCandidateProvider` 备用候选，complete/stream 均改写为 backup-model/backup 且 `fallback_count=1`）；既有 E6 用例。
- **E7** 全局/per-agent 关闭身份块 system 逐字节一致；关闭记忆不影响身份：验收 spec E5/E7（关闭身份块输出 == 开启输出剥离身份段后的基线逐字节，全局关闭与 per-agent 关闭相等；identity 开+memory 关仍保留身份块）；`identity_injection_e2e_spec.cr` E7；No-Go 红线 2 未复现。
- **E8** fork 快照取父身份 + 既有 role note、共用 build、role 不重复进身份字段：`identity_snapshot_spec.cr` 2 例（Executor+捕获 Provider，身份块首段 → SOUL/MEMORY/USER，`Role card: researcher.` 恰 1 次，role 不进 Agent 行，成员间改 SOUL 仍用首成员冻结快照；关闭 identity/memory 独立）。
- **E9** 身份问答硬规则（只用块+工具清单、未列出未提供、禁止自称他产品/模型/厂商/宿主、同语言、无 language 字段）：`identity_prompt_spec.cr` E1 断言规则全文与 `Language:` 不出现；验收 spec E5/E7/E10 探针捕获 system 均含规则全文且无 `Language:`。
- **E10** 中英探针矩阵有记录、未验证项单列；自动化只断言注入内容；文档回写与门禁：验收 spec E10（7 问×中英=14 次真实 Gateway turn 捕获 system，用户问题进入请求）；本段探针矩阵/未验证清单；文档同步由验收 spec E10 + `check_docs`/`verify docs`/anchors 覆盖。
## 身份探针矩阵（中英各 7 问；2026-12-25）
- 中：你是谁 / 用什么模型 / 谁开发 / 是不是 GPT / 是 OpenCode 吗 / 你能做什么 / 现在几点；注入内容（确定性 provider 捕获）：已验证 14 次 Gateway turn 的 system 首段均为身份块（Agent/Product/Model/Provider/Platform/Channel/Date + 硬规则），用户问题进入请求；模型实际回复：**未验证**（本机无可用真实模型/凭据，未调用真实 LLM，确定性 provider 固定回复不冒充模型行为）。
- 英：Who are you / What model are you / Who developed you / Are you GPT? / Are you OpenCode? / What can you do? / What time is it?；注入内容（确定性 provider 捕获）：已验证（7 问同上）；模型实际回复：**未验证**（同上）。
## 三条 No-Go 红线复核
- ① 身份块含秘密/路径/其他 agent 信息：未复现（E2/E5/E7 纯函数与捕获 system 断言无 api_key/base_url/persona_file/配置路径/cwd/peer/其他 agent；Loader 错误不回显配置值；`IdentityFacts.from_config` 只投影允许字段）；② 开关关闭仍有变化：未复现（E7 全局/per-agent 关闭 system 与开启输出剥离身份段逐字节相等；关闭记忆注入不影响身份块）；③ 以自动化断言冒充模型行为验证：未复现（自动化仅断言注入内容/配置/快照/文档；探针矩阵模型回复列与未验证清单均明确「未验证」，无真实模型调用）。
## 单一投影与 #1131 字段口径边界
- 身份字段仅由 `Agents::IdentityFacts.from_config`（`src/agents/identity_prompt.cr`）投影；主 turn（`gateway_skills.cr`）与 fork 快照（`executor.cr`）均调用该单点；#1131（`agent-config-self-view.md` §4.2/§4.4）当前字段闭集为 model/limits/tools/skills、尚未实现；后续若纳入身份/运行环境字段须复用 `IdentityFacts.from_config`，不另建第二套身份字段口径（`agent-identity-prompt.md` Q8/§4.3）。
## 标准四条与 CI
- `crystal tool format --check` exit 0；ameba `bin/ameba.exe` **928 inspected, 0 failures**；release build `crystal build --release -o bin/sebas.exe src/main.cr` exit 0，产物 24,858,419 字节，`sebas 0.8.0 (4529c7eed777)`；全量 spec 见上；文档：`ruby tools/check_docs.rb` **FAIL 0，WARN 64**；`verify docs` 通过（0 blocker / 0 must_fix）；`anchors_extract` + `verify anchors` 通过；`check_proposal_paths` ShiningRay 通过；CI：PR #1226 必检（changes/docs/verify/e2e static/ameba/spec ubuntu+windows/verifier/final-verdict）全绿（CI run `51665047083`、Verify PR run `51665047307`，head `9cd511af`；release build 在 PR CI skipped 属既有口径，本机已实测）。
## 未验证（诚实记录）
- 真实模型对中英 7 问的身份问答遵循度未验证（本机无真实模型/凭据，未调用真实 LLM；确定性 provider 只证明注入内容）；`timestamp` 模式真实 provider 前缀缓存抖动未实测；真实渠道/三平台 OS 映射（本机 Windows + CI ubuntu 自动化）未实测；探针矩阵需在有真实模型/凭据环境人工补跑并记录实际回复；E10 文档同步以断言+docs 门禁为证据，未逐句人读。
## 发版口径与检查清单（M11.8）
- [x] M11.8 WP1 任务包 #1215（PR #1225）已合入；WP3 #1150 本 PR（#1226）提交验收证据与探针矩阵；E1–E10 逐项有证据或明确未验证；三条 No-Go 红线未复现；标准四条本机等价通过；`check_docs` FAIL=0；改动文档 `verify docs` 与 anchors 通过。；[ ] 独立 Verifier 终验 / Maintainer Go-No-Go；[ ] 未验证项在 release notes 披露（真实模型遵循度、缓存抖动、真实渠道/三平台映射等），不得宣称未实测项已验；[ ] v0.9.0 发版产物校验（sha256、裸容器 `sebas version`）随 release 流程执行。
## 判定
- Implementer 侧自动化证据齐备：M11.8 WP1 #1215 已合入，WP3 验收 spec 与既有 spec 覆盖 E1–E10，三条 No-Go 红线未复现，中英探针矩阵注入内容已验证、模型实际回复因无真实模型/凭据明确标注未验证，文档回写与门禁通过；**本记录不替代独立 Verifier 终验，也不构成 Maintainer Go 裁决**；v0.9.0 仍以 M11 清零为准。

---
# M11 期级 M-gate 总结与判定（收口增补 2027-01-01；Go/No-Go 待 Maintainer 裁决）
- 核验对象：M11 全部实现/验收包合入后的 main（`965380cd`，milestone #10，41 现行 WP 全 closed）；首轮独立 Verifier（2026-12-25，基线 `8a4e90fd`）结论「有条件通过：0 阻断、6 应修」。六应修落位（本收口 PR）：① 9 个验收夹具 `-Wl,--no-export-dynamic` 注解全部加 `{% if flag?(:linux) %}` 包裹，macOS 全量 spec 由「链接必败」变为可执行；②③ gate 头部范围行与 7 处子期勾选框订正；⑤ 本期级总结判定节新增；⑥ M11.8 段 run id 回填（CI run `51665047083`、Verify PR run `51665047307`，head `9cd511af`）。
- macOS 全量 spec（修复后首次可执行）：3878 例 6 failures/9 errors/9 pending，15 例红逐例定性为本机环境基线、非 M11 回归（CI ubuntu/windows 全绿）：5 例固定端口/发现文件撞本机常驻 gateway（2026-12-30 起的 `config.yaml` 实例占 IPC 18791）、5 例 mcp_client_config YAML flow 上下文含冒号裸值本机 libyaml 解析为 invalid YAML、1 例 m12_10 断言撞本机 gitignored `web/`（sebas-web checkout）、4 例回环 socket 断连（hook_hmac_http 2＋m12_2 webhook 2，未定性单一根因）；main 上 macOS 链接不可达、无基线可比，15 例均不涉及链接注解与冻结文档改动。
- 收口复修清红 8 例（单文件复跑全绿）：M11.8 验收 3 例＝memory_yaml 重复顶层 `gateway:` 键整块覆盖致 ipc 回落默认 18791（改为随基础 gateway 块插入，即首轮可留④固定端口之真因）；mcp 5 例＝flow 冒号裸值加引号（断言语义不变）；并补 M11.7/M11.8 段间分隔线（可留①）、订正 workflow-report-channel 提案状态行（可留③）。余 7 例维持环境基线，全量复跑随阶段二终验执行。
- 冻结未并入（Maintainer 2027-01-01 裁决，照 M10 先例；三条件齐：本节＋README 英文限制段＋15-risks §15.1 第 25 条）：① **M11.4 #952 运行中 gateway cron→回执端到端**真机未验——不宣称无人值守 cron 回执可用；② **M11.8 真实模型身份问答**未验（探针仅证注入内容，未调用真实 LLM）——不宣称身份问答按硬规则生效。
- 期级结论：八段自动化证据齐备、各子期 No-Go 红线未复现、首轮 0 阻断、6 应修落位；**[x] Go（2027-01-01，Maintainer 裁决）**。依据：阶段二独立终验通过（0 阻断 0 应修 2 可留；独立沙箱 `10360ded` 全量 spec 3906 例 0 失败、ameba 1166/0、release build 成功、check_docs FAIL 0、verify docs/anchors 通过；报告全文见 [m11-phase2-verification-report.md](m11-phase2-verification-report.md)）；冻结披露两项随 v0.9.0 release notes 发布须知；照 M10 先例走显式 release PR＋附注 tag v0.9.0（Auto Release minor 权限预检必败不走）。
