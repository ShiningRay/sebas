# e2e 执行面：顶层目录、独立入口与配置、CI spec 零外部依赖护栏

> 状态：**accepted**（2026-12-04 定稿）；实现排期 M6.9，工作包见 `docs/design/plan/wbs/m6-e2e-harness.md`。
> Tracking：[#523](https://github.com/ShiningRay/sebas/issues/523)；[裁决评论](https://github.com/ShiningRay/sebas/issues/523#issuecomment-7411373048)。
> 修订记录：2026-12-04 初稿（Proposal issue #523）；同日 Maintainer 裁决 Q1=A（编译检查进 lint job）、Q2=A（与 #522 并存）、Q3=A（报告首版 schema:1 手写不进 git）、Q4=A（#86 人工口径不变，只提供工具），并排期 M6.9，本文按裁决落定正文。
> 本文职责：定义真实外部服务验证的执行面——顶层 `e2e/` 目录、独立入口、配置契约、CI 隔离机制与机读报告；不写工作包拆分（见 WBS），不改 #86（M6.4）人工验收口径。

## 1. 背景与现状

测试全在一条 `crystal spec` 里：112 个 `spec/**/*_spec.cr`、899 个 `it`（2026-12-04 基线），三平台 CI 各跑一遍。它们全部自给自足（进程内假服务、录制回放、临时 SQLite）——这是好事，但「能不能真的和 Google / Graph / IMAP / LLM 说话」在仓库里没有任何可执行的验证手段，只能按 gate 文档人工操作。现状核实：

- 裸 `crystal spec` 只扫 `spec/`（仓库外双目录实测：`spec/a_spec.cr` + `e2e/b_spec.cr` 只跑前者，`crystal spec e2e` 才跑后者）。
- `spec/` 内 URL 字面量全部落在回环地址、RFC 2606 保留域或纯字符串断言（`loader_spec.cr` 解析 `https://api.deepseek.com` 不发请求）——「零外部依赖」今天是事实，但没有任何检查在守护。
- 5 个文件名带 `e2e` 的 spec（`agents/e2e_harness_spec.cr`、`orchestration/commitment_e2e_spec.cr`、`orchestration/fork/e2e_spec.cr`、`platform/cli/hooks_e2e_spec.cr`、`platform/cli/steer_e2e_spec.cr`）实际都是进程内全链路：真实 Scheduler / Store / 进程，外部依赖一律 FakeProvider / 假 SMTP / 假 HTTP。
- 真实外部验证散落在门禁文档与人工操作：M6.4（#86）要求真实 Google/Microsoft/CalDAV 账户 round-trip（E.1#9），M8.1 要求企微/飞书真机（E.1#11 等）。每次人工点一遍，没有脚本、没有配置契约、没有可复现的报告。

由此四个缺口：**不可复现**（换人换机无统一入口）、**没有配置契约**（账户/scope/环境变量只散在 issue 正文）、**没有隔离护栏**（约定不是机制——有人往 `spec/` 加真实请求 CI 会直接连出去）、**证据不可机读**（gate 结论手写，无法与 commit 绑定、无法比较两次运行）。

## 2. 目标

1. **e2e 单列**：顶层 `e2e/` 目录承载真实外部服务测试；`spec/` 保持 100% 无外部依赖；`crystal spec`（本地与 CI）行为不变。
2. **独立入口**：`make e2e` / `ruby e2e/bin/run` 是唯一执行方式，支持按 provider 选择、`--list` 查看用例、`--report` 输出机读报告、`--dry-run` 校验配置与编译。
3. **配置驱动**：`e2e/config.example.yaml` 声明每个 provider 的账户与 scope；真实配置 `e2e/config.local.yaml`（gitignore）；凭据只写环境变量名，值走进程环境。
4. **CI 隔离有机制**：`spec/` 内真实外网请求被确定性检查拦下；`e2e/` 不进任何 CI job、不进 `changes` 的 spec 触发路径。
5. **门禁可引用**：`--report` 产出带版本、时间、provider、逐用例结果与脱敏运行信息的 JSON；gate 证据格直接引用该文件与 commit。
6. **安全默认值**：只读优先；写操作需显式 `allow_write: true` 且绑定专用测试集合；所有输出脱敏；每次运行有 API 调用上限与资源清理。

## 3. 目录与入口

```text
e2e/
  README.md                 # 怎么配、怎么跑、怎么写新用例
  config.example.yaml       # 模板（提交）
  config.local.yaml         # 真实配置（gitignore）
  bin/run                   # Ruby 入口（与 tools/ 惯例一致，不新增 Python）
  support/                  # 配置加载、脱敏、清理、报告（Crystal）
  cases/
    caldav_spec.cr          # tag: caldav
    google_calendar_spec.cr # tag: google
    microsoft_graph_spec.cr # tag: graph
    email_spec.cr           # tag: email（随 M8.1 接入）
    telegram_spec.cr        # tag: telegram（随 M8.1 接入）
  reports/                  # 运行产物（gitignore）
```

- 用例用 Crystal spec DSL 写（`--tag` 单选/多选与 `--junit_output` 已实测可用），但放在 `spec/` 之外，`crystal spec` 默认扫不到。
- `e2e/bin/run`（Ruby）负责：读配置 → 校验凭据存在 → 拼 `crystal spec e2e/cases/<tag>_spec.cr --tag <tag>` → 收集 JUnit XML → 生成报告 → 汇总退出码。
- 退出码：`0` 全过；`1` 有用例失败；`2` 配置错误（缺字段/凭据不存在）；`3` 配置里一条都未启用——**不能当绿**，避免「没跑」被误认为「跑了且过了」。

## 4. 配置契约（config.example.yaml 要点）

```yaml
caldav:
  enabled: false
  base_url: "http://127.0.0.1:5232"      # 或真实服务端
  username_env: SEBAS_E2E_CALDAV_USER
  password_env: SEBAS_E2E_CALDAV_PASS
  collection_path: "/dav/test/work/"
  allow_write: false
google:
  enabled: false
  client_id_env / client_secret_env / refresh_token_env   # 只写变量名
  calendar_id: "primary"
  allow_write: false
microsoft:
  enabled: false
  tenant_id_env / client_id_env / client_secret_env
  mailbox: "e2e@example.onmicrosoft.com"
  allow_write: false
limits:
  max_api_calls: 300
  max_runtime_seconds: 300
```

- **凭据只存变量名**，值不进文件、不进 git、不进报告——与「永不提交凭据」红线一致。
- 每个 provider 默认 `enabled: false`，`config.example.yaml` 不全开。
- `allow_write: false` 为默认；写用例（建事件→读回→删除）须显式开启，且 `assert_test_scope` 检查目标集合/日历名含 `e2e`/`test` 字样，否则拒绝启动。
- **不读 `~/.sebas` 凭据**：e2e 与生产 vault 完全隔离，避免「跑测试顺手改了生产配置」。

## 5. 用例分层（首批）

| tag | 用例 | 依赖 | 只读 |
|---|---|---|---|
| `caldav` | 集合枚举 → 全量 → 增量 → 改期 → 游标失效重建 → 删除 | 一个真实 CalDAV 服务端（Nextcloud/Radicale/Fastmail 测试账号） | 读为主，写需 `allow_write` |
| `google` | OAuth 换 token → 列日历 → events.list → syncToken 增量 → 410 重建 | Google Cloud OAuth 只读凭据（E.1#9） | 只读 |
| `graph` | client credentials → calendars → calendarView/delta → 失效重建 → todo/lists | Entra 租户应用（Calendars.Read + Tasks.Read） | 只读 |
| `email` | IMAP 登录 → SELECT → 收信 → SMTP 发信回环 | 一个专用邮箱 | 读写（发给自己） |
| `telegram` | getMe → getUpdates → sendMessage 到测试群 | 测试 bot token | 写（发消息） |

首批只做 `caldav` + `google` + `graph`（直接补 #86 的门禁证据面）；`email`/`telegram` 随 M8.1 排期接入。

## 6. CI 隔离机制（三层）

1. **结构**：`e2e/` 不在 `spec/` 下，`crystal spec` 不扫（已实测）。
2. **流程**：`Makefile` 新增独立 `e2e` 目标，`spec` 目标不变；CI `spec` job 不引用 `e2e/`；`e2e/` 不进 `changes_detect.sh` 的 `spec` 触发，但**加入 `build_relevant` 正则**，让 `crystal tool format --check` 覆盖 e2e 代码（否则 e2e 代码可带格式错误合入）。
3. **静态检查**：新增 `tools/tests/e2e/test_spec_hermetic.rb`（跑在既有工具层测试入口），断言：
   - `spec/**/*.cr` 不含 `LiveHttpTransport.new`；
   - `spec/**/*.cr` 不含 `require` 指向 `e2e/`；
   - `spec/**/*.cr` 的 URL 字面量主机必须属于 {`127.0.0.1`, `::1`, `localhost`, `*.test`, `*.example`, `*.invalid`, `example.com`}，例外需文件内 `# spec-external-ok: <理由>` 显式标注（用于纯字符串解析断言）；
   - 反向断言 `e2e/cases/` 存在且可被 `crystal spec --dry-run` 编译（不执行、不读凭据），保证 e2e 代码不长期腐烂。

例外标注是有意留的口子：`loader_spec.cr` 解析 `https://api.deepseek.com` 这类字符串断言是合理的，强制改写只会让人绕过检查。检查的价值在于**新代码默认被拦**，例外须写明理由；`verify` 输出例外清单供 review 抽查。

## 7. 报告与门禁衔接（Q3=A、Q4=A）

`e2e/bin/run --report e2e/reports/<timestamp>.json` 输出：

```json
{
  "schema": 1,
  "git_rev": "<commit>",
  "started_at": "2026-12-04T12:00:00Z",
  "duration_ms": 42130,
  "config_path": "e2e/config.local.yaml",
  "providers": [
    {"name": "caldav", "enabled": true, "cases": 6, "passed": 6, "failed": 0,
     "skipped": [], "notes": ["server: nextcloud 31.0.2"]}
  ],
  "redactions": ["tokens", "emails"],
  "exit_code": 0
}
```

- 报告首版 `schema: 1` 手写、**不进 git**（运行产物 gitignore），只作门禁引用；稳定后再抽独立 schema 文件（仿 `bench/schema/result-v1.schema.json`）。
- `m6-gate.md` 的 M6.4 证据格可写「`e2e/reports/<file>.json` @ `<commit>`，caldav/google/graph 各 N 例全过」作为**辅助**引用；**Q4 裁决：#86 的人工验收口径不变**——e2e 报告是工具面，不取代 gate 文档的人工验收与真机判读（时间边界、证据写回规则仍按 [calendar-live-check.md](../process/calendar-live-check.md) 执行）。
- 报告**不含**任何 token、完整邮箱、事件标题原文（只记计数与 id 哈希前缀）。这是硬约束，不靠 review 提醒。

## 8. 与 #522 的关系（Q2=A）

[#522](https://github.com/ShiningRay/sebas/issues/522)（[calendar-test-layering.md](calendar-test-layering.md)）定的是**适配器层测试手段**（L1–L4 分层）；本提案定的是**全局 e2e 边界与执行面**。#522 的 L3 是进程内假服务，仍在 CI 里跑，不依赖外部服务；本提案的 `e2e/` 就是 #522 说的 L4 的落地执行面。

**两案并存**（Q2=A）：#522 契约的 L1–L4 表已补一行「L4 → `e2e/` 目录与执行面，见本提案」。

## 9. 已裁决事项（2026-12-04）

| 项 | 裁决 | 依据 |
|---|---|---|
| Q1 `--dry-run` 编译检查进哪个 job | **lint job**（已装 Crystal，零新增依赖） | [裁决评论](https://github.com/ShiningRay/sebas/issues/523#issuecomment-7411373048) |
| Q2 与 #522 的关系 | **并存**；#522 契约 L1–L4 表补 L4 → `e2e/` 行 | 同上 |
| Q3 报告 schema 与入库 | **首版 `schema: 1` 手写、不进 git**，只作门禁引用 | 同上 |
| Q4 #86 是否改用报告作唯一证据 | **不改**：人工验收口径不变，本提案只提供工具与引用面 | 同上 |

## 10. 非目标

- 不动 `spec/` 里任何现有用例（含 5 个 `*_e2e_spec.cr` 不改名——改名会打断 `06-session-memory.md`、`14-roadmap.md` 的路径引用锚点；区别说明写进 `e2e/README.md`）。
- 不把 e2e 接入 CI（包括 schedule / workflow_dispatch）——真实凭据不进 GitHub；`workflow_dispatch` + Secrets 可作后续增量。
- 不在 `make check` 里加 e2e。
- 不引入 Docker、不引入外部进程编排。
- 首版不包含 LLM provider 用例（配额成本；如后续加，须设单次运行费用上限）。

## 11. 风险与缓解

- **凭据泄露面**：报告逐字段审查，只写 provider 名与计数，账号信息只写 sha256 前 8 位。
- **误触生产数据**：`allow_write` + `assert_test_scope` 两层之外，写用例只操作自己创建的资源 id（create → 读 → delete），绝不按名字匹配删除；删除前校验资源带本次运行的标记扩展属性。
- **静态检查的误报与反效果**：例外标注要求写理由、`verify` 输出例外清单供 review 抽查。
- **e2e 代码腐烂**：`--dry-run` 编译检查进 lint job（不执行、不读凭据）。
- **配额成本**：首版无 LLM 调用；日历 API 设 `max_api_calls` 上限。

## 12. 验收口径

- 顶层 `e2e/` 树存在且形态合 §3；`e2e/bin/run` 退出码 0/1/2/3 语义成立（含「全未启用 ≠ 绿」）；`--list` / `--dry-run` / `--report` 可用。
- `config.example.yaml` 落 §4 契约；`config.local.yaml` 与 `reports/` 进 gitignore；仓内无任何真实凭据值。
- 三层隔离机制生效：`test_spec_hermetic.rb` 四组断言全绿且能红（故意加一条 `LiveHttpTransport.new` 能拦下）；`changes_detect.sh` 的 `build_relevant` 含 e2e、`spec` 触发不含 e2e；lint job 编译检查就位。
- 首批 `caldav` / `google` / `graph` 三用例可跑（有凭据时真连，无凭据时退出码 2/3 并说明），报告脱敏且含 `git_rev`。
- #522 契约 L1–L4 表含 L4 → `e2e/` 行；`e2e/README.md` 说明与进程内 `*_e2e_spec.cr` 的命名区别。
