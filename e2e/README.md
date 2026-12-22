# e2e 执行面（真实外部服务）

顶层 `e2e/` 是**真实外部服务**端到端测试的唯一入口：CalDAV / Google Calendar / Microsoft Graph
等需要真账号的验证都跑在这里，和 `spec/` 下的进程内测试完全分开。

- 契约：[docs/design/proposals/e2e-harness.md](../docs/design/proposals/e2e-harness.md)（§3 目录与入口、§4 配置、§7 报告）
- 跟踪卡：#533（M6.9-WP1 执行面骨架）、#534（WP2 静态检查）、#535（WP3 首批用例）

## 三条隔离规则

1. **结构**：`e2e/` 不在 `spec/` 下，`crystal spec` 默认扫不到（已实测）。
2. **默认不联网**：配置里每个 provider 默认 `enabled: false`；一条都没启用时入口返回**退出码 3**，
   明确表示「没跑」，不会伪装成通过。
3. **凭据隔离**：配置只写环境变量的**名字**，值从进程环境读；e2e 不读 `~/.sebas` 的生产凭据。

## 快速开始

```sh
cp e2e/config.example.yaml e2e/config.local.yaml   # config.local.yaml 已被 gitignore

ruby e2e/bin/run --list        # 看有哪些 tag、用例文件是否已交付
ruby e2e/bin/run --dry-run     # 只校验配置/凭据/写作用域，不执行
```

真正跑（示例：只跑 CalDAV）：

```sh
export SEBAS_E2E_CALDAV_USER=...
export SEBAS_E2E_CALDAV_PASS=...
# config.local.yaml 里把 caldav.enabled 改成 true
ruby e2e/bin/run --provider caldav --report
```

`--provider` 既接受 tag（`caldav` / `google` / `graph`），也接受配置键（`microsoft`）。
不带 `--provider` 时跑所有 `enabled: true` 的 provider。

**报告只在传 `--report` 时才写**（不传就不落盘）：默认路径
`e2e/reports/e2e-<timestamp>.json`（gitignore），含 `schema: 1`、`git_rev`、逐 provider 的
`ok`/`junit`/计数/`exit_status`/`notes` 与汇总 `exit_code`。

## 退出码（契约 §3）

| 码 | 含义 | 典型原因 |
|---|---|---|
| `0` | 全部通过 | 每个 provider 都跑出了 example 且全绿 |
| `1` | 有用例失败**或没跑成** | 断言红、远端错误、**编译失败**、**超时被 KILL**、**`--tag` 下 0 个 example**、**全部 example 都是 skipped（pending/未实现）** |
| `2` | 配置错误 | 缺字段、凭据环境变量未设置、`*_env` 填了值而不是变量名、`limits` 非正整数、写作用域越界、用例文件未交付、点名了未启用的 provider、找不到 `crystal` 可执行文件、`--report` 指向目录 |
| `3` | 一条都没启用 | 全是 `enabled: false`——**不能当绿** |

「没跑成」与「跑了且过了」必须区分开：只有 **JUnit 存在 + 进程退出码 0 + 至少 1 个 example +
无失败无错误 + 至少 1 个 example 真的跑过** 才算 `0`，其余一律 `1`——否则编译失败、超时被杀、tag 打错、
用例全是 `pending`（一行断言都没跑）都会被读成绿（#545 核验 B2）。

## 安全默认值

- `allow_write: false` 是默认。写用例（建事件→读回→删除）必须显式开启。
- 开启后仍要求写目标（CalDAV `collection_path` / Google `calendar_id` / Graph `mailbox`）
  含 `e2e` 或 `test` 字样，否则入口**拒绝启动**（退出码 2）。
- `*_env` 字段必须是环境变量名（`/\A[A-Z][A-Z0-9_]*\z/`）；写成凭据本身会被判配置错误，
  且错误消息**不回显该值**。
- 清理用「先登记、后执行」：`E2E::Env.cleanup.register("删除 …") { … }`，断言失败也要走到。
- 脱敏分工：Crystal 用例侧的报告/日志走 `E2E::Redact`（token 打码、邮箱半遮、对象 id 只留
  8 位哈希前缀）；`bin/run` 产出的报告**只有计数、路径与 harness 备注，不含 stdout/stderr**，
  因此不需要脱敏，也没有可泄漏的载荷。

## 和进程内 `*_e2e_spec.cr` 的区别

`spec/` 里也有若干 `*_e2e_spec.cr`，它们起的是**进程内**假服务或回放桩（L3，见
[calendar-test-layering.md](../docs/design/proposals/calendar-test-layering.md)），CI 每次都跑。
本目录的用例要真账号、真网络，只在手动或专用环境跑，因此**命名与位置都分开**：
`spec/**/*_e2e_spec.cr` = 进程内，`e2e/cases/*_spec.cr` = 真实外部服务。

## 静态检查（M6.9-WP2 #534）

`make e2e` 是这条执行面的静态门禁，**故意不并入 `make check`**——真实服务用例永远不可能在
CI 上跑，把它塞进必检只会让门禁要么永远红要么被 Skip 成假绿。它做三件事：

1. `crystal tool format --check e2e spec`：`e2e/` 与 `spec/` 的格式（`e2e/` 不在 `spec/` 下，
   默认的 `format-check` 覆盖得到，但这里显式钉住，免得将来有人把 `e2e/` 加进忽略列表）。
2. `ruby tools/tests/run.rb e2e`：跑 [`tools/tests/e2e/test_spec_hermetic.rb`](../tools/tests/e2e/test_spec_hermetic.rb)
   的四组断言——`spec/` 里不许 `LiveHttpTransport.new`、不许 `require` 指向 `e2e/`、
   URL 字面量主机必须在白名单内、`e2e/cases` 必须能编译。
3. 有 `e2e/cases/*.cr` 时 `crystal spec --dry-run e2e/cases`；还没有用例时打印
   「跳过编译检查」而不是假装通过。**口径要说准**：`--dry-run` 会编译整个工程并加载顶层
   代码（常量初始化会执行），但不执行任何 example——所以用例不得在文件顶层发请求或读凭据。

### 主机白名单与例外标注

白名单只有回环（`127.0.0.1` / `::1` / `localhost`）与保留域名（`*.test` / `*.example` /
`*.invalid` / `example.com` 及其子域）；协议不限（`https` / `wss` / `ftp` 都查）、大小写不敏感。

例外**按检查项分开**，每类只豁免一项，且都必须写非空理由（空理由算违规）：

```crystal
# spec-external-ok: <为什么这个文件里的外部主机不会真的发出请求>   ← 只放行 URL 主机
# spec-transport-ok: <为什么需要真实传输实现>                      ← 只放行 LiveHttpTransport
# spec-require-ok: <为什么需要复用 e2e 的断言宏>                   ← 只放行 require e2e/
```

早先的实现让一行 `# spec-external-ok:` 同时免掉三组断言，结果两个 L3/L4 装置文件靠它过检，
「spec 不许 `new LiveHttpTransport`」形同虚设——核验方实测指出后改成分项豁免。
这是**文件级**豁免：检查每次运行都会把例外清单（文件 + 类别 + 理由）打印出来便于 review
抽查。标注是给人看的证据，不是免责——新增标注前请先确认该文件真的不会联网。

### CI 接线

`ci.yml` 有一个独立的 `e2e static` job，由 `changes_detect.sh` 新增的 `e2e` 输出驱动。
触发面不只是 `e2e/`：`tools/tests/e2e/`（检查器自己）、`Makefile`、`changes_detect.sh`、
`ci.yml` 改动同样会拉起它——否则「改检查器」这件事本身不受检（核验方实测指出）。
因此**纯 `e2e/` 改动不会触发 spec 矩阵**。这是对提案 §9「把 `e2e/` 加进
`build_relevant`」的有意偏差：`build_relevant` 会连带打开 `spec`×2、`ameba`、`release build`
三个 job（macOS 腿暂停期间），而它们对 `e2e/` 改动没有任何判别力。

`e2e static` 目前不在分支保护的 5 项必检里（必检是 `spec`×3 + `ameba` + `verify`，
改必检需要 Maintainer 动分支保护）。

## E.1#9 真实只读账户对接

外部条件 E.1#9（真实只读测试账户）由 Maintainer 准备。三个 provider 需要的授权面与变量名如下
（变量名对应 `config.example.yaml` 里的 `*_env` 字段——配置只写**变量名**，值放环境变量）：

| provider | 远端授权面 | 配置字段 → 环境变量 | 备注 |
|---|---|---|---|
| CalDAV | 一份可写的测试日历（写用例还需要） | `collection_path` 决定写目标；`username_env` / `password_env` | 应用专用密码，不用主账号密码；目标集合名必须含 `e2e`/`test` |
| Google | OAuth scope `https://www.googleapis.com/auth/calendar`（只读可用 `calendar.readonly`） | `calendar_id`；`client_id_env` / `client_secret_env` / `refresh_token_env` | access token 约 1 小时过期，适配器按 `token_provider` 自动换；refresh token 才是长期凭据 |
| Microsoft Graph | `Calendars.Read`（要跑 To Do 再加 `Tasks.Read`） | `mailbox`；`client_id_env` / `client_secret_env` / `tenant_id_env` | 用 client credentials 流；`include_todo` 默认 false，因为多数测试 app 没授 `Tasks.Read` |

要点：

- **凭据只经环境变量**。e2e 不读 `~/.sebas`、不读 `.env.test`（那是 `spec/` 的 L4 装置在用），
  也不把任何值写进报告或日志。
- **两条凭据路线，任选其一**：
  - **直连 access token（最简单的快速验证）**：给 `access_token_env`（Google / Graph 各一个）
    指向的环境变量填一个现成 token 即可，1 小时有效、不需要建 OAuth 应用。
    **只有那个变量真的设了才算选了这条路**：模板默认就写着这个名字，变量空着时会自动回落到
    下面的三件套，不会因为模板默认值被判成缺 token。Google 的取法是 OAuth Playground 选
    `calendar.readonly` → Authorize → Exchange → 复制 Access token；Graph 取 Graph Explorer 的 Access token。
  - **长期回归**：Google 用 `client_id_env` / `client_secret_env` / `refresh_token_env` 换 token，
    Graph 用 client credentials（`tenant_id_env` / `client_id_env` / `client_secret_env`）。
    注意 Google Cloud 项目处于「测试」发布状态时 refresh token 只有 7 天有效期。
- CalDAV 的写用例在进入写段之前调 `provider.assert_writable!`：`allow_write: false`（默认）或
  写目标不含 `e2e`/`test` 都直接退出 2，**不会**「只读地试一下能不能写」。
- 只读 provider（google / graph）的用例里不出现任何写请求；CalDAV 的写用例只碰本次运行自建的
  `e2e-<run_id>-*` 资源，并在创建成功后立刻登记清理。
- API 调用总量受 `limits.max_api_calls` 封顶，单 provider 运行时长受 `limits.max_runtime_seconds`
  封顶（超时会被 KILL，并记成「没跑成」= 退出码 1，不会误判成绿）。
- 取 token 的具体步骤（OAuth Playground / Graph Explorer / 应用专用密码）见
  [calendar-live-check.md](../docs/design/process/calendar-live-check.md) §1，两边口径一致。

## 报告与门禁引用口径

`--report` 写出的 `schema: 1` 报告是**辅助引用面**，不是门禁结论本身：

- 报告的字段只有 `git_rev` / `started_at` / `duration_ms` / 逐 provider 计数与备注 /
  `redactions` / `exit_code`；**不含** token、完整邮箱、事件标题原文，账号只记 sha256 前 8 位。
- 真机判读仍按
  [calendar-live-check.md](../docs/design/process/calendar-live-check.md)：哪些格子算「真机通过」、
  DST 缺口与秋季重复怎么读、`m6-gate.md` §3 怎么填，都以那份手册为准（Q4=A，本套用例
  不改变 #86 的人工验收口径）。
- 也就是说：**报告绿了不等于门禁格子填实**。报告证明「这一轮在真实服务上跑通了这几步」，
  门禁要的是「在单一集合、单一时间窗内做完一整套并留下可复核证据」。两者是证据强度不同的两层
  （L4 执行面 vs L4 判读面），不要混用。

## 目录结构

```text
e2e/
  README.md               # 本文件
  config.example.yaml     # 配置模板（提交）
  config.local.yaml       # 真实配置（gitignore）
  bin/run                 # Ruby 入口
  support/                # 配置加载、脱敏、清理、报告（Crystal）
  cases/                  # 用例（M6.9-WP3 交付）
  reports/                # 运行产物（gitignore）
```
