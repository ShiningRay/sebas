# design.md §11 配置热更新（硬需求③）

> 导航：[设计总览](../design.md) ｜ [文档索引](../README.md) ｜ 上一节：[§10](10-security.md) ｜ 下一节：[§12](12-plugin-layer.md)

## 11. 配置热更新（硬需求③专章：免重启重载）

> 用户原话：「在深度使用 Hermes 的过程中，我对于修改了配置之后就要重启 gateway 感到十分厌烦，请调研 crystal 中如何不重启热更新配置」。本章依据 `research/crystal-hot-reload.md`（以下称**热更新笔记**）；结论均有先例锚定，未验证处照实标注（§15.1）。

### 11.1 痛点定位与业界对照

- **反面教材 Hermes**：确认无热重载——四证据链（均为仓库 issue/PR）：issue #48693（「detect config.yaml changes without /restart」，2026-06 开放未实现）；PR #13217（CLI 改配置后打印「must restart the gateway」警告）；PR #66777（2026-09 插件 toggle 仍提示 restart，SIGUSR2 reload 「在途」）；PR #37880（仅个别 key 进 `_CACHE_BUSTING_CONFIG_KEYS` 缓存失效名单，非全量热载）（热更新笔记 §7.2）。用户厌烦的正是此缺陷。
- **正面教材 OpenClaw**：reload 是一等公民——`gateway.reload.mode` 默认 **hybrid**（hot / restart / hybrid / off 四模式）：多数改动静默热应用，结构性改动须重启（热更新笔记 §7.1）。**证据局限**：runbook 官方正文未逐字取到（docs.openclaw.ai fetch 仅返回导航目录），上述细节来自 openclawlab.com 与 openclaws.io 两镜像搜索快照互证（热更新笔记 §7.1/§9.1；已列 §15.1.12）。
- **语义参照 nginx**：`nginx -s reload`=SIGHUP → master 重读配置 → 新 worker 起旧 worker 优雅收尾。单进程 Crystal 翻译：**进程不重启、配置整根换新；进行中的 turn 用旧配置快照跑完，新 turn 用新配置**（热更新笔记 §7.3）。

### 11.2 四正交件架构（触发 → 校验 → 换引用 → 重应用）

| 件 | 设计 | 依据 |
|---|---|---|
| **① 触发** | **双通道并存**：文件监听主路（`naqvis/file_watcher`：Windows ReadDirectoryChangesW / Linux inotify 原生后端，初始化失败自动降级 snapshot 轮询）+ **IPC `reload` 命令**（确定性手动触发，复用 §9 NDJSON 命令面——Windows 主通道：Crystal 在 Windows 上 `Signal.trap` 直接抛 NotImplementedError，无 SIGHUP 可用；autobot `Ipc::Server` `cli/gateway.cr:102-143` 先例）+ POSIX SIGHUP 第三便利通道（nginx 惯例）。监听不可靠兜底：保留 autobot cron 式 mtime(+size) 轮询、间隔缩至 1–5s（网络盘/编辑器原子写/watch 实例耗尽丢事件的最后防线，~20 行零依赖已在 cron 中验证）。**去抖 200–500ms 合并窗口**吸收编辑器半写瞬态 | 热更新笔记 §2/§4 |
| **② 解析校验（先验后换）** | 读盘 → `expand_env_vars` → YAML 解析 → `validate!`（从启动 fail-fast 强化为**运行时全量校验**：必填 key、binding 引用的账号必须存在、账号 id 唯一）→ **失败保留旧配置 + Log.warn，不崩溃** | autobot cron `reload_if_changed` 先验后换先例（`cron/service.cr:275-290` rescue 保旧）+ `loader.cr:152-166` 现链复用；热更新笔记 §5 |
| **③ 换引用** | **`Atomic(Config)` 整根替换**：校验通过才 `CONFIG.set(new_cfg)`，旧引用自然 GC。Crystal 默认单线程调度下裸换本就安全，Atomic 是面向 Parallel 上下文演进的零成本写法。注明歧义：`Atomic#swap` 详注有「T cannot contain any reference types」字样，指算术版 swap；以 reference type 可用方法清单为准（compare_and_set/get/set 均可用） | 热更新笔记 §3 |
| **④ 消费纪律（每 turn 快照）** | **每 turn 开头取一次 `CONFIG.get` 快照**，turn 内不再受重载影响——「一次 turn 内配置语义一致」不依赖任何同步原语，天然兼容 fiber 切换；等价于 nginx「旧 worker 优雅收尾」的单进程实现 | 热更新笔记 §3.3 模式 B；OpenClaw runtime snapshot 同思路 |

### 11.3 组件重应用矩阵（可热换 vs 必须重启）

| 组件 | 热换 | 说明 |
|---|---|---|
| 路由 binding、编排规则、工具 allowlist、提示词 | ✅ | 纯数据，换引用即生效，turn 边界切换 |
| `mode` 与 `agents` 数量（solo 切换） | ✅（先验后换） | 候选配置须满足 `mode` 约束：切到 solo 时合并 `agents.d` 后必须恰好 1 个 agent，否则整份拒绝并保旧；合法切换后新入站与新 workflow run 按新快照归唯一 agent，已 admission / 持久化的会话仍按冻结 session 续跑（§3.5） |

- **路由根与规则表同点提交**：Gateway `apply_config` 在所有可能失败或让出 fiber 的步骤（MCP prepare/drain、
  日历重应用、inbound_raw 更新等）完成后才在收尾处紧邻替换 `@config` 与 `@rules`，`process_message`、
  hook 提交、终态封口与 `Engine#config_provider` 同读已提交的 `@config`。候选 apply 失败时 `@config`/`@rules`
  均保持旧值，由 `ReloadManager` 回滚 `CURRENT`，杜绝窗口期跨快照路由或失败后残留被拒 binding。
| 限流桶参数 | ✅ | 新参数下个 tick 生效，无需迁移状态 |
| provider key / LLM 凭据 | ✅ | 新 key 下次请求即用（Hermes `_CACHE_BUSTING_CONFIG_KEYS` 先例：key 级缓存失效已有先例） |
| 渠道凭据（app_id+secret） | ⚠️ | token 本就是 ~2h TTL 生命周期对象；换 secret 后保守做法=等 TTL 自然过期（≤2h）或维护失效标记——「主动作废旧 token」的 API 行为未验证（§15.1） |
| **账号增删** | ⚠️ | = **账号监督体（§5.1 账号生命周期）下的 fiber 创建/优雅停止**：加账号=spawn 新长连接 fiber；删账号=drain 在途消息后 close。与多账号设计合流，无需重启进程 |
| **`agents.d/` 目录** | ✅ | 与主配置同目录、非递归 watch（目录指纹轮询兜底）；增/改/删文件走先验后换，非法内容保旧；删除条目与主配置删除同语义（M11.2-WP2 #937，见下） |
| **`memory.*` 配置链** | ✅ | `gateway.memory` / `agents.<id>.memory` 的 `inject` / `consolidate` / `history` 与既有 `memory.window`；`Agents::Memory::Settings.resolve` 从 `Config::CURRENT` 逐字段解析，下一 turn 用新预算/开关与 HISTORY 截断，下一轮巩固扫描用新 `window` / `idle_after` / `enabled`，`memory.status` 立即可见；非法值由 Loader `validate_memory` 在装载/重载期拒绝并保留旧配置；无需重启（M11.3-WP1 #956–#960） |
| **`TranscriptIndexer` 会话全文检索索引器** | ✅ | 独立 supervisor 子树，run 启动、shutdown 与 `IdleSealer` 一同停止；配置热更新复用运行中实例（不重建、不重复 start；M11.5-WP2 #972） |
| **`mcp.servers`（MCP Client generation）** | ✅ | Gateway 先 prepare 候选 `RuntimeSnapshot`/Manager（合法配置连接失败只 degraded，不阻塞 apply），提交时原子替换当前 generation 快照，再 seal 旧代、有界 drain、回收旧 transport/进程；删除 server 立即从新投影消失，新调用用新 Manager，旧在途调用保留旧 generation/身份至 drain；prepare/apply 失败 ensure 回收候选并回滚 CURRENT，旧快照继续；凭据轮换只影响新调用（M12-WP2 #1017） |
| 监听端口/协议栈 | ❌ restart | 套接字绑定属进程资源，单进程内换端口会丢包；校验阶段对这类配置给出明确「此项需重启」提示（OpenClaw hybrid 的 restart 子集语义） |
| 数据根（`SEBAS_HOME` / `gateway.data_dir`） | ❌ restart | 数据库/vault/会话/工作流/IPC discovery 以解析后的数据路径为根，属启动资源（#274 sebas-home.md §3）：热更新不重读 `SEBAS_HOME`、不改换数据路径，`data_dir` 配置变更一律标记 restart-required，不允许半途换根；配置内相对资源路径（persona_file、plugins.dir）仍按同一配置文件目录重新解析（数据类热换） |

（依据热更新笔记 §6 组件矩阵；账号增删行与渠道笔记「每账号长连接配监督体」建议合流。）

- **ReloadManager 串行化与 mtime 基线（Telegram 停用未生效复盘，2026-12-25）**：
  - 并发触发串行化：`reload_from_content` / `reload_from_file` / mtime 轮询全程在同一把互斥锁内执行
    （含 `apply_config` 组件重应用）。watcher 去抖、mtime 轮询、IPC `config.reload` 与写命令 `commit`
    在不同 fiber 并发进入时按锁顺序逐个应用，不再交错覆盖 `CURRENT`、Gateway `@config` 与监督体实例；
    `reload_if_mtime_changed` 的「比对 mtime → 重读落盘」也在锁内一次完成，避免重复应用。
  - 锁重入红线：`on_apply`（Gateway `apply_config`）不得在当前 fiber 同步重入 `reload_from_content` /
    `reload_from_file`（非可重入 `Mutex`，同步自调会死锁；外部进程或独立连接异步发来的 `config.reload`
    只在锁后排队，不算重入）。
  - mtime / env / agents.d 基线前置：成功落账的 `@mtime` / `@env_mtime` / `@agents_d_fingerprint` 取进入
    reload（`reload_from_file` 读盘前）的基线，不再取 `apply_config` 跑完后的磁盘值。旧实现若在慢
    `apply_config`（含 MCP prepare/drain 等 IO）期间磁盘被写入新配置，收尾会把新 mtime 记到旧内容上，
    导致轮询永久误判「无变化」、`CURRENT` 滞留旧配置；基线前置后下一轮 mtime 轮询必检出差异并收敛。
  - 写命令「先内存 `reload_from_content(candidate)`、后原子写盘」在落盘后由 mtime 差异触发一次从盘复查
    收敛到同一内容；组件热换须对未变化配置幂等（见下条 Telegram `telegram_same?`），复查不重启运行实例。
- **Telegram 账号启停与热更口径（§5.1 / §5 `enabled` 开关在 Telegram 的完整落地）**：
  - 装配闸唯一：`spawn_adapters`（boot 注册，随后 `supervisor.start_all` 统一启动）与
    `register_telegram_adapter` 均以 `account.enabled? && account.credentials_complete?` 为准入——
    `enabled: false` 或 `allow_missing_credentials: true` 且未配 `bot_token` 的账号重启后也不会注册、
    不会启动 long-poll fiber。
  - 热更全量按账号态分派（`reapply_telegram_accounts`）：删除、`enabled: false` 或凭据不齐一律经
    `detach_channel_account` 摘除并 stop 旧实例；新增或配置变更才注册并显式 `start: true`。
    判等 `telegram_same?` 只比较适配器真实依赖的 `enabled?`、`effective_bot_token`、`api_base_url`，
    未变且已在册的实例原样保留，无关热更与落盘后复查不会打断 long-poll。
  - 与 `AccountsService` 关系：`accounts.disable` / `enable` 在 `commit` 热更阶段即完成摘除/启动，随后
    服务层的 `@registry.remove` / `@supervisor.remove_account`（disable）或 `@rebuild`（enable）幂等叠加，
    监督体内始终只保留一份实例；直接手改 `config.yaml` 的 `enabled` 也走同一热更结果。
  - 边界（如实声明）：`email` 的 `spawn_adapters` 行与 `spawn_messenger_channels`（wecom/lark/slack/
    qqbot/weixin）boot 装配、以及 `reapply_email_accounts` / `reapply_wecom_accounts` /
    `reapply_lark_accounts` / `reapply_slack_accounts` 目前仍只过滤 `credentials_complete?`，
    手改配置 `enabled` 或重启对 `enabled: false` 的完全生效在上述渠道尚待另卡对齐（`accounts.disable`
    显式摘除与 qqbot/weixin 热更 `enabled?` 判断不在缺口内）。

- **`agents.d/` 监听与删除语义（M11.2-WP2 #937）**：
  - 触发：`ReloadManager` 在主配置同目录 watch `agents.d/`（非递归；启动时目录存在则加入 watch 目标，
    目录创建/删除与文件 size+mtime 变化另由目录指纹轮询兜底）。只关注直接子文件 `.yml` / `.yaml`
    与目录自身事件；编辑器半写瞬态由既有去抖合并吸收。
  - 增改：任一变化先验后换重读主配置并重合并 `agents.d/`；解析或 `Loader.validate` 失败则拒本次
    重载、保留旧配置并记 warn。
  - 删除：删除 `agents.d/<id>.yml`（或 `.yaml`）与从主配置删除 `agents.<id>` 同语义。重载成功后该 id
    从 `Config.agents` 与 `agents.list` 消失（主配置仍有同名节点则仍以主配置为准）；仍有 Binding 指向
    该 id 时 `Loader.validate` 拒绝本次重载（旧配置继续生效），须先删除或改绑 Binding。删除不提供
    `agents.delete` 命令，也不强制卸载内存中已有 Agent 实例或归档会话；在途 turn 继续使用旧配置快照，
    后续路由与新一轮按新配置。

- **`memory.*` 热更新（M11.3-WP1 #956–#960）**：`ReloadManager` 换 `Config::CURRENT` 后无需重启。
  - 注入：`GatewaySkills#memory_injection_text` 每 turn 调 `Settings.resolve`，新预算、开关与
    `inject.enabled` 下一 turn 生效；手改记忆文件同样下一 turn 生效（每 turn 读盘一次）。
  - HISTORY：turn 收尾按当前配置的 `entry_chars` / `max_lines` 写入与轮转。
  - 巩固：`MemoryConsolidator#scan_once` 每轮读当前配置；reload 复用同一实例，仅更新 provider 解析闭包；
    新 `consolidate.enabled` / `window` / `idle_after` 下一轮扫描生效。
  - 既有 `memory.window`（agent 级 turn 历史尾部条数）不入 `memory.*` 继承链，下一 turn 按新值截尾；
    `gateway.memory.window` 不被消费（schema 与 agent 级共用 `MemoryConfig` 类，解析单点忽略）。
  - 校验：Loader `validate_memory` 在装载/重载期拒绝负预算、非正 `window` / `max_lines` / `entry_chars`
    与非法 `idle_after`，先验后换失败保留旧配置。

- **MCP Client generation 热更新（M12-WP2 #1017）**：
  - `Gateway#apply_config` 用新配置的 `mcp.servers` prepare 候选 Manager/RuntimeSnapshot（generation+1），
    合法配置下连接失败只是候选各 server degraded，不阻断配置提交；候选准备好后以单个 RuntimeSnapshot
    提交 config/目录/授权/Manager，随后 seal 旧代并等待在途调用在有界 deadline 内 drain，再停止旧 transport/
    进程；旧代调用记录保留原 generation 身份。
  - `RuntimeSnapshot` 的准入登记与 `seal!` 共用同步边界：seal 后新调用不得再登记旧代；Manager resolve/
    catalog/Status/call record 只读当前快照，不混用 `Config::CURRENT` 与旧 Manager。删除的 server 在下一
    generation 立即从投影消失；凭据轮换在新 generation/Manager 的新调用生效。
  - 候选 prepare 或 apply 抛错时 ensure 停止候选并回收其 transport/进程，`ReloadManager` 将 CURRENT 回滚
    到旧配置，旧 RuntimeSnapshot/Manager 继续服务；gateway shutdown 顺序为停止接收新调用 → drain 在途 →
    关闭 transport/进程 → 停止 Manager（见 [§10.1](10-security.md) 与契约 §5.3/§7）。
  - 只读管理面（M12-WP3 #1018）每次查询当前 `RuntimeSnapshot`，不维护第二份永久目录；reload 原子提交后
    下一次读取即见新 generation，旧代调用记录不混入新 Manager；未装配或快照缺失回 501 `unavailable`。

- **Webhook `trigger.security` 热更新（M12.2-WP2 #1027）**：
  - `trigger.security`（`mode` / `timestamp_tolerance_seconds` / `rate_limit`）随 workflow 装载、写命令与
    `WorkflowReloader` 同一路径生效；非法 security 被拒且旧注册保留（沿用既有单文件失败语义）。
  - Gateway 每请求从当前已注册 workflow 取一次策略快照（`mode` / 容差 / 限流参数），请求内不再重读配置；
    改 `mode`（hmac ↔ none）、容差或 `rate_limit` 后下一次请求即生效，无需重启 gateway 或重开 HTTP
    监听（bind/port 仍为启动资源）；非法 `security` 重载被拒并保留旧注册。
  - per-hook secret 不随配置热更新缓存：每次 HMAC 验签经 vault `reload!` + `get`（锁内串行）读取盘上当前值；
    `sebas hooks secret rotate` 成功后旧 secret 下一次请求即 401、新 secret 即生效（无宽限窗）。

- **Webhook 限流桶重建与暴露告警（M12.2-WP3 #1028）**：
  - workflow 重载成功后按当前已注册 webhook 重建 per-hook token bucket（旧桶清零、按新
    `rate_limit`/security 配置），仍存在的 hook 保留内存计数器，消失的 hook 行不再列出（新出现从零计）；
    查询 `metrics.hooks` 无副作用、不触发 refill。
  - 非回环 bind 且存在 effective mode=none webhook 时，启动后与每次 workflow 重载后各 `Log.warn`
    一条（含 bind/hook 数/名单），不阻断；回环或全 hmac 不告警。HTTP bind/port 仍是启动资源。

- **`notices.*` 配置（M12.6-WP3 #1067）**：顶层 `notices` 由 `NoticesConfig`（`YAML::Serializable::Strict`）
  解析并经 `NoticesConfigValidation` 原始 YAML/typed 双重校验；字段为 `enabled`（缺省 true，仅控自动源）、
  `health_window_ms`（30000；1000..300000）、`source_cooldown_ms`（60000；0..3600000）、`max_targets`
  （100；1..1000）、`max_body_bytes`（4096；256..16384）。未知键、非 mapping、错误类型或越界值在装载期
  拒绝并定位 `notices.<field>`；热更新沿用 §11.2 先验后换，成功后 `Config::CURRENT` 与 Gateway `@config`
  同步换新，无需重启；非法候选整体拒绝并保留旧配置与运行态（含已打开自动源）。
  - 生效时点：`notices.broadcast` 下一次发射读取当前 `max_targets`/`max_body_bytes`；健康自动源下一次
    observe/flush 读取新 `health_window_ms`/`source_cooldown_ms`（已有 active 窗口保旧 deadline，新窗口
    与下一次冷却判定用新值）；已持久化广播与在途投递不受影响。`enabled=false` 只停自动源并在
    observe/flush 清空未发射窗口，管理员 `notices.broadcast/list` 始终可用。

### 11.4 Crystal 实现要点

- 模式 A 代码骨架（热更新笔记 §3.3）：

```crystal
CONFIG = Atomic(Config).new(Config.load_initial)

def reload_config(path) : Bool
  new_cfg = Config.load_and_validate(path)  # 先验：读盘→展开→解析→校验，失败抛异常
  CONFIG.set(new_cfg)                       # 后换：整根替换，旧引用自然被 GC
  true
rescue ex
  Log.warn { "config reload rejected, keeping old config: #{ex.message}" }
  false
end
```

- **YAML 深合并：自写 ~20 行**。无可靠现成 shard（stdlib 拒收 `Hash#deep_merge`，crystal issue #6791；`deep-merge.cr` 数组合并 TODO 未实现、维护弱）。数组合并语义定为**整体替换**——可预测、避免半新半旧数组，与 OpenClaw/hydra 家族惯例一致（热更新笔记 §5）。
- **dotenv 不新增依赖**：约定读 `<home>/.env`（`--env-file PATH` 覆盖、`--no-env-file` 关闭、
  `SEBAS_ENV_FILE` 亦可），解析器在 `src/platform/config/env.cr`（约 60 行，支持 `export` 前缀、
  引号剥离、CRLF/BOM、带行号坏行报告）。优先级固定为**真实进程 ENV > `.env`**；
  首版不支持 `.env` 内 `${VAR}` 嵌套展开与多行值。
  未显式指定且 `<home>/.env` 不存在时，回退到配置文件同目录的 `.env`
  （legacy 项目目录场景，与配置文件回退同口径）。
- `sebas setup` 在加载现有配置前按同一路径规则读取一次 `.env`（`--env-file` /
  `--no-env-file` / `SEBAS_ENV_FILE` 同义）；它不进入热更新管线，只影响该次 setup 进程。
- **dotenv 热更新**：`ReloadManager` 的 watch 目标从单文件扩为 `{config.yaml, .env}`。重载顺序：解析候选 `.env` → 用候选层校验 config（不提前写进程 ENV）→ 全过才换 overlay 与 `CURRENT`。
  - overlay 只撤销自己注入的键（上一轮注入、本轮消失且 shell 原本没有）；shell export 的同名变量永不覆盖、永不删除。
  - 任一失败整体保旧；`LOG_LEVEL` 等直读 ENV 的启动期入口只在下次进程启动时重读。HTTP 管理 token 在热更新装配全部成功后按优先级重算并替换（非空 `gateway.http.token` > `SEBAS_HTTP_TOKEN` 环境层），失败保留旧 token。
- **未展开占位符 fail-closed**：配置里 `${VAR}` 查不到值时不再静默保留字面量，而是拒启并点名变量（`unresolved environment reference(s): ...`）；装配层另有兜底，绝不把占位符写入 vault，启动时还会清除历史 vault 里的占位符条目。
- validate! 运行时强化清单：必填 key、**binding 引用的账号必须存在**（防删账号后路由悬空，fail-closed 与 §3.2 一致）、accounts 数组内 id 唯一（防重复凭据注册，§10.1 同款 park 语义）。
