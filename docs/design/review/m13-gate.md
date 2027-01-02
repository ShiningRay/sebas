# M13 门禁记录（self-update.md §10/§12；design.md §14 M13）

> 记录日期：2027-01-02。范围：M13 主期五包 #1141–#1145（WP1–WP5，契约 [self-update.md](../proposals/self-update.md)）。
> 本文件是 Implementer 侧自动化证据汇编草稿，**不是独立 Verifier 终验结论**；独立 Verifier 与 Maintainer Go/No-Go 待做。
> 行版：WP1–WP4 已合并 main（24a6f190 / 4d217592 / 27902d11 / 1c715d4c / 07d52002）；WP5 实现与本文档随本 PR（Fixes #1145）。
> 声明：夹具密钥/环回 HTTP 桩/注入子进程句柄/临时目录只证明协议、状态机与安全链；真实 Release 包、真实 OS 服务管理器、Windows 实机文件锁与真实掉电**未实测**（§4），不得以夹具冒充。

## 1. 交付一览

| WP | issue | PR / 合并 | 内容 |
|---|---|---|---|
| WP1 受管安装与更新协议模型 | #1141 | #1341 → 24a6f190（含 #1344 修 require → 27902d11） | `src/platform/update/`：managed_root（受管根/install.json 闭集判定）、state_store（current/pending/launch 原子状态与锁）、version（SemVer）、ed25519（EVP 验签）、manifest（两阶段验签先于解析、渠道/降级/prerelease/major 判定）；config `update` 块 |
| WP2 更新获取与暂存 | #1142 | #1342 → 4d217592 | fetcher（仅 HTTPS/重定向≤5 不降级/限额硬失败/三层超时含逐读 deadline）、release_source、archive（流式安全解包：穿越/ADS/保留设备名/大小写重名/炸弹限额/隐式包根）、stager（验签→下载→size/sha256→解包→包根→冒烟→幂等落盘→pending staged） |
| WP3 监督器与受控重启 | #1143 | #1347 → 1c715d4c | supervisor_contract/state/runtime（白名单参数+launch.json、退出码 75 才切版本、重启恢复、attempts 上限、failed/rolled_back/blocked_schema_incompatible）、gateway_update_gate（ready 闸、认证 IPC `update.drain_for_update`、准入闸）、`sebas supervisor` |
| WP4 管理入口与自动策略 | #1144 | #1348 → 07d52002 | `sebas update status/check/apply`（退出码 0/1/2/3）、status_projection/checker/auto_policy/auto_updater/applier、`update.status` 双传输认证只读服务（IPC 专有帧 + HTTP 专用路由）、自动检查 fiber 与空闲/窗口/major/prerelease 闸 |
| WP5 Release 签名清单与验收 | #1145 | 本 PR | `release.yml` 清单生成+签名步骤（tag/version 交叉核对、构建产物读 `db.target_schema`、`rollback_ok_to` 默认空、资产 URL/size/sha256 实测、secret 私钥签名+自验）；`scripts/release_manifest.rb`；夹具密钥验签回归 spec；本门禁记录与公钥轮换文档 |

## 2. E1–E16 证据映射（契约 §12）

| 编号 | 证据（spec / PR） | 状态 |
|---|---|---|
| E1 | `spec/platform/update/managed_root_spec.cr`（WP1，PR #1341） | 通过（本地/CI） |
| E2 | `spec/platform/update/manifest_spec.cr`（WP1）；`checker_spec.cr`（WP4 验签/篡改/未签名）；`release_manifest_spec.cr`（WP5 清单夹具密钥验签 + 篡改拒绝） | 通过 |
| E3 | `spec/platform/update/manifest_spec.cr`（降级/no-op/prerelease/major/渠道/macOS 与未知架构 unsupported 零下载） | 通过 |
| E4 | `spec/platform/update/fetcher_spec.cr`、`archive_spec.cr`、`stager_spec.cr`（WP2，PR #1342） | 通过 |
| E5 | `spec/platform/update/stager_spec.cr`（冒烟一致才写 pending；不符/失败清理不写 pending） | 通过 |
| E6 | `spec/platform/update/state_store_spec.cr`（原子写/损坏 fail-closed/锁互斥）；`supervisor_state_spec.cr` / `supervisor_runtime_spec.cr`（重启与提交后崩溃窗口恢复） | 通过（跨进程真实崩溃注入见 §4 未实测） |
| E7 | `spec/platform/cli/supervisor_cli_spec.cr`（参数白名单/拒绝矩阵/help）；`supervisor_runtime_spec.cr`（args/cwd/`SEBAS_SUPERVISED=1` 保留）；`supervisor_state_spec.cr`（launch.json） | 通过 |
| E8 | `spec/platform/update/supervisor_runtime_spec.cr`（仅 75 且 staged/draining 切版本；非 75 原样上报）；`spec/platform/cli/gateway_update_gate_spec.cr`（排空命令退出 75/未受监督 not_supervised） | 通过 |
| E9 | `gateway_update_gate_spec.cr`（排空关准入、停触发/调度、在途 turn 有界等待、无 staged 拒绝）；`auto_policy_spec.cr`（空闲闸） | 通过 |
| E10 | `gateway_update_gate_spec.cr`（ready 全过才写 current 清 pending；schema 不符失败不写 current；ready 前 hook 503 拒绝入站） | 通过 |
| E11 | `supervisor_runtime_spec.cr`（未触碰失败有界重试→耗尽 failed 回旧版，current 不变） | 通过 |
| E12 | `supervisor_runtime_spec.cr` / `supervisor_state_spec.cr`（verifying 失败且 `rollback_ok_to` 含旧 schema → rolled_back 回退旧二进制） | 通过 |
| E13 | `supervisor_runtime_spec.cr` / `supervisor_state_spec.cr`（不兼容/未知 → blocked_schema_incompatible 停机告警，重启仍停机） | 通过 |
| E14 | `supervisor_runtime_spec.cr`（spawn 失败/非零/崩溃窗口/尝试上限跨重启）；WP2 `fetcher_spec`/`archive_spec`/`stager_spec`（下载中/写 pending 负例）；WP1 `state_store_spec`（原子写） | 通过（进程级注入未实测，见 §4） |
| E15 | `spec/platform/cli/update_command_spec.cr`（status/check/apply 退出码与投影）、`gateway_update_status_spec.cr`（update.status 双传输认证/未认证 401/双传输同形/非工具非斜杠命令）、`auto_policy_spec.cr`（auto_apply 默认关与 stable/空闲/窗口/major/prerelease 闸正反例）、`applier_spec.cr`、`checker_spec.cr` | 通过（CLI check/apply 真实网络成功路径见 §4） |
| E16 | `scripts/release_manifest.rb` + `.github/workflows/release.yml` 清单生成/签名步骤；`spec/platform/update/release_manifest_spec.cr`（字段闭集/资产实测 size+sha256+url/target_schema/rollback_ok_to/夹具密钥验签/篡改拒绝/版本不符 fail-closed/prerelease 渠道）；真实 Release 包全链见 §4 未实测 | 部分：流水线与夹具回归通过；真实包全链待发版前执行 |

## 3. 门禁执行记录（本机 macOS arm64 / Crystal 1.22.3，WP5 分支）

| 门禁 | 命令 | 结果 |
|---|---|---|
| 格式 | `crystal tool format --check` | exit 0 |
| WP5 定向 | `crystal spec spec/platform/update/release_manifest_spec.cr` | 2 examples, 0 failures |
| update 域 + WP3/WP4 回归 | `crystal spec spec/platform/update/ spec/platform/cli/{gateway_update_gate,supervisor_cli,update_command,gateway_update_status}_spec.cr` | 见 PR #1145 正文（143+ examples, 0 failures） |
| Lint | `ameba` | 见 PR 正文（0 failures） |
| 文档 | `ruby tools/check_docs.rb` / `verify docs` / `verify anchors` | FAIL 0 / WARN 67；ok |
| 全量 | `crystal spec` | 见 PR 正文（0 failures；4 本机回环环境基线 errors） |

## 4. 未实测项（不得以夹具冒充）

- **真实 Release 包全链**：Linux 真实包下载/验签/解包/暂存/监督器排空退出 75/ready 提交 current；Windows 真实包 `sebas.exe`+`sqlite3.dll` 整包切换与运行中文件锁；macOS 按契约 unsupported（无发布腿）。本机为 macOS，无法运行 Linux/Windows 发布包；须按 §5 在发布前用 release workflow 产物执行。
- **六类崩溃注入的进程级真实执行**（下载中、写 pending、旧进程退出、新进程启动、ready、提交 current）：WP1/WP2/WP3 spec 以状态窗口/注入子进程句柄/故障注入覆盖，未起真实进程在注入点强杀。
- **真实 OS 服务管理器**（systemd/launchd/Windows Service）与机器重启恢复；真实掉电/WAL 刷盘语义。
- **gateway 自动检查 fiber 的真实定时触发**（15 分钟+ 间隔）：以 `AutoUpdater` 单测 + `wire_update_gate!` 装配断言覆盖，未等待真实周期。
- **CLI `update check/apply` 成功路径端到端**：默认 `UpdateKeyring.default`（生产公钥环）当前为空，待发布公钥按 §10.14.4 内嵌后可用；Check/Applier 逻辑以注入 keyring/fetcher/stager 单测覆盖。
- **真实 GitHub Release API/限流/重定向与真实签名密钥**：release.yml 签名步骤待 CI secret `UPDATE_SIGNING_KEY` 配置后首次真实运行验证。

## 5. 发版前真实包验收步骤（供 Maintainer / Verifier 执行）

1. 配置 GitHub Actions：secret `UPDATE_SIGNING_KEY`（PEM Ed25519 私钥，仅 CI 注入）与 variable `UPDATE_SIGNING_KEY_ID`（默认 `ed25519:release`）；按 `docs/design/spec/10-security.md` §10.14.4 把对应公钥加入内嵌信任环并随版本发布。
2. 以候选 tag 触发 `release.yml`（或 `workflow_dispatch`，`rollback_ok_to` 默认空）；核对 `dist/sebas-update-manifest.json`：`version` 与 tag/`src/version.cr` 一致、`channel`、`key_id`/`alg`、`db.target_schema`（构建产物实测）、`db.rollback_ok_to`、两平台资产 `url/size/sha256`；用内嵌公钥验证 `.sig`，篡改清单应失败。
3. Linux 裸容器/实机：下载资产 → 验签清单 → `Stager` 暂存 → 受监督 gateway 排空退出 75 → 监督器切目标版本 → ready 后 `current.json` 提交并清 `pending.json`；Windows 实机验证 `sebas.exe`+`sqlite3.dll` 整包切换与运行中文件锁；macOS 预期 `unsupported_platform` 且零下载。
4. 六点故障注入与 schema 兼容回退 / 不兼容停告警两条路径逐项留证；结果回填本文件 §2 E16 与 §4。
5. 全过后才允许打 v0.11.0 tag；任一 No-Go 条件复现即停止发版。

## 6. 门禁判据（No-Go）

- schema 不兼容仍自动回退 / 验签失败仍落 pending / ready 前接收入站 / 六类崩溃注入任一无限重启 / 日志或状态泄露环境变量值或凭据——任一复现即 No-Go。
- WP5 未过不得打 v0.11.0 tag；v0.11.0 走 manual minor 流程并完成两平台资产 sha256 与裸 ubuntu:24.04 容器冒烟。
