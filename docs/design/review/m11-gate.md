# M11 门禁记录（external-conversation-session-model.md §6；design.md §14 M11）

> 期：M11 · v0.9.0（milestone order 11 / track main）。本文件由 M11-WP7（#933）按卡面交付物起草，
> 承载 M11 主线七包（#927–#933）证据勾稽与 §6 E1–E17 对照。**执行与验收分离**：本记录是自动化
> 证据汇编草稿，不是独立验收结论；终验由独立 Verifier 进程复核，v0.9.0 发版裁决归 Maintainer。
> 行版口径：写于 2026-12-24，`feat/933` 分支（base 7b165af）。
> 范围：本段只覆盖 M11 主线七包；M11.2–M11.8 仍在进行，其验收段完成后并入本文件，本段不宣称
> 这些子期或 v0.9.0 已通过。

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
