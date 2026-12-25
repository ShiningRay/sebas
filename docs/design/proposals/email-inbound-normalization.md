# email 入站正文规范化：MIME 解码、原件留存与 message.raw（Proposal）

> 状态：**accepted**（2026-12-21 定稿）；实现进度以期子卡 #1037 为准。
> Tracking：[Proposal #1011](https://github.com/ShiningRay/sebas/issues/1011)。
> 裁决：[accepted-design 评论](https://github.com/ShiningRay/sebas/issues/1011#issuecomment-7898909215)｜
> [研判](https://github.com/ShiningRay/sebas/issues/1011#issuecomment-7892097034)。
> 关联：[spec/05](../spec/05-multi-account.md)（渠道入站）、[spec/06](../spec/06-session-memory.md)（转录与来源）、
> [spec/09](../spec/09-admin-protocol.md)（管理命令）、[spec/10](../spec/10-security.md)、
> [spec/13](../spec/13-module-layout.md)。
> WBS：[m12-email-inbound-normalization.md](../plan/wbs/m12-email-inbound-normalization.md)。
> 修订记录：2026-12-21 初稿并定稿入排 M12.3；Q1–Q9 取 Maintainer 2026-12-21 指令
> 「按推荐方案拆卡并排期」采纳的推荐口径。

## 1. 背景

email 渠道把 IMAP 的**传输层原件**当作正文送进 Agent：`ImapClient#parse_message` 的极简解析只读顶层
`Content-Transfer-Encoding`，按 boundary 字符串切段取首个含 `text/plain` 的段，QP 解码把字节当 Latin-1 码点；
无部件级解码、无 charset 转码、无 RFC 2047 解码、无长度上限，raw 在解析后即丢弃。结果模型收到 base64、
乱码、boundary/部件头/HTML 与内嵌图片的原始结构；超过 32 KiB 的邮件和非 UTF-8 字符集邮件在准入或命令
判定处被静默丢弃（邮件已推进游标、转录无 user 行、Provider 零请求、只有一行 ERROR 日志）。

2026-12-21 在 `origin/main` `62253e8d` 复核上述缺口仍在；#1011 先判 `needs-design`，随后 Maintainer
指令「按推荐方案拆卡并排期」，Q1–Q9 按推荐口径定稿并排入 M12.3。本契约把「渠道边界产出已解码文本 +
原件按需留存 + 只读取用」落成一个可验收的 M12.3 子期。

## 2. 现状与缺口（2026-12-21 基线）

| 事实 | 位置 | 与本契约的差距 |
|---|---|---|
| 顶层 CTE 才被读；`first_text_part` 用 `split("--boundary")`；QP 用 `to_i(16).chr`；头名匹配大小写敏感 | `src/channels/email/imap_client.cr` | 无递归 MIME 树、部件级 CTE/charset、RFC 2047；乱码/原始结构进正文 |
| `fetch_uid` 用 `BODY.PEEK[]` 整封取回；`fetch_since` 先 SEARCH 再逐封 FETCH，无大小预检 | `src/channels/email/imap_client.cr` | 大邮件整封入内存；无头部占位路径 |
| `MailSummary.body` 直接作 `InboundMessage.content`；`advance_cursor` 在 `publish_inbound` 之前；raw 在解析后丢弃 | `src/channels/email/adapter.cr` | 无原件留存；解码等能力在解析层缺位 |
| 准入前 `dispatch_chat_command` 对正文跑正则；`strip_email_quote_junk` 遇非法 UTF-8 抛 `ArgumentError`；默认 `max_bytes` 32768 | `src/platform/cli/gateway_dispatch.cr`、`command_registry.cr`、`sessions/scheduling/policy.cr` | 非 UTF-8 被异常 fail-closed 丢；大邮件 admission rejected 只写日志 |
| `SourceContext` 当前仅 `chat_type`/`sender`/`subject`（#927 落地后为 `conversation_type`/`sender_id`/`thread_id`/`subject`），无显示名 | `src/platform/bus/message_source.cr` | 无 `sender_name`；主题未经 RFC 2047 解码 |
| 前台工具档只留 `session.read`；工具面按来源装配后再按 allow 与前台收窄 | `src/agents/reception/reception.cr`、`src/tools/face.cr` | 尚无 `message.raw`；不得默认进前台档 |
| `extract_html` 是确定性 HTML 正文提取，绝不回退原始 HTML | `src/tools/web/extractor.cr` | 尚未被 email 复用 |
| `Store` 迁移基线尾到 v21；无 `inbound_raw`/`inbound_drops` 表；`Tools.default_registry` 无 `message.raw` | `src/platform/store/store.cr`、`src/tools/executor.cr` | 无索引、无丢弃记录、无取用工具 |
| Crystal 1.22.3 的 `String#encode` 走 `Crystal::Iconv`；`flag?(:win32)` 时用 `LibIconv` 并链接 `iconv-2.dll`；Windows 发行包目前只复制 `sebas.exe` 与 `sqlite3.dll` | Crystal stdlib、`.github/workflows/release.yml` | 不能把「字符串转码可用」当作 Windows 默认成立；须三平台验证或平台分支 |

## 3. 裁决记录（2026-12-21）

Maintainer 指令「按推荐方案拆卡并排期」，以下九项按推荐口径定稿（详见 accepted-design 评论）：

| 编号 | 裁决 | 落地口径 |
|---|---|---|
| Q1 | 原件留存默认关闭（opt-in） | 启用后单封上限 25 MiB、保留 30 天、目录 0700 / 文件 0600、启动与周期清理；关闭时不解码以外的留存行为 |
| Q2 | `message.raw` 仅当前会话，不进前台档 | 同 `session.read` 的 `ctx.session_key` 越权口径；不加入 `Reception::READ_ONLY_TOOLS` |
| Q3 | 输出合法 UTF-8；失败 scrub + 首行标记写死；Iconv 不作硬约束 | 未知/不可转码/非法字节不抛异常、U+FFFD 替换并标记；实现可走平台分支 |
| Q4 | 自写 MIME 解析；v1 不引第三方 shard | 新 `src/channels/email/mime.cr` 纯 Crystal，可 spec 直测；保留将来按内部接口替换的可能 |
| Q5 | 与 #927 先后串行，#927 先合入 | M11-WP1 合入前 M12.3 各包以原生 `blocked_by` 阻塞，不并行改共享文件 |
| Q6 | 与 #923 边界：只暴露邮件头，不改线程 | `ParsedMail` 暴露 `Message-ID` / `In-Reply-To` / `References`；线程与会话键仍归 #923 |
| Q7 | 多模态首期不做 | 附件只列元数据与按需解出到本地文件，不送视觉模型、不把 base64 回进 Prompt |
| Q8 | 存量转录不回填 | 既有行保持原样；新规则只对定稿后入站生效 |
| Q9 | 飞书同类只写原则、另案 | 飞书文本消息 JSON 解包不纳入本期实现范围；另案开小 issue |

**Scribe 落地细化（不新增裁决）**：配置段取名 `inbound_raw`（顶层，`enabled/max_message_bytes/retain_days`）；
原件名为 `sha256(event_id)` 避免 event_id 中 `:` 在 Windows 非法；`message.raw` 的附件解出会在 data_dir 内
写派生文件，按仓库 `SideEffect` 四口径声明为 `FileWrite`（`ReplaySemantics::Safe`/`Risk::Low`），并
`self_records_effects?` 只在实际解出时记一笔——修正提案草案的「全工具 ReadOnly」表述，避免只读声明掩盖落盘写。

## 4. 目标与非目标

目标：

- 邮件入站进入 Agent 的 `content` 永远是解码后的可读文本：text/plain 优先；无 text/plain 时由 text/html
  提取文本；末尾附附件清单（文件名、MIME、字节数、inline/attachment）；不内联二进制/base64，不原样送 HTML。
- 主题与发件人显示名按 RFC 2047 解码并进入来源上下文；`Message-ID` / `In-Reply-To` / `References` 只在
  解析结果与 `message.raw` 结构中可见，不改变线程或会话键。
- 正文与来源字段在渠道/网关边界保证合法 UTF-8；非法字节 scrub、标记、不抛异常；大邮件与服务端字符集
  不再导致被静默丢弃。
- 原件留存默认关闭；启用后按 `event_id` 原子落盘、索引，30 天后清理；`message.raw` 只在当前会话内可读，
  支持清单、结构、分页读与附件解出到本地文件。
- 取信前按上限预检；准入/无 binding 的 email 丢弃有持久记录、管理面可查、下一轮会话提示一次。

非目标：

- 飞书、Telegram、Slack 等非 email 的内容解包实现（只写渠道边界原则，另案）。
- 邮件线程隔离/会话键调整（#923/#927）；多模态图片或附件送模型；Web/IPC 写入、写 API 或管理面板；
  历史转录/旧邮件的回填；修复 IMAP 服务器的行为或公网部署。
- 修改既有 MCP、webhook、调度 admission 上限或 `session.read` 的语义；为 MIME 解析引入第三方 shard。
- 宣称真实 IMAP 服务、真实邮件语料、Windows 转码链已在无实测情况下可用。

## 5. 设计

### 5.1 链路与不变量

```text
IMAP raw MIME（已按上限预检）
  → Mime.parse → ParsedMail（解码后的头 / text / html / attachments）
  → render_body（纯文本 + 附件清单，≤24 KiB，合法 UTF-8）
  → [可选] 原件落盘（在推进游标前）→ InboundMessage（content + 来源上下文 + 可取用提示）
  → Gateway admission（成功时写 inbound_raw 索引；拒绝/无 binding 时写 inbound_drops）
  → transcripts.content / Provider 消息（只有已解码文本）
  → message.raw（当前会话按需读原件；原件从不自动进入上下文）
```

1. **正文列只放已解码文本**：`InboundMessage.content` 不含传输编码、原始 MIME、HTML 标签或附件字节；
   `transcripts.content` 与 Provider 看到的是同一份归一结果。其它渠道、旧转录行不改写。
2. **原件是旁路**：默认不落盘；启用后写盘在推进游标之前、索引在 admission 成功时写；原件内容永不自动注入
   Prompt，只经 `message.raw` 按当前会话读取。
3. **会话是权限边界**：`session_key` 只在 admission 时确定；`message.raw` 只按 `ToolContext.session_key`
   查询，不跨会话、不按模型参数切会话。前台与只读子任务的默认工具面不包含它。
4. **失败不制造新静默丢失**：解析异常降级为占位/继续，编码问题 scrub 后送达；声音仍在的丢弃写记录并提示；
   只有日志的丢弃不再新增。

### 5.2 MIME 解析与正文渲染（M12.3-WP1， #1038）

- 新增 `src/channels/email/mime.cr`（纯函数、无网络/无磁盘依赖；HTML 提取复用
  `Tools::Web::Extractor.extract_html`）。`ImapClient#parse_message` 返回 `ParsedMail`，不再保留顶层 CTE/
  字符串切段/`chr` 解码；`MailSummary` 兼容包装可保留给旧调用方，但 adapter 只消费 `ParsedMail`。
- **解析**：头名大小写不敏感、冒号后空白与折叠续行（CRLF/LF）按 RFC 5322 展开；`Content-Type` 参数解析
  `boundary`（带引号/转义/空白容错）；递归 multipart 树，设最大深度 16、最大部件 256；超限/畸形结构截断该
  子树并写入 `warnings`，不抛异常。
- **正文选择**：
  - `multipart/alternative`：取首个可显示的 `text/plain`；无则取首个 `text/html` 用 Extractor 提取；其它候选忽略。
  - `multipart/related`：根部件作为正文候选，其余部件按 `inline` 附件登记，不拼进正文。
  - `multipart/mixed`：递归取首个可显示正文部件，其余叶子部件登记为附件；`Content-Disposition: attachment`
    的 text 部件只做附件。
  - 其它 multipart 递归兜底；单部件 `text/plain`/`text/html` 为正文，其余为附件。`可显示` 指非附件的
    `text/plain` 或 `text/html`。无任何可用正文时正文为空串，由渲染层写固定占位。
- **CTE**：部件级解码 base64（忽略空白，缺 padding 容错）、quoted-printable（`=XX` 还原字节、去软换行）、
  7bit/8bit/binary；**先得到字节，再按 charset 转码**，绝不把字节当码点。坏 base64/碎片只影响本部件并记 warning。
- **charset**：UTF-8/ASCII/ISO-8859-1/Windows-1252 原生；GB2312/GBK 统一按 GB18030、Big5、Shift_JIS 等
  常见旧字符集走转码路径（charset 别名大小写不敏感，未知别名不做猜测式乱码）。Unix 可用 Iconv；Windows
  先做三平台探针，可走随包 `iconv-2.dll` 或 Win32 代码页 API 分支。无论实现路径，**契约只要求结果**：
  输出合法 UTF-8；未知/不可用 charset 或非法/不完整字节 → `String#scrub` 为 U+FFFD，并在正文首行加稳定标记
  `[mail charset unsupported: <label>; body scrubbed]` 或 `[mail charset <label>: invalid bytes replaced]`
  （`label` 仅保留安全字符并截断）；不得抛异常、不得丢信。
- **RFC 2047**：解码 `Subject` 与 `From` 显示名的 encoded-word（B/Q、相邻编码词、大小写编码名），坏词原样
  保留；`From` 规整为地址与显示名两部分，`peer` 仍取地址。`ParsedMail` 至少含：`from`、`from_display`、
  `subject`、`date`、`message_id`、`in_reply_to`、`references`、`text`、`html`、`attachments`、`warnings`。
- **来源上下文**：`SourceContext.subject` 写解码后的主题；新增可选 `sender_name` 承载解码后的显示名并随
  `MessageSource` 进入 LLM 首行来源标记（沿用既有 `clean`/百分号编码，值内可伪造不了标记边界；其它渠道
  省略该键零变化）。`Message-ID`/`In-Reply-To`/`References` 只进 `ParsedMail` 与 `message.raw` 结构；
  `thread_id` 仍按 #927/#923 口径，不用邮件头改会话键。
- **渲染**：`render_body(parsed)` 输出纯文本 + 末尾附件清单。text 采用解码后的 text/plain 或 Extractor 的
  `text`；**正文上限 16 KiB**（按合法 UTF-8 字符边界截断，尾附 `[body truncated: N bytes omitted]` 类标记）；
  **附件清单最多 64 项**（显示 `序号. 文件名 (MIME, 字节数, inline|attachment)`；文件名去除控制符并截断；超出
  显示 `[more attachments: N]`）；**总内容 ≤ 24 KiB**，保证远低于默认 32 KiB 准入预算。无正文且无附件时
  输出固定占位 `[email body empty]`。HTML 只经 Extractor，提取为空时正文为空，不回退原始 HTML。
- **留存提示**：仅当 adapter 成功写出原件且要随信件投递时，在渲染文本末尾追加可取用提示
  （含 `event_id` 与 `message.raw` 字样）；留存关闭/写盘失败/超限时不出现该提示。提示本身是来源生成的数据，
  不计入不可信原件。

### 5.3 配置、原件留存与索引（M12.3-WP2， #1039）

- 顶层配置段（`Config` 增 `inbound_raw : InboundRawConfig = InboundRawConfig.new`）：

```yaml
inbound_raw:
  enabled: false              # 缺省 false（opt-in）
  max_message_bytes: 26214400 # 25 MiB；合法 1048576..67108864
  retain_days: 30             # 合法 1..365
```

  `YAML::Serializable::Strict` 口径：未知键、错误类型、越界值装载失败并保留旧配置。`max_message_bytes`
  同时是完整取信/解析与原件留存的单封上限（无论 `enabled` 与否）；`enabled` 只控制是否把 raw 写盘。
  配置在启动、热更新、邮箱账号新建与凭据轮换三条适配器装配路径上都以同一快照传给 email 适配器
  （启动、账号热建、热更新/轮换）；热更新成功后的下一次收信生效，非法候选整体拒绝。
- **数据位置**：`<data_dir>/inbound_raw/`（目录 0700）；文件 `<sha256(event_id) 小写十六进制>.eml`（0600），
  不直接用含 `:` 的 event_id 作文件名。附件解出目录 `<data_dir>/inbound_raw/<sha256(event_id)>/attachments/`。
  写入使用同目录临时文件 + rename 原子替换；路径只由内部 event_id 派生，不接受外部路径。
- **索引表 `inbound_raw`**：`event_id TEXT PRIMARY KEY`、`session_key TEXT NOT NULL`、`channel_type`、
  `account_id`、`peer`、`bytes INTEGER NOT NULL`、`sha256 TEXT NOT NULL`、`path TEXT NOT NULL`（相对 data_dir）、
  `received_at TEXT NOT NULL`；索引 `(session_key, received_at)`。列名与取值口径落进 v22 迁移（以实际合入时
  尾版本顺延，不改既有迁移）。
- **写入时机**：适配器在 event_id 派生后、`advance_cursor` 前写原文文件；写盘成功后在 `publish_inbound`
  前可带提示。写盘失败（权限/磁盘/序列化）只记 warn（含 event_id，不含正文/秘密），仍推进游标并发布解码后的
  正文；此件视为未留存、无提示、无索引。通过上限检查且 `enabled=true` 的信件写盘；`enabled=false` 不创建目录。
- **索引时机**：Gateway 在 admission 结果为 `accepted`（含前台会话路径）且文件存在时写 `inbound_raw` 行；
  `session_key` 取 admission 的会话键；duplicate 不新增，rejected 不写索引。无文件（关闭/超限占位/写失败）
  不写行。重复投放同一 event_id 的插入幂等。
- **清理（WP3）**：启动 + 周期 sweep 删除过期行及文件/附件目录，并回收无索引孤儿文件与残留临时文件；
  `received_at + retain_days` 到期但尚未 sweep 的行，`message.raw` 同样按 `raw_unavailable` 处理。
- 数据库只存索引；raw 文件在磁盘，不写 BLOB。

### 5.4 `message.raw` 工具（M12.3-WP2， #1039）

- 名称 `message.raw`，注册进 `Tools.default_registry` 基础面；`ReplaySemantics::Safe`、`Risk::Low`、
  `SideEffect::FileWrite`（附件解出才落盘；结构/列表/分页读无写），`self_records_effects? = true`：只有实际
  `attachment` 解出时向 `ctx.ledger` 记 `FileWrite`（目标路径、内容摘要），其余调用不记副作用台账。
  **不加入** `Reception::READ_ONLY_TOOLS`（仍仅 `session.read`），也不扩 Fork `DEFAULT_READ_ONLY`；
  `tools.allow` 继续按名称裁剪普通 agent。前台档收窄与只读子任务默认拿不到该工具。
- 所有成功结果用稳定边界包裹：`[UNTRUSTED_MAIL_RAW event_id=…]` … `[/UNTRUSTED_MAIL_RAW]`（列表无单一
  event 时用固定 `kind=list` 头）；外部可影响的字段只作数据，不允许伪造结束标记。原件是不可信内容。
- 动作（按参数闭集分派；未知参数/类型/互斥组合 → `invalid_args` / Permanent）：

| 调用 | 返回 |
|---|---|
| 无 `event_id` | 当前会话最近至多 50 条留存清单（event_id、received_at、bytes、发件人、主题、附件数；过期/文件缺失标 unavailable 并不泄露内容） |
| `event_id` | 结构：解码后的关键头、附件元数据与部件树摘要（不返回整封原文） |
| `event_id` + `part` ∈ `raw|html|text` + 可选 `offset`/`max_chars` | 分页文本；`offset` 非负缺省 0，`max_chars` 1..8000 缺省 4000；按 Unicode 标量边界切；`raw` 按 UTF-8 替换解码后分页返回；无该部件 → `part_unavailable`/`not_found` |
| `event_id` + `attachment`（1 起序号或文件名） | 把单个附件解到 `<data_dir>/inbound_raw/<hash>/attachments/<序号>-<净化文件名>`（目录 0700/文件 0600；默认名 `attachment-<n>.bin`），返回路径、原始文件名、MIME、bytes、sha256；不返回 base64/附件正文 |

- **会话/权限**：查询与文件访问先按 `ctx.session_key` 过滤；不存在的 event_id 与属于其它会话的 event_id
  一律 `not_found`（不可区分）；模型传入的 `session_key` 与 `ctx.session_key` 不同即 `scope_denied`。
  留存关闭/过期/文件缺失 → `raw_unavailable`；`enabled=false` 的无参清单只返回说明、不报成功有数据。
- **路径安全**：所有路径由表内相对 `path` 与 `sha256(event_id)` 计算并校验位于 data_dir 的 `inbound_raw/`
  内；附件名只取 basename、去控制符、限长，拒绝 `..`/绝对路径/盘符，保证不越出 attachments 目录。
- 单次 `part` 返回上限 8000 字符，`max_chars` 超限拒绝而非截断；附件一次只解一个；清单读取不主动连接
  IMAP，不新增网络面。
- `message.raw` 的 `tools.list` 可见性、`tools.allow` 差异、前台档排除、只读子任务隔离、错误码与台账
  记一笔都须有 spec；`session.read` 及既有工具零变化。

### 5.5 体积预检、清理、入站 scrub 与丢弃可观测（M12.3-WP3， #1040）

- **取信预检**：`ImapClient` 在完整 `BODY.PEEK[]` 前读 `RFC822.SIZE`。若单封字节数 `> inbound_raw.max_message_bytes`
  （`enabled` 与否都生效），只取 `BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE MESSAGE-ID IN-REPLY-TO)]`，
  复用 WP1 头解码产出一条合法 UTF-8 的头部占位 `InboundMessage`（内容含原大小/上限与「正文与附件未下载」，
  发件人/主题可读）；照常推进游标与发布、不写 raw、不写 `inbound_raw` 索引。上限内信件走原完整路径。
  取不到 `RFC822.SIZE` 时保守处理且不得无界读入。预检失败不得静默跳过邮件。
- **清理 sweep**：`Store`/`InboundRawStore#sweep(now)` 在 gateway 启动时与周期执行（默认间隔 1 小时）：
  删除 `received_at + retain_days` 到期的 `inbound_raw` 行、对应 `.eml` 与 attachments 目录；清理无索引行的
  孤儿 `.eml`/附件目录（mtime 超过 24 小时）与残留临时文件；索引在文件缺失时记 warn 并删行；同时覆盖
  rejected 后遗留的未索引文件。清理幂等、单文件失败不阻断其它项、返回并记录各项计数。
- **入站 scrub（纵深防御）**：`InboundMessage` 入站统一 sanitize helper（content、`source.subject`、
  `source.sender_name`）在 `GatewayDispatch#schedule_input`、前台 admission 与 `Gateway#process_message`
  消费前执行：非法 UTF-8 替换为 U+FFFD，合法字节零变化；`CommandRegistry.strip_email_quote_junk` 与命令
  判定、`append_transcript` 不再因非法 UTF-8 抛异常。合法输入的判定结果与既有渠道行为不变。
- **`inbound_drops` 表**：`id INTEGER PRIMARY KEY AUTOINCREMENT`、`event_id`、`session_key`（可空）、
  `channel_type`、`account_id`、`peer`、`reason`、`bytes INTEGER`、`created_at`、`notified_at`（可空）；
  索引 `(session_key, notified_at)`。本子期只为 email 写入：无 binding 且未进前台时 `reason=no_binding`；
  admission `rejected`（含前台路径）为 `admission_rejected`；`duplicate`/正常 accepted 不写。只写元数据
  （发件人、原因、字节数），不写正文/邮件内容；保留既有 intents/transcript 事实。
- **下一轮提示**：`Gateway#agent_turn` 组装系统提示时查当前 `session_key` 的未通知记录，把可读通知行附在
  系统提示末段（含 event_id、原因、bytes、peer、created_at），并把对应行 `notified_at` 置为当次时间；
  每个 drop 只在下一轮提示一次，其它会话不可见，不写入 transcript，不变成可被模型调用的工具结果。
- **管理面只读命令 `inbound.drops.list`**：注册进 `Admin::Service::Commands::COMMANDS`、IPC 协议与 admin
  HTTP `GET /api/v1/inbound.drops.list`；参数 `limit`（1..200 缺省 50）与可选 `session_key`，缺省需管理 token
  （不进 `ANONYMOUS_READ`）。返回按 created_at 倒序的 drops 数组及 `notified_at`；绝不返回正文或凭据。

### 5.6 来源标记、热更新与兼容边界

- `SourceContext.subject` 解码主题、`sender_name` 解码后的显示名；`MessageSource.tag` 追加可选
  `sender_name=`（复用 `clean`/引号转义，值不出现换行/边界伪造）。#927 落地后的 `conversation_type`/
  `sender_id`/`thread_id` 口径不变；其它渠道缺省为 nil，不新增来源字段。
- `InboundMessage` 的 `peer` 仍是 Email 地址（非显示名）；会话键仍 `agent:<id>:<account>:email:<from-address>`；
  不因邮件头改线程或会话。
- `inbound_raw`/`inbound_drops` 表为新增 schema 迁移，不改既有表结构/版本语句；旧库启动按迁移器前推。
- 热更新：`inbound_raw` 配置变更在 reload 成功后下一次入站按新值执行；`enabled` 从 on→off 后不再写新原件，
  已有原件仍可读至保留期；非法配置保留旧快照且不改变运行中 adapter 的行为。

### 5.7 实现回写与落地事实（M12.3-WP4 #1041，2026-12-25）

本节只记录 #1038/#1039/#1040 已合入实现与已裁决口径的落地事实，不改设计裁决；与上文有出入处保留上文，
差异列明并报 Coordinator/Maintainer。

- **配置范围**：`InboundRawConfig` 实际缺省 `enabled=false`、`max_message_bytes=26_214_400`、
  `retain_days=30`；装载校验 `max_message_bytes` 为 `1..67_108_864`（1 字节–64 MiB）、`retain_days` 为
  `1..365`；未知键/非 mapping/类型错/越界由 `InboundRawConfigValidation` 在原始 YAML 阶段拒绝并定位
  `inbound_raw.<field>`，热更新失败保留旧配置。**偏差**：§5.3 示例注释写 `1048576..67108864`，实现允许
  1 字节起；本节按实现事实记录，未擅自改裁决，待 Maintainer/Coordinator 确认收窄或修订契约。
- **迁移与表**：实际 v24 建 `inbound_raw`（字段与 §5.3 一致 + `(session_key, received_at)` 索引）；v25 建
  `inbound_drops` 与 `inbound_raw_tombstones(event_id PRIMARY KEY, swept_at)`（§5.3 的 v22 是提案基线，
  实现按合入尾版本顺延）。墓碑只存已清理 `event_id`/时间，不含正文，用于区分「已清理」与未知/跨会话。
- **清理**：`Store#sweep(now, retain_days=30, orphan_age=24h)` 返回 `InboundRawSweepReport`
  （rows/files/dirs/orphan_files/orphan_dirs/temp_files/missing_files/failures）；Gateway 启动同步一轮后按
  `inbound_raw_sweep_interval`（默认 1h；代码属性，非 YAML 配置）周期执行，shutdown 唤醒停止。到期行先删
  `.eml` 与附件目录，均成功才删索引行并写墓碑（文件缺失记 warn 并按成功清行）；无索引孤儿 `.eml`/附件目录按
  mtime >24h、残留 `.part`/`.tmp` 同 sweep 回收；单文件失败计数不阻断其它。
- **取信预检**：`ImapClient#fetch_uid` 先 `UID FETCH (RFC822.SIZE UID)`；超限或缺 `RFC822.SIZE` 时只发
  `BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE MESSAGE-ID IN-REPLY-TO)]`，复用 WP1 头解码产出头部占位
  `[mail size precheck] original size: ...; limit: ... bytes; body and attachments were not downloaded（正文与附件未下载）`
  （`raw=nil`，不落原件/不建索引）；若服务端在 SIZE 响应异常附带完整字面量则复用该响应、不发第二次 FETCH；
  上限内仍走 `BODY.PEEK[]`。
- **`message.raw` 实际接口**：清单上限 50；`part` 仅 `raw|html|text`（`offset≥0`、`max_chars` 1..8000
  默认 4000）；`raw` 为原始 MIME 字节按 UTF-8 解码失败 scrub 后分页，`text`/`html` 取解码部件文本；结构含
  `from/from_display/subject/date/message_id/in_reply_to/references`、`text_chars/html_chars`、`attachments`/
  `attachment.N`、`parts`/`part.N`、`warnings`；`attachment` 支持 1 起序号、原始文件名、默认/净化名或数字
  字符串，输出 `path/filename/mime/bytes/sha256` 并仅此时记 `FileWrite`；错误码
  `invalid_args`/`scope_denied`/`not_found`/`raw_unavailable`/`part_unavailable`/`io_error`。
  `enabled=false` 的清单与按 `event_id` 调用均回 `raw_unavailable`（非成功空数据）；字段去 CR/LF 与 `[]`
  并截断 200 字符，`[UNTRUSTED_MAIL_RAW ...]` 边界及伪造前缀改写见 §10.9。
- **charset**：原生 UTF-8/ASCII/ISO-8859-1/Windows-1252；旧字符集别名闭集含 GB2312/GBK→GB18030、Big5、
  Shift_JIS、EUC-JP、EUC-KR、Windows-1251/1250、KOI8-R、ISO-8859-15，经 `String.new(bytes, encoding)`
  平台转码；不支持/转码失败回退 U+FFFD scrub + §5.2 标记。三平台真实转码链与真实语料仍未实测（§9）。
- **入站 scrub 与提示**：实际 helper 为 `InboundSanitize.text/optional`（`inbound_sanitize.cr`）与
  `Bus::InboundSanitize.message`（`bus.cr`），接入 Bus#publish、schedule/前台 admission、
  `Gateway#process_message`、`Store#append_transcript`、`CommandRegistry.strip_email_quote_junk/parse`；非法
  UTF-8→U+FFFD，合法字节不变。`inbound_drops` 仅 email 的 `no_binding`/`admission_rejected` 写入；下一轮提示
  一次最多 100 条未通知记录并即置 `notified_at`，不写 transcript。`inbound.drops.list` 实际形状见 spec 09。

## 6. 契约变更清单（M12.3-WP4， #1041）

- `docs/design/spec/05-multi-account.md`：渠道入站规范化（email 解码、HTML 文本提取、附件清单、合法 UTF-8）。
- `docs/design/spec/06-session-memory.md`：转录正文/原件关系、`message.raw` 元数据与 `sender_name` 来源标记、
  存量不回填。
- `docs/design/spec/09-admin-protocol.md`：`inbound.drops.list` 命令/HTTP 路由/认证；`message.raw` 工具面。
- `docs/design/spec/10-security.md`：原件 opt-in、权限、保留期、不可信标记、当前会话隔离与路径护栏。
- `docs/design/spec/13-module-layout.md`：新增 `mime.cr`、`message_raw_tool.cr`、raw/drop 存储模块。
- `examples/config.example.yaml`（或对应示例）：`inbound_raw` 段；`CHANGELOG.md` 的 `[Unreleased]` 条目
  （按仓库 marker 口径、以 PR 号结尾）。

## 7. 工作包切片（M12.3）

| 包 | 内容 | 估时 | issue |
|---|---|---|---|
| M12.3-WP1 | MIME 解析与正文渲染：结构解码、CTE/charset、RFC 2047、附件清单与截断 | 2.5–4 pd | #1038 |
| M12.3-WP2 | 原件留存与 `message.raw`：config、`inbound_raw`、文件生命周期、工具与台账 | 3–5 pd | #1039 |
| M12.3-WP3 | 体积预检、保留期 sweep、入站 scrub、`inbound_drops`/提示/`inbound.drops.list` | 1.5–2.5 pd | #1040 |
| M12.3-WP4 | 契约与文档回写：spec 05/06/09/10/13、示例与 CHANGELOG | 0.5–1 pd | #1041 |
| M12.3-WP5 | 独立验收：E1–E16、故障注入与 `m12-gate.md` M12.3 段 | 1.5–2.5 pd | #1042 |

合计 **9–15 pd**；五包挂期子卡 #1037，#1037 挂 Proposal #1011。Automation order 为 `[12, 3, n]`，
排在 M12 主期 `[12, 0, n]` 与 M12.2 `[12, 2, n]` 之后。M12 合计变为 **13 包 / 25–41.5 pd**；全程序总量
（development-plan 口径）**493.5–786.5 pd / 296 包**（weekly 口径 483.5–769 pd / 286 包）。不改变当前
active 主线与 M12 标题。

依赖（全部原生 `blocked_by`）：WP1(#1038) → WP2(#1039) → WP3(#1040) → WP4(#1041) → WP5(#1042)；
五包均另受跨期前置 #927（M11-WP1，2026-12-21 仍 OPEN）阻塞，待 #927 合入后解除；不提前开工、不并行改
共享文件。开工仍须 active milestone、前置完成证据与外部依赖三闸。

## 8. 验收口径（E1–E16）

- **E1（WP1）MIME 结构与正文选择**：头名大小写不敏感、折叠续行、boundary 参数可用；
  `multipart/alternative` 含两个 base64 部件时正文是解码后的 text/plain 而非 base64；嵌套 `mixed`/`related`
  不把内层 boundary/头/图片 base64 带入正文；无 text/plain 时 HTML 走 `extract_html`，提取为空不回退原始 HTML。
- **E2（WP1）CTE 与坏部件**：7bit/8bit/binary/base64/QP 部件级还原；QP 中文按字节解码正确（不是乱码）；
  base64 空白/缺 padding 容错；坏部件/畸形 boundary 只影响自身，记 warning，不抛异常、不拖垮整封。
- **E3（WP1）charset 与 UTF-8 保证**：UTF-8/ASCII/Latin-1/Windows-1252 原生；GB2312/GBK→GB18030、Big5、
  Shift_JIS 测试样本在三平台解为可读文本；未知/不可用/非法字节输出合法 UTF-8（U+FFFD）并在正文首行有
  charset 标记，无异常逃逸；三平台探针与 Windows 转码路径有证据。
- **E4（WP1）RFC 2047、来源与线程边界**：主题与 `from_display` 的 encoded-word 解码正确、坏词不崩溃；
  `SourceContext.subject` 与新增 `sender_name` 随 `MessageSource` 进首行来源标记且不可伪造边界；
  `Message-ID`/`In-Reply-To`/`References` 仅在 `ParsedMail` 与 `message.raw` 结构可见，peer/会话键不变；
  非 email 渠道的来源上下文与标记不变。
- **E5（WP1）正文渲染上限**：text ≤ 16 KiB、附件清单 ≤ 64 项且只列元数据、总内容 ≤ 24 KiB；截断落在
  合法 UTF-8 字符边界并带说明；无正文且无附件有固定占位；提示行只在原件留存成功时出现；不变量：任何样例
  的 content 均 valid UTF-8 且不含原始 base64/HTML 包装。
- **E6（WP1）#1011 样本回归**：issue 列表中的 base64 alternative、嵌套 mixed、related、单部件 HTML、
  QP 中文、RFC 2047 主题、头大小写、GB2312、>32KB 图、附件十类样本全部转为回归 spec；经
  Gateway→Provider 的样本到达模型的是解码后可读文本，>32KB 与 GB2312 样本不再被丢弃；既有纯文本邮件不变。
- **E7（WP2）配置与默认关闭**：`inbound_raw` 缺省 `enabled=false/max_message_bytes=26214400/retain_days=30`，
  边界校验、未知键/错误类型拒绝并保留旧配置；关闭时收信不创建 `inbound_raw/` 目录、不写 raw 文件/索引；
  配置热更新与账号新建/轮换路径都拿到新快照。
- **E8（WP2）原件落盘与索引生命周期**：启用时 `.eml` 在推进游标前原子写入、目录 0700/文件 0600、
  文件名 `sha256(event_id)`、`bytes`/`sha256` 可回读；admission accepted（含前台路径）才写 `inbound_raw`
  行；duplicate/rejected 不写；写盘失败仍推进游标并投递解码正文且无提示/无索引；丢失/损坏文件报
  `raw_unavailable`；到期判定正确（清理归 WP3 实测）。
- **E9（WP2）`message.raw` 动作、隔离与护栏**：无参清单/结构/`part` 分页/`attachment` 均按 §5.4 契约；
  foreign/unknown event_id 均为 `not_found`，模型传不同 `session_key` 为 `scope_denied`；留存关闭/过期/
  缺失为 `raw_unavailable`；输出恒有 `[UNTRUSTED_MAIL_RAW …]` 边界；附件解出不回 base64、路径不可穿越、
  文件 0600 与 sha256 正确；前台档与 Fork 只读默认看不到；两次读取不产生副作用记录，仅附件解出记一笔
  `FileWrite`。
- **E10（WP2）工具面集成**：`message.raw` 在 `Tools.default_registry` 可见、`tools.allow` 可裁剪、
  `tools.list` 中 side_effect/source 标注符合声明；`session.read`、既有工具面与既有 allow 行为不回归；
  非法参数/超范围 `max_chars`/不存在 part 均返回稳定错误码且无状态变更。
- **E11（WP3）取信预检**：`RFC822.SIZE` 超过 `max_message_bytes` 时不发完整 `BODY.PEEK[]`，只取必需头部并
  产出合法 UTF-8 头部占位通知（含大小/上限/未下载说明），推进游标并投递；上限内样本走原路径；缺
  `RFC822.SIZE` 的保守路径有测试；不落原件、不写索引、不留孤儿文件。
- **E12（WP3）入站 scrub 纵深**：含非法 UTF-8 的 `InboundMessage` 经 schedule/前台 admission/process/
  transcript 不再抛 `ArgumentError`，写库与 Provider 文本合法；`strip_email_quote_junk` 对非法输入不抛且
  合法输入判定不变；控制命令与普通聊天路径的既有行为不回归。
- **E13（WP3）丢弃可观测**：email 的 `no_binding` 与 admission `admission_rejected` 写入 `inbound_drops`
  （字段完整、无正文/秘密）；duplicate/正常投递不写；同一 `session_key` 下一轮系统提示出现一次该记录，
  再下一轮不再出现、其它会话看不到；`inbound.drops.list` 在 IPC 与 HTTP 同源返回、需 token、`limit`/
  `session_key` 过滤正确、未知/超限参数有稳定错误。
- **E14（WP5）安全与隐私边界**：默认关闭不落原件；启用时仅 data_dir 内受控路径、0700/0600、无路径穿越；
  跨会话不可读、不可枚举存在性；日志/回执/管理命令无正文、附件或秘密；`[UNTRUSTED_MAIL_RAW]` 包裹与原
  件不可伪造边界；`enabled=false`/到期/清理后无法读取；拒绝路径不产生副作用。
- **E15（WP5）跨平台、门禁与回归**：标准四条（format-check/spec/lint/release）+ `ruby tools/check_docs.rb`
  FAIL=0 + verify docs/anchors；Crystal 1.22.3 的 ubuntu/macos/windows 三平台 CI 全过（含 Windows 文件名/
  charset 路径）；M12/M12.2 既有卡与其它渠道/管理面命令、`session.read`、`tools.allow` 不回归。
- **E16（WP4/WP5）文档、独立验收与门禁证据**：spec 05/06/09/10/13、示例与 CHANGELOG 回写；E1–E15 由
  WP5 独立复验，逐项写入 `docs/design/review/m12-gate.md` 的 M12.3 段，未实测项（真实 IMAP 服务、
  真实邮件语料、Windows Iconv/平台分支长期表现等）明确标「未验证」；WP5 未过不得打 v0.10.0 tag。

## 9. 风险与未验证项

- **Windows 转码**：Crystal 的 `String#encode` 依赖 Iconv；Windows 目标用 `LibIconv` 并需 `iconv-2.dll`，
  当前发行包只复制 `sqlite3.dll`。WP1 必须用三平台最小探针选路（随包 DLL 或 Win32 代码页 API），不得在
  未验证前宣称 GBK/Big5/Shift_JIS 三平台可用；不可用时的 scrub + 标记仍是合规退路。
- **真实邮件语料**：#1011 的样本为合成样本；真实世界的畸形 MIME、超长头、罕见 charset、嵌套附件与
  安全边界须在 WP5 或发版说明标未验证，不用合成样本冒充兼容性。
- **IMAP 预检差异**：不同服务的 `RFC822.SIZE` 缺失、FETCH 响应与 HEADER.FIELDS 行为未真机覆盖；缺失路径
  必须保守且无界读入不可接受。
- **隐私留存**：opt-in 的 raw 文件含验证码、账单、附件等敏感内容；删除只保证索引与文件移除，不承诺介质级
  擦除；30 天是建议策略，不是对具体用户合规要求的承诺。
- **性能**：25 MiB 单封解析/转码可能阻塞单账号 fiber；尚无真实规模压测；超出上限的预检只保证不整封读入。
- **迁移编号**：本契约写于 v21 基线，实际实现若遇其它迁移先合入则按尾版本顺延且不改已有版本；
  #927 未合入前，五包保持被其阻塞，不并行改共享文件。
- **Q9 边界**：飞书等其它渠道的同类问题本子期只写原则、另案处理；不得把本子期的 email 结论外推为全渠道
  已规范化。
