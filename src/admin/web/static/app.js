// Sebas 管理台（M9.1-WP2 骨架 / M9.1-WP4 只读视图）：零构建原生 ES 模块。
// 约定：token 只存本模块作用域，永不写 URL、本地存储或日志；SSE 走带 header 的 fetch。
// 四个只读面：Agents（含 avatar 与分类派生树）、Sessions（三分区 + cursor + 归档回放）、
// Fork-Join（只呈现一级）、Approvals（deny_only 时只出 deny）。

export const BACKOFF_BASE_MS = 1000;
export const BACKOFF_MAX_MS = 30000;

// 分页阈值（M9.1-WP4 实测，Edge 159 + tools/web_console_layout_probe.mjs）：
// 追加渲染 200 条 4.6ms、400 条 2.9ms、800 条 4.7ms、1600 条 10.6ms；
// 1600 条已接近一帧预算（16.7ms），故单页 200 条、DOM 窗口上限 800 条，
// 更早条目只留计数说明，不整份渲染。
export const PAGE_SIZE = 200;
export const VIRTUAL_THRESHOLD = 800;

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

// 会话三分区：运行中（active/dormant）、fork 运行中（kind=fork_child 且未归档）、
// 归档（archived）。分区结果与 IPC `sessions.list` 的过滤口径一致：归档只认
// status=archived，不按 kind 混入。
export function partitionSessions(entries) {
  const partitions = { active: [], fork: [], archived: [] };
  for (const entry of entries ?? []) {
    const status = String(entry.status ?? "");
    const kind = String(entry.kind ?? "");
    if (status === "archived") partitions.archived.push(entry);
    else if (kind === "fork_child") partitions.fork.push(entry);
    else partitions.active.push(entry);
  }
  return partitions;
}

// 分类是前端派生视图（提案 §7：不引入父子分类字段）：category 缺省归「未分类」
// 并排最后，其余按字典序。返回 [{category, agents}]。
export const UNCATEGORIZED = "未分类";

export function categoryTree(agents) {
  const groups = new Map();
  for (const agent of agents ?? []) {
    const category = typeof agent.category === "string" && agent.category.trim() !== ""
      ? agent.category
      : UNCATEGORIZED;
    if (!groups.has(category)) groups.set(category, []);
    groups.get(category).push(agent);
  }
  const names = [...groups.keys()].filter((name) => name !== UNCATEGORIZED).sort((a, b) => a.localeCompare(b, "zh-CN"));
  if (groups.has(UNCATEGORIZED)) names.push(UNCATEGORIZED);
  return names.map((category) => ({
    category,
    agents: groups.get(category).sort((a, b) => String(a.id).localeCompare(String(b.id))),
  }));
}

// 审批按钮态即约束（提案 §7）：`deny_only` 为真（等价于服务端 args_complete 为假）
// 时唯一可用动作是 deny。前端不得渲染 approve，也不得在 `decideApproval` 里放行。
export function approvalActions(item) {
  return item && item.deny_only === true ? ["deny"] : ["approve", "deny"];
}

// 只呈现一级 fork：根会话（非 fork_child）+ 其一级 fork_child；不递归展开，
// 二级 fork 不出现在本视图（由会话列表承载）。
// `sessions.list` 的条目不含父会话键（payload 无 fork_id），一级归属只能按
// agent_id 归组——同一 agent 的 fork 子会话挂到该 agent 的根会话下。
export function forkBranches(entries) {
  const list = entries ?? [];
  const roots = list.filter((entry) => String(entry.kind ?? "") !== "fork_child");
  const children = list.filter((entry) => String(entry.kind ?? "") === "fork_child");
  return roots.map((root) => ({
    root,
    branches: children.filter((child) => child.agent_id && child.agent_id === root.agent_id),
  }));
}

// 单页切片：cursor 分页与 DOM 窗口共用。返回 {page, rest, nextCursor}。
export function paginate(entries, limit = PAGE_SIZE) {
  const list = entries ?? [];
  const page = list.slice(0, limit);
  const rest = list.slice(limit);
  const last = page[page.length - 1];
  const nextCursor = last && (last.cursor ?? last.id) !== undefined ? (last.cursor ?? last.id) : null;
  return { page, rest, nextCursor };
}

// 虚拟滚动窗口：只保留最近 `limit` 条（新条目在后），返回被丢弃条数。
export function windowed(entries, limit = VIRTUAL_THRESHOLD) {
  const list = entries ?? [];
  if (list.length <= limit) return { visible: list, dropped: 0 };
  return { visible: list.slice(list.length - limit), dropped: list.length - limit };
}

// 未暴露字段显式标注（提案 §4.3）：payload 里 null 与「没有这个能力」不是一回事。
export function fieldState(value) {
  return value === null || value === undefined ? { text: "未暴露", exposed: false } : { text: String(value), exposed: true };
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


// ---------- 对话提交与状态找回（M9.1-WP5 #681） ----------
//
// 语义（提案 §3.1 / tui-conversational-console.md）：`tui.input` 返回 200 只表示
// 「已入 bus」，不是完成；终态以 admission 与 `tui.submissions.get` 为准。
// 幂等键 = client_submission_id：同键同文重发返回既有状态、绝不二次入 bus；
// 同键不同文返回 `client_submission_conflict`，界面如实呈现且不静默重发。
export const SUBMISSION_TERMINAL = ["admitted", "handled", "duplicate", "rejected", "recovery_required"];
export const PENDING_STORAGE_PREFIX = "sebas.pending.";
export const TUI_SESSION_PATTERN = /^agent:[^:]+:local:tui:[^:]+$/;

// 只有 `agent:<agent>:local:tui:<peer>` 五段会话可提交（GatewayTui 的同一文法）。
export function isTuiSession(sessionKey) {
  return TUI_SESSION_PATTERN.test(String(sessionKey ?? ""));
}

// 提交幂等键：浏览器侧生成一次、重试复用；不含内容摘要，避免同文不同键。
export function newSubmissionId(now = () => Date.now(), random = () => Math.random()) {
  return `web-${now().toString(36)}-${Math.floor(random() * 1e9).toString(36)}`;
}

// 状态 → 展示。pending 只说「已入 bus」，终态才说完成。
export function submissionView(status, reason) {
  const value = String(status ?? "");
  if (value === "pending") return { label: "已入 bus", detail: "等待准入（未完成）", terminal: false, tone: "queued" };
  if (value === "admitted") return { label: "已准入", detail: "", terminal: true, tone: "ok" };
  if (value === "handled") return { label: "已处理（命令）", detail: "", terminal: true, tone: "ok" };
  if (value === "duplicate") return { label: "重复提交（已受理过）", detail: "", terminal: true, tone: "ok" };
  if (value === "rejected") return { label: "被拒", detail: String(reason ?? ""), terminal: true, tone: "error" };
  if (value === "recovery_required") return { label: "需人工恢复", detail: String(reason ?? ""), terminal: true, tone: "error" };
  return { label: value || "未知", detail: "", terminal: false, tone: "queued" };
}

// 服务端统一信封 `{ok, payload}`；兼容直接返回载荷的假 api（探针/测试）。
function unwrapPayload(envelope) {
  if (envelope && typeof envelope === "object" && "payload" in envelope) return envelope.payload ?? {};
  return envelope ?? {};
}

// 提交状态机：与面板解耦，可用假 api 在 Node 里直接测（tools/web_console_submission_probe.mjs）。
export class SubmissionTracker {
  constructor({ api, storage = null }) {
    this.api = api;
    this.storage = storage;
  }

  // 发送或重试：同一 clientSubmissionId 复用；200 → 已入 bus（或既有终态）。
  async submit(sessionKey, content, clientSubmissionId = null) {
    const id = clientSubmissionId ?? newSubmissionId();
    const { status, payload } = await this.api("/api/v1/tui.input", {
      method: "POST",
      body: { client_submission_id: id, content, session_key: sessionKey },
    });
    const error = String(payload?.error ?? "");
    if (status === 200) {
      const data = unwrapPayload(payload);
      const record = { clientSubmissionId: id, sessionKey, content, status: String(data.status ?? ""), reason: data.reason ?? null };
      this.remember(record);
      return { kind: "ok", record, clientSubmissionId: id };
    }
    if (status === 400 && error.includes("client_submission_conflict")) return { kind: "conflict", error, clientSubmissionId: id };
    return { kind: "error", status, error: error || `tui.input ${status}`, clientSubmissionId: id };
  }

  // 状态找回：先查持久快照（刷新恢复），再以服务端为准刷新一次。
  async restore(sessionKey) {
    const saved = this.load(sessionKey);
    if (!saved) return null;
    return (await this.refresh(saved)) ?? null;
  }

  // 轮询/事件驱动的单次刷新；400（not found）视为记录不存在并清掉本地快照。
  async refresh(record) {
    const { status, payload } = await this.api("/api/v1/tui.submissions.get", {
      params: { client_submission_id: record.clientSubmissionId },
    });
    if (status !== 200) {
      if (status === 400) this.forget(record);
      return null;
    }
    const data = unwrapPayload(payload);
    const next = { ...record, status: String(data.status ?? ""), reason: data.reason ?? null };
    this.remember(next);
    return next;
  }

  remember(record) {
    if (!this.storage) return;
    if (SUBMISSION_TERMINAL.includes(record.status)) {
      this.storage.removeItem(PENDING_STORAGE_PREFIX + record.sessionKey);
      return;
    }
    this.storage.setItem(PENDING_STORAGE_PREFIX + record.sessionKey, JSON.stringify(record));
  }

  forget(record) {
    this.storage?.removeItem(PENDING_STORAGE_PREFIX + record.sessionKey);
  }

  load(sessionKey) {
    const raw = this.storage?.getItem(PENDING_STORAGE_PREFIX + sessionKey);
    if (!raw) return null;
    try {
      const value = JSON.parse(raw);
      return value && value.clientSubmissionId ? value : null;
    } catch {
      return null;
    }
  }
}

// 刷新恢复用的 sessionStorage：不可用（无痕/禁用）时退化为 null，不影响只读面。
function safeSessionStorage() {
  try {
    const storage = globalThis.sessionStorage;
    if (!storage) return null;
    const probe = "__sebas_storage_probe__";
    storage.setItem(probe, "1");
    storage.removeItem(probe);
    return storage;
  } catch {
    return null;
  }
}

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function createPanel(root = globalThis.document) {
  const byId = (id) => root.getElementById(id);
  const tokenInput = byId("token");
  const tokenForm = byId("token-form");
  const statusEl = byId("status");
  const sessionsEl = byId("sessions");
  const transcriptEl = byId("transcript");
  const eventsEl = byId("events");
  const agentsEl = byId("agents");
  const forkEl = byId("forks");
  const approvalsEl = byId("approvals");
  const transcriptMeta = byId("transcript-meta");
  const composerInput = byId("composer");
  const sendButton = byId("send");
  const submitStatus = byId("submit-status");
  const submitHint = byId("submit-hint");

  let token = ""; // 只存内存
  let selected = null;
  let cursor = null;
  let stopped = false;
  const entries = []; // 当前会话已加载的转录条目（windowed 渲染）
  // 提交状态机（M9.1-WP5）：token 不落盘，快照只存幂等键与状态。
  const tracker = new SubmissionTracker({ api, storage: safeSessionStorage() });
  let activeSubmission = null; // { clientSubmissionId, sessionKey, content, status, reason }
  let pollTimer = null;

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

  // ---------- Agents ----------

  function renderAgents(list) {
    agentsEl.replaceChildren();
    if (!list || list.length === 0) {
      agentsEl.append(el("li", "empty", "没有 agent"));
      return;
    }
    for (const group of categoryTree(list)) {
      const section = el("li", "category");
      section.append(el("h3", null, group.category));
      const ul = el("ul");
      for (const agent of group.agents) {
        const item = el("li", "agent");
        item.dataset.agentId = String(agent.id);
        const head = el("div", "agent-head");
        const avatar = el("span", "avatar");
        if (agent.avatar_kind === "emoji") avatar.textContent = String(agent.avatar);
        else if (agent.avatar_kind === "url") avatar.append(el("img", null));
        else { avatar.textContent = "·"; avatar.dataset.kind = "none"; }
        if (agent.avatar_kind === "url") {
          const img = avatar.querySelector("img");
          img.src = String(agent.avatar);
          img.alt = `${agent.id} avatar`;
          img.loading = "lazy";
        }
        head.append(avatar, el("strong", null, String(agent.display_name ?? agent.id)), el("code", null, String(agent.model ?? "")));
        item.append(head);
        const meta = el("div", "agent-meta");
        const persona = fieldState(agent.persona);
        const skills = fieldState(agent.skills);
        meta.append(
          el("span", "tag", persona.text),
          el("span", "tag", skills.text),
          ...(Array.isArray(agent.tags) ? agent.tags.map((tag) => el("span", "tag", String(tag))) : []),
        );
        item.append(meta);
        ul.append(item);
      }
      section.append(ul);
      agentsEl.append(section);
    }
  }

  async function loadAgents() {
    const { status, payload } = await api("/api/v1/agents.list");
    if (status !== 200) { console.log(`[agents] ${status}`); return; }
    renderAgents(payload.agents ?? []);
  }

  // ---------- Sessions ----------

  function renderSessions(list) {
    sessionsEl.replaceChildren();
    const partitions = partitionSessions(list);
    const groups = [
      ["active", "运行中", partitions.active],
      ["fork", "Fork 运行中", partitions.fork],
      ["archived", "归档", partitions.archived],
    ];
    for (const [id, label, items] of groups) {
      const group = el("li", "partition");
      group.dataset.partition = id;
      group.append(el("h3", null, `${label}（${items.length}）`));
      if (items.length === 0) group.append(el("p", "empty", "无"));
      // 分区本身是 <li>，会话行另包一层 <ul>：<li> 不得直接嵌 <li>。
      const rows = el("ul", "session-rows");
      for (const entry of items) {
        const li = el("li", "session");
        li.dataset.key = entry.session_key ?? entry.key;
        li.dataset.status = entry.status ?? "";
        li.dataset.kind = entry.kind ?? "";
        li.setAttribute("aria-selected", String(li.dataset.key === selected));
        li.append(el("span", "key", li.dataset.key), el("span", "meta", [entry.agent_id, entry.kind, entry.status].filter(Boolean).join(" · ")));
        li.addEventListener("click", () => selectSession(li.dataset.key, li.dataset.status));
        rows.append(li);
      }
      group.append(rows);
      sessionsEl.append(group);
    }
  }

  async function loadSessions() {
    const { status, payload } = await api("/api/v1/sessions.list", { params: { status: "active,dormant,archived" } });
    if (status === 401) { setStatus("需要 token", "error"); return; }
    if (status !== 200) { setStatus(`sessions.list ${status}`, "error"); return; }
    setStatus("已连接", "ok");
    const list = payload.entries ?? [];
    renderSessions(list);
    renderForks(list);
    if (selected === null && list.length > 0) {
      await selectSession(list[0].session_key, list[0].status);
    }
  }

  async function selectSession(key, sessionStatus) {
    selected = key;
    cursor = null;
    entries.length = 0;
    transcriptEl.replaceChildren();
    for (const li of sessionsEl.querySelectorAll("li[data-key]")) {
      li.setAttribute("aria-selected", String(li.dataset.key === key));
    }
    updateComposerState();
    stopPoll();
    activeSubmission = null;
    renderSubmission();
    if (isTuiSession(key)) {
      // 刷新恢复：先按持久快照找回，再以服务端状态为准。
      const restored = await tracker.restore(key);
      if (restored) {
        activeSubmission = restored;
        renderSubmission();
        if (!submissionView(restored.status).terminal) schedulePoll();
      }
    }
    await reconcileSession(sessionStatus === "archived");
  }

  // 对账：先拉持久快照，再按 after_cursor 补增量；归档会话拒绝游标，只能整份回放。
  async function reconcileSession(archived, afterCursor = cursor) {
    const params = { session_key: selected };
    if (!archived) {
      // 首屏与续页统一按 PAGE_SIZE 取一页；归档回放忽略 limit，整份返回。
      params.limit = PAGE_SIZE;
      if (afterCursor !== null && afterCursor !== undefined) params.after_cursor = afterCursor;
    }
    const { status, payload, } = await api("/api/v1/sessions.read", { params });
    if (status === 400 && String(payload.error ?? "").includes("after_cursor")) {
      console.log("[reconcile] archived session rejects after_cursor; full replay");
      return reconcileSession(true, null);
    }
    if (status !== 200) {
      console.log(`[reconcile] sessions.read ${status}`);
      return { ok: false, status };
    }
    const incoming = payload.entries ?? [];
    for (const entry of incoming) {
      const value = typeof entry === "string" ? { content: entry } : entry;
      if (value.cursor !== undefined && value.cursor !== null) cursor = value.cursor;
      entries.push(value);
    }
    renderTranscript(archived);
    // 分页按钮：只有服务端明确 has_more 且游标有效时出现（归档恒隐藏）。
    const moreButton = byId("load-more");
    if (moreButton) {
      moreButton.hidden = archived || String(payload.has_more ?? "") !== "true" || cursor === null;
    }
    return { ok: true, appended: incoming.length, cursor, hasMore: String(payload.has_more ?? "") === "true" };
  }

  function renderTranscript(archived) {
    const { visible, dropped } = windowed(entries);
    transcriptEl.replaceChildren();
    for (const entry of visible) {
      const line = typeof entry === "string" ? entry : (entry.content ?? entry.text ?? JSON.stringify(entry));
      transcriptEl.append(document.createTextNode(`${line}\n`));
    }
    transcriptMeta.textContent = [
      archived ? "归档只读 · 整份回放" : "可增量",
      `${entries.length} 条`,
      dropped > 0 ? `更早 ${dropped} 条未渲染` : "",
    ].filter(Boolean).join(" · ");
    transcriptEl.scrollTop = transcriptEl.scrollHeight;
  }

  async function loadMore() {
    if (cursor === null || selected === null) return;
    await reconcileSession(false, cursor);
  }

  // ---------- 对话提交与状态找回（M9.1-WP5） ----------

  function updateComposerState() {
    const tui = isTuiSession(selected);
    if (composerInput) composerInput.disabled = !tui || stopped;
    if (sendButton) sendButton.disabled = !tui || stopped;
    if (submitHint) {
      submitHint.textContent = tui
        ? "Enter 发送；打开状态只代表「已入 bus」，终态看准入状态"
        : "该会话不是 tui 本地会话（agent:<id>:local:tui:<peer>），不能提交";
    }
  }

  function renderSubmission() {
    if (!submitStatus) return;
    if (!activeSubmission) {
      submitStatus.textContent = "";
      submitStatus.dataset.tone = "";
      return;
    }
    const view = submissionView(activeSubmission.status, activeSubmission.reason);
    const detail = view.detail ? ` · ${view.detail}` : "";
    submitStatus.textContent = `${view.label}${detail}`;
    submitStatus.dataset.tone = view.tone;
    submitStatus.dataset.submissionId = activeSubmission.clientSubmissionId ?? "";
  }

  async function sendMessage(clientSubmissionId = null) {
    if (!isTuiSession(selected) || !composerInput) return;
    const content = composerInput.value.trim();
    if (content === "") return;
    if (sendButton) sendButton.disabled = true;
    try {
      const result = await tracker.submit(selected, content, clientSubmissionId);
      if (result.kind === "ok") {
        activeSubmission = result.record;
        composerInput.value = "";
        renderSubmission();
        schedulePoll();
      } else if (result.kind === "conflict") {
        // 同键不同文：如实呈现，不静默换键重发（换键等于二次入 bus）。
        activeSubmission = null;
        renderSubmission();
        if (submitStatus) {
          submitStatus.textContent = "client_submission_conflict · 同一提交键内容不同，未重发";
          submitStatus.dataset.tone = "error";
        }
      } else {
        activeSubmission = {
          clientSubmissionId: result.clientSubmissionId ?? null,
          sessionKey: selected,
          content,
          status: "error",
          reason: result.error,
        };
        renderSubmission();
        if (submitStatus) {
          submitStatus.textContent = `发送失败：${result.error}（可重试，复用同一提交键）`;
          submitStatus.dataset.tone = "error";
        }
      }
    } finally {
      if (sendButton) sendButton.disabled = false;
      updateComposerState();
    }
  }

  function stopPoll() {
    if (pollTimer) clearInterval(pollTimer);
    pollTimer = null;
  }

  // 状态找回：pending 期间每秒查一次提交状态；终态即停，并按持久快照对账转录。
  function schedulePoll() {
    stopPoll();
    if (!activeSubmission) return;
    if (submissionView(activeSubmission.status).terminal) return;
    pollTimer = setInterval(async () => {
      const current = activeSubmission;
      if (!current) { stopPoll(); return; }
      const next = await tracker.refresh(current);
      if (!next) { stopPoll(); return; }
      activeSubmission = next;
      renderSubmission();
      if (submissionView(next.status).terminal) {
        stopPoll();
        await reconcileSession(false);
      }
    }, 1000);
  }

  // SSE 只作低延迟提示：`event.tui.admission` 到达时立即更新，权威仍是查询。
  function applyAdmission(payload) {
    if (!activeSubmission) return;
    if (String(payload?.client_submission_id ?? "") !== String(activeSubmission.clientSubmissionId ?? "")) return;
    activeSubmission = { ...activeSubmission, status: String(payload.status ?? activeSubmission.status), reason: payload.reason ?? null };
    renderSubmission();
    if (submissionView(activeSubmission.status).terminal) {
      stopPoll();
      void reconcileSession(false);
    }
  }

  async function onSend() {
    const content = composerInput ? composerInput.value.trim() : "";
    const reuse = activeSubmission && activeSubmission.status === "error" && activeSubmission.content === content
      ? activeSubmission.clientSubmissionId
      : null;
    await sendMessage(reuse);
  }

  // ---------- Fork-Join ----------

  function renderForks(list) {
    forkEl.replaceChildren();
    const branches = forkBranches(list);
    let shown = 0;
    for (const { root, branches: children } of branches) {
      if (children.length === 0) continue;
      const item = el("li", "fork-root");
      item.dataset.root = root.session_key;
      item.append(el("strong", null, root.session_key));
      const ul = el("ul", "fork-children");
      for (const child of children) {
        shown += 1;
        const li = el("li", "fork-child");
        li.dataset.key = child.session_key;
        li.append(el("span", null, child.session_key), el("span", "meta", `${child.status} · ${child.last_active_at ?? ""}`));
        ul.append(li);
      }
      item.append(ul);
      forkEl.append(item);
    }
    if (shown === 0) forkEl.append(el("li", "empty", "没有 fork 关系"));
  }

  // ---------- Approvals ----------

  function renderApprovals(pending) {
    approvalsEl.replaceChildren();
    if (!pending || pending.length === 0) {
      approvalsEl.append(el("li", "empty", "没有待决审批"));
      return;
    }
    for (const item of pending) {
      const li = el("li", "approval");
      li.dataset.id = String(item.id);
      li.dataset.denyOnly = String(item.deny_only === true);
      li.append(el("strong", null, String(item.tool)), el("code", null, String(item.args ?? "")));
      const actions = el("div", "actions");
      for (const action of approvalActions(item)) {
        const button = el("button", `action-${action}`, action === "deny" ? "拒绝" : "批准");
        button.type = "button";
        button.dataset.action = action;
        button.addEventListener("click", () => decideApproval(item, action));
        actions.append(button);
      }
      li.append(actions);
      approvalsEl.append(li);
    }
  }

  async function decideApproval(item, action) {
    if (!approvalActions(item).includes(action)) {
      console.log(`[approvals] ${action} not allowed for ${item.id}`);
      return;
    }
    const path = action === "approve" ? "/api/v1/approvals.approve" : "/api/v1/approvals.deny";
    const { status, payload } = await api(path, { method: "POST", body: { id: item.id } });
    if (status !== 200) { setStatus(`审批 ${action} 失败 ${status}`, "error"); return; }
    console.log(`[approvals] ${action} ${item.id} ${JSON.stringify(payload).slice(0, 120)}`);
    await loadApprovals();
  }

  async function loadApprovals() {
    const { status, payload } = await api("/api/v1/approvals.pending");
    if (status !== 200) { console.log(`[approvals] ${status}`); return; }
    renderApprovals(payload.pending ?? []);
  }

  // ---------- 事件流 ----------

  async function reconcile() {
    if (stopped) return { ok: false };
    const archived = sessionsEl.querySelector(`li[data-key="${CSS.escape(selected ?? "")}"]`)?.dataset.status === "archived";
    const result = await reconcileSession(archived);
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
      for (const raw of parsed.events) appendEvent(raw);
      if (parsed.events.length > 0) {
        await reconcile();
        await loadApprovals();
      }
    }
  }

  function appendEvent(raw) {
    const li = el("li");
    let text = raw;
    try {
      const parsed = JSON.parse(raw);
      if (parsed.type === "event.tui.admission") applyAdmission(parsed.payload ?? {});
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

  byId("load-more")?.addEventListener("click", () => loadMore());
  sendButton?.addEventListener("click", () => onSend());
  composerInput?.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.shiftKey) {
      event.preventDefault();
      onSend();
    }
  });
  updateComposerState();

  tokenForm.addEventListener("submit", async (event) => {
    event.preventDefault();
    token = tokenInput.value.trim();
    tokenInput.value = "";
    setStatus(token ? "校验中" : "未连接", token ? "retry" : "idle");
    await Promise.all([loadSessions(), loadAgents(), loadApprovals()]);
    if (!stopped) eventLoop();
  });

  return {
    start: async () => { await Promise.all([loadSessions(), loadAgents(), loadApprovals()]); },
    stop: () => { stopped = true; skeleton.stop(); },
  };
}

if (typeof document !== "undefined") {
  createPanel(document).start();
}
