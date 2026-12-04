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
