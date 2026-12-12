// Sebas 管理台骨架（M9.1-WP2）：零构建原生 ES 模块。
// 约定：token 只存本模块作用域，永不写 URL、本地存储或日志；SSE 走带 header 的 fetch。

export const BACKOFF_BASE_MS = 1000;
export const BACKOFF_MAX_MS = 30000;

// 指数退避：1s, 2s, 4s ... 封顶 30s。
export function backoffDelay(attempt) {
  const exp = Math.min(attempt, 5);
  return Math.min(BACKOFF_MAX_MS, BACKOFF_BASE_MS * 2 ** exp);
}

// 从 SSE 字节流缓冲里切出完整事件（以空行分隔）；返回剩余未完成部分。
export function parseSseChunk(buffer) {
  const events = [];
  let rest = buffer;
  let index;
  while ((index = rest.indexOf("\n\n")) >= 0) {
    const block = rest.slice(0, index);
    rest = rest.slice(index + 2);
    let data = [];
    for (const line of block.split("\n")) {
      if (line.startsWith("data:")) data.push(line.slice(5).trimStart());
    }
    if (data.length > 0) events.push(data.join("\n"));
  }
  return { events, rest };
}

// 重连与对账骨架：不持有权威状态，只驱动「断开→退避→重连→对账一次」。
export class ReconnectSkeleton {
  constructor({ reconcile, sleep = (ms) => Promise.resolve(ms), log = () => {} }) {
    this.reconcile = reconcile;
    this.sleep = sleep;
    this.log = log;
    this.attempt = 0;
    this.stopped = false;
  }

  async onDisconnect() {
    if (this.stopped) return 0;
    const delay = backoffDelay(this.attempt);
    this.attempt += 1;
    this.log(`[sse] disconnected; retry in ${delay}ms (attempt ${this.attempt})`);
    return delay;
  }

  // 连接成功后调用：退避归零，并按游标对账一次（SSE 不承担权威状态）。
  async onReconnect(afterCursor) {
    this.attempt = 0;
    const result = await this.reconcile({ afterCursor, reconciledOnce: true });
    this.log(`[reconcile] after_cursor=${afterCursor ?? "none"} done=${JSON.stringify(result)}`);
    return result;
  }

  stop() {
    this.stopped = true;
  }
}

function createPanel(root = globalThis.document) {
  const tokenInput = root.getElementById("token");
  const tokenForm = root.getElementById("token-form");
  const statusEl = root.getElementById("status");
  const sessionsEl = root.getElementById("sessions");
  const transcriptEl = root.getElementById("transcript");
  const eventsEl = root.getElementById("events");

  let token = ""; // 只存内存
  let selected = null;
  let cursor = null;
  let dirty = false;
  let stopped = false;

  const setStatus = (text, state) => {
    statusEl.textContent = text;
    statusEl.dataset.state = state;
  };

  const headers = (extra = {}) => {
    const out = { Accept: "application/json", ...extra };
    if (token) out.Authorization = `Bearer ${token}`;
    return out;
  };

  async function api(path, { method = "GET", params = null, body = null } = {}) {
    const url = new URL(path, location.origin);
    if (params) for (const [key, value] of Object.entries(params)) url.searchParams.set(key, String(value));
    const response = await fetch(url, {
      method,
      headers: headers(body ? { "Content-Type": "application/json" } : {}),
      body: body ? JSON.stringify(body) : null,
    });
    const text = await response.text();
    let payload = null;
    try { payload = JSON.parse(text); } catch { payload = { raw: text }; }
    return { status: response.status, payload };
  }

  function renderSessions(list) {
    sessionsEl.replaceChildren();
    if (list.length === 0) {
      const li = document.createElement("li");
      li.className = "empty";
      li.textContent = "没有会话";
      sessionsEl.append(li);
      return;
    }
    for (const entry of list) {
      const li = document.createElement("li");
      li.dataset.key = entry.key ?? entry.session_key;
      li.dataset.status = entry.status ?? "";
      li.setAttribute("aria-selected", String(li.dataset.key === selected));
      const name = document.createElement("span");
      name.textContent = li.dataset.key;
      const meta = document.createElement("span");
      meta.className = "meta";
      meta.textContent = [entry.status, entry.kind].filter(Boolean).join(" · ");
      li.append(name, meta);
      li.addEventListener("click", () => selectSession(li.dataset.key, li.dataset.status));
      sessionsEl.append(li);
    }
  }

  async function loadSessions() {
    const { status, payload } = await api("/api/v1/sessions.list", { params: { status: "active,dormant,archived" } });
    if (status === 401) { setStatus("需要 token", "error"); return; }
    if (status !== 200) { setStatus(`sessions.list ${status}`, "error"); return; }
    setStatus("已连接", "ok");
    const list = payload.sessions ?? payload.entries ?? [];
    renderSessions(list);
    if (selected === null && list.length > 0) {
      await selectSession(list[0].key ?? list[0].session_key, list[0].status);
    }
  }

  async function selectSession(key, sessionStatus) {
    selected = key;
    cursor = null;
    transcriptEl.textContent = "";
    for (const li of sessionsEl.querySelectorAll("li[data-key]")) {
      li.setAttribute("aria-selected", String(li.dataset.key === key));
    }
    await reconcileSession(sessionStatus === "archived");
  }

  // 对账：先拉持久快照，再按 after_cursor 补增量；归档会话拒绝游标，只能整份回放。
  async function reconcileSession(archived, afterCursor = cursor) {
    const params = { session_key: selected };
    if (afterCursor !== null && afterCursor !== undefined && !archived) params.after_cursor = afterCursor;
    const { status, payload } = await api("/api/v1/sessions.read", { params });
    if (status === 400 && String(payload.error ?? "").includes("after_cursor")) {
      console.log("[reconcile] archived session rejects after_cursor; full replay");
      return reconcileSession(true, null);
    }
    if (status !== 200) {
      console.log(`[reconcile] sessions.read ${status}`);
      return { ok: false, status };
    }
    const entries = payload.entries ?? [];
    for (const entry of entries) {
      if (entry.cursor !== undefined && entry.cursor !== null) cursor = entry.cursor;
      const line = typeof entry === "string" ? entry : (entry.content ?? entry.text ?? JSON.stringify(entry));
      transcriptEl.textContent += `${line}\n`;
    }
    transcriptEl.scrollTop = transcriptEl.scrollHeight;
    return { ok: true, appended: entries.length, cursor };
  }

  async function reconcile() {
    if (stopped) return { ok: false };
    const result = await reconcileSession(selected !== null && sessionsEl.querySelector(`li[data-key="${CSS.escape(selected)}"]`)?.dataset.status === "archived");
    dirty = false;
    return result;
  }

  async function consumeEvents(response) {
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let buffer = "";
    for (;;) {
      const { value, done } = await reader.read();
      if (done) return;
      buffer += decoder.decode(value, { stream: true });
      const parsed = parseSseChunk(buffer);
      buffer = parsed.rest;
      for (const raw of parsed.events) {
        appendEvent(raw);
        dirty = true;
      }
      if (dirty) await reconcile();
    }
  }

  function appendEvent(raw) {
    const li = document.createElement("li");
    let text = raw;
    try {
      const parsed = JSON.parse(raw);
      text = `${parsed.type ?? "event"} ${JSON.stringify(parsed).slice(0, 240)}`;
    } catch { /* 非 JSON 事件原样展示 */ }
    li.textContent = text;
    eventsEl.prepend(li);
    while (eventsEl.childElementCount > 200) eventsEl.lastElementChild?.remove();
  }

  const skeleton = new ReconnectSkeleton({
    reconcile: () => reconcile(),
    log: (line) => console.log(line),
  });

  async function eventLoop() {
    while (!stopped) {
      try {
        const response = await fetch("/api/v1/events", { headers: headers({ Accept: "text/event-stream" }) });
        if (response.status === 401) { setStatus("事件流需要 token", "error"); return; }
        if (!response.ok) throw new Error(`events ${response.status}`);
        setStatus("实时", "ok");
        await skeleton.onReconnect(cursor);
        await consumeEvents(response);
        throw new Error("stream closed");
      } catch (error) {
        if (stopped) return;
        setStatus("重连中", "retry");
        const delay = await skeleton.onDisconnect();
        console.log(`[sse] ${String(error.message ?? error)}; backing off ${delay}ms`);
        await skeleton.sleep(delay);
      }
    }
  }

  tokenForm.addEventListener("submit", async (event) => {
    event.preventDefault();
    token = tokenInput.value.trim();
    tokenInput.value = "";
    setStatus(token ? "校验中" : "未连接", token ? "retry" : "idle");
    await loadSessions();
    if (!stopped) eventLoop();
  });

  return { start: () => loadSessions(), stop: () => { stopped = true; skeleton.stop(); } };
}

if (typeof document !== "undefined") {
  createPanel(document).start();
}
