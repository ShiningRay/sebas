#!/usr/bin/env node
// 管理台外部会话分组视图浏览器探针（M11-WP5 #931，契约 §4.7 / E14）。
//
// 沿用 web_console_acceptance_probe.mjs 的做法：本机 Edge + CDP，零依赖；
// 服务端用固定夹具（含 source / last_message / sender），不访问外网。
// 断言分组层级、标题/来源回退、群聊发送者前缀、外部会话只读（composer 禁用、
// 无 tui.input 请求）以及三分区与 tui 提交面不回归。
//
// 用法：node tools/web_console_group_dom_probe.mjs [--keep-open]
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { readFileSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = dirname(dirname(fileURLToPath(import.meta.url)));
const STATIC = join(ROOT, "src", "admin", "web", "static");
const TOKEN = "group-probe-token";
const EDGE_CANDIDATES = [
  "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe",
  "C:/Program Files/Microsoft/Edge/Application/msedge.exe",
  "/usr/bin/microsoft-edge",
  "/usr/bin/google-chrome",
];

const SOURCE_GROUP = {
  channel_type: "lark", account_id: "work", account_name: "工作飞书",
  conversation_type: "group", conversation_id: "oc_group", thread_id: null, title: "项目群",
};
const SOURCE_P2P = {
  channel_type: "lark", account_id: "work", account_name: "工作飞书",
  conversation_type: "p2p", conversation_id: "ou_bob", thread_id: null, title: null,
};
const SOURCE_SLACK = {
  channel_type: "slack", account_id: "work", account_name: null,
  conversation_type: "group", conversation_id: "C123", thread_id: null, title: "  ",
};
const GROUP_KEY = "agent:main:work:lark:oc_group";
const P2P_KEY = "agent:main:work:lark:ou_bob";
const SLACK_KEY = "agent:main:work:slack:C123";
const INTERNAL_KEY = "agent:main:internal:subagent:subtask-1";
const TUI_KEY = "agent:main:local:tui:operator";

const SESSIONS = [
  { session_key: GROUP_KEY, agent_id: "main", kind: "user", status: "active", last_active_at: "2026-12-19T10:00:00Z", archived_path: null, fork_id: null, source: SOURCE_GROUP, last_message: { preview: "文件已上传", sender_id: "ou_alice", at: "2026-12-19T09:59:00Z" } },
  { session_key: P2P_KEY, agent_id: "main", kind: "user", status: "dormant", last_active_at: "2026-12-19T11:00:00Z", archived_path: null, fork_id: null, source: SOURCE_P2P, last_message: null },
  { session_key: SLACK_KEY, agent_id: "main", kind: "user", status: "archived", last_active_at: "2026-12-18T08:00:00Z", archived_path: "archive.jsonl", fork_id: null, source: SOURCE_SLACK, last_message: { preview: "deploy?", sender_id: "U1", at: "2026-12-18T07:59:00Z" } },
  { session_key: INTERNAL_KEY, agent_id: "main", kind: "user", status: "active", last_active_at: "2026-12-19T12:00:00Z", archived_path: null, fork_id: null, source: null, last_message: null },
  { session_key: TUI_KEY, agent_id: "main", kind: "user", status: "active", last_active_at: "2026-12-19T12:30:00Z", archived_path: null, fork_id: null, source: null, last_message: null },
];

function transcriptFor(key) {
  if (key === GROUP_KEY) {
    return [
      { cursor: 1, role: "user", content: "你好", created_at: "2026-12-19T09:58:00Z", source: { channel: "lark", account: "work", conversation_id: "oc_group", conversation_type: "group", sender_id: "ou_alice" }, sender: { id: "ou_alice", display_name: "爱丽丝" } },
      { cursor: 2, role: "assistant", content: "收到", created_at: "2026-12-19T09:59:00Z", source: { channel: "lark", account: "work", conversation_id: "oc_group", conversation_type: "group", sender_id: "ou_alice" }, sender: { id: "ou_alice", display_name: "爱丽丝" } },
    ];
  }
  if (key === P2P_KEY) {
    return [{ cursor: 1, role: "user", content: "私聊原文", created_at: "2026-12-19T11:00:00Z", source: { channel: "lark", account: "work", conversation_id: "ou_bob", conversation_type: "p2p", sender_id: "ou_bob" }, sender: { id: "ou_bob", display_name: null } }];
  }
  if (key === TUI_KEY) return [{ cursor: 1, role: "user", content: "/help", created_at: "2026-12-19T12:30:00Z" }];
  return [{ cursor: 1, role: "user", content: "archive line", created_at: "2026-12-18T08:00:00Z" }];
}

function loadAsset(path) {
  const table = { "/": "index.html", "/index.html": "index.html", "/assets/app.js": "app.js", "/assets/app.css": "app.css" };
  const name = table[path];
  return name ? readFileSync(join(STATIC, name), "utf8") : null;
}

function contentType(path) {
  if (path === "/assets/app.js") return "text/javascript; charset=utf-8";
  if (path === "/assets/app.css") return "text/css; charset=utf-8";
  return "text/html; charset=utf-8";
}

function startServer() {
  const state = { writes: [] };
  const server = createServer((req, res) => {
    const url = new URL(req.url, "http://localhost");
    if (url.pathname === "/api/v1/events") {
      res.writeHead(200, { "Content-Type": "text/event-stream; charset=utf-8", "Cache-Control": "no-cache" });
      res.write(": connected\n\n");
      return;
    }
    if (url.pathname.startsWith("/api/v1/")) {
      const command = url.pathname.slice("/api/v1/".length);
      const chunks = [];
      req.on("data", (chunk) => chunks.push(chunk));
      req.on("end", () => {
        let input = {};
        try { const text = Buffer.concat(chunks).toString("utf8"); input = text ? JSON.parse(text) : {}; } catch { input = {}; }
        if (req.method === "POST") state.writes.push({ command, input });
        let payload = {};
        let status = 200;
        if (command === "sessions.list") payload = { entries: SESSIONS };
        else if (command === "sessions.read") payload = { entries: transcriptFor(url.searchParams.get("session_key")), has_more: false };
        else if (command === "agents.list") payload = { agents: [{ id: "main", display_name: "主号", model: "openai/gpt-4o-mini", category: "work", tags: [], avatar: null, avatar_kind: "none", persona: null, skills: null }] };
        else if (command === "templates.list") payload = { templates: [] };
        else if (command === "approvals.pending") payload = { pending: [] };
        else if (command === "today.view") payload = { current: [], tasks: [], inbox: [] };
        else { status = 404; payload = { error: `no fixture for ${command}` }; }
        res.writeHead(status, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify(payload));
      });
      return;
    }
    const asset = loadAsset(url.pathname);
    if (asset === null) {
      res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
      res.end("not found");
      return;
    }
    res.writeHead(200, { "Content-Type": contentType(url.pathname) });
    res.end(asset);
  });
  return new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve({ server, state })));
}

async function waitForJson(url, timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    try {
      const response = await fetch(url);
      if (response.ok) return await response.json();
    } catch { /* 浏览器还没起来 */ }
    if (Date.now() > deadline) throw new Error(`timeout waiting for ${url}`);
    await new Promise((resolve) => setTimeout(resolve, 150));
  }
}

class Cdp {
  constructor(ws) {
    this.ws = ws;
    this.id = 0;
    this.pending = new Map();
    ws.addEventListener("message", (event) => {
      const message = JSON.parse(event.data);
      if (message.id && this.pending.has(message.id)) {
        const { resolve, reject } = this.pending.get(message.id);
        this.pending.delete(message.id);
        message.error ? reject(new Error(JSON.stringify(message.error))) : resolve(message.result);
      }
    });
  }

  send(method, params = {}) {
    const id = ++this.id;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
      setTimeout(() => { if (this.pending.delete(id)) reject(new Error(`timeout: ${method}`)); }, 20000);
    });
  }

  async evaluate(expression, awaitPromise = false) {
    const result = await this.send("Runtime.evaluate", {
      expression, awaitPromise, returnByValue: true, allowUnsafeEvalBlockedByCSP: true,
    });
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.text ?? "evaluate failed");
    return result.result?.value;
  }

  async waitFor(expression, timeoutMs = 15000, label = expression) {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      if (await this.evaluate(expression)) return;
      if (Date.now() > deadline) throw new Error(`timeout waiting for ${label}`);
      await new Promise((resolve) => setTimeout(resolve, 120));
    }
  }
}

async function openSocket(url) {
  const ws = new WebSocket(url);
  await new Promise((resolve, reject) => {
    ws.addEventListener("open", resolve, { once: true });
    ws.addEventListener("error", () => reject(new Error(`ws error: ${url}`)), { once: true });
  });
  return ws;
}

function findEdge() {
  for (const candidate of EDGE_CANDIDATES) {
    try { readFileSync(candidate); return candidate; } catch { /* 下一个 */ }
  }
  return null;
}

const results = [];
function pass(name, detail) { results.push({ name, ok: true }); console.log(`PASS ${name}${detail ? ` — ${detail}` : ""}`); }
function fail(name, detail) { results.push({ name, ok: false }); console.log(`FAIL ${name}${detail ? ` — ${detail}` : ""}`); }
async function check(name, fn) {
  try { const detail = await fn(); pass(name, detail); } catch (error) { fail(name, error.message); }
}
function assert(condition, message) {
  if (!condition) throw new Error(message);
}

async function main() {
  const keepOpen = process.argv.includes("--keep-open");
  const edge = findEdge();
  if (!edge) throw new Error("未找到 Edge/Chrome 可执行文件；本探针需要本机浏览器");
  const { server, state } = await startServer();
  const port = server.address().port;
  const profile = mkdtempSync(join(tmpdir(), "sebas-group-probe-"));
  const debugPort = 9800 + Math.floor(Math.random() * 400);
  const browser = spawn(edge, [
    "--headless=new", `--remote-debugging-port=${debugPort}`, `--user-data-dir=${profile}`,
    "--no-first-run", "--no-default-browser-check", "--disable-gpu", "--hide-scrollbars", "about:blank",
  ], { stdio: "ignore" });

  let cdp = null;
  try {
    await waitForJson(`http://127.0.0.1:${debugPort}/json/version`);
    const targets = await waitForJson(`http://127.0.0.1:${debugPort}/json/list`);
    const page = targets.find((target) => target.type === "page");
    if (!page) throw new Error("浏览器没有可用页面目标");
    cdp = new Cdp(await openSocket(page.webSocketDebuggerUrl));
    await cdp.send("Page.enable");
    await cdp.send("Runtime.enable");
    await cdp.send("Emulation.setDeviceMetricsOverride", { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
    await cdp.send("Page.navigate", { url: `http://127.0.0.1:${port}/` });
    await cdp.waitFor("document.querySelector('#token') !== null", 15000, "页面加载");
    await cdp.evaluate(`(() => {
      document.querySelector('#token').value = ${JSON.stringify(TOKEN)};
      document.querySelector('#token-form').dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }));
      return true;
    })()`);
    await cdp.waitFor("document.querySelector('#status').dataset.state === 'ok'", 15000, "连接成功");
    await cdp.waitFor("document.querySelectorAll('#session-groups li.external-session').length === 3", 15000, "分组视图渲染");
    await cdp.waitFor("document.querySelectorAll('#sessions li[data-key]').length === 5", 15000, "三分区渲染");

    await check("分组层级 Agent → 账号 → 渠道 → 私聊/群聊（source:null 不进分组）", async () => {
      const info = await cdp.evaluate(`(() => {
        const root = document.querySelector('#session-groups');
        const agents = [...root.querySelectorAll('.session-group-agent')].map((a) => a.dataset.agentId);
        const accounts = [...root.querySelectorAll('.session-group-account')].map((a) => a.textContent);
        const channels = [...root.querySelectorAll('.session-group-channel')].map((a) => a.dataset.channel);
        const lark = [...root.querySelectorAll('.session-group-channel')].find((c) => c.dataset.channel === 'lark');
        const slack = [...root.querySelectorAll('.session-group-channel')].find((c) => c.dataset.channel === 'slack');
        const larkTypes = lark ? [...lark.querySelectorAll('.session-group-conversation')].map((a) => a.dataset.conversationType) : [];
        const larkLabels = lark ? [...lark.querySelectorAll('.session-group-conversation h6')].map((h) => h.textContent) : [];
        const slackTypes = slack ? [...slack.querySelectorAll('.session-group-conversation')].map((a) => a.dataset.conversationType) : [];
        return { agents, accounts, channels, larkTypes, larkLabels, slackTypes, text: root.textContent, html: root.innerHTML };
      })()`);
      assert(info.agents.join(",") === "main", `agents=${info.agents}`);
      assert(info.accounts.some((t) => t.includes("工作飞书（work）")), `accounts=${info.accounts}`);
      assert(info.accounts.some((t) => t.includes("work（work）")), `accounts=${info.accounts}`);
      assert(info.channels.join(",") === "lark,slack", `channels=${info.channels}`);
      assert(info.larkTypes.join(",") === "p2p,group", `lark types=${info.larkTypes}`);
      assert(info.larkLabels.join(",") === "私聊（1）,群聊（1）", `lark labels=${info.larkLabels}`);
      assert(info.slackTypes.join(",") === "group", `slack types=${info.slackTypes}`);
      assert(info.text.includes("私聊（1）") && info.text.includes("群聊（1）"), "形态标签缺失");
      assert(!info.html.includes(INTERNAL_KEY), "source:null 会话进入了分组视图");
      return "main / 工作飞书 / 飞书 / 私聊·群聊";
    });

    await check("行内标题回退、最后消息、最后活跃时间、状态、来源提示与原始键详情", async () => {
      const rows = await cdp.evaluate(`(() => {
        const pick = (key) => {
          const li = document.querySelector('#session-groups li.external-session[data-key="' + key + '"]');
          if (!li) return null;
          return { text: li.textContent, title: li.querySelector('.title')?.textContent, notice: li.querySelector('.source-notice')?.textContent, key: li.querySelector('details.session-detail code')?.textContent, details: Boolean(li.querySelector('details.session-detail summary')) };
        };
        return { group: pick(${JSON.stringify(GROUP_KEY)}), p2p: pick(${JSON.stringify(P2P_KEY)}), slack: pick(${JSON.stringify(SLACK_KEY)}) };
      })()`);
      assert(rows.group && rows.group.title === "项目群", `group title=${rows.group?.title}`);
      assert(rows.group.text.includes("文件已上传") && rows.group.text.includes("active") && rows.group.text.includes("2026-12-19T10:00:00Z"), `group row=${rows.group.text}`);
      assert(rows.group.notice === "来自 飞书·工作飞书，Web 只读，请前往原渠道回复", `group notice=${rows.group.notice}`);
      assert(rows.group.key === GROUP_KEY && rows.group.details, "原始会话键未放在行内详情");
      assert(rows.p2p && rows.p2p.title === "ou_bob", `p2p title=${rows.p2p?.title}`);
      assert(rows.p2p.text.includes("无消息"), `p2p row=${rows.p2p.text}`);
      assert(rows.slack && rows.slack.title === "C123", `slack title=${rows.slack?.title}`);
      assert(rows.slack.notice === "来自 Slack·work，Web 只读，请前往原渠道回复", `slack notice=${rows.slack?.notice}`);
      return "项目群 / ou_bob / C123 回退正确";
    });

    await check("三分区保留全部会话（含 source:null 与归档）", async () => {
      const info = await cdp.evaluate(`(() => ({
        partitions: [...document.querySelectorAll('#sessions li.partition')].map((p) => [p.dataset.partition, p.querySelectorAll('li[data-key]').length]),
        keys: [...document.querySelectorAll('#sessions li[data-key]')].map((li) => li.dataset.key),
      }))()`);
      const map = Object.fromEntries(info.partitions);
      assert(map.active === 4 && map.fork === 0 && map.archived === 1, `partitions=${JSON.stringify(info.partitions)}`);
      for (const key of [GROUP_KEY, P2P_KEY, SLACK_KEY, INTERNAL_KEY, TUI_KEY]) assert(info.keys.includes(key), `三分区缺 ${key}`);
      return "active=4 / fork=0 / archived=1";
    });

    await check("点击群聊行：转录前缀发送者显示名、Agent 身份，composer 禁用且无写请求", async () => {
      await cdp.evaluate(`document.querySelector('#session-groups li.external-session[data-key="${GROUP_KEY}"]').click()`);
      await cdp.waitFor("document.querySelector('#transcript').textContent.includes('爱丽丝: 你好')", 10000, "群聊发送者前缀");
      const info = await cdp.evaluate(`(() => ({
        text: document.querySelector('#transcript').textContent,
        composerDisabled: document.querySelector('#composer').disabled,
        sendDisabled: document.querySelector('#send').disabled,
        hint: document.querySelector('#submit-hint').textContent,
        selected: document.querySelector('#session-groups li.external-session[data-key="${GROUP_KEY}"]').getAttribute('aria-selected'),
      }))()`);
      assert(info.text.includes("爱丽丝: 你好"), `transcript=${info.text}`);
      assert(info.text.includes("Agent: 收到"), `transcript=${info.text}`);
      assert(info.composerDisabled === true && info.sendDisabled === true, "外部会话 composer 未禁用");
      assert(info.hint.includes("Web 只读"), `hint=${info.hint}`);
      assert(info.selected === "true", "分组行未选中");
      assert(state.writes.length === 0, `产生了写请求：${JSON.stringify(state.writes)}`);
      return "爱丽丝: 你好 / Agent: 收到 / composer disabled";
    });

    await check("私聊保持原文；回退 sender_id 的群聊消息不空白", async () => {
      await cdp.evaluate(`document.querySelector('#session-groups li.external-session[data-key="${P2P_KEY}"]').click()`);
      await cdp.waitFor("document.querySelector('#transcript').textContent.includes('私聊原文')", 10000, "私聊转录");
      const p2pText = await cdp.evaluate("document.querySelector('#transcript').textContent");
      assert(!p2pText.includes("爱丽丝") && p2pText.includes("私聊原文"), `p2p transcript=${p2pText}`);
      const disabled = await cdp.evaluate("document.querySelector('#composer').disabled");
      assert(disabled === true, "私聊外部会话 composer 未禁用");
      assert(state.writes.length === 0, `产生了写请求：${JSON.stringify(state.writes)}`);
      return "私聊原文不前缀";
    });

    await check("tui 会话提交面不回归（可输入），再切回外部会话仍只读", async () => {
      await cdp.evaluate(`document.querySelector('#sessions li[data-key="${TUI_KEY}"]').click()`);
      await cdp.waitFor("document.querySelector('#transcript').textContent.includes('/help')", 10000, "tui 转录");
      const enabled = await cdp.evaluate("document.querySelector('#composer').disabled === false && document.querySelector('#send').disabled === false");
      assert(enabled === true, "tui 会话 composer 被误禁用");
      await cdp.evaluate(`document.querySelector('#session-groups li.external-session[data-key="${SLACK_KEY}"]').click()`);
      await cdp.waitFor("document.querySelector('#composer').disabled === true", 10000, "外部会话只读");
      assert(state.writes.length === 0, `产生了写请求：${JSON.stringify(state.writes)}`);
      return "tui 可输入；外部会话禁用；零写请求";
    });

    await check("390 窄屏无页面级横向滚动", async () => {
      await cdp.send("Emulation.setDeviceMetricsOverride", { width: 390, height: 900, deviceScaleFactor: 1, mobile: true });
      const overflow = await cdp.evaluate("document.documentElement.scrollWidth > window.innerWidth");
      assert(overflow === false, "390 宽出现横向滚动");
      await cdp.send("Emulation.setDeviceMetricsOverride", { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
      return "overflow=0";
    });

    if (state.writes.length !== 0) throw new Error(`探针期间出现写请求：${JSON.stringify(state.writes)}`);
    const failed = results.filter((entry) => !entry.ok);
    console.log(`\n${results.length - failed.length}/${results.length} checks passed`);
    if (failed.length > 0) process.exitCode = 1;
    if (keepOpen) await new Promise(() => {});
  } finally {
    try { await cdp?.send("Browser.close"); } catch { /* 已退出 */ }
    try { cdp?.ws?.close(); } catch { /* ignore */ }
    try { browser.kill(); } catch { /* ignore */ }
    server.close();
    try { server.closeAllConnections?.(); } catch { /* ignore */ }
    try { rmSync(profile, { recursive: true, force: true }); } catch { /* ignore */ }
  }
}

main().catch((error) => { console.error(error.stack ?? String(error)); process.exitCode = 1; });
