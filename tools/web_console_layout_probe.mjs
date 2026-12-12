#!/usr/bin/env node
// 管理台只读视图的布局与分页实测（M9.1-WP4 #680）。
//
// 为什么不是「读 CSS 推断」：验收要求「390 / 320 宽度下页面级横向溢出为 0」与
// 「大 transcript 有分页实测阈值」，这两条只有在真实排版引擎里量才算数。本探针
// 用无构建的方式驱动本机 Edge（Windows 自带）+ CDP：
//   1. 起一个只读静态服务，按真实资产字节提供 /、/assets/app.js、/assets/app.css，
//      并用固定夹具响应 /api/v1/*（不连真 gateway，避免依赖本机数据）；
//   2. Emulation.setDeviceMetricsOverride 设 390 / 320 视口，读
//      documentElement.scrollWidth - clientWidth；
//   3. 在真实页面上逐档追加 transcript 行，测首屏渲染耗时，给出分页/窗口阈值。
//
// 用法：node tools/web_console_layout_probe.mjs [--keep-open]
// 退出码：0 全部观测到；1 观测失败（浏览器缺失/超时）。

import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { readFileSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = dirname(dirname(fileURLToPath(import.meta.url)));
const STATIC = join(ROOT, "src", "admin", "web", "static");
const EDGE_CANDIDATES = [
  "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe",
  "C:/Program Files/Microsoft/Edge/Application/msedge.exe",
  "/usr/bin/microsoft-edge",
  "/usr/bin/google-chrome",
];

const FIXTURES = {
  "agents.list": {
    agents: [
      { id: "main", display_name: "主号", model: "openai/gpt-4o-mini", category: "work", tags: ["default"], avatar: "🦊", avatar_kind: "emoji", persona: null, skills: null },
      { id: "helper", display_name: "助手", model: "openai/gpt-4o-mini", category: null, tags: [], avatar: null, avatar_kind: null, persona: null, skills: null },
    ],
  },
  "sessions.list": {
    sessions: ["agent:main:acc1:email:p1", "agent:main:acc1:fork:p2", "agent:main:acc1:email:old"],
    entries: [
      { session_key: "agent:main:acc1:email:p1", agent_id: "main", kind: "user", status: "active", last_active_at: "2026-12-13T05:00:00Z", archived_path: null },
      { session_key: "agent:main:acc1:fork:p2", agent_id: "main", kind: "fork_child", status: "active", last_active_at: "2026-12-13T05:01:00Z", archived_path: null },
      { session_key: "agent:main:acc1:email:old", agent_id: "main", kind: "user", status: "archived", last_active_at: "2026-12-01T00:00:00Z", archived_path: "archive.jsonl" },
      { session_key: "agent:ops:local:tui:operator", agent_id: "ops", kind: "user", status: "active", last_active_at: "2026-12-13T05:02:00Z", archived_path: null },
    ],
  },
  "approvals.pending": {
    pending: [
      { id: "req-1", tool: "command.exec", args: "rm -rf build", run_id: "run-1", deadline: "2026-12-13T06:00:00Z", deny_only: true },
      { id: "req-2", tool: "web.fetch", args: "https://example.invalid", run_id: "run-2", deadline: "2026-12-13T06:00:00Z", deny_only: false },
    ],
  },
  "sessions.read": {
    entries: [
      { cursor: 1, role: "user", content: "第一行", created_at: "2026-12-13T05:00:00Z" },
      { cursor: 2, role: "assistant", content: "第二行", created_at: "2026-12-13T05:00:01Z" },
    ],
    has_more: false,
  },
};

function viewOf(row) {
  return {
    event_id: `tui:operator:${row.id}`,
    client_submission_id: row.id,
    session_key: row.session_key,
    status: row.status,
    reason: row.reason,
  };
}

function serve(command, method, url, input, submissions) {
  if (command === "tui.input" && method === "POST") {
    const id = input.client_submission_id;
    const existing = submissions.get(id);
    if (existing) {
      if (existing.content !== input.content) {
        return { status: 400, payload: { ok: false, error: "client_submission_conflict" } };
      }
      return { payload: { ok: true, payload: viewOf(existing) } };
    }
    const row = { id, content: input.content, session_key: input.session_key, status: "pending", reason: null };
    submissions.set(id, row);
    // 400ms 后由「执行面」推进到终态，客户端只能靠查询或事件得知。
    setTimeout(() => { row.status = "admitted"; }, 400);
    return { payload: { ok: true, payload: viewOf(row) } };
  }
  if (command === "tui.submissions.get") {
    const row = submissions.get(url.searchParams.get("client_submission_id"));
    return row
      ? { payload: { ok: true, payload: viewOf(row) } }
      : { status: 400, payload: { ok: false, error: "tui submission not found" } };
  }
  const body = FIXTURES[command];
  return body
    ? { payload: body }
    : { status: 404, payload: { error: `no fixture for ${command}` } };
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

// M9.1-WP5 提交面：与 GatewayTui 同语义的假服务端（pending→admitted、同键同文幂等、
// 同键不同文 client_submission_conflict、查询 not found 400）。
function startServer() {
  const submissions = new Map();
  const server = createServer((req, res) => {
    const url = new URL(req.url, "http://localhost");
    if (url.pathname.startsWith("/api/v1/")) {
      const command = url.pathname.slice("/api/v1/".length);
      const chunks = [];
      req.on("data", (chunk) => chunks.push(chunk));
      req.on("end", () => {
        const text = Buffer.concat(chunks).toString("utf8");
        let input = {};
        try { input = text ? JSON.parse(text) : {}; } catch { input = {}; }
        const served = serve(command, req.method, url, input, submissions);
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
  return new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve(server)));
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
      setTimeout(() => {
        if (this.pending.delete(id)) reject(new Error(`timeout: ${method}`));
      }, 20000);
    });
  }

  async evaluate(expression, awaitPromise = false) {
    const result = await this.send("Runtime.evaluate", {
      expression,
      awaitPromise,
      returnByValue: true,
      allowUnsafeEvalBlockedByCSP: true,
    });
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.text ?? "evaluate failed");
    return result.result?.value;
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
    try {
      readFileSync(candidate);
      return candidate;
    } catch { /* 下一个 */ }
  }
  return null;
}

async function main() {
  const edge = findEdge();
  if (!edge) throw new Error("未找到 Edge/Chrome 可执行文件；本探针需要本机浏览器");
  const server = await startServer();
  const port = server.address().port;
  const profile = mkdtempSync(join(tmpdir(), "sebas-layout-probe-"));
  const debugPort = 9300 + Math.floor(Math.random() * 500);
  const browser = spawn(edge, [
    "--headless=new",
    `--remote-debugging-port=${debugPort}`,
    `--user-data-dir=${profile}`,
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-gpu",
    "--hide-scrollbars",
    "about:blank",
  ], { stdio: "ignore" });

  try {
    const version = await waitForJson(`http://127.0.0.1:${debugPort}/json/version`);
    const targets = await waitForJson(`http://127.0.0.1:${debugPort}/json/list`);
    const page = targets.find((target) => target.type === "page");
    if (!page) throw new Error("浏览器没有可用页面目标");
    const ws = await openSocket(page.webSocketDebuggerUrl);
    const cdp = new Cdp(ws);
    await cdp.send("Page.enable");
    await cdp.send("Runtime.enable");

    const url = `http://127.0.0.1:${port}/`;
    const report = { browser: version.Browser, url, viewports: [], thresholds: {} };

    for (const width of [390, 320, 280]) {
      await cdp.send("Emulation.setDeviceMetricsOverride", {
        width, height: 900, deviceScaleFactor: 1, mobile: true,
      });
      await cdp.send("Page.navigate", { url });
      await new Promise((resolve) => setTimeout(resolve, 1200)); // 模块加载 + 夹具请求
      const overflow = await cdp.evaluate(
        "(() => { const d = document.documentElement; return d.scrollWidth - d.clientWidth; })()",
      );
      const overflowing = await cdp.evaluate(
        `(() => {
          const limit = document.documentElement.clientWidth;
          return [...document.querySelectorAll("body *")]
            .filter((node) => node.getBoundingClientRect().right > limit + 0.5)
            .slice(0, 5)
            .map((node) => node.tagName.toLowerCase() + (node.id ? "#" + node.id : ""));
        })()`,
      );
      report.viewports.push({ width, overflow, overflowing });
    }

    // 分页/窗口阈值：在真实排版引擎里逐档追加 transcript 行，量追加耗时。
    await cdp.send("Emulation.setDeviceMetricsOverride", { width: 1280, height: 900, deviceScaleFactor: 1, mobile: false });
    await cdp.send("Page.navigate", { url });
    await new Promise((resolve) => setTimeout(resolve, 1200));
    for (const count of [200, 400, 800, 1600]) {
      const ms = await cdp.evaluate(`(() => {
        const pre = document.getElementById("transcript");
        if (!pre) return -1;
        pre.replaceChildren();
        const start = performance.now();
        for (let i = 0; i < ${count}; i += 1) {
          pre.append(document.createTextNode("第 " + i + " 行：" + "内容".repeat(8) + "\\n"));
        }
        pre.scrollTop = pre.scrollHeight;
        return performance.now() - start;
      })()`);
      report.thresholds[count] = Math.round(ms * 100) / 100;
    }

    // 只读约束的运行时抽查：deny_only 的审批行不出现 approve 按钮。
    const denyOnlyButtons = await cdp.evaluate(`(() => {
      const row = document.querySelector('#approvals li[data-deny-only="true"]');
      if (!row) return null;
      return [...row.querySelectorAll("button")].map((button) => button.dataset.action);
    })()`);
    report.denyOnlyActions = denyOnlyButtons;

    // 提交面（M9.1-WP5）：非 tui 会话禁用 composer；tui 会话可发送，状态先「已入 bus」、
    // 轮询到 admission 终态后变「已准入」。
    await cdp.evaluate(`document.querySelector('#sessions li.session[data-key^="agent:main:"]')?.click()`);
    await new Promise((resolve) => setTimeout(resolve, 500));
    const disabledForNonTui = await cdp.evaluate(`document.getElementById("composer")?.disabled`);
    await cdp.evaluate(`document.querySelector('#sessions li.session[data-key="agent:ops:local:tui:operator"]')?.click()`);
    await new Promise((resolve) => setTimeout(resolve, 600));
    const enabledForTui = await cdp.evaluate(`document.getElementById("composer")?.disabled === false`);
    await cdp.evaluate(`(() => { const box = document.getElementById("composer"); box.value = "探针消息"; box.dispatchEvent(new Event("input", { bubbles: true })); document.getElementById("send").click(); return null; })()`);
    await new Promise((resolve) => setTimeout(resolve, 200));
    const queuedText = await cdp.evaluate(`document.getElementById("submit-status")?.textContent ?? ""`);
    await new Promise((resolve) => setTimeout(resolve, 1800));
    const terminalText = await cdp.evaluate(`document.getElementById("submit-status")?.textContent ?? ""`);
    report.submission = { disabledForNonTui, enabledForTui, queuedText, terminalText };

    console.log(JSON.stringify(report, null, 2));
    ws.close();
  } finally {
    browser.kill();
    server.close();
    // Windows 上浏览器退出与 profile 句柄释放有竞态：失败视为清理不净，不判失败。
    await new Promise((resolve) => setTimeout(resolve, 800));
    try { rmSync(profile, { recursive: true, force: true }); } catch { /* 句柄未释放 */ }
  }
}

main().catch((error) => {
  console.error(`layout probe failed: ${error.message}`);
  process.exit(1);
});
