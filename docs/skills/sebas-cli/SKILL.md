---
name: sebas-cli
description: 使用 Sebas CLI（sebas 命令行，人类与 Agent 双模）查询与操作运行中的 Sebas gateway：查 Agent 名册与会话、发异步用户消息、审批、看运行记录与事件、配置自检。触发词：sebas、sebas CLI、sebas 命令行、agents 列表、发消息给 agent、sessions 查询、approvals 审批、runs 运行记录、events 订阅、doctor 自检、sebas ipc。
---

# Sebas CLI 使用说明

面向人类与 Agent 的双模命令行。一条命令只经 IPC 与运行中的 gateway 通信；不在本机直连
SQLite/HTTP。本文只写已交付的命令；`logs`/`usage`/`secrets`/`cron`/`memory` 等高级命令
尚未实现，不得当作可用能力。命令清单以实际 `sebas help` 输出为准。

## 开工检查

先确认环境可用，任一失败先修环境再继续：

```sh
sebas version
sebas --json health
sebas doctor --json
```

`doctor` 依次检查配置可读、discovery 协议版本、token 存在（只报有无，不回显值）、gateway
TCP 可达、IPC 握手；全过退出 0，任一失败退出码非 0 且失败后的检查项标 `skipped`。

## 输出约定

- 终端（isatty）默认人读表格；管道或显式 `--json` 输出单行 JSON 对象，与 IPC payload 同形。
- `--pretty` 对 JSON 缩进美化；`--jq '<filter>'` 用系统 `jq` 过滤（缺失时退出 2 并提示安装，
  不静默降级）。
- 错误写 stderr，单行 JSON（键 `error`/`exit`/`command`/`detail`）；stdout 不被调试污染。
- `--verbose` 打印 IPC 帧往返，`token`/secret 字段打码。

## 必记约束

- 退出码固定语义：`0` 成功；`1` IPC 错误；`2` 参数错误（含 jq 缺失）；`3` 连接或握手失败；
  `4` 未认证或 token 不匹配；`5` 显式登记的 not found；`6` 超时。
- 环境变量：`SEBAS_HOME`（主目录，缺省 `~/.sebas`）、`SEBAS_DISCOVERY`（只覆盖 discovery
  路径）、`SEBAS_TOKEN`（只覆盖 discovery 内 token，不回显）、`NO_COLOR`（关表格颜色）。
  不读取 `SEBAS_CONFIG` 与 HTTP 相关环境变量。
- `--input <path|->` 从文件或 stdin 读 JSON body；与具名 flag 提供同一字段时冲突退出 2；
  帧保留字段 `type` 不可经 `--input` 注入。
- 写命令需要 token；无 token 退出 4。审批命令带 `--by <name>` 记录审批人。
- `events subscribe` 必须有界：`--limit <n>` 收满即退，`--duration <secs>` 到时即退，两者
  同用先到先收口，都缺省按 30s；输出为 NDJSON 原样逐行，断连退出 3 且保留已输出。
- 不等待异步结果完成：`message send` 立即返回 `intent_id`，turn 结果用 `sessions read` 读转录。

## 常用操作

查 Agent 名册与单条（无凭据；未知 id 退 5）：

```sh
sebas --json agents list
sebas --json agents get <agent_id>
```

向指定 Agent 发异步用户消息（立即 ACK，不等待回复；`--idempotency-key` 可选，同键同文
重试返回同一 `intent_id`，异文冲突退 1 并报 `conflict`）：

```sh
sebas --json message send <agent_id> --text "今晚跑批前先确认队列已清空"
sebas --json message send <agent_id> --text "重试同一条" --idempotency-key nightly-20270101
```

读回异步结果（turn 完成后的转录）：

```sh
sebas --json sessions list
sebas --json sessions read <session_key> --limit 20
```

查与处理审批：

```sh
sebas --json approvals list
sebas --json approvals approve <id> --by <你的名字>
sebas --json approvals deny <id> --by <你的名字>
```

查运行记录与检查点：

```sh
sebas --json runs list
sebas --json runs get <run_id>
sebas --json checkpoints list
sebas --json deliveries list
```

有界订阅事件（先到先收口）：

```sh
sebas --json events subscribe --limit 3
sebas --json events subscribe --duration 5
```

配置与调度健康：

```sh
sebas --json config status
sebas --json metrics scheduling
```

逃生门：任意管理命令（含尚未升格一级子命令的新命令）都可用 `sebas ipc` 原样发帧：

```sh
sebas ipc mcp.servers.list --json
sebas ipc messages.send --input request.json --json
```

模板与账号（旧入口保留）：

```sh
sebas --json templates list
sebas --json accounts list
```

## references

- 命令总表与每命令用法：`sebas help`、`sebas <group> --help`。
- 协议与行为口径：仓库内 `docs/design/spec/09-admin-protocol.md`。
- 客户端契约（输出/退出码/环境变量）：仓库内 `docs/design/proposals/sebas-cli-agent-facing.md`。
