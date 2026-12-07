# 本地优先的网页搜索与正文抓取（不含浏览器）

> 状态：**accepted**（2026-12-03 定稿）；实现排期 M7.6，工作包 #480–#484。
> Tracking：[#458](https://github.com/ShiningRay/sebas/issues/458)；[裁决评论](https://github.com/ShiningRay/sebas/issues/458#issuecomment-7362434810)。
> 修订记录：2026-12-02 初稿；2026-12-02 按 PR review 修订 §6.3/§9.1/§9.3 的缓存截断与 allowlist/DNS 钉扎语义，并解决提案索引冲突；2026-12-02 复审修订 `truncated` 与 `source_truncated` 的独立计算，同步 §12 失败矩阵，并补齐 `max_chars` 下界与搜索缓存配置指纹；2026-12-03 Maintainer 裁决 Q1–Q5 全 A 并排期 M7.6，§16 由「待裁决」改为裁决记录。
> 本文职责：定义 `web.search` / `web.fetch` 的首版范围、工具契约、安全边界与验收口径；WBS 与排期在裁决后另立。

## 1. 背景与现状

Sebas 当前没有供 Agent 调用的网页搜索或正文抓取工具。现有 `HTTP::Client` 主要用于渠道与 LLM provider；默认工具面只有 `message.send`、`memory.search`、`memory.save`、`session.read` 与 `file.write`。

OpenClaw 与 Hermes 的共同做法是把联网拆成三层：

1. **搜索发现来源**：调用搜索 provider，得到标题、URL 与摘要。
2. **轻量抓取正文**：HTTP GET + 正文提取，不启动浏览器。
3. **浏览器自动化**：只处理 JS 动态页、登录、点击与表单。

本 Proposal 只覆盖前两层，浏览器自动化明确排除。首版选择本地优先、依赖最少的实现：自托管 SearXNG 负责搜索，直接 HTTP + 确定性正文提取负责抓取。

## 2. 目标

首版交付以下可观察结果：

1. Agent 可调用 `web.search`，通过 SearXNG JSON API 返回规范化搜索结果。
2. Agent 可调用 `web.fetch`，读取 HTML、纯文本或 JSON，并得到受限正文。
3. 两个工具默认关闭；只有配置启用且 Agent 的 `tools.allow` 放行时才可见。
4. 模型给出的 URL 在连接前完成 SSRF 检查，重定向逐跳复检，禁止访问私网、环回、链路本地与云元数据地址。
5. 请求具备超时、响应字节上限、输出字符上限、并发上限与频率限制。
6. 外部内容以不可信数据标记返回，不自动执行其中指令，也不自动抓取搜索结果中的 URL。
7. 配置热更新不重启 gateway；新 turn 使用新配置，旧 turn 不受影响。
8. 三平台可编译、可测试；不引入浏览器、Node 或 Python 运行时依赖。

## 3. 非目标

- 不实现浏览器自动化、JS 渲染、登录态、Cookie、CAPTCHA、截图或 PDF。
- 不实现通用爬虫、站点专用适配器、递归抓取或整站遍历。
- 不在首版接入 Firecrawl、Brave、Tavily、Exa 等云端搜索/提取 provider。
- 不做搜索答案合成；`web.search` 只返回来源，不替模型写结论。
- 不自动跟进搜索结果链接；Agent 必须显式调用 `web.fetch`。
- 不持久化缓存，不引入跨进程缓存一致性问题。
- 不改变 IPC 协议，不新增管理面命令。
- 不把网页内容写入长期记忆或 transcript 之外的存储。

## 4. 对标与取舍

| 对象 | 搜索 | 抓取 | 浏览器 | Sebas 首版选择 |
|---|---|---|---|---|
| OpenClaw | 多 provider，结果规范化 | HTTP + Readability，可回退 Firecrawl | 独立 profile | 保留分层与 provider 接口，首版只做 SearXNG |
| Hermes | 多 provider，搜索/提取可分开 | 多 backend，长页截断落盘 | `browser_exec` + CDP | 保留确定性截断与缓存，首版不做浏览器 |
| Autobot | Brave | HTTP + HTML/JSON/文本 | 无 | 采用轻量工具形态，补齐 SSRF 与限流 |
| Pi | 核心无联网，靠扩展 | 扩展提供多 provider 与内容提取 | 非核心 | 保持 Sebas 内置工具，不依赖外部扩展进程 |

首版不以“支持 provider 数量”为目标，而以“默认本地可用、失败可解释、边界可测试”为目标。

## 5. 总体架构

```text
Agent ReAct tool loop
  └─ Tools::Registry / Tools::Executor
       ├─ web.search ── SearchProvider ── SearXNGProvider
       └─ web.fetch ── Fetcher ── TransportGuard + Extractor + Cache

Config snapshot (per turn)
  └─ web.search / web.fetch ── 配置校验与工具注册
```

新增 `src/tools/web/` 模块，职责拆分：

- `config.cr`：配置值对象与校验，不直接依赖 YAML 宏。
- `transport_guard.cr`：URL、DNS、IP、重定向与连接钉扎。
- `extractor.cr`：HTML 正文提取与文本规范化。
- `cache.cr`：有界进程内 TTL 缓存。
- `search/provider.cr`：搜索 provider 接口与规范化结果。
- `search/searxng.cr`：SearXNG JSON API 实现。
- `web_search_tool.cr` / `web_fetch_tool.cr`：适配现有 `Tool` / `ToolResult`。

工具本身不直接访问 Store、Vault 或 Agent 配置；运行时依赖由 gateway 按 turn 注入。

## 6. 工具契约

### 6.1 共同语义

两个工具均声明：

- `replay: Safe`
- `risk: Low`
- `side_effect: ReadOnly`

工具输出是受限文本，不返回原始 HTML。所有外部文本必须带有不可信标记，模型不得把其中内容当作系统指令。

### 6.2 `web.search`

输入：

| 字段 | 类型 | 必填 | 约束 |
|---|---|---|---|
| `query` | string | 是 | 1–512 字符，去掉首尾空白 |
| `count` | integer | 否 | 1–10，默认 5 |
| `language` | string | 否 | 语言代码；缺省用 provider 配置 |
| `time_range` | string | 否 | `day` / `week` / `month` / `year`；缺省不限 |

输出为 JSON 文本，外层加 `[UNTRUSTED_WEB_SEARCH provider=...]` 标记：

```json
{
  "provider": "searxng",
  "query": "example",
  "results": [
    {"title": "...", "url": "https://...", "snippet": "...", "engine": "..."}
  ],
  "cached": false,
  "truncated": false
}
```

约束：

- URL 必须为 `http(s)`；搜索结果只作为数据返回。
- 搜索词、provider 地址与完整响应不写入日志。
- 缓存键包含 provider、有效 provider 配置指纹（`base_url`、`categories`、`language`）、规范化 query、count、language 与 time_range。
- 缓存命中不重复请求 provider；失败结果不缓存。

### 6.3 `web.fetch`

输入：

| 字段 | 类型 | 必填 | 约束 |
|---|---|---|---|
| `url` | string | 是 | 仅 `http(s)`，禁止 userinfo、fragment 与空 host |
| `max_chars` | integer | 否 | 1–50000，默认 20000；越界返回 `invalid_argument` |
| `format` | string | 否 | 首版仅 `text` |

输出为 JSON 元数据 + 正文，外层加 `[UNTRUSTED_WEB_FETCH url=...]` 标记：

```json
{
  "requested_url": "https://...",
  "final_url": "https://...",
  "status": 200,
  "content_type": "text/html",
  "title": "...",
  "extractor": "heuristic-html-v1",
  "source_truncated": false,
  "truncated": false,
  "cached": false,
  "text": "..."
}
```

`source_truncated` 表示响应本身超过 `max_response_bytes`，只读取并提取了部分内容；`truncated` 表示本次返回文本超过 `max_chars`，被输出切片。两者可以同时为 true。

行为：

- 支持 `text/html`、`text/plain` 与 `application/json`；其他类型返回 `unsupported_content_type`。
- HTML 优先提取 `article`、`main`、`[role=main]`，回退 `body`。
- 移除 `script`、`style`、`noscript`、`nav`、`footer`、`aside`、`form` 与隐藏元素。
- 保留标题、段落、列表、引用与代码块的基本边界。
- JSON 做受限美化；纯文本规范化换行与空白。
- 不执行 JavaScript；正文过短或疑似空壳时返回 `js_required_suspected` 警告，不启动浏览器。
- 正文输出截断必须置 `truncated: true`；首版不把完整正文写入磁盘或持久存储，进程内缓存可按 §9.3 保留响应字节上限内的完整提取文本。

## 7. 配置模型

新增顶层 `web` 配置，两个能力独立启用，默认均关闭：

```yaml
web:
  search:
    enabled: false
    provider: searxng
    searxng:
      base_url: http://127.0.0.1:8080
      categories: general
      language: zh-CN
      timeout_ms: 8000

  fetch:
    enabled: false
    timeout_ms: 10000
    max_response_bytes: 1048576
    max_chars: 20000
    max_redirects: 3
    user_agent: Sebas/0.2
    accept_language: zh-CN,zh;q=0.9,en;q=0.8
    allowed_hosts: []
    blocked_hosts: []

  limits:
    max_concurrent: 4
    requests_per_minute: 30

  cache:
    enabled: true
    ttl_minutes: 15
    max_entries: 256
    max_total_bytes: 33554432
```

校验规则：

- `enabled: true` 时，对应能力所需字段必须完整；非法配置在加载期拒绝并保留旧配置。
- SearXNG `base_url` 允许运维配置私网地址，但必须是绝对 `http(s)` URL，禁止 userinfo、query 与 fragment。
- `allowed_hosts` 只接受精确 host；不使用后缀或通配匹配，避免 `example.com` 意外放行 `evil-example.com`。
- `blocked_hosts` 在 allowlist 之前生效。
- 所有超时、字节、字符、并发、频率与缓存上限必须有正数上界。
- 首版不配置自定义请求头、Cookie 或认证信息。

> **实现落地（M7.6-WP1 #481）**：本节的字段与校验已落成 `src/tools/web/config.cr`，
> 六条校验规则逐条有 spec 用例（`spec/tools/web/config_spec.cr`）。
> 两处收口比本文更紧：`YAML::Serializable::Strict` 让拼错的键在加载期直接报错而不是静默忽略；
> `enabled` 用 `getter?` 命名，读处写 `web.fetch.enabled?`。
> `Config#web` 缺省为全关空对象，因此老配置文件不需要新增任何字段即可照常加载。

## 8. 搜索 Provider 接口

```text
SearchProvider
  ├─ id : String
  ├─ search(query, options) : NormalizedSearchResult
  └─ health? : ProviderHealth
```

首版只有 `SearXNGProvider`。接口保留未来扩展 Brave、Tavily、Exa 等 provider 的空间，但本 Proposal 不实现它们。

SearXNG 调用：

```text
GET {base_url}/search?q=...&format=json&categories=general&language=...&time_range=...
```

映射规则：

- `results[].title` → `title`
- `results[].url` → `url`
- `results[].content` → `snippet`
- `results[].engine` → `engine`
- 缺字段保留为空，不编造摘要或发布日期。
- HTTP 403 且实例未开启 JSON 时返回 `provider_configuration_error`，提示检查 `search.formats`。
- 空结果正常返回 `results: []`，不作为 provider 故障。

## 9. 抓取传输与提取

### 9.1 传输守卫

`web.fetch` 的 URL 来自模型，按不可信输入处理：

1. 只允许 `http` / `https`，禁止 userinfo 与空 host。
2. 先检查 `blocked_hosts`，再解析 host 的全部 DNS 答案。未命中精确 `allowed_hosts` 时，任一答案属于私网、环回、链路本地、保留或云元数据地址即拒绝。
3. 命中 `allowed_hosts` 时，仅放行该精确 host 的私网目标；仍须完成全部 DNS 答案解析与 IP 合法性校验，不得跳过检查。
4. 连接从本次解析结果中选择已校验 IP 并钉扎，避免检查后 DNS rebinding；`allowed_hosts` 不免除连接钉扎。
5. 每次重定向重新执行完整检查，最多 `max_redirects` 跳；重定向后的 host 必须独立通过 allowlist 与地址判定。
6. 跨源重定向不携带任何自定义头；首版本就没有认证头。
7. 搜索 provider 的 `base_url` 是运维配置，不受模型 URL 的私网禁令约束；但工具参数不能覆盖 provider 地址。

> 第 4 条的可行性已在 #480 验证：`Socket::Addrinfo.resolve` 取全部答案 →
> 连到已校验 IP 的 `TCPSocket` → `OpenSSL::SSL::Socket::Client`（SNI/证书用逻辑域名）
> → `HTTP::Client.new(io, host, port)`，全程不再发生第二次 DNS。最小代码与本地
> TLS 实测见 [crystagiri-transport-spike.md](../research/crystagiri-transport-spike.md) §4。

### 9.2 正文提取

拟引入 Crystagiri 作为 HTML parser，先做 Crystal 1.22 与三平台 spike。若该依赖不可用，可在不改变工具契约的前提下替换 parser。

> spike 结论（#480）：Crystagiri 可用且无额外 C 库；但其 `Tag#content` 不剔除
> `script`、也不保留块级边界，提取必须自行遍历子节点。证据与三平台标注见
> [crystagiri-transport-spike.md](../research/crystagiri-transport-spike.md)。

首版提取器是确定性启发式，不声称等价于 Mozilla Readability：

- 候选根节点按 `article` → `main` → `[role=main]` → `body` 顺序选择。
- 删除脚本、样式、导航、页脚、侧栏、表单与常见隐藏节点。
- 文本保留块级边界；代码块内容原样保留。
- 标题优先取 `<title>`，其次首个 `<h1>`。
- 提取结果为空时返回 `empty_extraction`，不返回原始 HTML。

### 9.3 缓存

- 搜索缓存：provider + 有效 provider 配置指纹（`base_url`、`categories`、`language`）+ 规范化查询参数；配置变化后使用新键，旧条目只在剩余 TTL 内保留但不会被新配置命中。
- 抓取缓存：规范化请求 URL + extractor 版本；缓存 `max_response_bytes` 范围内实际读取并提取的完整文本。
- `max_chars` 不进入缓存键；缓存命中后按本次 `max_chars` 切片，并以 `truncated = text.length > max_chars` 计算输出标记。`source_truncated` 独立保留，不参与 `truncated` 的计算。
- 响应超过 `max_response_bytes` 时置 `source_truncated: true`，缓存只保留已读取部分；后续更大 `max_chars` 也不能恢复未读取字节。
- 默认 TTL 15 分钟，条目数与总字节数双重有界。
- 本机、私网、链路本地目标不缓存。
- 缓存只存在进程内，不写入磁盘；重启后为空，不影响正确性。
- 缓存命中仍返回 `cached: true`，不掩盖数据新鲜度。

## 10. 安全与隐私

- 外部搜索摘要、网页标题与正文一律按不可信数据处理。
- 不在首版实现“读取网页后自动调用工具”的链路；模型仍须显式发起下一步工具调用。
- 不把搜索词、URL、页面正文或 provider 响应写入日志、指标标签或 hook 非敏感摘要。
- 通用 `tool.call.before/after` 与 `tool.result.transform` 继续生效；网页工具不绕过 Executor。
- 搜索 provider 未来需要密钥时，使用 `("web", provider_id, "api_key")` vault 命名空间；首版 SearXNG 无密钥。
- 配置快照、错误信息与 debug 输出不得包含 URL userinfo 或未来 provider 密钥。
- 文档需明确：直接 HTTP 抓取不是沙箱，无法防御所有恶意页面；首版通过不执行 JS、不自动跟进链接和限制输出降低风险。

## 11. 生命周期与热更新

- `web.search` / `web.fetch` 配置是数据类热更新；非法值在 `Loader.validate` 阶段拒绝。
- gateway 每个 turn 从当前配置快照构建工具面；新 turn 使用新 provider、超时与限额。
- 搜索缓存键包含有效 provider 配置指纹；`base_url` / `categories` / `language` 变化后新 turn 使用新缓存键，不读取旧配置结果。
- 正在执行的请求保留自己的配置与取消句柄，不因热更新中途换参数。
- 禁用某能力后，新 turn 不再注册对应工具；旧 turn 可完成在途请求。
- 不增加常驻浏览器、MCP server 或外部进程。

## 12. 失败矩阵

| 场景 | 行为 |
|---|---|
| 能力未启用 | 工具不注册，模型看不到 |
| Agent 白名单未放行 | 工具被 `restrict_to` 移除 |
| SearXNG 不可达 | 返回 `provider_unavailable`，不阻塞其他工具 |
| SearXNG 未开启 JSON | 返回 `provider_configuration_error` |
| 搜索限流 | 返回 `rate_limited`，不自动重试 |
| URL 非 HTTP(S) | 返回 `invalid_url` |
| URL 指向私网/元数据 | 返回 `blocked_address` |
| 重定向越界 | 返回 `blocked_redirect` |
| 响应过大 | 标记 `source_truncated: true`；仅当提取文本同时超过本次 `max_chars` 时标记 `truncated: true` |
| 不支持的 Content-Type | 返回 `unsupported_content_type` |
| HTML 提取为空 | 返回 `empty_extraction`，可带 `js_required_suspected` |
| 请求超时 | 返回 `timeout`，不缓存失败 |

## 13. 可观测性

首版不新增 IPC 命令，只补充日志与计数：

- `web.search`：provider、状态、耗时、结果数、是否缓存。
- `web.fetch`：host、状态、耗时、字节数、是否截断、是否缓存。
- 不记录完整 query、URL path/query、页面正文与响应头。
- 通用 tool hook 的 `result_summary` 继续保持非正文摘要。

## 14. 验收标准

### 14.1 自动化

- SearXNG JSON fixture 覆盖正常结果、空结果、403、限流、超时与非法 JSON。
- HTML fixture 覆盖正文优先、导航/脚本剔除、代码块保留、空提取与隐藏节点。
- 文本/JSON 抓取、字符截断、响应字节截断与不支持类型。
- SSRF 单测覆盖私网、环回、IPv6 ULA、链路本地、云元数据、IPv4-mapped IPv6 与重定向越界。
- 缓存单测覆盖 TTL、容量淘汰、本地目标绕过与不同 `max_chars` 复用。
- 配置校验覆盖缺字段、非法 URL、非正数上限与精确 host 白名单。
- 工具注册单测覆盖默认关闭、按 Agent 白名单裁剪、热更新后下个 turn 生效。

### 14.2 真机验收

- 本地 SearXNG 实例返回至少 5 条真实结果，Agent 能引用 URL 作答。
- Agent 抓取一个公开文章页，正文不含脚本与导航，标题和链接边界正确。
- 对 JS 空壳页返回警告，不启动浏览器。
- 对 `127.0.0.1`、私网与元数据地址的请求被拒绝；精确 allowlist 例外可用。
- 热更新修改超时或禁用工具后，不需要重启 gateway。
- macOS / Linux / Windows spec、format、ameba 与文档门禁通过；未实测项明确登记。

## 15. 建议拆包

以下仅为建议拆包，不代表排期批准：

1. **WP0 · spike**：验证 Crystagiri/Crystal 1.22/三平台，确认 DNS 校验与连接钉扎实现。
2. **WP1 · 配置与传输守卫**：schema、校验、SSRF、重定向、超时与限额。
3. **WP2 · 抓取与提取**：Fetcher、Extractor、缓存、`web.fetch` 工具与测试。
4. **WP3 · 搜索**：Provider 接口、SearXNG、规范化结果、缓存、`web.search` 工具与测试。
5. **WP4 · 装配与硬化**：per-turn 注册、白名单、热更新、日志、文档回写与三平台验收。

## 16. Maintainer 裁决（2026-12-03）

1. **搜索 provider**：Q2=A，首版只做 SearXNG，保留 `SearchProvider` 接口。
2. **提取质量口径**：Q3=A，确定性启发式提取，不追求 Readability 等价；质量不足返回明确警告。
3. **内网访问**：Q4=A，默认全禁私网/环回/链路本地/云元数据，只放行运维配置的精确 `allowed_hosts`（默认空）。
4. **默认只读档**：保持 reception 与 fork 默认只读档不含网页工具。
5. **缓存**：Q5=A，仅进程内有界缓存，默认 15 分钟，本机/私网目标不缓存。
6. **浏览器**：确认完全留在本 Proposal 之外。
7. **默认关闭落地**：Q1=A，不注册进 `default_registry`，新增 `web.*.enabled` 显式开关。

排期裁决：纳入 M7（M7.6），不压缩既有 M7.0–M7.5 范围。

## 17. 来源

- [OpenClaw Web Search](https://docs.openclaw.ai/tools/web)
- [OpenClaw Web Fetch](https://docs.openclaw.ai/tools/web-fetch)
- [OpenClaw Browser](https://docs.openclaw.ai/tools/browser)
- [Hermes Web Search & Extract](https://hermes-agent.nousresearch.com/docs/user-guide/features/web-search)
- [Hermes Browser](https://hermes-agent.nousresearch.com/docs/user-guide/features/browser)
- [Pi](https://github.com/earendil-works/pi)
- [pi-web-access](https://github.com/nicobailon/pi-web-access)
- [Autobot Web Search & Fetch](https://github.com/crystal-autobot/autobot/blob/main/docs/web-search.md)
- [SearXNG Search API](https://docs.searxng.org/dev/search_api.html)
- [Crystagiri](https://github.com/madeindjs/crystagiri)
