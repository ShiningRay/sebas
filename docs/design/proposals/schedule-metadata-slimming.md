# 流程元数据瘦身：kind→label、依赖→blockedBy 单源（accepted）

> 状态：**accepted（设计定稿）**。裁决：[ShiningRay/sebas#315 评论 7255157003](https://github.com/ShiningRay/sebas/issues/315#issuecomment-7255157003)（2026-11-29）；补充裁决 [评论 7255235590](https://github.com/ShiningRay/sebas/issues/315#issuecomment-7255235590)（Q2：external 按实际引用迁移）。
> Proposal 归档：[#315](https://github.com/ShiningRay/sebas/issues/315)（保持 open）。实现工作包：#331 → #332 → #333 → #334（挂期父卡 #91；#331 前置 #329）。
> 本文是唯一权威设计文档；原 Proposal 正文是问题陈述与讨论记录，冲突时以本文为准。

## 1. 决议内容

调度元数据从「Automation 六字段 + 正文依赖节 + 原生 blocked_by 三方对账」瘦身为单源：

| 维度 | 旧形态 | 新形态 |
|---|---|---|
| 执行依赖 | `automation.depends_on` + 原生 `blocked_by` + 正文「依赖」节三方对账 | **唯一事实源 = 原生 `blocked_by`**；正文与 Automation 不再承载依赖 |
| kind | `automation.kind` 字段 | **互斥 label**：`kind:design` / `kind:manual` / `kind:tracking`；无 label 即 `work_package` |
| order | 三元组数组（保留） | 不变：数组字典序、重复检测照旧；不采用裸整数拼接（有撞值风险） |
| scope | 缺省冻结全仓 | 缺省只表示**本卡**不参与并行；在途缺 scope 不再冻结其他候选 |
| gate: | 设计存在、全仓零使用 | 废除 |
| external | 数组 + Evidence 判定 | 迁移期数组自身为唯一声明（阻塞待迁移）；#332 将实际引用迁为真实前置 |

保留不撤：Automation 块仍是工作包元数据载体（order/scope）；Proposal、无 Automation 的
独立 Bug/Feature 与纯人工准备事项不进实现选卡；#190 租约契约、集中合并队列、独立
Verifier 不变；per-coordinator capacity 与 assignee 分区归 #333，本文不处理。

## 2. 关键语义裁定

1. **完成语义**：`state=CLOSED` 且 `state_reason=COMPLETED`；`not planned` 不算完成
   （#326 已落地，依赖判定沿用）。
2. **`not planned` 的 UI/判定差异（#331 实证）**：临时 issue 对（#340/#341，验证后已删）
   实测——前置以 not_planned 关闭后，原生依赖边**保留**（REST 回读 `[340]` 仍在），
   但 GitHub UI 的 Relationships 面板给该前置画对勾（视觉上「已解除」）。判定不受
   UI 影响：`Dependencies.evaluate` 仍按 `state_reason` 判 blocked，回归测试锁定。
3. **分叉 fail-closed**：迁移采用双读审计——`automation.depends_on` 与原生
   `blocked_by` 逐卡比对，对齐才迁，分叉逐卡上报拒绝，不猜哪一边正确
   （工具：`tools/migrate_single_source_deps.rb`）。
4. **写边回读**：迁移与后续建卡改卡写依赖边一律走 dependencies 专用端点并回读；
   不一致即失败，不得声称已建。单卡前置上限 100，超限 fail-closed。
5. **旧字段残留拒绝**：迁移后 `automation.depends_on` / `automation.kind` 按
   结构非法拒绝（不静默读取）——旧卡装作已迁移比显式失败更危险。

## 3. 迁移实况（#331 交付记录）

- 全仓 168 张 issue 审计：107 张对齐卡迁移（含 8 张补 `kind:` label——2 design、
  2 tracking、4 manual；work_package 免 label）；#70 分叉（`external:8` 的
  `to_i` 归零假象）按裁决留给 #332 按实际引用迁移；60 张无 Automation 卡属
  后续期欠账，归 #332 盘点。
- 迁移工具幂等：已迁移卡（无 depends_on/kind）记 skipped 不重复比对。

## 3.5 per-coordinator 容量与显式身份（#333 交付记录）

- **容量分桶**：`capacity` 只约束本 coordinator 的在途卡（本机 runs/ 记录为准）。
  本 coordinator 超额 → `wait`（排队）；其他 coordinator 的合法在途卡不占配额、
  不构成 `invalid_plan`。恢复自己的在途（resume）优先于容量排队——它不新增占用。
- **显式身份**：写路径（claim/heartbeat/queue --apply 与全部 ref 锁凭据）必须显式
  `SEBAS_COORDINATOR_ID`；hostname 隐式分桶废除，缺失/空值 fail-closed。id 必须在
  `.github/agents.yml` coordinators 有 `github_login` 映射（哈希新形态；字符串旧形态
  折叠为 id == login），错误映射 fail-closed。
- **assignee 分区**：`next`/`plan` 候选过滤 = assignee 为空或含本 coordinator 映射的
  github_login；分区只作候选过滤，不作认领锁——所有权仍由租约评论 + Status 承担。
  读路径未设置 env 时候选不过滤（单人旧语义）；第二开发者必须显式配置。
- **Triager 指派**：`MAINTAINER` 硬编码废除，指派目标 = 本 coordinator 映射的
  github_login（缺失回退 maintainers 首位）。
- 同机双 coordinator 实测（2026-11-30，离线快照）：分区隔离（alice 看到自己的卡、
  bob 被排除并选无主卡）、错误映射与缺 env 的 claim 均 fail-closed。

## 3.5 收口审计（#334，2026-11-30 回填）

- **全仓只读扫描**：open 卡带 Automation 的 59 张——51 张 work_package（零 kind
  label）、8 张恰一个 kind label；多 label、legacy `kind`/`depends_on` 残留、
  非空 `external` 残留均为 **0**。policy/lib 无整数 `depends_on`、`gate:`、
  `external:` 活跃读取（枚举码字符串与提示文案除外）。
- **行为实证**：M5 单源链真实合并七轮（#336/#337/#338/#339/#342/#343/#344）
  全部经新队列与 main 必需检查等待器；`not_planned` 负向（#331 临时卡实测，
  验证对象已清理留回执）；跨期闭包（M6 卡 ← M5 卡的 blocked_by 边随 #332
  回填并回读）；容量隔离与 scope 冲突（#333 同机双 coordinator 离线实测）。
- **分流复核（live）**：`next` 排除 tracking（`kind=tracking`）、proposal
  （`proposal 不进入 Implementer 选卡`）；`claim 77` 正确阻塞于在途 #334。
- **未验证项**：M6/M7/M8 各期的边在各自 milestone 激活前未经真实调度验证
  （激活前应跑 `tools/check_card_metadata.rb` 逐卡自检）；assignee 分区的
  双人真实并行尚未发生（单 coordinator 环境，逻辑由固定快照测试锁定）。
- **迁移清单**：#331 审计 JSON（168 张卡双读结果）与 #332 回填记录在
  PR #342/#343/#344 描述留档；本节数字为终态复核。

## 4. 与其他工作包的边界

- **#332**：#70 的 `external:8` 迁为真实前置 #4/#5；M6/M7/M8 欠账盘点与建卡硬校验。
- **#333**：capacity per-coordinator、显式 `SEBAS_COORDINATOR_ID`、assignee 工作分区。
- **#334**：迁移审计与 #315 收口（`proposal:done`）。
- **scribe.md** 的「依赖字段格式约定」随正文对账删除——依赖只写 GitHub 关系，
  正文不写依赖（写了也不读）。

## 5. 回滚边界

- 本包代码 revert 恢复三方对账与 automation.kind/depends_on 读取；已迁移的卡
  （卡面已无旧字段）需要反向补写 depends_on/kind 才能在旧代码下工作——
  迁移工具不提供反向模式，回滚须逐卡手工恢复（附审计 JSON 里有迁移前形状）。
- kind label 不删除：旧代码忽略 kind:* label（读 automation.kind），label 残留
  无副作用；blocked_by 边在旧代码下与 depends_on 双读一致（迁移前提就是对齐）。
  因此 revert 后需要的是补 automation 字段，不是回滚 GitHub 数据。
