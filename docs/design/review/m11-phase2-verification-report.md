# M11 阶段二终验报告（独立 Verifier，第二轮复核）

- 日期：2027-01-01（macOS arm64 本机，crystal 1.22.3 / ruby 3.4.13，经 mise）
- 核验对象：独立沙箱 `/tmp/sebas-m11-phase2`（origin 全新 clone，基线 commit `10360dede2167e36f493bfa5abe76447c6b05aad` = PR #1312 squash 合并进 main 的 M11 收口提交；`git log -1` 实证，`git status` 0 改动）
- 角色：独立 Verifier（只读进程；本进程不读取先前核验对话，仅依据任务材料与沙箱现场独立核验；唯一写动作为本报告文件）

## 一、逐项核验结果

### 1. 首轮六应修落位复核

| # | 应修项 | 结果 | 证据（命令与输出） |
|---|---|---|---|
| ① | 9 个验收夹具 `-Wl,--no-export-dynamic` 注解加 `{% if flag?(:linux) %}` 包裹；macOS 编译链接成功 | **落位** | `grep -rn "no-export-dynamic" spec/` 命中恰好 9 处（m11_3/4/5/6/7、m12_2/3/4/6），逐个查看均在 `{% if flag?(:linux) %}`…`{% end %}` 内（如 `spec/support/m11_3_acceptance_support.cr:23-25`）。macOS 实证：本机全量 `crystal spec` 编译+链接成功并跑完（3906 例，见下），首轮「链接必败」已消除 |
| ② | gate 头部范围行订正＋7 处子期「并入」勾选框置位 | **落位** | `m11-gate.md` 第 6 行：「范围：M11 主线七包段与 M11.2–M11.8 八个子期验收段（全部并入）…」。并入勾选框 7 处全部 `[x]`：行 62（主线：M11.2–M11.8 已并入）、119（M11.2）、181（M11.3）、222（M11.4）、265（M11.5）、306（M11.6）、355（M11.7）；无 `[ ]` 状态的并入残留（各行的 `[ ]` 均为「独立 Verifier 终验」「release notes 披露」「发版产物校验」等尚待本阶段/发版流程的合法未勾项） |
| ③ | 15-risks §15.1 第 25 条 M11 冻结条目 | **落位** | `docs/design/spec/15-risks.md:107`：「25. **M11 期级冻结未并入与未验证项**（2027-01-01 Maintainer 裁决照 M10 先例冻结披露…）」含 ① gateway 运行中 cron→回执端到端（#952）② M11.8 真实模型身份问答遵循度两条 |
| ⑤ | gate 文末「M11 期级 M-gate 总结与判定」节 | **落位** | `m11-gate.md:395`：「# M11 期级 M-gate 总结与判定（收口增补 2027-01-01；Go/No-Go 待 Maintainer 裁决）」，末行含「**[ ] Go　[ ] No-Go**（待 Maintainer 附日期与理由签字…）」，符合 m10-gate 先例格式 |
| ⑥ | M11.8 段 CI run id 回填 | **落位** | `m11-gate.md:386`：「CI run `51665047083`、Verify PR run `51665047307`，head `9cd511af`」；期级总结节（397 行）同口径记载 |

**冻结三条件口径一致性**：gate 期级总结节（397 行）、README 英文限制段（`README.md:79-81`：「Session-model verification status (v0.9.0, freeze disclosure per Maintainer ruling 2027-01-01)… cron-triggered receipts on a running gateway (#952) and real-model identity Q&A are frozen / unverified…」）、15-risks §15.1 第 25 条——三处均为同两条冻结项（#952 cron 回执真机链路、真实模型身份问答），口径一致。

### 2. 标准四条（沙箱内实跑）

| 门禁 | 命令 | 结果 |
|---|---|---|
| format | `mise exec -- crystal tool format --check` | exit 0 |
| 全量 spec | `mise exec -- crystal spec` | **3906 examples, 0 failures, 4 errors, 10 pending**（6 分 11 秒）。4 个 error 全部为「回环 socket 断连」环境基线类：`spec/admin/hook_hmac_http_spec.cr:70`、`:150`（Connection reset by peer）＋ `spec/acceptance/m12_2_webhook_e2e_acceptance_spec.cr:14`（Connection reset）、`:323`（Broken pipe）——与本机常驻 gateway（18791/18790 占用）环境一致，与 gate 总结节记载的基线分类（hook_hmac_http 2＋m12_2 webhook 2）逐条对上；本轮 M12.5 discovery 2 例与 m12_10 web/ 1 例未复现，红数少于基线 7 例。0 failures；0 例 M11 范围失败/错误 |
| ameba | `crystal build -o bin/ameba lib/ameba/bin/ameba.cr && ./bin/ameba` | 1166 inspected, 0 failures（exit 0） |
| release build | `mise exec -- crystal build --release -o bin/sebas src/main.cr` | exit 0（2 条 `Time.monotonic` 弃用 warning，既有风格告警非错误）；`./bin/sebas version` → `sebas 0.8.0 (10360dede216)`，commit 与沙箱基线一致。版本号 0.8.0 为发版前既有口径（M10 gate 同口径），v0.9.0 由后续 release PR 提升 |

（注：ameba 首次构建因沙箱无 `bin/` 目录链接失败一次，`mkdir -p bin` 后通过，环境操作非代码问题。）

### 3. 文档门禁

| 门禁 | 命令 | 结果 |
|---|---|---|
| check_docs | `ruby tools/check_docs.rb` | 「检查 244 个 Markdown 文件：FAIL 0，WARN 67」，exit 0（WARN 为存档行号锚与体量告警，工具放行） |
| verify docs | `ruby tools/sebas-process verify docs m11-gate.md gates.md 14-roadmap.md 15-risks.md README.md` | conclusion「通过」，blocker 0 / must_fix 0 / acceptable 0 / unverified 0，ok=true |
| anchors | `ruby tools/anchors_extract.rb <五文档> --output /tmp/verifier-m11-anchors.json` → `ruby tools/sebas-process verify anchors …` | 提取 12 条锚点、跳过 0 外部引用；verify anchors conclusion「通过」，exit 0 |

### 4. 八段 E 条目抽验（每段 1–2 条，读 spec 源码核对）

| 段 | 抽验条目 | 结果 |
|---|---|---|
| M11 主线 | E2 同发送者两群两会话/同群共会话保 sender_id：`spec/platform/cli/conversation_session_e2e_spec.cr:70`；E10 通配不配 group：`spec/routing/binding_spec.cr:67-77` | 均对上（用例名、oc_a/oc_b 断言、group/nil/fallback 断言与 gate 描述一致） |
| M11.2 | E3 amf 版本键整批拒绝：`spec/platform/config/agent_manifest_parser_spec.cr:97-108`；E8 主配置整节点覆盖：`spec/platform/config/agents_d_spec.cr:52-64` | 均对上（"is required"/"must be v1"、`origin: "config"`、整节点覆盖日志） |
| M11.3 | E1 层闭集与日期校验：`spec/agents/memory_spec.cr:19,74,77`（LAYERS 五层、拒 2026-02-29、拒 ../SOUL）；E15 fingerprint_changed：`spec/agents/memory_consolidator_spec.cr:284` | 均对上 |
| M11.4 | E2 done 恰一封＋幂等键：`spec/acceptance/m11_4_report_e2e_acceptance_spec.cr:62-82`（adapter 1 封、`tool-send:report:evt-m114-e2:done`、`report:evt-m114-e2:done`、缺省 on 无发送）；E8 七变量与未知占位：`spec/orchestration/report_delivery_spec.cr:7-12` | 均对上 |
| M11.5 | E6 中文检索：`spec/sessions/search/transcript_indexer_spec.cr:68-70`、`transcript_search_gc_spec.cr:27-44`（北京命中/短语相邻/字面化）；E11 伪造行真值校验：`spec/platform/store/transcript_search_store_spec.cr:234-264` | 均对上 |
| M11.6 | E9 校准：`spec/sessions/compaction/token_trigger_spec.cr:123-131`（Calibration 3.0、1000×3=3000≥2500 触发）；E12 工具轮不入样本：`spec/acceptance/m11_6_compaction_token_e2e_acceptance_spec.cr:390` | 均对上 |
| M11.7 | E2 webhook 同形封口：`spec/acceptance/m11_7_terminal_seal_e2e_acceptance_spec.cr:88-110`（POST /hooks/m117-e2 → 202、sealed 1「M117 E2 摘要」、锚点=尾、open nil、dormant、compaction 1）；E14 重放/恢复：`spec/orchestration/run_replay_spec.cr`（runs.replay）＋ `spec/orchestration/run_end_registration_spec.cr`（resume_interrupted） | 均对上（E2 的 gate 证据列写 `run_end_registration_spec.cr`，HTTP 202 断言实际在验收 spec、会话命名与登记在 registration spec——证据拆两文件，实质齐备，见可留 b） |
| M11.8 | E4 时钟三模式：`spec/agents/identity_prompt_spec.cr:145-157`（Asia/Shanghai → Date: 2026-12-23 / Time: 2026-12-23T20:31+08:00 / off 无时间行）；E7 关闭逐字节：`spec/platform/cli/m11_8_identity_acceptance_spec.cr:155-218`；E6 fallback：同文件 240-278（fallback_count=1、complete/stream 改写） | 均对上 |

### 5. No-Go 红线抽验（2 条）

| 红线 | 防线 spec | 结果 |
|---|---|---|
| M11.3 红线 3「关闭注入后 system 消息仍有变化」 | `spec/platform/cli/memory_injection_e2e_spec.cr:196`「E5 关闭对照：inject.enabled=false 时 system 消息与无记忆文件的此前输出逐字节一致」，断言 `off_content.should eq(base_content)`（~222 行） | 防线存在、断言覆盖红线场景（逐字节 ==） |
| M11.8 红线 ①「身份块含秘密/路径/其他 agent 信息」 | `spec/platform/cli/m11_8_identity_acceptance_spec.cr:187-192`：`should_not contain` Language:/alice@example.com/secret.example.invalid//agents/main/cwd/sk- 六连断言；且 Loader 配置含 `base_url: https://secret.example.invalid/v1` 专门注入（164 行） | 防线存在、断言覆盖泄密/路径/peer 场景 |

### 6. gh 只读核验

- `gh pr view 1312 --json state,mergeCommit,statusCheckRollup`：state=**MERGED**，mergedAt 2027-01-01T03:18:21Z，mergeCommit oid `10360dede216…`（与沙箱基线一致）。必检全 SUCCESS：changes/docs/verify/e2e static/ameba/spec ubuntu/spec windows/verifier/final-verdict（CI run 53079601392、Verify PR run 53079599163）；「release build」SKIPPED 为既有口径；「publish verdict」SKIPPED 为非打回路径的正常跳过。未观察到本轮 ubuntu spec 失败（无重跑痕迹需求）。
- `gh api repos/ShiningRay/sebas/milestones/10`：`{"number":10,"state":"open","open_issues":16,"closed_issues":51,"title":"M11 · v0.9.0 全渠道外部对话会话模型与 Agent 会话视图"}`——milestone #10 仍 open。

## 二、未实测项及原因

1. Linux/Windows 本机 lane 未跑（本机为 macOS arm64）：由 PR #1312 CI ubuntu/windows spec 双腿 SUCCESS 覆盖（run 53079601392）。Linux 上 `{% if flag?(:linux) %}` 分支实际注入 `-Wl,--no-export-dynamic` 的行为本机未直接实测，CI 绿为间接证据。
2. 9 个夹具的单文件定向 spec 编译未逐一单独执行：全量 spec 已整体编译链接并跑完，夹具注解在 macOS 下不生效（不注入 ldflags）已由全量跑通实证，无需逐文件重验。
3. 真机/真实模型项（#952 cron 回执真机链路、真实 LLM 身份问答）属冻结披露项，按 Maintainer 2027-01-01 裁决不在本版验证范围。

## 三、三级结论

- **阻断：0**
- **应修：0**（首轮 6 项应修全部落位，见第一节；无新增）
- **可留：2**
  - a) 全量 spec 4 errors 为本机回环 socket 环境基线（与 gate 总结节定性一致，本轮红数 4 低于基线 7），CI 双腿全绿佐证非代码回归——维持「环境基线」口径即可，不改代码。
  - b) M11.7 E2 的 gate 证据列写 `run_end_registration_spec.cr`，HTTP 202 与封口断言实际在 `spec/acceptance/m11_7_terminal_seal_e2e_acceptance_spec.cr`（会话命名/登记在 registration spec）。证据拆两文件、实质齐备，措辞层面可在后续文档维护中补全路径。

## 四、终验结论

**通过。**

依据：首轮 6 项应修全部实证落位；标准四条全绿（全量 spec 3906 例 0 failures，4 errors 均为已定性的本机回环 socket 环境基线，且少于 gate 记载的 7 例基线）；文档三门禁通过（check_docs FAIL 0 / verify docs 通过 / anchors 12 条通过）；八段 E 抽验 16 条与两条红线防线全部核真；冻结三条件三处口径一致；PR #1312 已 MERGED 且必检 CI 全绿、milestone #10 保持 open。0 阻断、0 应修。可以进入 Maintainer Go/No-Go 裁决（gate 文末 [ ] Go / [ ] No-Go 待签字）。
