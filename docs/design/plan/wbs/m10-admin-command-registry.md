# development-plan M10.1 · Admin 命令自动注册：文件发现、统一路由与漂移回归（9–14.5 pd）

> 导航：[设计总览](../../design.md) ｜ [文档索引](../../README.md) ｜ [计划总览](../../development-plan.md)
> ｜ [M10 无人值守恢复](m10-unattended-recovery.md) ｜ [M10.2 渠道接入](m10-channel-onboarding.md)
> 契约：[admin-command-auto-registry.md](../../proposals/admin-command-auto-registry.md)；
> Proposal [#1010](https://github.com/ShiningRay/sebas/issues/1010) 已 accepted-design 并排入 M10。
> 期子卡：#1019。

## 1. 范围与高优先级裁决

Maintainer 2026-12-21 指令「通过 #1010 排M10，优先级高」。本子期采用编译期文件自动发现，统一
`Service::Commands` 的命令存在性、认证、执行、IPC 分派和标准 HTTP 路由。使用既有域 adapter / 依赖的
普通命令只新增一个 handler 文件，重新编译后生效，不修改中央清单或 `COMMAND_ROUTES`。

- Automation order 取 `[10, 1, n]`，排在 M10 基础恢复包 `[10, 0, n]` 之后、M10.2–M10.6 之前。
- 五包串行，9–14.5 pd；M10 扩为 42 包 / 74.5–115 pd，标题和既有子期卡不改。
- `Commands` 仅保留组合根、现有 setter 和统一查找执行；definition 持有类型化 `CommandHandler`。
- 首个合入 registry 的阶段就覆盖全部 67 条命令及 HTTP 路由，未迁 handler 暂委托 legacy。
- HTTP 方法逐条保持，不能按读写推断；`models.list`、`models.refresh`、`plugins.validate` 继续为 POST。
- 五包均为 v0.8.0 发版前置；挂 milestone 不代表绕过开工三闸。

非目标：运行时目录监视热加载、第三方动态注册、新外部依赖自动装配、对话层斜杠命令注册表，以及
`system.health`、SSE、webhook 等不经过 `Service::Commands` 的特殊路由。

## 2. 前置与外部依赖

| 前置 | 就绪时点 | 说明 |
|---|---|---|
| M9.1 共享命令服务（#677） | 已交付 | `Commands`、`Result` 与 IPC / HTTP 同实例基座 |
| 现有域 service / writer / view | 已交付 | 迁移调用与共享逻辑，不重写业务内核 |
| Crystal 1.22.3 | 已核实 | 顶级宏 `all_subclasses` 最小 probe 通过，真实目录形状仍须验收 |
| 外部依赖 | 无 | compile fixture、隔离实例、双传输 specs 与故障样例均在本地完成 |

本子期无跨子期原生依赖边；作为 M10 高优先级增量排在 M10.2 之前，不改变 active 主线。

## 3. 工作包

### M10.1-WP1 全量表征基线与两个门面断链修复（1.5–2.5 pd，#1020）

- 目标：锁定 67 条命令的 known/auth/call/method/path/unwired/参数错误基线，修复已实证漂移。
- 范围：整理 `COMMANDS`、顶层分派与 `COMMAND_ROUTES` 对照；补 `bindings.*` known/call 一致性；
  接通常态 `onboarding.verify` 到 service；测试必须经过 `Commands` 和 HTTP / IPC 门面。
- 交付物：67 条表征清单、双传输回归、两个断链修复。
- 依赖：无本期前置。
- 验收：两个断链均有关门前失败、修复后通过证据；三条 POST 例外及其余 64 条 method+path 全量锁定。

### M10.1-WP2 类型化 handler、全量 registry 与 HTTP 路由单源（2–3 pd，#1021）

- 目标：编译期发现覆盖全部 67 条命令，known/auth/call/IPC/HTTP 只读同一 registry。
- 范围：`CommandDefinition`、`CommandHandler`、`CommandRegistry`、递归 `require` 和顶级宏发现；
  definition 直接持有 handler；构造命令名及 `{method, path}` 双索引并校验重复、非法方法和 abstract 类型；
  `Commands` 统一入口；HTTP `command_route` 改查 registry；未迁 definition 暂委托 legacy。
- 交付物：自动发现基础设施、67 条全量定义、双索引、compile fixture、兼容 setter。
- 依赖：M10.1-WP1。
- 验收：新增一个使用既有 adapter 的 fixture 文件即可发现并路由；未知认证 fail-closed、仅 sessions.list
  匿名、未装配 501；每个中间态 67 条 known/auth/call/HTTP 一致。

### M10.1-WP3 只读域与共享 adapter 迁移（2–3 pd，#1022）

- 目标：只读命令不再依赖 legacy 或字符串二次分派，验证真实 adapter 形状。
- 范围：sessions / agents / workflows 读 / approvals.pending / tools / skills / providers 读 / models 读 /
  plugins 读 / accounts 读 / bindings.list 等；迁移未装配检查、参数解析与共享展示逻辑；
  `sessions.list` 匿名、`models.list` 与 `models.refresh` POST 原样保留。
- 交付物：只读 handler、域 adapter、共用参数模块、对应 legacy 分支删除与 specs。
- 依赖：M10.1-WP2。
- 验收：代表性 `sessions.list` 与 `models.list` 双传输通过；全部只读域表征和错误文案不漂移。

### M10.1-WP4 写域迁移与破坏性 fallback 清除（2.5–4 pd，#1023）

- 目标：写命令直接绑定实现，未知值不可能落入 uninstall 或 recovery cancel。
- 范围：agents / accounts / onboarding / providers / models / bindings / plugins / workflows / runs /
  recoveries / approvals / tui / fork-join 等写命令；命令专属校验进 handler，共享逻辑进 adapter；
  `onboarding.verify` 走新 handler；`accounts.rotate-credential` HTTP stdin 限制保持；
  `plugins.validate` 继续 POST；删除已迁 legacy 写分支。
- 交付物：写 handler、写 adapter、fallback 删除、门面及副作用 specs。
- 依赖：M10.1-WP3。
- 验收：`plugins.uninstall`、四个 recovery action 和未知命令故障样例通过；写回执、状态码、错误文案、
  事件与载荷除既定断链修复外不变。

### M10.1-WP5 旧权威清理、文档回写与独立验收（1–2 pd，#1024）

- 目标：删除所有旧清单和纯路由 case，完成全量门禁与 M10.1 独立验收。
- 范围：删除 legacy、`COMMANDS`、`ANONYMOUS_READ`、`COMMAND_ROUTES`、多余 complexity 豁免；
  回写 spec/09、spec/13、spec/14、CHANGELOG 与本契约；独立 verifier 复跑 compile fixture、67 条表征、
  双传输、认证、重复/非法元数据和特殊路由对照；证据进入 `m10-gate.md`。
- 交付物：清理提交、文档、验收证据、未验证项清单。
- 依赖：M10.1-WP4。
- 验收：全仓不再有第二份命令/认证/HTTP 权威；标准 spec、format、ameba、docs-check、verify docs/anchors
  和三平台 CI 全绿；任一旧清单残留、路由漏登记或破坏性 fallback 复现判 No-Go。

## 4. DAG 与开工三闸

```text
#1020（WP1）→ #1021（WP2）→ #1022（WP3）→ #1023（WP4）→ #1024（WP5，v0.8.0 发版）
```

- 所有边使用 GitHub 原生 `blocked_by`；五包挂期子卡 #1019，期子卡挂 Proposal #1010。
- 五包串行是因为共享 `commands.cr`、registry、HTTP server、adapter 与表征 specs，不并行改写同一权威。
- 无外部依赖；只有 active milestone、前置完成证据和外部依赖三项均满足时才可认领。
- WP1 可独立交付两个真实缺陷修复；后续包不以此为借口跳过完整表征。

## 5. 期级门禁与发版

- 67 条命令及 HTTP 方法、路径、认证、未装配和错误形状都有迁移前后对照。
- compile fixture 必须证明普通命令只新增文件；运行时热加载不得被宣称为已实现。
- `models.list`、`models.refresh`、`plugins.validate` 任一变成 GET 即判 No-Go。
- 任一 `bindings.*` known/call 漂移、`onboarding.verify` 门面断链、未知值触发 uninstall/cancel 复现判 No-Go。
- 标准 spec、format、ameba、docs-check、verify docs/anchors 与三平台 CI 全绿；证据并入 `m10-gate.md`。
- M10 清零（含本子期五包）后才允许发布 v0.8.0。

## 6. 风险

- 自动发现依赖真实 require / 宏展开顺序，最小 probe 不是完整交付证据。
- handler 文件直接构成公开 API，名称、方法、匿名标记须审查；默认认证和重名 fail-fast 不可削弱。
- 域 adapter 不能依赖跨模块 protected 调用，也不能为省事把全部 `Commands` helper 公开。
- 迁移期 legacy 只能承载执行，不得再持有命令、认证或 HTTP 元数据。
- “只新增文件”不覆盖新外部依赖、新域 adapter、非标准路径或特殊传输策略。
