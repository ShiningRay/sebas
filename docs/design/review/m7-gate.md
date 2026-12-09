# M7 门禁记录（design.md §14 M7 展开勾稽）

> 环境：Windows 11 x64、Crystal 1.22.3 `x86_64-pc-windows-msvc`（CI 钉版）、
> MSVC 14.44、sqlite3 3.45.1。本机无 `make`，下表四条以等价命令执行（命令列同时给出 `make` 目标名）。
>
> 本文件由 **M7.8-WP6（#585）建立**，现承载 **M7 期级门禁**与各子期验收证据：
> M7.0–M7.2 投影与撤销、M7.3 六包（#429–#434）、M7.4 五包（#443–#447）、
> M7.5 五包（#451–#455）、M7.6 五包（#480–#484）、M7.8 六包（#580–#585）。
> 期级条件与 v0.5.0 判定见「M7 期级门禁」节。
>
> **当前判定：门禁条件在证据层面已满足；v0.5.0 的发版动作待 Maintainer，且 §15.1 第 21 条的 No-Go 表述需在发版前同步。** 真机写→撤销 round-trip 已于 2026-12-09
> 用自建 CalDAV（Radicale 3.9.3）跑通，证据见「真机写→撤销 round-trip」节；#637（写路径「实验/未验证」标注）
> 已于同日修复。真机探查新发现两个缺陷：**#647**（非 happy-path 的 transport 结果词不在 store 白名单）与
> **#649**（Windows 下集合路径不带尾斜杠时 `member_url` 产出反斜杠 URL 被 400）。两者都已登记，是否作为发版
> 前置由 Maintainer 裁决。真机证据的复现配置（集合路径**带尾斜杠**）写在「真机写→撤销 round-trip」节。
>
> 最近一次全量复核：**2026-12-09**——调度四条在 `64c2d99` 上执行，CI 与最终门禁基线取当期 main `77a337c`（三平台 CI 全绿）。

## 门禁调度四条

| 命令 | 本机等价命令 | 结果（2026-12-09 在 `64c2d99` 上执行；CI 与最终门禁基线取当期 main `77a337c`） |
| --- | --- | --- |
| `make format-check` | `crystal tool format --check` | 通过（exit 0，无输出） |
| `make spec` | `crystal spec` | `1609 examples, 1 failures, 2 errors, 10 pending`（2:05）——3 条失败是本机 Windows 基线，见下注 |
| `make lint` | `./bin/ameba` | `494 inspected, 0 failures` |
| `make release` | `crystal build --release -o bin/sebas src/main.cr` | 成功（`bin/sebas.exe` 8,170,496 B，exit 0） |

- 10 条 pending 是既有口径（L4 真机用例在无凭据时跳过），不是本次新增。
- 3 条失败在 main 上可复现，与本文件任何子期无关：`spec/plugins/runner_wp5_spec.cr:37`
  （进程树清理超时）、`spec/plugins/plugin_lifecycle_spec.cr:216`/`:360`（Windows symlink 权限）。
  **三平台必检以 CI 为准**：`64c2d99` 的 `spec / ubuntu-latest`、`spec / macos-latest`（PR 事件下的 job 名；main 上为 `spec / macos-ci`，见 `ci.yml` 按事件类型分派）、
  `spec / windows-latest`、`ameba`、`verify`、`docs` 全绿。
- 本机跑 `crystal spec` / 构建前须把 sqlite 头与库指向本机安装：`$env:LIB="<sqlite-msvc>"`、`$env:PATH="<sqlite-msvc>;$env:PATH"`，否则链接期报 `Cannot locate the .lib files ... sqlite3`。
- `./bin/ameba` 前须 `mkdir -p bin`：worktree 首次构建不带 `bin/`，直接 `crystal build -o bin/ameba`
  会以 `ld.exe: cannot open output file ...bin\ameba.exe: No such file or directory` 失败。
- 三平台必检以 CI 为准（PR #596 / #597 / #598 / #600 / #601 与 #585 自身的
  `spec / ubuntu-latest`、macOS spec job、`spec / windows-latest`、`ameba`、`verify`、`docs`）。
  期间 Windows job 多次以 `Invalid memory access (C0000005)` 在 `run_evloop`（`iocp.cr:155`）
  崩溃，与 main 上的既有签名一致，归因 #367（上游 IOCP 缺陷），`--failed` 重跑即恢复；
  **不作为本子期的失败归因**，也不据此豁免任何包。

docs 同步：`ruby tools/check_docs.rb` → **FAIL 0，WARN 53**（均为历史存档长行存量；
其中 `docs/design/spec/14-roadmap.md:54` 的 613 列长行为既有，本次未加剧）。

## §14 M7 展开勾稽（五条）

> 条目原文见 [spec/14-roadmap.md](../spec/14-roadmap.md) 的 M7 行（「M7.0 投影契约 → M7.1 写路径/撤销/审计 → M7.2 门禁与发版；
> 并行纳入 M7.3/M7.4/M7.5/M7.6/M7.8」）与 2026-12-02/03/07 三次范围调整注。

| # | 条目 | 结论 |
| --- | --- | --- |
| 1 | M7.0 投影/撤销批次契约定稿（#87） | ✅ 契约合入（纯文档包，以评审通过替代命令门禁） |
| 2 | M7.1 独立 Sebas 日历写路径 + 整体启停、批次撤销/审计/管理面（#88/#89） | ✅ 回放就绪（36 例）+ **真机 round-trip 通过**（自建 CalDAV，2026-12-09） |
| 3 | M7.2 门禁与 v0.5.0 发版（#90） | ✅ 门禁证据齐全（本文件）；发版动作待 Maintainer 触发，见下节 |
| 4 | M7.3 六包（#429–#434）/ M7.4 五包（#443–#447）/ M7.5 五包（#451–#455）/ M7.6 五包（#480–#484） | ✅ 逐包 `CLOSED`，各子期证据见本文件对应节 |
| 5 | M7.8 渲染底座六包（#580–#585） | ✅ 逐包 `CLOSED`，证据见「M7.8 六包验收」节 |

## M7 期级门禁：条件与判定

> 条件来源：[m7-projection.md](../plan/wbs/m7-projection.md) 期门禁行、[gates.md](../plan/schedule/gates.md) B.3。
> 判定日期 2026-12-09；调度四条在 `64c2d99` 执行，三平台 CI 以当期 main `77a337c` 为准。

| 条件 | 证据 | 结论 |
| --- | --- | --- |
| 调度四条全绿 | 见上「门禁调度四条」；本机 `crystal spec` 有 3 条 Windows 基线失败（与 main 一致），三平台 CI 在当期 main 全绿 | ✅（以 CI 为准） |
| M7.3 六包 / M7.4 五包 / M7.5 五包 / M7.6 五包 / M7.8 六包 | 逐包 issue 全部 `CLOSED`（#429–#434、#443–#447、#451–#455、#480–#484、#580–#585）；各子期证据见本文件对应节 | ✅ |
| fail-closed 实测 | `privacy_failure_spec.cr`：四类失败态 + `revoked` 不被遮蔽、连接器停用保留本地数据、HTTP 鉴权 fail-closed；`projection_revoke_spec.cr`：目标不在允许清单时 fail-closed | ✅（规格级实测，非真机） |
| **真机写→撤销 round-trip** | 2026-12-09 用自建 CalDAV（Radicale 3.9.3，`auth=htpasswd` / `rights=owner_only`）跑通：写入 `created`+ETag → 读回 200 → 整批撤销 `revoked`（1 条、0 失败）→ 读回 404 → 重复撤销幂等。详见「真机写→撤销 round-trip」节 | ✅ 通过 |
| **产品面标「实验/未验证」**（B.3 第 6 条配套） | **已满足**：`verification.cr` 的 `write_annotation` 与读路径共用三值口径；`projections.list`/`projections.revoke` 输出 `verification{status,label,experimental}`，TUI Commitments Tab 顶部展示「⚠ 投影写入：实验/未验证」；spec `projection_admin_spec.cr` 断言 caldav 批次的 `experimental=true`，microsoft 批次 `verified_l4` | ✅ 已满足（#637） |
| 非目标拒绝口径（B.3 第 7 条） | 抽查 M7.1 投影实现：只写目标 Sebas 日历、按批次撤销、不接管外部对象所有权，未引入「全功能日历 / 默认全量双向 / 自动重排 / 红点代处理 / 送达当完成」（证据：`projection_revoke_spec.cr` 的「未知批次/允许清单外拒绝」与 `privacy_failure_spec.cr` 的隐私档） | ✅（抽查，非逐条审计） |
| Go/No-Go 判据（B.3 专属五条） | M7 判据：整批撤销失败仍报全成功 / 投影写入无幂等键 / skill 自动写绕过审批 / 运行指标把缺失值显示为 0·泄露正文·错归 attempt / 网页工具默认暴露或绕过传输守卫——逐条对照：撤销部分失败如实报（`projection_revoke_spec.cr`）、幂等键有 spec、skill 写走审批（M7.4）、指标缺失显示 `n/a`（M7.5）、web 工具默认关闭且走传输守卫（M7.6） | ✅ 五条均未触发 |

### v0.5.0 发版判定：条件已满足（发版动作待 Maintainer）

按 B.3 第 6 条，provider 没有真机 round-trip 证据时只能记「回放就绪」；本轮已补上真机证据（见下一节），
因此该条不再阻塞。

- 当前状态：**回放就绪（36 例）+ 真机 round-trip 通过**。
- B.3 第 6 条要求的三件配套：①风险登记 —— **已做**（[spec/15-risks.md](../spec/15-risks.md) 第 21 条）；
  ②产品面标「实验/未验证」—— **已做**：`src/orchestration/calendar/verification.cr` 的三值状态经
  `write_annotation` 覆盖到写路径，`projections.list` / `projections.revoke` 输出 `verification{status,label,experimental}`，
  TUI Commitments Tab 在批次未验证时显示「⚠ 投影写入：实验/未验证」；未知 provider 一律按未验证处理（#637）；
  ③「未实测越界当已测即 No-Go」—— 本文件按此执行，真机证据已落。
- 剩余动作：①**发版本身**由 Maintainer 在 Actions 走 `workflow_dispatch`（minor），tag 与 Release 产物核验另记；②下面两条待裁决缺陷是否作为发版前置。
- 发版说明（Release notes）随发版补齐，须列明**「不做全字段/全对象双向同步」**这条边界（验收项之一）。
- **待 Maintainer 裁决的已知缺陷**：真机探查出 **#647**——CalDAV transport 产出的 `delete` 成员结果词
  （`deleted` / `absent`）与冲突结果（`conflicted`）不在 `projection_members.result` 的 CHECK 白名单，
  落库抛异常后被宽 rescue 掩成 `unknown`/`transport_error`。影响面**按取值分别说清**：
  ①`conflicted`（create 撞同名 412 / update 用过期 etag 412）、`deleted`、`absent`（PUT 撞 404/410 与 delete 成员都产 `absent`）**不在白名单 → 落库必撞**，
  真机实测结果被掩成 `unknown`；②`failed`（如 400）在白名单内，**落库正常，但 `error_code` 为空**，现场无法诊断；
  ③「create/update 一次成功」与整批撤销（走 `RevokeOutcome` 独立映射）不受影响，已实测通过。
  建议作为发版前置修掉；若按「已知限制」登记，
  发版说明里必须写明。
- 不做的事：不把回放当实测，也不因「条件满足」代替 Maintainer 的发版决定。
- **第二处待裁决缺陷**：**#649**——Windows 下集合路径不带尾斜杠时 `member_url` 用 `File.join` 产出反斜杠 URL
  被服务器 400，`failed` 又没带 `error_code`。本文件记录的复现配置用了带尾斜杠形式，故真机证据成立；但配置面若允许
  不带尾斜杠，普通用户会直接踩到。建议与 #647 一并作为发版前置，或至少在配置校验里拒绝该形式。
- **待同步的一处旧表述**：[spec/15-risks.md](../spec/15-risks.md) 第 21 条仍写「不得据此发 v0.5.0」——该结论已被
  本节的真机证据解除。本卡 scope 只含本文件，故未就地修改；下次触碰 15-risks 时应把该条改为「真机段已补，见 m7-gate」。

### 真机写→撤销 round-trip（自建 CalDAV / Radicale，2026-12-09）

**环境**：Radicale 3.9.3（pip `--target` 安装，DSH 自带 Python 3.12），`auth=htpasswd`、`rights=owner_only`、
filesystem storage，监听 `127.0.0.1:5232`；`MKCALENDAR /sebas/calendar/` 返回 `201`。
Maintainer 裁决「自建 CalDAV 算 E.1#11」后执行，被测代码为 main `77a337c`。**集合路径必须写带尾斜杠的形式**（`collection_path = "/sebas/calendar/"`）：不带尾斜杠时，Windows 上 `member_url` 的 `File.join` 会产出反斜杠路径段被服务器 `400` 拒绝，本项目已登记为 **#649**。

两级探针（脚本不进仓库，放在 `.sebas-agent/probe/`）：

| 层级 | 步骤 | 实测结果 |
| --- | --- | --- |
| transport | `CalDAVProjectionTransport#write`（create） | `result=created`，返回 `remote_ref` 与真实 ETag |
| transport | 直接 GET 该 `remote_ref` | `200`，正文含提交的摘要 |
| transport | `#revoke(remote_ref, etag)`（DELETE + `If-Match`） | `result=revoked` |
| transport | 再次 GET | `404` |
| writer | `ProjectionWriter#write`（1 成员批次） | `batch=committed`、`member=created` |
| writer | GET 读回 | `200`，含摘要 |
| writer | `ProjectionRevoker#revoke(batch, "maintainer")` | `status=revoked`、revoked=1、failures=0 |
| writer | 读回为空 | `404` |
| writer | 重复撤销（幂等） | 仍 `revoked`，未产生第二次远端删除 |

writer 级关键输出：

```
batch=b94407259705c7aa56ea47ec2edf8e363d9f008a status=committed committed=true
member=created ref=/sebas/calendar/wp4-1796830716-0f5a0e-3dc0b0492e6f.ics etag="254d92c2..."
GET .../wp4-1796830716-0f5a0e-3dc0b0492e6f.ics -> 200   含摘要: true
status=revoked revoked_count=1 failures=0
GET .../wp4-1796830716-0f5a0e-3dc0b0492e6f.ics -> 404 (期望 404)
重复撤销: status=revoked revoked_count=1
```

**这轮的对照价值**：假 transport 只返回白名单内的词，所以「非 happy-path 结果落库」这条路径在回放里根本不存在——
真机一跑就暴露 #647。这说明「回放就该当已测」不能替代真机段，但也要说清：**回放覆盖的是成功路径**，它没有变差。

### M7.0–M7.2 投影与撤销：回放就绪证据

| 用例 | 覆盖 | 结果 |
| --- | --- | --- |
| `spec/orchestration/calendar/projection_spec.cr` | 写路径、幂等键、批次身份、审计字段 | 12 例全绿 |
| `spec/orchestration/calendar/projection_revoke_spec.cr` | 整批撤销：部分失败如实报 4 成 1 败、版本冲突不覆盖手工修改、未写成 `skipped`、远端已无 `already_absent`、开关关闭零远端请求、重复撤销幂等、未知批次/空发起人拒绝、允许清单外 fail-closed | 8 例全绿 |
| `spec/orchestration/calendar/revaluation_spec.cr` | 变化驱动重估 | 6 例全绿 |
| `spec/orchestration/calendar/privacy_failure_spec.cr` | 隐私四态 + `revoked`、连接器停用保留本地与历史、HTTP 鉴权 fail-closed、provider 验证状态在产品面标注（experimental vs L4） | 5 例全绿 |
| `spec/admin/projection_admin_spec.cr` | 管理面：批次列表、撤销入口、审计可见 | 5 例全绿 |

注：`privacy_failure_spec.cr` 单文件跑会因既有 require 组织问题缺 `Sessions::Lifecycle::Store`，
需与 `spec/sebas_spec.cr` 同跑（11 例全绿）；全量套件内正常。这是既有的 spec 组织问题，不在本卡范围。

## M7.8 六包验收

| WP | 卡 | 交付 | 结论 |
| --- | --- | --- | --- |
| WP1 | #580 | termisu 0.7.0 落地、删旧三件套（`keys.cr` / `terminal.cr` / `terminal_windows.cr`）、`backdrop/` 适配层、逐簇宽度迁移、无头 IO Renderer、R1/R3 兜底 | ✅ PR #596 |
| WP2 | #581 | widget 层拆分（Layout / SessionList / Transcript / InputBox / StatusDialog / StatusBar / TabBar）、边框与间距规范、语义配色可关、左栏自适应、审批卡片 widget 化、TabBar 留位 | ✅ PR #597 |
| WP3 | #582 | transcript markdown 渲染（四类块）与规则法高亮（关键字/字符串/注释/数字），未覆盖语法按字面 | ✅ PR #598 |
| WP4 | #583 | 括号粘贴、SGR 鼠标、修饰键与完整键位表，移除 `first_final_index` 推断 | ✅ PR #600 |
| WP5 | #584 | 承载性骨架（三 Tab + 指标栏 + 进程分区同屏）、最小可用宽度 48 列、依赖建议清单 | ✅ PR #601 |
| WP6 | #585 | 本文件、排期/路线图回写、CHANGELOG 条目、端到端验收记录 | ✅ 本卡 |

## 21 条 TUI 验收逐条记录

判据来源分三类：**spec**（自动化，`spec/admin/tui/` 共 108 examples）、
**e2e**（真实二进制 + 真实 gateway + 本地 OpenAI 兼容 stub，按键经文件流注入）、
**未实测**（明确标注，不冒充）。

| # | 判据 | 证据 |
|---|---|---|
| 1 | spec + e2e | `console_spec` 三分区/`▸` 标出选中；e2e 首帧含 `─Active (1)` 与 `▸main/local/operator`，无条目分区不占行 |
| 2 | spec | `console_spec` `toggle_list` 用例：`Tab` 收起后列表隐藏、空历史会话仍在 `sessions` |
| 3 | spec + e2e | e2e 主区显示 `[user] 你好` / `[agent] stub 回显：你好`；`console_spec` 输入框可编辑 |
| 4 | spec | `console_spec` 只读判定用例：email 会话输入框为「只读：不能从 TUI 向其他渠道会话发言」，回车不提交 |
| 5 | e2e | 真实二进制发送 `你好` 后状态行 `已发送 tui-29f78faa`，随后 `[agent] stub 回显：你好` 入流，`tui.admission` 终态 `admitted` |
| 6 | spec | `app_spec` 静默丢事件用例：直插 SQLite 不广播，200 ms 对账 tick 内补齐且 `scan("[agent] 静默补齐").size == 1` |
| 7 | spec | `console_spec` 游标连续/去重用例：连发两条按序追加，无重复行 |
| 8 | e2e | 输入框清空时写 `q`，进程 exit 0；`TerminalScreen#close` 走 termisu `exit_ca_seq` 恢复光标与屏幕 |
| 9 | spec | `console_spec` `Ctrl-C` 只清空输入不退出，再 `q` 才退出 |
| 10 | spec | `backdrop_spec` R3 用例 + `chrome_spec`/`widget_spec` 过窄用例：0×0 被钳到 40×8；< 48 列整帧只出提示行，不抛异常 |
| 11 | spec | `console_spec` 审批卡片渲染：工具名、参数摘要、时限，输入框此时不可编辑 |
| 12 | spec | `app_spec` 审批用例：`y` 后 `approved == true`，状态行先「已批准 memory.save」再被 `审批结果：通过` 覆盖，无「审批提交失败」 |
| 13 | spec | `app_spec` `approvals.pending` 对账用例：事件被丢弃时卡片由周期对账补出，已决卡片对账后移除 |
| 14 | spec | `console_spec` `Esc` 收起用例：卡片收起不再弹出，审批仍在 pending |
| 15 | spec | `spec/platform/cli/control_commands_spec.cr`：`/stop` 三处边界、`/flush` `seal_reason=flush`、归档会话拒绝 |
| 16 | spec | `console_spec` `Ctrl-A` 折叠/展开与「手动折过一次后不再擅自展开」用例全套（含全归档、选中分身被归档） |
| 17 | spec | `app_spec` 归档用例：横幅 `[ARCHIVED] 归档会话 · 只读`，`Backspace` 后草稿仍在，`Enter` 被拦且 provider 零调用 |
| 18 | spec | `console_spec` 分身横幅 `[FORK] 运行中的分身 · 输入禁用` 与 `fork_id`/`member` 渲染 |
| 19 | spec | `console_spec` `Ctrl-P` 回退用例：回到上一次选中的非分身上游会话，无目标时状态行说明原因 |
| 20 | spec | `console_spec` dormant 横幅 `[DORMANT] 休眠会话 · 仍可发送`；翻回 active 仍待引擎侧支持（见已知限制） |
| 21 | spec | `app_spec` 归档事件用例：左栏立即重排、选中转只读、草稿保留不可发送 |

**未实测（诚实记录）**：11–14 的审批问答、15 的 `/stop` `/flush` 只有自动化覆盖，
未在真实终端手按（本地 stub provider 只回固定文本，触发不了 L3 工具审批）；
18–21 的分身/归档/dormant 场景同理。真实终端上的「手按」复核须按
[tui-acceptance.md](../process/tui-acceptance.md) 在带真实 provider 的机器上重跑。

## M7.8 特有八项验收

| 项 | 判据 | 证据 |
|---|---|---|
| 静止界面零重绘零闪烁 | 实测 | 100×24 下首帧 3226 B，同状态再绘三帧增量 **0 B** |
| 退出后 scrollback 完好 | 实测（序列层） | `HeadlessScreen` 输出不含 `\e[?1049h` / `\e[2J` / `\e[H`；真实终端由 `TerminalScreen#close → Termisu#close` 发 `exit_ca_seq` 退出备屏，不清主屏回滚 |
| 无 TERM 不崩 | 实测 | 无 `TERM` → 自动降级 `HeadlessScreen`，`terminal?=false`，size `{100, 30}`，未抛 `Termisu::Error` |
| `TERM=dumb` 不崩 | 实测 | 同上，逐帧无异常 |
| size {0,0} 不产生 0 宽渲染 | 实测 | 请求 0×0 → 钳到 `{40, 8}`，渲染 391 B / 8 行 / 每行宽 40 |
| 多行粘贴仅一次发送 | 实测 + spec | `\e[200~第一行\n第二行\n第三行\e[201~\r` → 解码出 1 个 `PasteEvent` + 1 个 `Enter`，粘贴内容整体入框未发送；`input_spec` 14 examples 覆盖边界 |
| markdown 四类渲染正确 | 实测 + spec | `Heading,Paragraph,ListItem,CodeBlock` 四类块；渲染行 `结论` / `粗体 与 斜体` / `- 列表项` / `  ```crystal` + `  │ puts 1`；`markdown_spec` 18 examples |
| CJK/emoji/组合符/区域指示符混排对齐 | 实测 | `中文`=4、`👍`=2、`e+U+0301`=1、`🇨🇳`=2、`│─▸↑…`=5、`a中👍é🇨🇳`=8；12 列折行得 12/11/12 宽的三行 |
| 鼠标点击与滚轮生效 | 实测 + spec | `\e[<0;5;3M` → `Left@(4,2)` 命中左栏会话；`\e[<65;5;3M` → `WheelDown`；`scroll_by(3)` 使 `scroll 0 → 3`；`input_spec` 覆盖审批卡 `y/n` 命中 |

宽度口径提醒：`Widget::Text.width_of` 是**单簇**宽度，整串必须用 `Widget::Text.display_width`；
误用 `width_of` 传整串会得到饱和值 2（与 termisu 的 `grapheme_width` 同款陷阱）。

ambiguous width 决策（沿用 WP1 结论）：接受 termisu 固定的 `AMBIGUOUS_WIDTH = 1u8`，
不做终端探测。CJK「ambiguous-wide」终端下 box/arrow 字形仍可能错位，属已知限制。

## M7.3 三 Tab 与 New Agent 向导验收（#430–#434）

| 项 | 判据 | 证据 |
|---|---|---|
| 三 Tab 切换 | spec | `chrome_spec`/`tui_cli_spec`：`Ctrl-T` 顺序 Agent→Today→Commitments→Agent，指示行显示 `[Agent] [Today] [Commitments]` |
| Today 六段 | spec + e2e | `today_tab_spec` 10 例（当前事项/下一固定/今日任务/Projection/容量缺口/Inbox 顺序、空态「无进行中事项」、Inbox 空整段隐藏）；`today_dayend_flow_spec` 真 gateway |
| 日终四操作 | spec + e2e | `Ctrl-D` 打开 `DayEndDialog`；完成/改期/缩范围/退 Inbox 的 `today.dayend` 参数形状由 `today_tab_spec` 校验；改期缺时间客户端拒绝；overdue 改期禁用并显原因（`due_wall` 无字段可判，交服务端 409 原话） |
| Commitments 列表/过滤/详情 | spec + e2e | `commitments_tab_spec` 9 例（七态排序、徽标、过滤映射、空态、详情全字段）；`commitments_flow_spec` 真 gateway |
| New Agent 向导 | spec + e2e | `agent_wizard_spec` 8 例（两步、ID/tag 校验、Tab 展开、params 形状）；`wizard_flow_spec` 真 gateway（`Ctrl-N`→选模板→填 beta→创建并选中、写盘与 config.yaml 齐备） |
| 30 秒轮询 + `Ctrl-R` | spec | `today_tab_spec`/`commitments_tab_spec` 的 `fresh?`/`age_text` 用例；`Ctrl-R` 按 Tab 返回 `:refresh_today`/`:refresh_commitments` |
| 文档回写 | 本卡 | `tui-conversational-console.md §6.1`、`fork-join-lifecycle.md §5.1`（实施注）、`tui-agent-view.md §3.6/§3.7/§9` 均已改 |

**未实测（诚实记录）**：以上 e2e 均在「普通文件注入按键」的非 TTY 路径跑通，未在真实终端手按
（与下方 M7.8 已知限制同源：Windows IOCP 下交互式管道 stdin 不唤醒 `Channel#send`）；
真终端手按须按 [tui-acceptance.md](../process/tui-acceptance.md) 在带真实 provider 的机器上重跑。
向导未覆盖「模板克隆后热重载失败回滚」的界面路径（服务端 `publish_clone` 有单元覆盖）。

## M7.4 Skill 沉淀闭环验收（#443）

| 项 | 判据 | 证据 |
|---|---|---|
| 全链：执行 → 候选 → 审批 → 落盘 → 按需加载 → usage | e2e | `spec/platform/cli/skills_m7_e2e_spec.cr` 第 1 例：用户纠正部署顺序 → 审查候选 → 批准 → `skills/deploy-runbook/SKILL.md` 落盘 → 下一轮 system prompt 只含 `- deploy-runbook: 部署顺序：先迁移再发版`、不含正文 `## 步骤` → 假 provider 发 `skills.view` 取回正文 → `.usage.json` 记到技能名、`.ledger.jsonl` 有记录 |
| 审批拒绝路径 | e2e | 第 2 例：拒绝后 `skills/deploy-runbook/SKILL.md` 不存在，且不产生 usage |
| fork role 接线 | e2e | 第 3 例：`handle_fork_command` 的分身 system prompt 含 `- generic-skill`/`- research-card`、不含 `- ops-card`，且不含任何正文 |
| 索引稳定性（prompt cache） | unit | `spec/agents/skills/index_spec.cr`：按名排序、`render` 反转输入后字节一致、只含名称/描述/角色与锁定标记 |
| 审查契约与排除项 | unit | `spec/agents/skills/review_spec.cr` 7 例：四类值得沉淀/四类排除、优先级顺序、坏条目丢弃不影响好条目、`max_ops` 截断、provider 失败转 error |
| 变更通知 | unit | `src/platform/cli/gateway_skills.cr#skill_index_notice` 按会话摘要只在变化时追加一行；未变化时返回空串（`skills_wiring_spec` 的空库/allowlist 用例） |
| usage / archive / restore | unit（#444 既有） | `spec/agents/skills/usage_spec.cr`、`curator_spec.cr`：计数、独占锁、stale 只认证据、pin/lock 免自动归档、archive→restore 不丢内容 |
| 非目标零越界 | 目录检查 | 全库无市场/远端安装/`scripts/` 执行入口；`skills.manage` 只接受 `create`/`patch`/`write_file`/`remove_file`/`archive`；无 LLM 自动合并路径（`curator` 的合并默认关闭） |
| 文档回写 | 本卡 | `spec/12-plugin-layer.md`（注入改为索引 + 新增 WP3 bullet）、`plan/wbs/m7-projection.md`（WP2–WP5 实施记录）、`proposals/skill-sedimentation.md §7.1` |

**未实测（诚实记录）**：审查链路用桩 provider 验证契约与装配，未评价真实 LLM 的「值不值得沉淀」判断质量；
Windows 上 reparse/symlink 防护用例依赖管理员权限（与 `plugin_lifecycle_spec` 同一限制，本机 2 例以错误记录而非失败）；
未做多机并发写 `.usage.json` 的压测（单机 8 进程 × 20 次见 #444 记录）。

## M7.5 实时请求指标验收（#455）

| 验收项 | 证据 |
|---|---|
| 重试只归属成功 attempt | `spec/agents/retry_attribution_spec.cr`：同模型重试后 `retry_count=1`、TTFT/tokens/s/缓存率取自成功段 |
| 备用模型接棒独立计数 | 同上：`fallback_count=1`、`retry_count=0`、最终 `model` 为备用模型 |
| 工具轮/空档不计入生成时长 | 同上：两请求之间 1.2s 墙钟空档后，各自 `generation_ms ≤ 50` |
| 断线重连不重复累计、不串会话 | `spec/admin/tui/reconnect_spec.cr`：同 `last_request_id` 快照 `:ignored`；两会话隔离 |
| 缺失 usage 显示 `n/a` 不折叠 0 | 同上：空 usage 时 `cache/ctx` 为 nil，指标栏渲染 `n/a` |
| 重试/备用次数可见 | `spec/admin/ipc/metrics_spec.cr` 快照字段 + `reconnect_spec.cr` 展开态「重试 2 · 备用 1」 |
| 文档与行为一致 | `spec/04-architecture.md` §4.2.1、`spec/09-admin-protocol.md` §9.2 已回写 |

**未实测（诚实记录）**：真实 provider 的 TTFT/tokens/s/缓存命中率显示需要真实凭据与交互式终端，本卡用确定性 provider 与事件夹具验证链路；终端截图/录屏待真机验收补。Windows 上 `plugin_lifecycle_spec` 的 symlink 用例因本机权限报错，与本期无关。

## M7.6 本地优先网页搜索与正文抓取验收（#484）

| WP | 卡 | 交付 | 结论 |
| --- | --- | --- | --- |
| WP0 | #480 | Crystagiri 与 DNS 钉扎 spike、结论写入提案 §9.1/§9.2 | ✅ PR #595 |
| WP1 | #481 | `web` 配置模型（两个能力默认关闭）与 `TransportGuard` | ✅ PR #603 |
| WP2 | #482 | `Fetcher` / `Extractor` / `FetchCache` / `web.fetch` | ✅ PR #620 |
| WP3 | #483 | `SearchProvider` / `SearxNG` / `WebSearchTool` / `SearchCache` | ✅ PR #629 |
| WP4 | #484 | per-turn 装配、缓存跨 turn 复用、`§13` 日志、`query` 脱敏 | ✅ 本 PR |

### 装配与热更新

| 验收项 | 证据 |
| --- | --- |
| 默认关闭时两工具不可见 | `spec/platform/cli/web_tools_wiring_spec.cr`：turn 的 system prompt 里既无 `web.search` 也无 `web.fetch`，`memory.search` 照常 |
| 启用后进工具面 | 同上：`web.search.enabled` 与 `web.fetch.enabled` 都置真后，两个名字都出现在 prompt 里（两项独立启用，没有合并的 `web.enabled` 开关） |
| 热更新下个 turn 生效、无需重启 | 同上：改盘上配置 → `trigger_reload` 返回 `accepted=true` 且 `restart_required` 为空 → 下一 turn prompt 里出现两工具 |
| 不进 `default_registry` | `src/tools/executor.cr#default_registry` 未改动；注册只发生在 `GatewayWebFace#register_web_face`（`gateway_dispatch.cr` 的 `attenuated_registry` 调用它） |
| reception / fork 只读档不收录网页工具 | `Agents::Reception::READ_ONLY_TOOLS` 与 fork 的 `DEFAULT_READ_ONLY` 逐一核对：都不含 `web.search` / `web.fetch`（零改动）——前台只读档不会因此多出联网能力 |
| 白名单裁剪 | `spec/tools/web/registration_spec.cr`：`Tools::Web.apply_face` 先注册再 `restrict_to`——`["memory.*"]` 让两工具都不见（会把两步反过来吗？该用例会红）、`["web.search"]` 只留一个 |
| 两个缓存跨 turn 复用 | `spec/tools/web/face_spec.cr`：`web.cache` 不变时 `refresh` 返回同一对实例且条目存活；变化才重建。`spec/tools/web/registration_spec.cr` 另行证明注册出来的工具**真的用了**注入的缓存（搜索侧预置命中项 → `cached:true` 且不打远端；抓取侧比对 `fetcher.cache` 实例） |
| 日志字段与隐私 | `spec/tools/web/observability_spec.cr`：fetch 只记 host/状态/耗时/字节/双截断/缓存，搜索词、URL path/query、正文均不出现 |
| `query` / `url` 脱敏 | `Registry::SENSITIVE_KEYS` 含两者；`spec/tools/executor_spec.cr` 断言 `redact` 后搜索词消失，`observability_spec.cr` 抓 `sebas.tools.executor` 源的 `args=` 行断言完整 URL 不出现（工具自身日志干净不等于调用链干净） |

### 真机证据（Windows 11 / Crystal 1.22.3 / 2026-12-09）

| 项 | 结果 |
| --- | --- |
| 公开文章页正文 | `https://www.rfc-editor.org/rfc/rfc2616.html` → `status=200`、提取 5000 字符、`truncated=true`；正文里无 `<script`、无 `function(`、无导航词；标题 `nil`（该页无 `<title>`/`<h1>`，按契约留空不编造） |
| `127.0.0.1` / 私网 / 元数据被拒 | `http://127.0.0.1:8080/`、`http://10.0.0.1/`、`http://192.168.1.1/`、`http://[::1]/`、`http://169.254.169.254/latest/meta-data/` 全部 `blocked_address` |
| 精确 allowlist 例外 | `allowed_hosts: [127.0.0.1]` + 本机桩：文章页 200 且提取出「Hello This paragraph survived extraction. puts \"kept\"」（`nav`/`footer`/`script` 已剔除），脚本列表不缓存 |
| JS 空壳页 | 本机桩只含 `<script>`：`empty_extraction`（消息提示需要 JavaScript 渲染），不启浏览器 |
| 搜索真机 | 指向可达实例 `https://searx.tiekoetter.com`：实例返回 429 → 工具输出 `rate_limited`，日志一行 `provider=searxng status=rate_limited`，未重试 |

### 门禁（本 PR head，2026-12-09）

| 命令 | 结果 |
| --- | --- |
| `crystal tool format --check` | 通过（exit 0） |
| `crystal spec` | `1609 examples, 1 failures, 2 errors, 10 pending`（3 条为本机 Windows 基线：`spec/plugins/runner_wp5_spec.cr:37` 进程树超时、`plugin_lifecycle_spec.cr:216`/`:360` symlink 权限；同一 head 在 main 上可复现） |
| `./bin/ameba` | `494 inspected, 0 failures` |
| `ruby tools/check_docs.rb` | FAIL 0，WARN 53（历史存档长行存量） |
| 三平台 CI | `spec / ubuntu-latest`、macOS spec job、`spec / windows-latest` 全绿（head `da4efa0`） |
| 三平台 spec | 以 CI 为准（ubuntu / macOS / windows 三个 spec job） |

### 未实测 / 已登记

- **本地 SearXNG ≥5 条真实结果未实测**：本机能触达的公开实例当前返回 429（`rate_limited` 映射已真机验证）；本机 Docker Desktop 无可用镜像源，`searxng/searxng` 拉取 20 分钟无进展后放弃。搜索链路本身由 12 条 provider 用例 + 1 条真 HTTP 往返用例（#483）覆盖。
- **网关级白名单 e2e 被既有缺陷挡住**：`agents.<name>.tools.allow` 存在时，gateway 规格进程在 turn 结束、`shutdown` 返回之后以异常状态退出（#630，已用「撤掉本 PR 接线」证明与本卡无关）。白名单行为因此只有注册表层单测覆盖。
- **客户端限流未实现**：`web.limits.max_concurrent` / `requests_per_minute` 仍无消费者；本次只映射 provider 侧 429。
- **提案实施状态回写**：`docs/design/proposals/web-search-fetch.md` 属 `proposals/` 作者门禁路径，非 Maintainer 身份不能改；本节与 `plan/wbs/m7-projection.md` 的落地记录已承载等价信息，提案侧待 Maintainer 补。
- ~~`04-architecture.md` §4.2.2 的「装配尚无调用者」已过时~~：**已由 #633 / PR #634 修正**为「已接线」，并补上 `query`/`url` 脱敏前置。
- **`gateway_dispatch.cr` 仍超体量上限**：399 物理行 / 406 等效屏幕行（本卡从 402/409 降下来，未达标），已开 #632 跟进，不在本卡夹带拆分。

## 许可证核验

- `shard.yml` 仍是 `license: MIT`。
- 依赖 14 个：`db` / `sqlite3` / `file_watcher` / `crystal_llm` / `crest` / `http-client-digest_auth` /
  `http_proxy` / `cookie_jar` / `awscr-signer` / `jwt` / `openssl_ext` / `termisu` 均声明 `license: MIT`；
  `bindata`（2018 ACA Projects）与 `ed25519`（2022 Place Technology Limited）虽无 license 字段，
  `LICENSE` 正文为 MIT。
- 全仓 `grep -ril "affero" lib/*/LICENSE* lib/*/shard.yml` 为空 → **依赖树无 AGPL 传递依赖**。
  Crysterm（AGPL-3.0，含 `crystallabs/tput` 无 Windows 分支）仍未引入。

## e2e 复现方式（供复核者重跑）

拓扑：`bin/sebas.exe gateway --config <cfg>`（后台常驻）+ 本地 OpenAI 兼容 stub
（WEBrick，`POST /v1/chat/completions` 回固定文本，`127.0.0.1:18999`）+ `bin/sebas.exe tui --config <cfg>`。

配置要点：`gateway.http.port: 0` / `gateway.ipc.port: 0` / `gateway.data_dir` 指向自带目录；
`providers.stub.base_url: http://127.0.0.1:18999/v1` + `protocol: openai-compatible`；
`agents.main.model: gpt-stub` + `provider: stub`；`channels.tui.accounts[local]`；
`bindings: - { channel: tui, account: local, peer: operator, agent: main }`。

驱动：按键经**普通文件**注入（`bin/sebas.exe tui --config <cfg> < keys.txt > out.bin 2> err.txt`），
`keys.txt` 内按需预写 `你好\r` 与 `q`。帧为 termisu 差分渲染（逐行 `\e[<row>;1H`），
去 ANSI 用 `gsub(/\e\[[0-9;?]*[a-zA-Z]/, "")`，**不能**按 `\e[H\e[2J` 切帧。

### 未实测（诚实记录）

- **交互式管道 stdin 不生效（Windows）**：把 `IO.pipe` 传给 `sebas tui` 后写按键，
  进程不消费——帧字节数恒定（3498→3499），只有写端 `close`（EOF）后才退出；
  写 `abc` 无回显重绘、写 `q` 不退出。已排除解码层（`HeadlessScreen` 单独在管道上正常）、
  CLI 层（独立探针直调 `App.run` 行为一致）、调度器冻结（`spawn`+`sleep` tick 正常）、
  Crystal 管道读（`STDIN.gets` 正常）；带时间戳的探针显示 `Channel#send` 已执行，
  但主 fiber 的 `select ... when timeout 2.seconds` 既未收到值也未按时超时。
  归因为 Windows IOCP 下 `Channel#send` 无法唤醒另一 fiber 的 `select`（与 #367 同族，
  但此处是 100% 稳定复现而非偶发崩溃），**未在真实 TTY 下验证是否同样受影响**。
- MSYS 命名管道（`mkfifo`）在本机 `Permission denied`，`setsid` 不存在，
  `Termisu::Testing` 的 PTY 仅 POSIX —— Windows 上暂无真实 PTY 方案，上述交互路径
  只能由 `spec/admin/tui/app_spec.cr`（同进程 `IO.pipe` 直调 `App.run`）覆盖。
  **另立跟进项**：Windows 上的交互式输入路径需在 #367 上游修复后重测，或补一条
  「非 TTY 下事件循环唤醒」的回归。
- 真机多终端并发、Linux/macOS 终端手按、真实 provider 的端到端：仅由 spec 与 CI 三平台覆盖。

## 独立核验与整改

本文件已由 #90 / PR #635 补齐 M7 期级门禁证据（§14 勾稽、条件表、No-Go 判定与回放证据）；M7 期级门禁的**独立核验**由 Verifier 两阶段执行，结论与整改记在 PR #635 及其 review 记录里。原「本文件只承载 M7.8 子期证据」的定位已作废。
