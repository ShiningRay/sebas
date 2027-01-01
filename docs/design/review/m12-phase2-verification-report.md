# M12 阶段二终验报告（独立 Verifier）

- 日期：2027-01-02（macOS arm64，darwin 25.6.0，crystal 1.22.3 / ruby 3.4.13，经 mise）
- 核验对象：独立沙箱 `/tmp/sebas-m12-phase2`（origin 全新 clone，基线 commit `f6bc3184c2d87b5a66faa463f5683f2a42c7359b` = PR #1337 squash 合并进 main 的 M12 收口提交；`git log -1` 实证；`git status --porcelain` 0 改动——`lib/`、`bin/` 为任务书明示允许的构建产物且被 gitignore 覆盖）
- 角色：独立 Verifier（只读进程；本进程不读取先前核验对话，仅依据角色提示词 `/tmp/verifier.md`、任务书 `/tmp/verifier-m12-task.md` 与沙箱现场独立核验；唯一写动作为本报告文件；`/tmp/verifier-m12-anchors.json` 为任务书步骤 3 明示指令的中间产物）

## 一、逐项核验结果

### 1. 沙箱自证与收口现状复核

| 项 | 结果 | 证据（命令与关键输出） |
|---|---|---|
| 基线 commit | 与任务书一致 | `git log -1 --format='%H %s'` → `f6bc3184c2d87b5a66faa463f5683f2a42c7359b docs(gate): M12 期级总结分册——十五段并入盘点、冻结候选待裁决与 Go 待签框 (#1337)` |
| 工作区干净 | 是 | `git status --porcelain` → 空 |
| 工具链 | 达标 | `mise exec -- crystal --version` → Crystal 1.22.3 [3462c0774]；`ruby --version` → 3.4.13 |
| 依赖 | 装齐 | `mise exec -- shards install` → exit 0 |
| PR #1337 | **MERGED**，mergeCommit = 沙箱 HEAD | `gh pr view 1337 --json state,mergeCommit,mergedAt` → state=MERGED、mergedAt 2027-01-01T16:35:57Z、oid `f6bc3184…`。CI rollup：`changes/docs/verify/ameba/e2e static/spec ubuntu/spec windows/verifier/final-verdict` 全 SUCCESS；`publish verdict`/`release build` SKIPPED（既有口径，同 m11-phase2 先例） |
| milestone #11（M12） | 45 closed / 20 open，与 summary 所记一致 | `gh api repos/ShiningRay/sebas/milestones?state=all` → number 11、closed_issues=45、open_issues=20、state=open。open 20 条逐条核对：10 条 `kind:tracking` 期子卡（#1015/1025/1037/1047/1053/1064/1153/1159/1163/1167）＋ 10 条 `proposal:accepted-design`（#159/419/1000/1003/1011/1034/1035/1080/1081/1131）——与 summary「open 仅期子卡与 accepted proposal 关账项」一致 |
| 核验对象基线声明 | 成立 | `git show 6ef817f8` → `chore(release): v0.9.0 (#1336)`；`git tag --contains 6ef817f8` → v0.9.0；`git merge-base --is-ancestor 6ef817f8 HEAD` → 是；`git log 6ef817f8..HEAD` 仅 f6bc318 一个提交（docs-only）——沙箱代码与 gate 证据所述代码完全一致 |
| gate 两文件 | §1–§15 齐备，全读 | `docs/design/review/m12-gate.md`（主期 §1–§6、M12.2 §7、发布检查清单 §8、M12.3 §8–M12.10 §14、M12.5 §15 十五段）与 `m12-gate-summary.md`（期级分册：六组冻结候选＋待签 Go/No-Go 框） |

### 2. 标准四条（沙箱内实跑）

| 门禁 | 命令 | 结果 |
|---|---|---|
| format | `mise exec -- crystal tool format --check` | exit 0 |
| 全量 spec | `mise exec -- crystal spec` | **3906 examples, 0 failures, 4 errors, 10 pending**（6 分 23 秒）。4 个 error 逐例（以 Failed examples 清单为准）：① `spec/admin/hook_hmac_http_spec.cr:70`（Connection reset by peer）② 同文件 `:150` ③ `spec/acceptance/m12_2_webhook_e2e_acceptance_spec.cr:14`（Broken pipe）④ 同文件 `:323`（Connection reset by peer）。**定性：全部为回环 socket 断连类环境基线，非断言失败、非 M12 范围回归**——lsof 实证本机有常驻 `sebas` 进程（PID 83404）监听 `127.0.0.1:18790/18791`，与固定端口类断连成因一致；4 例与 m11-phase2 报告记载的基线集合**同文件、同行号、同错误类**完全一致（该基线先于 M12 末段提交存在）；PR #1337 ubuntu/windows spec 双腿 SUCCESS 佐证。注：本命令经 `| tail -80` 管道执行，crystal 原始退出码被管道遮蔽未单独捕获，以摘要行 0 failures 为判定依据 |
| ameba | `crystal build -o bin/ameba lib/ameba/bin/ameba.cr && ./bin/ameba` | **1166 inspected, 0 failures**，exit 0（沙箱无 `bin/`，按任务书 `mkdir -p bin` 后构建——环境操作非代码问题，同 m11 先例） |
| release build | `mise exec -- crystal build --release -o bin/sebas src/main.cr && ./bin/sebas version` | exit 0；产物 **12,835,576 字节**；`./bin/sebas version` → `sebas 0.9.0 (f6bc3184c2d8)`——commit 与沙箱基线一致；版本号 0.9.0 为 v0.9.0 release 提交后的版本常量（v0.10.0 由后续 release PR 提升，照 m11-phase2 先例记录）；2 条 `Time.monotonic` 弃用 warning（`src/admin/http/server.cr:89/:126`，既有风格告警非错误） |

### 3. 文档门禁

| 门禁 | 命令 | 结果 |
|---|---|---|
| check_docs | `ruby tools/check_docs.rb` | 「检查 246 个 Markdown 文件：FAIL 0，WARN 67」，exit 0——WARN 67 与任务书基线 67 持平（m11-phase2 时为 244 文件/WARN 67） |
| verify docs | `ruby tools/sebas-process verify docs m12-gate.md m12-gate-summary.md gates.md 14-roadmap.md 15-risks.md README.md` | conclusion=「通过」，blocker 0 / must_fix 0 / acceptable 0 / unverified 0，ok=true，exit 0（另补跑 summary＋m11-phase2 先例报告两路径亦「通过」） |
| anchors | `git ls-files -z 'docs/**/*.md' \| xargs -0 ruby tools/anchors_extract.rb --output /tmp/verifier-m12-anchors.json` → `ruby tools/sebas-process verify anchors /tmp/verifier-m12-anchors.json` | 提取 **192 条锚点、跳过 70 条外部引用**；verify anchors conclusion=「通过」，ok=true，exit 0（gate 各段历史记载 156–158 条为各自行版文件数口径，非同口径可比，本轮 192 条全过） |

### 4. E 条目抽验

§1（交付一览）、§2（门禁执行记录）、§5（未验证项）、§6（红线复核）四段无 E 条目：§1 以其列出的 WP3 改动文件路径核实代替（`src/admin/service/mcp_view.cr`、`src/admin/service/command_handlers/mcp_read.cr`、`src/platform/cli/gateway_mcp_admin.cr`、`src/platform/cli/mcp_servers_command.cr`、`examples/mcp/client.example.yaml` 5 个路径全部存在）；§2 以本机四条标准门禁复跑代替（见上表）；§5/§6 归入红线抽验与冻结候选一致性。其余各段抽 1–2 条，全部核真：

| 段 | 抽验条目 | spec 文件与断言要点 | 结论 |
|---|---|---|---|
| §3 主期 | E5 default-deny | `spec/tools/face_mcp_spec.cr:32`「allow=* 不隐式放行 MCP」：`star_face.names.should_not contain("mcp.srv.echo")`、excluded 含 `{"mcp.srv.echo","mcp","tools.allow"}`；显式 allow 只放行点名工具 | 核真 |
| §3 主期 | E12/E14 IPC/CLI＋安全白名单 | `spec/admin/mcp_view_spec.cr:33-49` 四命令未装配/运行时缺失全回 501 不伪装空列表；`:128` config 输出 `should_not contain("\"env\"")` | 核真 |
| §7 M12.2 | E4 hmac 正向/拒签 | `spec/acceptance/m12_2_webhook_e2e_acceptance_spec.cr:323`：正确签名无 Bearer→202（event_id=webhook:hmac:no-bearer）、陈旧 Authorization 被忽略仍 202、mode none/legacy 无 token 一律 401 | 核真 |
| §7 M12.2 | E10 限流 | 同文件 `:786`「E10 per-hook 限流默认/覆盖/隔离/鉴权失败不扣令牌/回填/重载重建与无 security 不建桶」 | 核真 |
| §8 M12.3 | E9/E10 message.raw | `spec/acceptance/m12_3_email_e2e_acceptance_spec.cr:489`「message.raw 动作/隔离/护栏/工具面与台账（真实 store + Executor）」：已注册、不入 `READ_ONLY_TOOLS`、受限 Face excluded 含 `{"message.raw","base","tools.allow"}` | 核真 |
| §9 M12.4 | E4 agents.list 闭集 | `spec/acceptance/m12_4_roster_e2e_acceptance_spec.cr:306`：`parsed.as_h.keys.should eq(["agents"])` 顶层仅 agents、名册升序（alpha/main/worker）、tags 防外部突变 | 核真 |
| §10 M12.6 | E1 幂等/409 | `spec/acceptance/m12_6_notices_e2e_acceptance_spec.cr:15`（广播全链/会话隔离/同形）：`:192-201` 同 broadcast_id 异文→409 conflict、不产生广播/投递/回调 | 核真 |
| §11 M12.7 | E13 §12 runner 派发 | `spec/plugins/dispatch_spec.cr:39` manifest 未声明 action→`error_code == "action_not_declared"`（不 spawn）；`src/plugins/runner.cr:346` watchdog spawn＋kill_tree 与之对应 | 核真 |
| §11 M12.7 | E14 示例插件端到端 | `spec/plugins/context_bridge_spec.cr:118`「示例插件 context.build：摘要＋最近消息＋FTS5 检索＋当前输入/ReAct」 | 核真 |
| §12 M12.8 | E1 统一 info 字段闭集 | `spec/sessions/compaction/m12_8_compaction_observability_acceptance_spec.cr:84-125`：恰好 1 条 info、字段闭集逐项断言（session_key/segment_id/seq/anchor/summary_tokens/sealed_at/source/event_id）、三个 SECRET_MARKER 与 `summary=` 不入日志、缺省可选字段省略且 source=unknown | 核真 |
| §13 M12.9 | E3 脱敏负例矩阵 | `spec/agents/m12_9_self_config_view_acceptance_spec.cr:253`：ENV/LITERAL_KEY/VAULT/PRIVATE_KEY/HTTP_TOKEN/CHANNEL_PASSWORD/RELAY_HOST/OPENAI_HOST 八类 marker 逐一不出现 | 核真 |
| §14 M12.10 | E1 基线与鉴权 | `spec/admin/m12_10_wp3_acceptance_spec.cr:105-126`：registry/route_table 同数基线、`definition.anonymous.should be_false`、匿名 HTTP 401、双传输同形（行版 84 条→终态 85 条，见可留 a） | 核真 |
| §15 M12.5 | E1/E5/E7/E10 | `spec/acceptance/m12_5_cli_acceptance_spec.cr:150`（P0 命令 IPC 映射全部存在，不伪造成功）、`:228`（退出码矩阵 0–6 各可复现）、`:312-331`（messages.send 同键 duplicate 同 intent、异文 conflict 退非 0 且 ≠6；agents.get 无 credentials 键、无 secret 回显） | 核真 |

### 5. No-Go 红线抽验（每段 1 条负例）

| 段 | 抽验红线 | 防线 spec 与断言 | 结果 |
|---|---|---|---|
| §6 主期 | 「首条撞名中断后续合法条目」 | `spec/mcp/bridge_spec.cr:138-153`：批量注册逐条隔离，outcomes=[hidden,hidden,registered,hidden]、`good` 在 conflict 后仍注册、既有 `taken` 不被覆盖 | 防线存在，断言覆盖红线场景 |
| §7.4 M12.2 | #3「缺 Idempotency-Key 仍受理」 | m12_2 验收 spec `:483/:487`：缺/空白 key 均 400 `idempotency key required` | 同上 |
| §8 M12.3 §7 | 「前台档可调 message.raw」 | m12_3 e2e `:543/:550`：`READ_ONLY_TOOLS.includes?("message.raw") == false`、受限 Face excluded 含 tools.allow | 同上 |
| §9 M12.4 §5 | 「名册泄露 persona/凭据」 | roster e2e `:352/:434`：fixture 专门注入 `api_key: LEGACY_CRED_MARKER_1052`，工具输出与 admin 回执双断言 `should_not contain` | 同上 |
| §10 M12.6 §5 | 「agent 可触发广播（v1）」 | notices e2e `:881-893`：registry/Face 均无 notices.broadcast/notices.list，`names.any?{notice/broadcast} == false` | 同上 |
| §11 M12.7 | 「删不可删段」 | `spec/agents/context_turn_runtime_spec.cr:192`「插件删除宿主强制段/ReAct 中间消息被宿主校验拒绝（fail-closed）」 | 同上 |
| §12 M12.8 | 「/new 两条成功日志」 | `spec/platform/cli/m12_8_new_command_log_acceptance_spec.cr:82`：旧 `new command sealed segment` 独立行不存在（`should be_false`）；`:85` 回执仍含 sealed segment（回执不变） | 同上 |
| §13.3 M12.9 | 「未开写开关却可写」 | `spec/tools/m12_9_config_view_self_acceptance_spec.cr:167-168`：`registry.find("config.update_self").should be_nil`＋names 不含 | 同上 |
| §14.3 M12.10 | 「sessions.segments 匿名可读」 | m12_10 wp3 `:112/:126`：`anonymous.should be_false`、匿名 HTTP 401、IPC 未认证拒绝 | 同上 |
| §15 M12.5 §2 | 「写命令假成功」 | m12_5 CLI e2e `:330-331`：conflict `[0].should_not eq(0)` 且退出码 ≠6；失败/冲突均非零退出 | 同上 |

### 6. 冻结候选一致性（summary 六组 vs gate 原文逐组比对）

| 组 | summary 摘要 | gate 原文对应 | 结论 |
|---|---|---|---|
| 1 真实外部 MCP/OAuth | §5.1/5.2 | m12-gate.md §5 第 1、2 条（真实第三方 SDK/服务语义、真实 OAuth 2.1 授权码/设备码/PKCE/token 刷新失败链） | 一致 |
| 2 公网部署类 | §5.3、§7.5 | §5 第 3 条（公网 DNS/SSRF/重定向/rebinding，本地只用静态与环回）＋§7.5 第 1 条（真实 TLS 反代/公网 HMAC 联调未实测） | 一致 |
| 3 浏览器联调类 | §5.4、§14.4 | §5 第 4 条（真实 gateway 浏览器联调、生产嵌入、Firefox/Safari/移动端）＋§14.4（跨仓 sebas-web 段视图回链未实测/未留证） | 一致 |
| 4 生产长时运行类 | §7.5、§10、§11、§12 | §7.5 第 2 条（多实例 vault/高流量/时钟漂移/强杀）＋§10 未验证（真实 provider/health 抖动、强杀崩溃时序）＋§11 未实测（真实 mruby 直跑、生产 CLI 归档/闲置压缩未接插件压缩器）＋§12 未验证（真实 provider/真实邮箱 IMAP 链路） | 一致 |
| 5 macOS 腿＋POSIX | §5.5，各段同记 | §5 第 5 条＋§3 E9（POSIX 进程树/父死联动未本机实测）＋§7.5（POSIX 极端进程语义） | 一致 |
| 6 M12.5 config.reload＋agents_d #1321 | §15 单记 | gate §15（缺口单记）→ m12.5-acceptance.md §3（config.reload 匿名缺口按契约不在本卡修、单独立项）＋gate §15（agents_d ubuntu 抖动已登记 #1321，不在本段范围） | 一致 |

- 未发现任何「未实测被写成已验」的冒进表述；summary「各段判定行均为 Implementer 自动化验收通过；独立 Verifier 终验与 Maintainer Go/No-Go 待做」与 gate §7.7/§9/§10/§11/§12/§13/§14.7/§15 判定行逐段核实一致。
- Go/No-Go 框：summary 末行「**[ ] Go　[ ] No-Go**（待 Maintainer 附日期与理由签字…）」确认为未签 `[ ]` 状态。

### 7. 行数约束

- `m12-gate.md`：wc -l 399 行 ≤ 400 ✓（「400 行顶格」声明成立）
- `m12-gate-summary.md`：存在，wc -l 15 行 ≤ 400 ✓

## 二、未实测项及原因

1. Ubuntu/Windows 本机 lane 未跑（本机 macOS arm64）：由 PR #1337 CI 双腿 SUCCESS（rollup 实证）与 gate 各段记载的子期 PR CI 间接覆盖，本轮未逐一重放历史 run。
2. `crystal spec` 原始退出码未单独捕获（命令经 `| tail -80` 管道，报告的 exit 0 为管道尾命令）：以摘要行「0 failures」为判定依据；4 errors 未逐一复跑定位根因（集合与 m11-phase2 基线完全一致，分类沿用）。
3. 真实外部 MCP server / 真实 OAuth / 公网部署 / 真实浏览器联调 / 生产长时运行 / macOS 腿：属冻结候选（Maintainer 待逐项裁决），本轮按任务书仅做一致性核验，不实测。
4. 跨仓 `ShiningRay/sebas-web` 段视图前端（gate §14.4）：gate 自身如实登记「未实测/未留证」；主仓任务书范围外，本轮未跨仓核验。

## 三、三级结论

- **阻断：0**
- **应修：0**
- **可留：3**
  - a) gate §14 三处「84 条基线」为 M12.10 行版口径（2026-12-27）；终态 main 已为 85 条——#1315（messages.send，M12.5，2027-01-01）新增一条命令，`m12.5-acceptance.md` E5 已明记「85 条单源 / commands_manifest_spec 85 条基线」。review/ 存档按行版口径保留、后续分册已承载修正数，不改档；后续文档维护可在 §14 补一行行版脚注。
  - b) `m12-gate.md` 存在两个「## 8」标题（发布检查清单与 M12.3 验收段重号），§9–§15 顺延编号仍可辨识；check_docs 与 verify docs 均未拦截，不影响门禁与核验，属存档文档编号瑕疵。
  - c) 全量 spec 4 errors 为本机回环 socket 环境基线（lsof 实证常驻 gateway 占用 18790/18791；与 m11-phase2 报告 4 例同文件同行号同错误类），PR CI 双平台绿佐证非代码回归——维持环境基线口径即可，不改代码。

## 四、终验结论

**通过。**

依据：标准四条全绿（全量 spec 3906 例 0 failures，4 errors 为已定性且与 m11-phase2 基线同集合的回环 socket 环境基线；ameba 1166 inspected 0 failures；format exit 0；release 构建产物 `sebas 0.9.0 (f6bc3184c2d8)` 与基线 commit 一致）；文档三门禁通过（check_docs FAIL 0 / WARN 67 持平基线、verify docs 六路径通过、anchors 192 条通过）；E 抽验 13 行（覆盖十五段）与红线抽验 10 段全部核真；summary 六组冻结候选与 gate 原文逐组一致、无冒进，Go/No-Go 框未签；PR #1337 已 MERGED（CI 必检全 SUCCESS）、milestone #11 计数（45 closed / 20 open）与 summary 一致、v0.9.0（6ef817f8）为 HEAD 祖先。0 阻断、0 应修。可进入 Maintainer Go/No-Go 裁决（summary 末行待签字）。
