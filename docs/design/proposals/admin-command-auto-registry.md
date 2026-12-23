# Admin 命令自动注册：文件发现、统一路由与漂移回归（Proposal）

> 状态：**accepted**（2026-12-21 定稿）；实现进度以期子卡 #1019 为准。
> Tracking：[Proposal #1010](https://github.com/ShiningRay/sebas/issues/1010)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1010#issuecomment-7897725281)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1010#issuecomment-7891221927)。
> 关联：[spec/09](../spec/09-admin-protocol.md)、[M10.1 WBS](../plan/wbs/m10-admin-command-registry.md)。
> 本文职责：定义 Admin 内置服务命令的编译期发现、类型化 handler、域 adapter、统一执行与 HTTP 路由。
> 对话层斜杠命令、特殊 HTTP / IPC 路由和运行时第三方插件注册不在本文。
> 修订记录：2026-12-21 按 Maintainer「只新增文件自动加载 route」要求定稿并排入 M10.1。
> 修订记录（2026-12-23，#1136）：M10 期级独立 Verifier 复核实测发现 WP2–WP5 当时只把门面与 HTTP 接到 registry，
> `src/admin/ipc/server.cr` 的 socket `dispatch` 仍是旧手工白名单（漏接 33 条 REGISTRY 命令、新 handler 文件在 IPC
> 不可达，且读分支绕过 `auth_required?`）。本修复按本契约补齐 IPC socket 入口 registry 单源分派与 `auth_required?`
> 认证闸、补真实 socket 帧回归并修正直调假覆盖测试，使 AC 第 2/3/4/11 条在 IPC 链路上实证成立。

## Problem and current behavior

`src/admin/service/commands.cr` 已约 730 行，包含 9 处按 `command` / `action` 的 `case`。问题不只是分支较长，而是同一个命令的存在性、认证、执行和 HTTP 暴露由多份手工索引共同描述：

1. `COMMANDS` 声明已知命令；`Commands#call` 再写顶层 `case`；accounts / onboarding / providers / bindings / models / plugins / workflows / recoveries 等又写域内 `case`。
2. 匿名访问另由 `ANONYMOUS_READ` 维护，HTTP 暴露还要同步 `Admin::HTTP::Server::COMMAND_ROUTES`。
3. 域内分派存在宽泛 fallback：`plugins_write` 的 `else` 默认进入 `uninstall`，`recoveries_write` 的 `else` 默认进入 `cancel`。当前虽然由顶层分支保护，但后续复用这些 helper 或新增 action 时容易把未知值变成破坏性操作。
4. 文件同时承担注册、路由、依赖装配、参数校验和不少业务适配，已超过仓库单文件 400 行的体量约束，新增命令的修改面和 review 成本持续上升。

这些索引已经发生实际漂移，而非理论风险。基于当前 `97d06ed` 及工作区中的同名文件核实：

- `COMMANDS` 有 64 条，顶层分派实际覆盖 67 条；`bindings.list/create/remove` 只在分派和 HTTP 路由中，漏了 `COMMANDS`。本地 probe 得到 `Commands.known?("bindings.list") == false`，但同一个实例 `call("bindings.list")` 在未装配时返回 501。
- `onboarding.verify` 已在 `COMMANDS`、HTTP 路由和顶层 `case` 中登记，`onboarding_dispatch` 却只处理 begin / poll / cancel。注入真实 `OnboardingService` 后，本地 probe 仍得到 `400 unknown onboarding command: onboarding.verify`，没有到达已实现的 `OnboardingService#verify`。
- 现有 `onboarding_service_spec.cr` 直接测试 service，`bindings_writer_spec.cr` 直接测试 writer，均未经过 `Commands` 门面，所以没有覆盖上述断链。
- 此前 `accounts.get` 也曾因只漏 HTTP 路由登记而返回 `unknown api route`（PR #868），说明只统一服务层清单仍会留下同类断点。

相关位置：

- `src/admin/service/commands.cr`：`COMMANDS`、`call`、`onboarding_dispatch` 及各域 `*_write`。
- `src/admin/http/server.cr`：`COMMAND_ROUTES` 与 `command_route`。
- `docs/design/spec/09-admin-protocol.md` §9.3：仍引用 `COMMANDS` / `ANONYMOUS_READ` 并手工维护命令数量。

## Desired outcome

采用**编译期自动发现 + 命令定义单源 + 按域组织 handler + 统一查找执行与 HTTP 路由**。

2026-12-21 Maintainer 明确扩展目标：**新增一条使用既有域 adapter / 依赖的普通管理命令，只需在 `src/admin/service/command_handlers/` 中新增一个 `.cr` 文件；重新编译后自动注册到 `Commands`、IPC 和 HTTP。** 不得再修改中央命令清单、顶层分派、匿名清单、HTTP 路由表或新增一条 `require`。

这里的“自动加载”是源码的编译期发现，不是运行中的二进制监视目录并热加载新代码。需要引入全新外部依赖或新域 adapter 时，仍须修改组合根；测试与设计文档仍按仓库门禁补齐。

本期范围包括：

- `Service::Commands` 管辖的内置命令及其对应 HTTP `COMMAND_ROUTES`。
- IPC 中经过 `Service::Commands` 的分派部分。
- 不经过该服务层的其他 IPC 命令，`system.health`、SSE、webhook 等特殊 HTTP 路由，以及对话层 `Platform::CLI::CommandRegistry`（#653）均不在本期范围。

必须保持以下既有契约：

- `Commands#call` 对未知命令返回 `nil`，由传输层继续映射 unknown command。
- `Commands.auth_required?` 对未知命令仍为 `true`，认证 fail-closed。
- 仅 `sessions.list` 匿名；其他已注册命令默认要求 token。
- 命令已注册但依赖未装配时仍返回 501，不得退化为 unknown、空结果或 404。
- IPC / HTTP 继续共用同一 `Commands` 实例和 `Result`，参数校验、状态码、错误文案和载荷形状不因传输不同而分叉。
- `Commands.new` 及 gateway 现有的 setter 装配方式尽量不变，避免把本重构扩大成 gateway 依赖注入重写。
- 现有服务命令的路径保持 `/api/v1/<command>`，HTTP 方法逐条保持现状，不能按名称或读写语义推断。尤其 `models.list`、`models.refresh`、`plugins.validate` 当前都是 `POST`，不得被“读命令自动 GET”改成 `GET`。特殊传输策略（例如 HTTP 拒绝 `accounts.rotate-credential` 的 stdin 来源）保持原行为。

两个已存在的漂移应尽快修复并各补独立回归：`bindings.*` 的 known/call 一致性，以及 `onboarding.verify` 必须真正到达 `OnboardingService#verify`。两者可先用小 bug PR 修复，不必等待完整重构。其余行为保持兼容。

## Suggested approach

### 1. 用编译期发现构造不可变 registry

`src/admin/service/command_handlers/` 由入口固定递归加载一次：

```crystal
require "./command_handlers/**"
```

每个 handler 文件定义自己的命令元数据和执行逻辑。基类只约束发现接口，不要求中央清单登记：

```crystal
alias Params = Hash(String, JSON::Any)

record CommandDefinition,
  name : String,
  http_method : String,
  handler : CommandHandler,
  anonymous : Bool = false

abstract class CommandHandler
  abstract def name : String
  abstract def http_method : String
  abstract def call(commands : Commands, params : Params) : Result

  def anonymous? : Bool
    false
  end

  def definition : CommandDefinition
    CommandDefinition.new(name, http_method, self, anonymous?)
  end
end
```

definition 直接持有类型化的 `CommandHandler`，不再为每条命令构造 `Proc(Commands, Params, Result)`；`Commands#call` 查找 definition 后调用 `definition.handler.call(self, params)`。这样执行接口只有一份，也避免 handler 通过 proc 闭包访问 `Commands` private helper。

在全部 handler 文件加载之后，用顶级宏枚举 `CommandHandler.all_subclasses`，过滤 abstract 类型，实例化具体 handler 并收集 definition。已用 Crystal 1.22.3 最小 probe 验证顶级宏的 `all_subclasses` 能自动发现两个 handler 类型并派生 `GET /api/v1/accounts.get` 与 `POST /api/v1/accounts.create`；实现前仍须用真实目录加载形状做 compile fixture，不能只依赖最小探针。

`CommandRegistry` 构造时同时建立：

- `name => definition`，供 `known?`、`auth_required?`、`call` 与 IPC 使用。
- `{http_method, "/api/v1/#{name}"} => definition`，供 HTTP `command_route` 使用。

`http_method` 只允许 `GET` / `POST`；命令名、派生路径和 `{method, path}` 均需校验，重复命令名或路由冲突在初始化时明确失败。registry 构造后不可修改。认证默认 require token，只有 definition 显式声明匿名才放行；未知命令仍 fail-closed。

HTTP `command_route` 改为查询 registry 后调用同一 `Commands#call`，删除 `COMMAND_ROUTES`。不从命令名猜测读写方法，也不把“读命令”自动等同“匿名”。

### 2. 一个新增文件自包含命令定义与域适配

目标文件结构：

```text
src/admin/service/
├── commands.cr                  # 组合根、现有 setter、known?/auth_required?/call
├── command_definition.cr        # 命令元数据
├── command_handler.cr           # handler 基类与编译期发现
├── command_registry.cr          # 命令及 HTTP 双索引
├── command_params.cr            # optional_string / string_array 等共用解析
├── command_adapters/
│   ├── agents.cr                # Agent 依赖、事件、模型警告等共享逻辑
│   ├── accounts.cr
│   ├── providers.cr
│   ├── workflows.cr
│   └── ...
└── command_handlers/
    ├── agents/list.cr
    ├── agents/create.cr
    ├── accounts/get.cr
    ├── onboarding/verify.cr
    └── ...
```

`Commands` 不再拥有 67 条命令的业务方法，只保留组合根、域 adapter 和统一查找执行：

```crystal
class Commands
  getter agents : AgentsAdapter
  getter accounts : AccountsAdapter

  def self.known?(name : String) : Bool
    !REGISTRY.find(name).nil?
  end

  def self.auth_required?(name : String) : Bool
    definition = REGISTRY.find(name)
    definition ? !definition.anonymous : true
  end

  def call(name : String, params : Params) : Result?
    definition = REGISTRY.find(name)
    return unless definition
    definition.handler.call(self, params)
  end
end
```

gateway 现有 `accounts_service=`、`plugins_writer=` 等 setter 名称和调用方式不变，内部转为装配对应 adapter。`Commands.new` 的构造参数也保持不变，避免把本重构扩大成 gateway 依赖注入重写。

一个普通 handler 文件示意：

```crystal
final class AccountsGetHandler < CommandHandler
  def name : String
    "accounts.get"
  end

  def http_method : String
    "GET"
  end

  def call(commands : Commands, params : Params) : Result
    commands.accounts.get(params)
  end
end
```

HTTP `command_route` 从 registry 取得 definition 后仍走原有认证顺序和 `serve_command`，再进入同一 `Commands#call`；IPC 继续直接调用该实例方法。两条传输没有各自的 handler 清单。

建议在 `command_handlers/` 下按 agents / sessions / workflows / accounts / onboarding / providers / plugins 等现有边界组织文件：

- 一个文件可以承载一个命令，或同一紧耦合动作的实现；每条命令一个明确的 `CommandHandler`，不再传字符串给域内 helper 做二次判断。
- handler 文件自包含名称、HTTP 方法、匿名标记、参数校验和该命令的业务适配；使用既有域 adapter 时，不需要修改其他源码文件。
- 域 adapter 承载现有 service / writer / view 的窄调用接口、未装配 501 检查及多条命令共享的逻辑。例如 `AgentsAdapter` 持有 `AgentAdmin`、event sink、model catalog，并承载 `with_model_warnings`；`AccountsAdapter` 持有 `AccountsService`；`optional_string` / `string_array` 则迁到共用参数模块。
- 不得假定 Crystal `protected` 能供独立模块或 handler 类型跨域调用；已用最小 probe 验证这种调用会编译失败。先以匿名读、POST 例外、破坏性写三个样例验证真实 adapter 形状，不把全部 helper 改为 public。
- `Commands` 保留组合根、共享依赖和统一 `call`，不再承载所有域的分派细节；不为现有依赖另造第二套装配流程。
- 现有 `accounts_dispatch`、`onboarding_dispatch`、各域 `*_write` 字符串分派全部消失；命令专属参数校验进入对应 handler，共享业务逻辑进入域 adapter，既有 service / writer / view 本身不另造一套。
- `plugins.uninstall`、四个 recovery action 等直接绑定各自实现，删除“未知值落入最后一个写操作”的 fallback。
- 一命令一 handler 类型是自动发现的实现单元，不是仅转发字符串的永久 wrapper；参数校验和业务适配应逐步迁入对应文件或域 adapter。

注册表只描述编译期内置服务命令，不引入运行时反射、第三方动态注册或目录监视热加载。新文件是否暴露 HTTP 是代码审查的一部分：方法必须显式声明，认证默认开启，匿名必须显式声明。

### 3. 先锁定契约，再增量迁移

1. **表征测试先行**：从当前 `COMMANDS` + 顶层分派 + HTTP 路由整理 67 条基线，记录 known/auth/unknown/unwired/参数错误、HTTP 方法和路径等既有行为；加入 bindings 与 onboarding.verify 两个失败回归。
2. **代表性垂直原型**：先用 `sessions.list` 验证匿名例外、`models.list` 验证查询语义的 POST 例外、`plugins.uninstall` 验证破坏性写命令直接绑定。原型须覆盖真实目录加载、handler 类型、adapter 装配和双传输，不只跑独立最小宏探针。
3. **首步建立完整的唯一 registry**：第一个合入 registry 的阶段就覆盖全部 67 条命令及对应 HTTP 路由。尚未迁移的 definition 暂委托内部 legacy dispatcher，不能出现“registry 只含已迁域、旧 `case` 同时决定存在性/认证”的混合状态。
4. **逐域替换 handler**：每迁一个域就删除对应 legacy 分支并运行完整表征测试及该域 specs。迁移期 legacy 只作为 handler 的内部实现，不是第二份命令元数据或路由权威。
5. **清理与文档回写**：删除 legacy dispatcher、顶层和域内纯路由 `case`、`COMMANDS`、`ANONYMOUS_READ`、`COMMAND_ROUTES` 及不再需要的 ameba complexity 豁免；更新 §9.3，不再手写容易过期的命令总数。

可按“完整 registry + 表征测试 / 只读域 / 写域 / 清理与文档”切 PR；每个合并阶段都必须保持 67 条命令的 known/auth/call/HTTP 一致。具体工作包和排期由后续流程决定。

## Acceptance criteria

- [ ] 所有现有 67 条服务命令及其 HTTP 路由均来自同一 registry，名称与 `{method, path}` 唯一；重复注册在启动/初始化时明确失败。
- [ ] `known?`、`auth_required?`、`call`、IPC 分派和 HTTP `command_route` 不再读取不同清单；`COMMANDS`、`ANONYMOUS_READ`、`COMMAND_ROUTES` 及纯字符串路由 `case` 均删除。
- [ ] compile fixture 实证：只在 `command_handlers/` 新增一个使用既有 adapter 的 handler 文件，不修改任何现有注册、分派、HTTP 或 `require` 文件，重新编译后即能通过命令名调用，并按声明暴露 `/api/v1/<command>`。
- [ ] 上述新增文件默认要求 token；声明 `GET` 或 `POST` 后方法与路径正确，IPC 与 HTTP 使用同一 handler 和 `Result`。
- [ ] `models.list`、`models.refresh`、`plugins.validate` 迁移前后均为 `POST /api/v1/<command>`；表征基线逐条锁定其余 64 条方法及路径，禁止按读写语义重推。
- [ ] abstract handler 不会被实例化；非法 HTTP 方法、非法命令名、重复名称和路由冲突均 fail-fast。
- [ ] 匿名集合恰好为 `sessions.list`；未知命令认证仍为 true；未知命令 `call` 仍为 nil，未知 HTTP 路由仍按原契约处理。
- [ ] `bindings.list/create/remove` 的 `known?` 均为 true，call 与 HTTP 行为符合 writer 装配状态。
- [ ] `onboarding.verify` 经过 `Commands` 门面到达 service；用不存在的 attempt + 合法验证码至少验证返回 404，而不是当前的 400 unknown onboarding command。
- [ ] `plugins.uninstall` / recovery cancel 不再作为任意未知值的默认分支；未知命令不会触发这些 writer。
- [ ] 现有 IPC / HTTP 契约 specs 全绿；补充的门面测试不能只直接调用 writer/service。
- [ ] 未装配 501、参数错误、状态码、错误文案、载荷形状、HTTP 方法和路径均有迁移前后对照；除两个明确列出的漂移修复外无行为变化。
- [ ] `accounts.rotate-credential` 的 HTTP stdin 限制等特殊传输策略保持原行为；范围外的特殊 HTTP、IPC 和斜杠命令不被改动。
- [ ] `docs/design/spec/09-admin-protocol.md` §9.3 与实现同步，明确编译期发现而非运行时热加载。
- [ ] 通过仓库标准 spec、format、ameba、docs-check、`verify docs` 和 `verify anchors` 门禁。

## Alternatives considered

### A. 保留 `case`，只加清单一致性测试

改动最小，表征测试也应保留；但只能发现部分漂移，无法降低二次分派、宽泛 fallback 和 730 行文件的维护成本，也不能实现新增文件自动注册，不作为长期方案。

### B. 手工维护 definition 集合，只把顶层 `case` 换成 Hash

可以减少一次分派，但新增文件后仍须修改中央集合；若继续保留域内 `case` 和 HTTP 路由表，只是换一种重复登记方式，不满足本提案目标。

### C. 只统一服务层，HTTP 路由另开 proposal

仍会出现服务命令存在而 HTTP 路由漏登记的问题，且新增命令必须修改第二个文件。该选项已被 2026-12-21 Maintainer 的自动路由目标否决。

### D. 运行时扫描目录并动态加载 Crystal 文件

Crystal 静态编译，现有发布二进制不具备直接加载新 `.cr` 文件并实例化类型的能力。引入运行时编译、原生动态库或独立插件进程会显著扩大生命周期、权限与安全边界；本提案只提供编译期自动发现，未来若需要第三方运行时管理命令另行设计。

### E. 同时合并对话层斜杠命令与所有特殊 HTTP / IPC 路由

这些入口的职责和路由形状不同，一次性合并会扩大行为风险。本期仅统一 `Service::Commands` 管辖命令及其标准 HTTP 路由，#653 和特殊传输路由保持独立。

## Risks and open questions

- 自动发现依赖递归 `require`、宏展开时机和真实类型层级；必须用实际目录结构的 compile fixture 验证 abstract 过滤、加载顺序和全量构建，不能只凭最小 probe 判定完成。
- 自动暴露 HTTP 会增加新命令的审查责任：文件中的名称、方法、匿名标记就是公开 API 契约；认证默认开启，匿名必须显式，且需测试重复与非法元数据 fail-fast。
- 域 adapter 的可见性和依赖装配仍需用 `sessions.list`、`models.list`、`plugins.uninstall` 三个代表性样例收敛；不得把 `private -> protected` 当作跨模块调用方案，也不得为省事公开全部 helper。
- 首个迁移阶段必须让 registry 覆盖全部 67 条命令。legacy 只负责未迁 handler 的执行，不得继续拥有独立的命令、认证或 HTTP 元数据；每个迁移 PR 都跑完整表征测试。
- “只新增一个文件”适用于使用既有域 adapter / 依赖的普通命令。新外部依赖、新域 adapter、特殊 HTTP 方法或非标准路径仍需单独修改基础设施，并在设计中明示，不能靠隐式约定伪造自动装配。
- 运行中的进程不会因源码目录新增文件自动获得新命令；重新编译与重启是生效前提。

## 调研与定稿边界

提案阶段只做了源码、测试与文档核查，以及命令门面、protected 可见性和编译期子类发现的最小 probe；未运行全量 spec，未修改实现。2026-12-21 Maintainer 接受设计并排入 M10 高优先级子期 M10.1；实现、实测与文档回写由五个工作包完成。
