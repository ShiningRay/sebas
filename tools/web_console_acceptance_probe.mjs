#!/usr/bin/env node
// 管理台浏览器端到端验收（M9.1-WP7 #683）。
//
// 为什么不是「用 curl 打 API 断言 JSON」：本卡要的是「浏览器端到端」——
// 只读面渲染、对话提交、审批决策、一次写操作，都必须走真实 DOM 与真实前端
// 逻辑（app.js 的分区、表单补丁、错误回显都在 JS 里）。本探针沿用
// web_console_layout_probe.mjs 的既有口径：本机 Edge + CDP，不引入构建与依赖。
//
// 网络边界：只监听 127.0.0.1，无任何外网请求；服务端用固定夹具响应
// /api/v1/*，并把写操作（tui.input / approvals.approve / agents.update）
// 记录到内存账本，浏览器侧动作产生的请求就是验收证据。
//
// 用法：node tools/web_console_acceptance_probe.mjs [--keep-open]
// 退出码：0 全场景通过；1 任一场景失败（浏览器缺失/超时/断言不符）。

import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { readFileSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = dirname(dirname(fileURLToPath(import.meta.url)));
const STATIC = join(ROOT, "src", "admin", "web", "static");
const TOKEN = "acceptance-token";
const EDGE_CANDIDATES = [
  "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe",
  "C:/Program Files/Microsoft/Edge/Application/msedge.exe",
  "/usr/bin/microsoft-edge",
  "/usr/bin/google-chrome",
];

const AGENT = {
  id: "main", display_name: "主号", model: "openai/gpt-4o-mini", category: "work",
  tags: ["default"], avatar: "🦊", avatar_kind: "emoji", persona: null, skills: null,
};

// 夹具只覆盖探针真正会读到的字段：多给字段等于替实现兜底，会让断言失真。
const FIXTURES = {
  "agents.list": { agents: [AGENT] },
  "templates.list": { templates: ["main", "ops"] },
  "sessions.list": {
    entries: [
      { session_key: "agent:main:local:tui:operator", agent_id: "main", kind: "user", status: "active", last_active_at: "2026-12-13T05:00:00Z", archived_path: null },
      { session_key: "agent:main:acc1:email:p1", agent_id: "main", kind: "user", status: "archived", last_active_at: "2026-12-01T00:00:00Z", archived_path: "archive.jsonl" },
    ],
  },
  "sessions.read": {
    entries: [
      { cursor: 1, role: "user", content: "你好", created_at: "2026-12-13T05:00:00Z" },
      { cursor: 2, role: "assistant", content: "可用命令：/help /stop /flush /steer", created_at: "2026-12-13T05:00:01Z" },
    ],
    has_more: false,
  },
  "approvals.pending": {
    pending: [
      { id: "req-1", tool: "command.exec", args: "rm -rf build", run_id: "run-1", deadline: "2026-12-13T06:00:00Z", deny_only: false },
    ],
  },
  "today.view": {
    current: [{ id: "c-1", outcome: "支付重试补丁", state: "in_progress", due_at: "2026-12-13T12:00:00Z" }],
    tasks: [],
    inbox: [],
    projections: [],
    work_sessions: [],
    risks: [],
    next_fixed: [],
    external_scheduled: [],
    external_recent: [],
  },
};

class Ledger {
  constructor() { this.writes = []; }
  record(command, body) { this.writes.push({ command, body }); }
  count(command) { return this.writes.filter((write) => write.command === command).length; }
  last(command) { return [...this.writes].reverse().find((write) => write.command === command); }
}

function approvalView(id, status, reason = null) {
  return { id, status, reason, decided_at: "2026-12-13T05:00:02Z" };
}

function submissionsView(row) {
  return {
    event_id: `tui:operator:${row.id}`,
    client_submission_id: row.id,
    session_key: row.session_key,
    status: row.status,
    reason: row.reason ?? null,
  };
}

function serve(command, method, url, input, state) {
  if (command === "tui.input" && method === "POST") {
    state.ledger.record("tui.input", input);
    const row = {
      id: input.client_submission_id, content: input.content,
      session_key: input.session_key, status: "pending", reason: null,
    };
    state.submissions.set(row.id, row);
    setTimeout(() => { row.status = "admitted"; }, 300);
    return { payload: { ok: true, payload: submissionsView(row) } };
  }
  if (command === "tui.submissions.get") {
    const row = state.submissions.get(url.searchParams.get("client_submission_id"));
    return row
      ? { payload: { ok: true, payload: submissionsView(row) } }
      : { status: 400, payload: { ok: false, error: "tui submission not found" } };
  }
  if (command === "approvals.approve" && method === "POST") {
    state.ledger.record("approvals.approve", input);
    state.pending = state.pending.filter((item) => String(item.id) !== String(input.id));
    return { payload: { ok: true, approval: approvalView(input.id, "approved") } };
  }
  if (command === "approvals.deny" && method === "POST") {
    state.ledger.record("approvals.deny", input);
    state.pending = state.pending.filter((item) => String(item.id) !== String(input.id));
    return { payload: { ok: true, approval: approvalView(input.id, "denied") } };
  }
  if (command === "agents.update" && method === "POST") {
    state.ledger.record("agents.update", input);
    return { payload: { ok: true, agent_id: input.agent_id, patch: input.patch } };
  }
  if (command === "agents.create" && method === "POST") {
    state.ledger.record("agents.create", input);
    return { status: 400, payload: { error: "探针不覆盖创建分支，写操作只验更新补丁" } };
  }
  if (command === "approvals.pending") return { payload: { pending: state.pending } };
  if (command === "today.dayend") {
    state.ledger.record("today.dayend", input);
    return { payload: { ok: true } };
  }
  const body = FIXTURES[command];
  return body ? { payload: body } : { status: 404, payload: { error: `no fixture for ${command}` } };
}

function loadAsset(path) {
  const table = {
    "/": join(STATIC, "index.html"),
    "/index.html": join(STATIC, "index.html"),
    "/assets/app.js": join(STATIC, "app.js"),
    "/assets/app.css": join(STATIC, "app.css"),
  };
  const file = table[path];
  return file ? readFileSync(file, "utf8") : null;
}

function contentType(path) {
  if (path === "/assets/app.js") return "text/javascript; charset=utf-8";
  if (path === "/assets/app.css") return "text/css; charset=utf-8";
  return "text/html; charset=utf-8";
}

function startServer() {
  const state = { ledger: new Ledger(), submissions: new Map(), pending: [...FIXTURES["approvals.pending"].pending] };
  const server = createServer((req, res) => {
    const url = new URL(req.url, "http://localhost");
    if (url.pathname === "/api/v1/events") {
      res.writeHead(200, { "Content-Type": "text/event-stream; charset=utf-8", "Cache-Control": "no-cache" });
      res.write(": connected\n\n");
      return; // 保持连接：探针只验首屏渲染，不验推送
    }
    if (url.pathname.startsWith("/api/v1/")) {
      const command = url.pathname.slice("/api/v1/".length);
      const chunks = [];
      req.on("data", (chunk) => chunks.push(chunk));
      req.on("end", () => {
        let input = {};
        try { const text = Buffer.concat(chunks).toString("utf8"); input = text ? JSON.parse(text) : {}; } catch { input = {}; }
        const served = serve(command, req.method, url, input, state);
        res.writeHead(served.status ?? 200, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify(served.payload));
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
function pass(name, detail) { results.push({ name, ok: true, detail }); console.log(`PASS ${name}${detail ? ` — ${detail}` : ""}`); }
function fail(name, detail) { results.push({ name, ok: false, detail }); console.log(`FAIL ${name}${detail ? ` — ${detail}` : ""}`); }
async function check(name, fn) {
  try { const detail = await fn(); pass(name, detail); } catch (error) { fail(name, error.message); }
}

async function main() {
  const keepOpen = process.argv.includes("--keep-open");
  const edge = findEdge();
  if (!edge) throw new Error("未找到 Edge/Chrome 可执行文件；本探针需要本机浏览器");
  const { server, state } = await startServer();
  const port = server.address().port;
  const profile = mkdtempSync(join(tmpdir(), "sebas-acceptance-probe-"));
  const debugPort = 9800 + Math.floor(Math.random() * 400);
  const browser = spawn(edge, [
    "--headless=new", `--remote-debugging-port=${debugPort}`, `--user-data-dir=${profile}`,
    "--no-first-run", "--no-default-browser-check", "--disable-gpu", "--hide-scrollbars", "about:blank",
  ], { stdio: "ignore" });

  let cdp = null;
  try {
    const version = await waitForJson(`http://127.0.0.1:${debugPort}/json/version`);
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

    await check("只读面渲染（agents/sessions/transcript/approvals/today）", async () => {
      await cdp.waitFor("document.querySelectorAll('#agents li').length >= 1", 10000, "agents");
      await cdp.waitFor("document.querySelectorAll('#sessions li[data-key]').length >= 2", 10000, "sessions");
      await cdp.waitFor("document.querySelector('#transcript').textContent.includes('/help')", 10000, "transcript 回放");
      await cdp.waitFor("document.querySelectorAll('#approvals li[data-id]').length >= 1", 10000, "approvals");
      await cdp.waitFor("document.querySelectorAll('#today li.today-item').length >= 1", 10000, "today");
      const text = await cdp.evaluate("document.querySelector('#agents').textContent");
      if (!text.includes("主号")) throw new Error(`agents 未渲染 display_name：${text}`);
      return "五处均有内容";
    });

    await check("对话提交（/help 经 tui.input 并进入转录）", async () => {
      await cdp.evaluate(`(() => {
        const box = document.querySelector('#composer');
        box.value = '/help';
        box.dispatchEvent(new Event('input', { bubbles: true }));
        document.querySelector('#send').click();
        return true;
      })()`);
      await cdp.waitFor("document.querySelector('#submit-status').textContent.length > 0", 10000, "提交状态");
      if (state.ledger.count("tui.input") !== 1) throw new Error(`tui.input 记录 ${state.ledger.count("tui.input")} 次`);
      const body = state.ledger.last("tui.input").body;
      if (body.content !== "/help") throw new Error(`提交内容 ${body.content}`);
      if (!String(body.client_submission_id ?? "").length) throw new Error("缺 client_submission_id");
      await cdp.waitFor("document.querySelector('#transcript').textContent.includes('可用命令')", 10000, "转录刷新");
      return `content=${body.content}`;
    });

    await check("审批决策（点批准产生 approvals.approve 并从列表消失）", async () => {
      await cdp.evaluate(`(() => {
        document.querySelector('#approvals li[data-id] button.action-approve').click();
        return true;
      })()`);
      await cdp.waitFor(`document.querySelectorAll('#approvals li[data-id]').length === 0`, 10000, "列表清空");
      if (state.ledger.count("approvals.approve") !== 1) throw new Error(`approvals.approve 记录 ${state.ledger.count("approvals.approve")} 次`);
      const body = state.ledger.last("approvals.approve").body;
      if (String(body.id) !== "req-1") throw new Error(`审批 id ${body.id}`);
      return "req-1 approved";
    });

    await check("一次写操作（改 display_name 只发该字段的 patch）", async () => {
      await cdp.evaluate(`(() => { document.querySelector('#agents button.agent-edit').click(); return true; })()`);
      await cdp.waitFor("document.querySelector('#agent-id').value === 'main'", 10000, "编辑态载入");
      await cdp.evaluate(`(() => {
        const input = document.querySelector('#agent-display-name');
        input.value = '主号二号';
        input.dispatchEvent(new Event('input', { bubbles: true }));
        document.querySelector('#agent-save').click();
        return true;
      })()`);
      await cdp.waitFor("document.querySelector('#agent-form-error').textContent.includes('已保存')", 10000, "保存成功");
      if (state.ledger.count("agents.update") !== 1) throw new Error(`agents.update 记录 ${state.ledger.count("agents.update")} 次`);
      const body = state.ledger.last("agents.update").body;
      if (body.agent_id !== "main") throw new Error(`agent_id ${body.agent_id}`);
      const keys = Object.keys(body.patch ?? {}).sort();
      if (keys.join(",") !== "display_name") throw new Error(`patch 字段 ${keys.join(",")}（应只含 display_name）`);
      if (body.patch.display_name !== "主号二号") throw new Error(`display_name ${body.patch.display_name}`);
      return `patch=${keys.join(",")}`;
    });

    const failures = results.filter((result) => !result.ok);
    console.log(`\n${results.length - failures.length}/${results.length} 场景通过；浏览器 ${version.Browser}`);
    if (failures.length > 0) process.exitCode = 1;
    if (keepOpen) {
      console.log(`页面 ${port}；Ctrl+C 结束`);
      await new Promise(() => {});
    }
  } finally {
    server.close();
    if (cdp) { try { await cdp.send("Browser.close"); } catch { /* 已退出 */ } }
    browser.kill();
    try { rmSync(profile, { recursive: true, force: true }); } catch { /* Windows 占用 */ }
  }
}

main().catch((error) => { console.error(`探针失败：${error.message}`); process.exitCode = 1; });
