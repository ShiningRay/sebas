# Sebas

**A local-first, multi-account orchestration platform for personal agents — shipped as a single Crystal binary.**

Sebas binds several accounts per channel (multiple mailboxes, multiple WeCom companies,
multiple Lark/Feishu workspaces) on the machine you own, and lets you orchestrate them
with a **trigger → condition → action** model: durable tasks, approvals, budgets, and
hot-reloading configuration without restarting the gateway.

> 中文简介：运行在你自己机器上的 Crystal 单二进制 Personal Agent 平台——同一渠道可绑定 N 个账号，
> 以「触发→条件→动作」编排自动化流程，支持多 agent 协作、配置免重启热更新与插件脚本层。

[![CI](https://github.com/ShiningRay/sebas/actions/workflows/ci.yml/badge.svg)](https://github.com/ShiningRay/sebas/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Crystal](https://img.shields.io/badge/crystal-%3E%3D1.22-black)](https://crystal-lang.org)

---

## Contents

[Why Sebas](#why-sebas) · [Features](#features) · [Requirements](#requirements) ·
[Install](#install) · [Quick start](#quick-start) · [Configuration](#configuration) ·
[Architecture](#architecture) · [Project status](#project-status) · [Development](#development) · [Contributing](#contributing) · [Security](#security) · [License](#license)

## Why Sebas

Most personal-agent tooling assumes one account, one channel, and a cloud runtime.
Sebas takes the opposite stance:

| Concern | Sebas approach |
| --- | --- |
| Many accounts, one process | Account / Agent / Binding are orthogonal concepts; routing is an explicit table, not hard-coded per channel. |
| Configuration churn | Validate-then-swap hot reload: an invalid config keeps the previous one running; only socket resources require a restart. |
| Crash safety | Every inbound message is a durable intent; effects sit between intent and result records, so restarts resume instead of duplicating. |
| Automation | Workflows are `trigger → condition → action` with approvals, budgets, leases, and an auditable ledger. |
| Extensibility | A sandboxed script layer keeps custom actions out of the core binary. |
| Your data | Local-first: state lives in SQLite on your machine, secrets live in the OS keyring. |

## Features

- **Channels** — Email (IMAP IDLE / SMTP), WeCom (企业微信, AIBot long connection or app
  callback), Lark/Feishu (WS long connection or webhook), Slack (Socket Mode), Telegram;
  N accounts each, hot-reloadable.
- **MCP** — Expose a token-scoped MCP facade over IPC (`sebas mcp serve`) and consume external
  MCP servers as bridged tools; every call keeps the gateway's hooks, L3 approvals, ledger and
  budget.
- **Routing** — Most-specific binding resolution across `channel / account / peer → agent`.
- **Orchestration** — Durable workflow engine with cron, event, webhook, and account triggers;
  conditions; approval center (fail-closed); ledger, budget circuit-breaker, and leases.
- **Hot reload** — File-watch plus IPC reload; components re-apply selectively (data hot-swap,
  listeners flagged as restart-required).
- **Agents** — Multiple agent personas with independent memory, loop-guarded inter-agent messaging,
  subagent concurrency limits.
- **Credentials** — AES-256-GCM vault; master key in the Windows Credential Manager with a
  file fallback on other platforms.
- **Admin surfaces** — Local HTTP + IPC admin API and a terminal UI (NDJSON).
- **Commitments & reminders** — One-sentence capture of long-lived intents (dormant / waiting-condition / clarification states); persistent wake schedules with catch-up policies, silent-until-changed checkpoint evaluation, deadline-escalating reminders; admin command set over IPC/HTTP.

## Channel matrix

Every channel binds N accounts of the same `channel_type`; routing matches
`channel / account / peer → agent`. Minimal, copy-paste runnable configs for each inbound form live
under [`examples/`](examples/):

| Channel | `channel_type` | Receive forms | Required credentials | Example |
| --- | --- | --- | --- | --- |
| Email | `email` | `imap-idle` + SMTP send | `user`, `password` | [`examples/config.example.yaml`](examples/config.example.yaml) |
| 企业微信 | `wecom` | `aibot-longconn` (default), `app-callback` | aibot: `corpid` + `aibot_secret`; callback: `corpid`, `agentid`, `secret`, `token`, `aes_key` | [`examples/wecom-callback.yaml`](examples/wecom-callback.yaml) |
| Lark / Feishu | `lark` | `ws-longconn` (default), `webhook` | `app_id`, `app_secret`, `platform` (`feishu.cn` or `larksuite.com`) | [`examples/lark-bot.yaml`](examples/lark-bot.yaml) |
| Slack | `slack` | Socket Mode only | `app_token` (xapp-, `connections:write`), `bot_token` (xoxb-) | [`examples/slack-bot.yaml`](examples/slack-bot.yaml) |
| Telegram | `telegram` | Bot API long polling | `bot_token` | see [`examples/config.example.yaml`](examples/config.example.yaml) |

**Channel verification status (v0.8.0):** Weixin iLink QR binding, QQ QR/manual binding, and Telegram manual
`bot_token` have passed real-account smoke checks on `main`. **DingTalk** (`dingtalk` Stream onboarding) and
**Telegram Managed Bots QR creation** are **frozen / not merged as verified features for v0.8.0** after real-device
review — do not treat them as available/verified in this release. Use Telegram with manual `bot_token`; DingTalk
remains unverified and unsupported until a later release passes real-device onboarding and round-trip checks.

**Verification status (freeze disclosures per Maintainer rulings 2027-01-01 & 2027-01-02):** v0.9.0 (M11): cron-triggered receipts on a running gateway (#952)
and real-model identity Q&A are **frozen / unverified**. v0.10.0 (M12): real external MCP servers & real OAuth 2.1 authorization chains, public-network TLS reverse-proxy/HMAC
caller integration, live-gateway browser & cross-repo web views, long-running production behaviors, and the macOS CI leg are **frozen / unverified** — do not claim them as verified until real-environment checks pass. See `docs/design/review/m11-gate.md` and `docs/design/review/m12-gate-summary.md`.

Long-connection forms need no public IP, domain or tunnel; callback forms require the gateway's
HTTP listener to be reachable from the vendor platform. Credentials are always read from the
environment (or `<home>/.env`) and stored in the encrypted vault — never write secrets into
`config.yaml`.

## Requirements

- [Crystal](https://crystal-lang.org/install/) **>= 1.22** and [Shards](https://github.com/crystal-lang/shards)
- A C toolchain plus development headers for **SQLite3**, **OpenSSL**, and **PCRE2**
- Windows, macOS, or Linux

## Install

### Build from source

```sh
git clone https://github.com/ShiningRay/sebas.git
cd sebas
shards install
make release          # -> bin/sebas (bin/sebas.exe on Windows)
```

`shards build sebas` also works if you prefer the Shards default output directory.

### Prebuilt binaries

Starting with `v0.1.0`, release assets are attached to each
[GitHub release](https://github.com/ShiningRay/sebas/releases) for Linux, macOS, and
Windows. Download the archive for your platform, extract it, and run `sebas`.

> On Windows, building needs the MSVC Crystal distribution plus a SQLite3 development
> library (for example `vcpkg install sqlite3`), or an MSYS2 UCRT64 toolchain.

## Quick start

The guided path is the default: it writes a working config, collects the provider key
through a masked prompt, and never starts a daemon by itself.

```sh
# 1. Build once (or download the release archive above)
shards install && crystal build src/main.cr -o bin/sebas

# 2. Answer the wizard: provider -> model -> agent -> channel -> binding -> review.
#    Needs a TTY; an existing config is detected and reused.
./bin/sebas setup --config config.yaml

# 3. Start the resident gateway in one terminal...
./bin/sebas gateway --config config.yaml

# 4. ...and open the TUI in another one
./bin/sebas tui
```

The wizard prints these exact commands when it finishes. It only writes `config.yaml`,
the persona file and the vault entry — it does not start the gateway, open public ports
or install a service. It also does not call the provider, so a green wizard does not
prove the key works: the first real turn does.

If you run `sebas gateway` or `sebas tui` before the resolved config file exists, the CLI
enters this same wizard instead of stopping at `config not found`. After a successful
setup, `gateway` continues starting with the new config; `tui` prints the next steps and
exits. Without a TTY the wizard still refuses and writes nothing.

An `agents` block is optional: when it is missing or empty, loading synthesizes an in-memory
`main` agent from the declared provider's default model (legacy `deepseek/deepseek-chat`
when no provider is declared). Declare any agent explicitly to replace this fallback.

Scripted and manual paths stay available:

```sh
# Same semantics as the wizard, answers from a file (CI / provisioning).
# Secrets must not be in this file: they come from the vault or the environment.
./bin/sebas setup --config config.yaml --non-interactive --input answers.json
```

```sh
# Hand-written YAML: copy the example, then provide the persona file and secrets.
cp examples/config.example.yaml config.yaml
mkdir -p agents/main && printf '# main\n\nYou are my personal assistant.\n' > agents/main/SOUL.md
export MAIL_USER=you@example.com
export MAIL_PASSWORD=...
export LLM_API_KEY=...
./bin/sebas gateway --config config.yaml
```

Process environment wins over `<home>/.env`; `--env-file PATH` overrides the location and
`--no-env-file` disables it. `sebas setup` uses the same `.env` lookup before validating an
existing config and accepts the same two flags. Unresolved references refuse startup.

The HTTP admin bearer token resolves in this order: non-empty `gateway.http.token` in
`config.yaml` (literal or `"${SEBAS_HTTP_TOKEN}"`), process environment `SEBAS_HTTP_TOKEN`,
then `SEBAS_HTTP_TOKEN` in `.env`. Prefer `"${SEBAS_HTTP_TOKEN}"` over a literal so the secret
stays out of `config.yaml`. A blank, leading/trailing-whitespace or control-char `gateway.http.token` is rejected.
With `auth: token` and no token from any source, admin API routes stay fail-closed (401).
Token changes from `config.yaml` or `.env` apply on hot reload; a failed reload keeps the old token.

The gateway:

1. loads and validates the config (an invalid config refuses to start; during reload the old one is kept);
2. opens the SQLite store and replays unfinished intents;
3. binds channel accounts and starts the trigger engine;
4. serves the local admin API and the terminal UI.

Configuration hot reload is on by default — editing `config.yaml` re-applies the change
without restarting the process.

## Home root

All default locations resolve from a single application root: `~/.sebas`, overridable via
`SEBAS_HOME` (a blank value refuses to start; `~` is expanded; a relative value is resolved
against the startup directory and never changes in-process afterwards). Without `--config`,
the gateway reads `<home>/config.yaml` and defaults data to `<home>/data`; an explicit
`--config` only selects the config file and never moves the home root or the default data
directory. Relative paths inside the config (`gateway.data_dir`, `agents.<name>.persona_file`,
`plugins.dir`) resolve against the directory of the actual config file. As a one-version
fallback, when `<home>/config.yaml` does not exist and a `config.yaml` exists in the startup
directory, the legacy file is read with a migration warning — nothing is copied or moved.
Hot reload never re-reads `SEBAS_HOME` and never switches the database/vault paths; a
`gateway.data_dir` change is flagged restart-required.

## Configuration

See [`examples/config.example.yaml`](examples/config.example.yaml) for the full shape and
[`docs/design/design.md`](docs/design/design.md) §3.4 for the config tree. Per-channel minimal
configs are in the [channel matrix](#channel-matrix); MCP server examples, client snippets and the
security boundary are in [`examples/mcp/README.md`](examples/mcp/README.md).

### Solo mode (single agent, no bindings)

Set top-level `mode: solo` to run exactly one agent. Omit `agents` to synthesize
`main`, or declare exactly one custom agent id:

```yaml
mode: solo
providers:
  deepseek:
    api_key: ${DEEPSEEK_API_KEY}
# agents omitted -> in-memory main; or declare only one custom agent:
# agents:
#   assistant: { provider: deepseek, model: deepseek-chat }
```

No `bindings` and no `workflow.agent` are needed:

- Every inbound message on connected channels — private, group, and unbound
  `weixin`/`qqbot` messages — goes to that agent instead of dropping fail-closed,
  going to reception, or hitting the owner-only drop gate. Replies still use the
  source `account_id`; TUI opens that agent without a `tui` binding.
- Workflows omitting `agent` run under it (run session, webhook hook session, MCP
  and compaction ownership); `accounts create --qr` and `onboarding.begin` default
  to it when the agent argument is omitted (including a blank Web form field).
- Strict single agent: after merging `agents.d`, more than one agent rejects startup
  and hot reload, keeping the previous config. Bindings or `workflow.agent` targeting
  another id also fail validation; `agents.create` / `import` roll back. Updating the
  one agent itself still works.

**Security trade-off:** solo intentionally relaxes unbound-sender drop, group
explicit-binding isolation, and `weixin`/`qqbot` owner-only ingress. Anyone or any
group able to message a connected account can invoke the agent and its shared memory
and tools. Leave `mode` omitted (default `multi`) to keep those guards; narrow
`agents.<id>.tools.allow` in solo. Hot reload commits routing mode, rules, and
providers together after fallible apply steps, so a rejected apply keeps the old
routing. New runs use the committed mode. In-flight chat batches keep their admitted
session key; workflow replay/resume and explicit workflow `ctx_session` in solo keep their
channel/peer suffixes but re-key the agent segment to the sole agent (`RunSession.lock_owner`).

> 中文要点：`mode: solo` + provider 即可零 Binding 上手；空 `agents` 自动补 `main`，也可只写一个自定义 agent。
> 所有渠道消息（含群聊和微信/QQ 未绑定消息）与 workflow 新 run 都归它；配出第二个 agent 或指向其他 agent
> 的编排会被拒绝。代价是主动放开群聊隔离与 owner-only 闸，请只接可信账号并收紧 `tools.allow`。

```yaml
channels:
  email:
    accounts:
      - id: personal-mailbox
        platform: imap.example.com
        receive: imap-idle
        smtp: { port: 465, tls: implicit }
        credentials:
          user: ${MAIL_USER}
          password: ${MAIL_PASSWORD}

# Provider layer: vendor-level config (key / base_url / protocol);
# multiple agents share one key by referencing the provider by name
providers:
  deepseek:
    api_key: ${LLM_API_KEY}
    base_url: https://api.deepseek.com
    protocol: openai-compatible   # openai-compatible | anthropic
    # allow_insecure_http: false  # default: plain HTTP to non-loopback hosts is
                                  # refused (the API key must not travel in clear).
                                  # Set true only for LAN/self-hosted relays without TLS.

agents:
  main:
    provider: deepseek
    model: deepseek-chat          # bare model name, no `<provider>/` prefix
    retry: { max_attempts: 3, initial_delay_ms: 1000, max_delay_ms: 8000 }
    # Optional ordered fallbacks; omit `provider` to reuse deepseek.
    # fallbacks:
    #   - { model: deepseek-reasoner }
    #   - { provider: anthropic, model: claude-sonnet-4 }

bindings:
  - { channel: email, account: personal-mailbox, peer: "*", agent: main }

gateway:
  http:
    bind: 127.0.0.1
    port: 18790
    auth: token
    # token: "${SEBAS_HTTP_TOKEN}"   # optional; or a literal; defaults to env / .env SEBAS_HTTP_TOKEN
  ipc: { mode: auto, port: 18791 }
  data_dir: data
```

Secrets are never stored in the config file: `${VAR}` is expanded from the process environment,
and from `<home>/.env` (override the location with `--env-file` or `SEBAS_ENV_FILE`, disable with
`--no-env-file`; the process environment wins; if `<home>/.env` is missing, the `.env` next to the
config file is used). A reference that cannot be resolved refuses
startup instead of sending the literal placeholder. Provider credentials are then served from
the encrypted vault (one key per provider, rotated via hot reload for every referencing agent).
The legacy per-agent `agents.<name>.api_key` + `<provider>/<model>` form still loads with a
readable migration hint logged at startup.

Provider calls retry transient HTTP/rate-limit/network failures with bounded jittered
backoff. Set `agents.<name>.fallbacks` for ordered same-provider or cross-provider model
fallback. Authentication and request errors fail immediately. Fallback never replays the
tool loop or changes the configured primary model. See design §4.2.1 for the error matrix.

### Local command execution (`command.exec`)

M8.4 adds a single-tool bridge to a local process. It is **off by default** (`command.enabled`),
must be allowlisted per agent through `tools.allow`, and every call is an L3 approval —
`manual`/`smart` both ask a human, unattended paths deny. argv mode and shell mode are separate
switches; `command.shell.kind: auto` runs `/bin/sh -c` on POSIX and `cmd.exe /c` on Windows,
with UTF-8 output decoding (invalid bytes replace with U+FFFD).

- **Not a sandbox.** The tool does not restrict egress; run the gateway in a container or a
  separate network namespace when a command must be network-isolated. `allowed_commands` is an
  exact-token allowlist plus a token-level hardline (destructive `rm -rf` on critical roots),
  and unparsable command strings fail closed.
- **No interactive programs.** stdin is empty and there is no PTY; programs that prompt hang
  until `timeout_ms` and are killed (process tree, including grandchildren).
- **Output is bounded.** stdout/stderr are truncated at `max_output_bytes` (64 KiB default) and
  never spilled to disk; long output therefore loses the tail.
- `max_concurrent` (default 2) rejects immediately rather than queueing; the rejection surfaces
  as `command_busy` with no approval request.

## Architecture

```
src/
  platform/       config, store (SQLite), keys/vault, supervisor, bus, CLI, admin
  channels/       email, wecom, lark, slack, telegram + shared rate limiting / markdown
  mcp/            MCP facade (serve) and outbound MCP client bridge
  routing/        binding resolution
  agents/         persona pool, skills, subagents
  orchestration/  DSL, engine, triggers, approvals, ledger, runs view
  tools/          tool registry and executor
  providers/      LLM provider pool (fake provider for tests)
  plugins/        mruby script layer
```

Design documents (Chinese, as-authored) — start at [`docs/design/README.md`](docs/design/README.md):

- [`docs/design/design.md`](docs/design/design.md) — design overview; the 16 chapters live in [`docs/design/spec/`](docs/design/spec/README.md)
- [`docs/design/development-plan.md`](docs/design/development-plan.md) — plan overview; WBS, schedule and gates live in [`docs/design/plan/`](docs/design/plan/README.md)
- [`docs/design/proposals/`](docs/design/proposals/) — approved proposals not yet implemented
- [`docs/design/review/`](docs/design/review/) — milestone gate evidence (`m0-gate.md` … `m3-gate.md`)
- [`docs/design/research/`](docs/design/research/) — prior-art research notes

## Project status

| Milestone | Scope | Status |
| --- | --- | --- |
| M0 | Single-account MVP: email + agent + store + tools + TUI | Gate passed |
| M1 | Multi-account, multi-channel, hot reload, keyring | Gate passed |
| M2 | Orchestration DSL, durable tasks, approvals, budget/lease, ledger | Gate passed |
| M3 | Multi-agent collaboration, loop guard, subagents, plugin sandbox | Gate passed (plugin layer validated as a feasibility study) |

Pre-1.0: APIs and configuration may change between minor releases. See [CHANGELOG.md](CHANGELOG.md).

## Development

```sh
make build     # debug build
make spec      # crystal spec
make lint      # ameba
make release   # optimized build
make format    # crystal tool format
```

The three gates that must stay green (they mirror CI):

```sh
crystal spec
crystal tool format --check
crystal build bin/ameba lib/ameba/bin/ameba.cr && ./bin/ameba
```

CI runs these on **Windows, Linux, and macOS**, then performs a release build and a
crash-recovery drill against the built binary.

## Contributing

Issues and pull requests are welcome — please read [CONTRIBUTING.md](CONTRIBUTING.md)
and our [Code of Conduct](CODE_OF_CONDUCT.md) first. `main` is protected: every change
lands through a pull request with green CI.

## Security

See [SECURITY.md](SECURITY.md). Report vulnerabilities privately through GitHub security
advisories; do not open a public issue.

## License

[MIT](LICENSE) © 2026 ShiningRay
