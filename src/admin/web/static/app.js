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

// 外部会话分组（M11-WP5 #931，契约 external-conversation-session-model.md §4.7）：
// Agent → 账号 → 渠道 → 私聊 / 群聊。只收 source 非 null 的条目；source: null
// （internal / hooks / fork 等）留在既有三分区，不进分组视图。
export const CHANNEL_LABELS = {
  lark: "飞书",
  slack: "Slack",
  telegram: "Telegram",
  wecom: "企业微信",
  weixin: "微信",
  qqbot: "QQ",
  dingtalk: "钉钉",
  email: "邮箱",
  tui: "TUI",
};

export const CONVERSATION_LABELS = { p2p: "私聊", group: "群聊" };

export function conversationLabel(type) {
  return CONVERSATION_LABELS[String(type ?? "")] ?? "未知形态";
}

// 标题优先平台名称；未取到（null/空白）回退 conversation_id，不把空标题留给界面。
export function sourceDisplayTitle(source) {
  const title = typeof source?.title === "string" ? source.title.trim() : "";
  if (title !== "") return title;
  const id = String(source?.conversation_id ?? "").trim();
  return id !== "" ? id : "未知会话";
}

// 外部会话来源提示：如「来自 飞书·工作，Web 只读，请前往原渠道回复」。
export function sourceNotice(source) {
  const channel = String(source?.channel_type ?? "");
  const channelLabel = CHANNEL_LABELS[channel] ?? (channel || "未知渠道");
  const account = String(source?.account_name ?? "").trim() || String(source?.account_id ?? "").trim() || "未知账号";
  return `来自 ${channelLabel}·${account}，Web 只读，请前往原渠道回复`;
}

export function externalSessionView(entry) {
  const source = entry?.source ?? null;
  const last = entry?.last_message ?? null;
  return {
    key: String(entry?.session_key ?? ""),
    title: sourceDisplayTitle(source),
    conversationId: String(source?.conversation_id ?? ""),
    preview: typeof last?.preview === "string" ? last.preview : "",
    lastActiveAt: String(entry?.last_active_at ?? last?.at ?? ""),
    status: String(entry?.status ?? ""),
    notice: sourceNotice(source),
  };
}

// 层级分组纯函数：输入 sessions.list.entries，输出稳定的
// [{agent_id, accounts:[{account_id, account_name, channels:[{channel_type,
// channel_label, conversations:[{conversation_type, label, sessions}]}]}]}]。
// 私聊在前、群聊其次、未知形态最后（不把 unknown 伪装成私聊）。
export function groupExternalSessions(entries) {
  const agents = new Map();
  for (const entry of entries ?? []) {
    const source = entry?.source;
    if (!source || typeof source !== "object") continue;
    const agentId = String(entry?.agent_id ?? "unknown");
    const accountId = String(source.account_id ?? "unknown");
    const accountName = String(source.account_name ?? "").trim() || accountId;
    const channel = String(source.channel_type ?? "unknown");
    const type = String(source.conversation_type ?? "unknown");
    if (!agents.has(agentId)) agents.set(agentId, { agent_id: agentId, accounts: new Map() });
    const agent = agents.get(agentId);
    const accountKey = `${accountId}\u0000${accountName}`;
    if (!agent.accounts.has(accountKey)) {
      agent.accounts.set(accountKey, { account_id: accountId, account_name: accountName, channels: new Map() });
    }
    const account = agent.accounts.get(accountKey);
    if (!account.channels.has(channel)) {
      account.channels.set(channel, { channel_type: channel, conversations: new Map() });
    }
    const channelGroup = account.channels.get(channel);
    if (!channelGroup.conversations.has(type)) {
      channelGroup.conversations.set(type, {
        conversation_type: type,
        label: conversationLabel(type),
        sessions: [],
      });
    }
    channelGroup.conversations.get(type).sessions.push(entry);
  }
  const typeOrder = (type) => (type === "p2p" ? 0 : type === "group" ? 1 : 2);
  return [...agents.values()]
    .sort((a, b) => a.agent_id.localeCompare(b.agent_id))
    .map((agent) => ({
      agent_id: agent.agent_id,
      accounts: [...agent.accounts.values()]
        .sort((a, b) => a.account_name.localeCompare(b.account_name) || a.account_id.localeCompare(b.account_id))
        .map((account) => ({
          account_id: account.account_id,
          account_name: account.account_name,
          channels: [...account.channels.values()]
            .sort((a, b) => a.channel_type.localeCompare(b.channel_type))
            .map((channel) => ({
              channel_type: channel.channel_type,
              channel_label: CHANNEL_LABELS[channel.channel_type] ?? channel.channel_type,
              conversations: [...channel.conversations.values()]
                .sort((a, b) => typeOrder(a.conversation_type) - typeOrder(b.conversation_type) ||
                  a.conversation_type.localeCompare(b.conversation_type)),
            })),
        })),
    }));
}

// 转录行：群聊用户消息前缀发送者显示名（display_name → sender_id → 未知发送者）；
// Agent 消息保留 Agent 身份（`Agent:` 前缀），非群聊/无来源条目保持原文。
export function transcriptLine(entry) {
  const value = typeof entry === "string" ? { content: entry } : (entry ?? {});
  const content = String(value.content ?? value.text ?? JSON.stringify(value));
  const source = value.source && typeof value.source === "object" ? value.source : null;
  if (!source || String(source.conversation_type ?? "") !== "group") return content;
  const role = String(value.role ?? "");
  if (role === "assistant" || role === "agent") return `Agent: ${content}`;
  if (role !== "" && role !== "user") return content;
  const sender = value.sender && typeof value.sender === "object" ? value.sender : {};
  const name = String(sender.display_name ?? "").trim() ||
    String(sender.id ?? "").trim() ||
    String(source.sender_id ?? "").trim() ||
    "未知发送者";
  return `${name}: ${content}`;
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

// 写路径（M9.1-WP6 #682）：编辑补丁只收显式改动字段；`agent_id` 进补丁即拒
// （后端 `AgentAdmin#update` 同样拒绝，前端只是不生成非法请求）。
export const AGENT_EDIT_FIELDS = ["display_name", "model", "tags", "persona_file"];

// model 目录按 "provider/model" 的 provider 段分组；无斜杠的归入「其它」。
export function modelGroups(models) {
  const groups = new Map();
  for (const model of models ?? []) {
    const text = String(model ?? "").trim();
    if (text === "") continue;
    const slash = text.indexOf("/");
    const provider = slash > 0 ? text.slice(0, slash) : "其它";
    if (!groups.has(provider)) groups.set(provider, new Set());
    groups.get(provider).add(text);
  }
  return [...groups.entries()]
    .map(([provider, set]) => ({ provider, models: [...set].sort((a, b) => a.localeCompare(b)) }))
    .sort((a, b) => a.provider.localeCompare(b.provider));
}

export function agentPatch(original, form) {
  if (String(form?.agent_id ?? "") !== String(original?.id ?? "")) {
    return { error: "agent_id 不可修改；需要新身份请用新建 Agent" };
  }
  const patch = {};
  if (form.display_name !== undefined && form.display_name !== (original?.display_name ?? "")) {
    patch.display_name = form.display_name;
  }
  if (form.model !== undefined && form.model !== (original?.model ?? "")) {
    patch.model = form.model;
  }
  if (form.tags !== undefined) {
    const next = String(form.tags).split(",").map((tag) => tag.trim()).filter(Boolean);
    const before = (original?.tags ?? []).map(String);
    if (next.join("\u0000") !== before.join("\u0000")) patch.tags = next;
  }
  if (form.persona_file !== undefined && String(form.persona_file).trim() !== "") {
    patch.persona_file = String(form.persona_file).trim();
  }
  const unknown = Object.keys(patch).filter((key) => !AGENT_EDIT_FIELDS.includes(key));
  if (unknown.length > 0) return { error: `不可编辑字段：${unknown.join(", ")}` };
  return Object.keys(patch).length === 0 ? { error: "没有需要保存的改动" } : { patch };
}

// `today.view` 的载荷按 TodayView 语义分三组：current（今日固定）/ tasks / inbox。
// 面板只呈现这三组；projections / risks / external_* 留给后续切片，不在本包硬塞。
export function todaySections(payload) {
  const pick = (value) => (Array.isArray(value) ? value : []);
  return [
    { key: "current", label: "今日固定", items: pick(payload?.current) },
    { key: "tasks", label: "任务", items: pick(payload?.tasks) },
    { key: "inbox", label: "收件箱", items: pick(payload?.inbox) },
  ].filter((section) => section.items.length > 0);
}

// Today 日终四操作：与 `today.dayend` 接受的 op 集合一致；终态不再给动作。
export function todayActions(state) {
  const value = String(state ?? "");
  if (value === "completed" || value === "cancelled") return [];
  return ["complete", "reschedule", "narrow", "to_inbox"];
}

// 服务端错误原文：优先 error 字段，其次 message，最后状态码；不吞错、不编造。
export function serverErrorText(status, payload) {
  const text = payload && (payload.error ?? payload.message);
  if (typeof text === "string" && text.trim() !== "") return text;
  return `HTTP ${status}`;
}

export function approvalRequest(action, id) {
  const path = action === "approve" ? "/api/v1/approvals.approve" : "/api/v1/approvals.deny";
  return { path, body: { id: String(id) } };
}

export const TODAY_LABELS = {
  complete: "完成",
  reschedule: "改期",
  narrow: "收窄",
  to_inbox: "退回收件箱",
};

// 只呈现一级 fork：根会话（非 fork_child）+ 其一级 fork_child；不递归展开，
// 二级 fork 不出现在本视图（由会话列表承载）。
// `sessions.list` 的条目不含父会话键（payload 无 fork_id），一级归属只能按
// agent_id 归组——同一 agent 的 fork 子会话挂到该 agent 的根会话下。
// onboarding.begin 请求体：agent_id 留空时省略该键（由后端按 multi→main / solo→唯一 agent 解析），
// 不能把空输入改写成 "main"，否则自定义 id 的 solo 配置会在 Landing 校验失败。
export function onboardingBeginBody(channel, accountId, agentInput) {
  const body = { channel, account_id: accountId };
  if (agentInput) body.agent_id = agentInput;
  return body;
}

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
  const sessionGroupsEl = byId("session-groups");
  const transcriptEl = byId("transcript");
  const eventsEl = byId("events");
  const agentsEl = byId("agents");
  const forkEl = byId("forks");
  const approvalsEl = byId("approvals");
  const agentForm = byId("agent-form");
  const agentFormTitle = byId("agent-form-title");
  const agentIdInput = byId("agent-id");
  const agentTemplateInput = byId("agent-template");
  const agentDisplayNameInput = byId("agent-display-name");
  const agentModelSelect = byId("agent-model");
  const agentModelCustom = byId("agent-model-custom");
  const agentTagsInput = byId("agent-tags");
  const agentPersonaInput = byId("agent-persona-file");
  const agentFormError = byId("agent-form-error");
  const agentResetButton = byId("agent-reset");
  const todayEl = byId("today");
  const todayMeta = byId("today-meta");
  const transcriptMeta = byId("transcript-meta");
  const composerInput = byId("composer");
  const sendButton = byId("send");
  const submitStatus = byId("submit-status");
  const submitHint = byId("submit-hint");

  let token = ""; // 只存内存
  let selected = null;
  let selectedEntry = null;
  let sessionEntries = [];
  let cursor = null;
  let stopped = false;
  const entries = []; // 当前会话已加载的转录条目（windowed 渲染）
  // 提交状态机（M9.1-WP5）：token 不落盘，快照只存幂等键与状态。
  const tracker = new SubmissionTracker({ api, storage: safeSessionStorage() });
  let activeSubmission = null; // { clientSubmissionId, sessionKey, content, status, reason }
  let pollTimer = null;
  // 写路径状态（M9.1-WP6）：编辑草稿与创建草稿共用同一表单；失败不清空输入。
  let agentsCache = [];
  let editingAgentId = null; // null = 新建模式
  let agentDraft = null;     // 失败后保留的表单值（重新渲染不清空）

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
        const edit = el("button", "agent-edit", "编辑");
        edit.type = "button";
        edit.addEventListener("click", () => startEditAgent(agent));
        item.append(edit);
        ul.append(item);
      }
      section.append(ul);
      agentsEl.append(section);
    }
  }

  async function loadAgents() {
    const { status, payload } = await api("/api/v1/agents.list");
    if (status !== 200) { console.log(`[agents] ${status}`); return; }
    agentsCache = payload.agents ?? [];
    renderAgents(agentsCache);
    renderModelOptions();
  }

  // ---------- Agents 写路径（M9.1-WP6 #682） ----------

  function renderModelOptions() {
    if (!agentModelSelect) return;
    const selected = agentModelSelect.value;
    agentModelSelect.replaceChildren(el("option", null, "（沿用模板）"), el("option", null, "自定义…"));
    agentModelSelect.firstElementChild.value = "";
    agentModelSelect.lastElementChild.value = "__custom__";
    for (const group of modelGroups(agentsCache.map((agent) => agent.model))) {
      const optgroup = el("optgroup");
      optgroup.label = group.provider;
      for (const model of group.models) {
        const option = el("option", null, model);
        option.value = model;
        optgroup.append(option);
      }
      agentModelSelect.append(optgroup);
    }
    if (selected && [...agentModelSelect.options].some((option) => option.value === selected)) {
      agentModelSelect.value = selected;
    }
    syncModelCustom();
  }

  function syncModelCustom() {
    if (!agentModelCustom) return;
    const custom = agentModelSelect?.value === "__custom__";
    agentModelCustom.hidden = !custom;
    agentModelCustom.disabled = !custom;
  }

  function agentFormValues() {
    return {
      agent_id: agentIdInput?.value.trim() ?? "",
      template: agentTemplateInput?.value ?? "",
      display_name: agentDisplayNameInput?.value.trim() ?? "",
      model: agentModelSelect?.value === "__custom__"
        ? (agentModelCustom?.value.trim() ?? "")
        : (agentModelSelect?.value ?? ""),
      tags: agentTagsInput?.value ?? "",
      persona_file: agentPersonaInput?.value.trim() ?? "",
    };
  }

  function fillAgentForm(values) {
    if (!values) return;
    if (agentIdInput) agentIdInput.value = values.agent_id ?? "";
    if (agentDisplayNameInput) agentDisplayNameInput.value = values.display_name ?? "";
    if (agentTagsInput) agentTagsInput.value = values.tags ?? "";
    if (agentPersonaInput) agentPersonaInput.value = values.persona_file ?? "";
    if (agentModelSelect) {
      const model = values.model ?? "";
      const known = [...agentModelSelect.options].some((option) => option.value === model);
      if (model !== "" && !known) {
        agentModelSelect.value = "__custom__";
        if (agentModelCustom) agentModelCustom.value = model;
      } else {
        agentModelSelect.value = model;
      }
      syncModelCustom();
    }
  }

  function startEditAgent(agent) {
    editingAgentId = String(agent?.id ?? "");
    agentDraft = null;
    if (agentFormTitle) agentFormTitle.textContent = `编辑 Agent · ${editingAgentId}`;
    if (agentTemplateInput) { agentTemplateInput.disabled = true; agentTemplateInput.value = ""; }
    if (agentIdInput) agentIdInput.readOnly = true;
    if (agentPersonaInput) { agentPersonaInput.disabled = false; }
    if (agentFormError) agentFormError.textContent = "";
    fillAgentForm({
      agent_id: editingAgentId,
      display_name: agent?.display_name ?? "",
      model: agent?.model ?? "",
      tags: (agent?.tags ?? []).join(", "),
      persona_file: "",
    });
  }

  function startCreateAgent() {
    editingAgentId = null;
    agentDraft = agentDraft ?? null;
    if (agentFormTitle) agentFormTitle.textContent = "新建 Agent";
    if (agentTemplateInput) agentTemplateInput.disabled = false;
    if (agentIdInput) { agentIdInput.readOnly = false; agentIdInput.value = ""; }
    // 新建接口只收模板 + display_name/model/tags（persona 走创建后的编辑态），
    // 这里禁用输入而不是把文件名当正文静默写进 SOUL.md。
    if (agentPersonaInput) { agentPersonaInput.disabled = true; agentPersonaInput.value = ""; }
    if (agentFormError) agentFormError.textContent = "";
    fillAgentForm(agentDraft ?? { agent_id: "", display_name: "", model: "", tags: "", persona_file: "" });
  }

  async function loadTemplates() {
    if (!agentTemplateInput) return;
    const { status, payload } = await api("/api/v1/templates.list");
    if (status !== 200) return;
    agentTemplateInput.replaceChildren(el("option", null, "（选择模板）"));
    agentTemplateInput.firstElementChild.value = "";
    for (const id of payload.templates ?? []) {
      const option = el("option", null, String(id));
      option.value = String(id);
      agentTemplateInput.append(option);
    }
  }

  async function submitAgentForm() {
    if (!agentForm) return;
    const values = agentFormValues();
    agentDraft = values; // 失败后保留草稿（不清空、不重置焦点）
    if (agentFormError) agentFormError.textContent = "";
    let path = "";
    let body = null;
    if (editingAgentId === null) {
      if (values.agent_id === "" || values.template === "") {
        if (agentFormError) agentFormError.textContent = "agent_id 与模板都必填";
        return;
      }
      path = "/api/v1/agents.create";
      body = { agent_id: values.agent_id, template: values.template };
      if (values.display_name !== "") body.display_name = values.display_name;
      if (values.model !== "") body.model = values.model;
      if (values.tags.trim() !== "") body.tags = values.tags.split(",").map((tag) => tag.trim()).filter(Boolean);
    } else {
      const original = agentsCache.find((agent) => String(agent.id) === editingAgentId);
      const built = agentPatch(original ?? { id: editingAgentId }, values);
      if (built.error) { if (agentFormError) agentFormError.textContent = built.error; return; }
      path = "/api/v1/agents.update";
      body = { agent_id: editingAgentId, patch: built.patch };
    }
    const { status, payload } = await api(path, { method: "POST", body });
    if (status !== 200) {
      // 服务端原文回显；表单保留用户输入（StatusCode 400/404/501 都走这里）。
      if (agentFormError) agentFormError.textContent = serverErrorText(status, payload);
      return;
    }
    agentDraft = null;
    await loadAgents();
    const savedId = String(payload?.agent_id ?? values.agent_id);
    const saved = agentsCache.find((agent) => String(agent.id) === savedId);
    if (saved) startEditAgent(saved);
    else startCreateAgent();
    if (agentFormError) agentFormError.textContent = editingAgentId === null ? `已创建 ${savedId}` : `已保存 ${savedId}`;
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

  // 外部会话分组视图（M11-WP5 #931）：Agent → 账号 → 渠道 → 私聊 / 群聊。
  // 只呈现 source 非 null 的条目；三分区仍保留全部会话作为运维/搜索/归档入口。
  function renderSessionGroups(list) {
    if (!sessionGroupsEl) return;
    sessionGroupsEl.replaceChildren();
    const groups = groupExternalSessions(list);
    if (groups.length === 0) {
      sessionGroupsEl.append(el("p", "empty", "暂无外部渠道会话"));
      return;
    }
    for (const agent of groups) {
      const agentBlock = el("section", "session-group-agent");
      agentBlock.dataset.agentId = agent.agent_id;
      agentBlock.append(el("h3", null, `Agent · ${agent.agent_id}`));
      for (const account of agent.accounts) {
        const accountBlock = el("div", "session-group-account");
        accountBlock.dataset.accountId = account.account_id;
        accountBlock.append(el("h4", null, `${account.account_name}（${account.account_id}）`));
        for (const channel of account.channels) {
          const channelBlock = el("div", "session-group-channel");
          channelBlock.dataset.channel = channel.channel_type;
          channelBlock.append(el("h5", null, channel.channel_label));
          for (const conversation of channel.conversations) {
            const conversationBlock = el("div", "session-group-conversation");
            conversationBlock.dataset.conversationType = conversation.conversation_type;
            conversationBlock.append(el("h6", null, `${conversation.label}（${conversation.sessions.length}）`));
            const rows = el("ul", "external-session-rows");
            for (const entry of conversation.sessions) {
              const view = externalSessionView(entry);
              const li = el("li", "external-session");
              li.dataset.key = view.key;
              li.dataset.status = view.status;
              li.dataset.conversationType = conversation.conversation_type;
              li.setAttribute("aria-selected", String(view.key === selected));
              li.append(
                el("span", "title", view.title),
                el("span", "meta", [view.status, view.lastActiveAt].filter(Boolean).join(" · ")),
                el("span", "last-message", view.preview || "无消息"),
                el("span", "source-notice", view.notice),
              );
              const details = el("details", "session-detail");
              details.append(el("summary", null, "详情"), el("code", null, view.key));
              li.append(details);
              li.addEventListener("click", () => selectSession(li.dataset.key, li.dataset.status));
              rows.append(li);
            }
            conversationBlock.append(rows);
            channelBlock.append(conversationBlock);
          }
          accountBlock.append(channelBlock);
        }
        agentBlock.append(accountBlock);
      }
      sessionGroupsEl.append(agentBlock);
    }
  }

  async function loadSessions() {
    const { status, payload } = await api("/api/v1/sessions.list", { params: { status: "active,dormant,archived" } });
    if (status === 401) { setStatus("需要 token", "error"); return; }
    if (status !== 200) { setStatus(`sessions.list ${status}`, "error"); return; }
    setStatus("已连接", "ok");
    const list = payload.entries ?? [];
    sessionEntries = list;
    selectedEntry = list.find((entry) => entry.session_key === selected) ?? null;
    renderSessions(list);
    renderSessionGroups(list);
    renderForks(list);
    if (selected === null && list.length > 0) {
      await selectSession(list[0].session_key, list[0].status);
    } else {
      updateComposerState();
    }
  }

  async function selectSession(key, sessionStatus) {
    selected = key;
    selectedEntry = sessionEntries.find((entry) => entry.session_key === key) ?? null;
    cursor = null;
    entries.length = 0;
    transcriptEl.replaceChildren();
    for (const li of sessionsEl.querySelectorAll("li[data-key]")) {
      li.setAttribute("aria-selected", String(li.dataset.key === key));
    }
    for (const li of sessionGroupsEl?.querySelectorAll("li[data-key]") ?? []) {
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
      const line = transcriptLine(entry);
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
      if (tui) {
        submitHint.textContent = "Enter 发送；打开状态只代表「已入 bus」，终态看准入状态";
      } else if (selectedEntry?.source) {
        submitHint.textContent = `${sourceNotice(selectedEntry.source)}（composer 已禁用）`;
      } else {
        submitHint.textContent = "该会话不是 tui 本地会话（agent:<id>:local:tui:<peer>），不能提交";
      }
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

  // ---------- Today 日终（M9.1-WP6 #682） ----------

  async function loadToday() {
    if (!todayEl) return;
    const { status, payload } = await api("/api/v1/today.view");
    if (status !== 200) { console.log(`[today] ${status}`); return; }
    renderToday(payload);
  }

  function renderToday(payload) {
    todayEl.replaceChildren();
    const sections = todaySections(payload);
    const total = sections.reduce((sum, section) => sum + section.items.length, 0);
    if (todayMeta) {
      todayMeta.textContent = sections.map((section) => `${section.label} ${section.items.length}`).join(" · ") ||
        "今天没有待办承诺";
    }
    if (total === 0) {
      todayEl.append(el("li", "empty", "今天没有待办承诺"));
      return;
    }
    for (const section of sections) {
      const heading = el("li", "today-group", section.label);
      todayEl.append(heading);
      for (const item of section.items) {
        const li = el("li", "today-item");
        li.dataset.id = String(item.id);
        li.append(el("strong", null, String(item.outcome ?? item.id)),
          el("span", "meta", `${item.state ?? ""} · ${item.due_at ?? ""}`));
        const controls = el("div", "actions");
        const condition = el("input");
        condition.type = "text";
        condition.placeholder = "narrow 条件";
        condition.dataset.field = "completion_condition";
        const plannedAt = el("input");
        plannedAt.type = "datetime-local";
        plannedAt.dataset.field = "new_planned_at";
        for (const op of todayActions(item.state)) {
          const button = el("button", `action-${op}`, TODAY_LABELS[op] ?? op);
          button.type = "button";
          button.dataset.action = op;
          button.addEventListener("click", () => dayEnd(item.id, op, {
            completion_condition: condition.value.trim(),
            new_planned_at: plannedAt.value,
          }, li));
          controls.append(button);
        }
        const error = el("p", "today-error");
        error.setAttribute("role", "alert");
        controls.append(condition, plannedAt);
        li.append(controls, error);
        todayEl.append(li);
      }
    }
  }

  async function dayEnd(id, op, extra, row) {
    const errorEl = row?.querySelector(".today-error");
    if (errorEl) errorEl.textContent = "";
    const body = { id: String(id), op };
    if (op === "reschedule") {
      if (!extra.new_planned_at) { if (errorEl) errorEl.textContent = "改期需要 new_planned_at"; return; }
      body.new_planned_at = extra.new_planned_at;
    }
    if (op === "narrow") {
      if (!extra.completion_condition) { if (errorEl) errorEl.textContent = "收窄需要 completion_condition"; return; }
      body.completion_condition = extra.completion_condition;
    }
    const { status, payload } = await api("/api/v1/today.dayend", { method: "POST", body });
    if (status !== 200) {
      if (errorEl) errorEl.textContent = serverErrorText(status, payload);
      return;
    }
    await loadToday();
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
      const error = el("p", "approval-error");
      error.setAttribute("role", "alert");
      li.append(actions, error);
      approvalsEl.append(li);
    }
  }

  async function decideApproval(item, action) {
    if (!approvalActions(item).includes(action)) {
      console.log(`[approvals] ${action} not allowed for ${item.id}`);
      return;
    }
    const row = approvalsEl.querySelector(`li[data-id="${CSS.escape(String(item.id))}"]`);
    const errorEl = row?.querySelector(".approval-error");
    for (const button of row?.querySelectorAll("button.action-approve, button.action-deny") ?? []) {
      button.disabled = true;
    }
    if (errorEl) errorEl.textContent = "";
    try {
      const { path, body } = approvalRequest(action, item.id);
      const { status, payload } = await api(path, { method: "POST", body });
      if (status !== 200) {
        // 无待决 → 后端 404「no pending approval <id>」，原样回显，不静默成功。
        if (errorEl) errorEl.textContent = serverErrorText(status, payload);
        else setStatus(`审批 ${action} 失败 ${status}`, "error");
        return;
      }
      await loadApprovals();
    } finally {
      for (const button of row?.querySelectorAll("button.action-approve, button.action-deny") ?? []) {
        if (!approvalActions(item).includes(button.dataset.action)) continue;
        button.disabled = false;
      }
    }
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

  agentForm?.addEventListener("submit", (event) => {
    event.preventDefault();
    void submitAgentForm();
  });
  agentResetButton?.addEventListener("click", () => startCreateAgent());
  agentModelSelect?.addEventListener("change", () => syncModelCustom());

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
    await Promise.all([loadSessions(), loadAgents(), loadApprovals(), loadTemplates(), loadToday()]);
    if (!stopped) eventLoop();
  });

  return {
    start: async () => { await Promise.all([loadSessions(), loadAgents(), loadApprovals(), loadTemplates(), loadToday()]); },
    stop: () => { stopped = true; skeleton.stop(); },
  };
}

if (typeof document !== "undefined") {
  createPanel(document).start();
}

// ---- 渠道扫码 onboarding（M10.2-WP8 #882，契约 §4/§6.1）----
// attempt_id 只存本页内存；验证码在单次请求体里流转，本页不显示、不保存；
// 回执不回显 token/secret（服务端也不回传）。
if (typeof document !== "undefined") {
(function () {
  const onbForm = document.getElementById("onboarding-form");
  if (!onbForm) return;
  const verifyForm = document.getElementById("onboarding-verify-form");
  const actionsBox = document.getElementById("onb-actions");
  const output = document.getElementById("onb-output");
  const qrBox = document.getElementById("onb-qr");
  let attemptId = null;
  let pollTimer = null;

  function clearQr() {
    if (qrBox) qrBox.innerHTML = "";
  }

  // 用 begin 返回的 01 矩阵本地画 SVG 二维码（4 模块静区 + 白底）；坐标全为数值，不拼外部字符串。
  function renderQrSvg(matrix) {
    if (!qrBox) return;
    if (!Array.isArray(matrix) || matrix.length === 0 || !Array.isArray(matrix[0])) {
      clearQr();
      return;
    }
    const n = matrix.length;
    const pad = 4;
    const parts = [];
    for (let y = 0; y < n; y += 1) {
      const row = matrix[y];
      if (!Array.isArray(row) || row.length !== n) { clearQr(); return; }
      for (let x = 0; x < n; x += 1) {
        if (Number(row[x]) === 1) parts.push("M" + (x + pad) + " " + (y + pad) + "h1v1h-1z");
      }
    }
    const size = n + pad * 2;
    qrBox.innerHTML = parts.length
      ? '<svg viewBox="0 0 ' + size + ' ' + size + '" role="img" aria-label="扫码二维码" shape-rendering="crispEdges"><rect width="100%" height="100%" fill="#ffffff"/><path d="' + parts.join("") + '" fill="#000000"/></svg>'
      : "";
  }

  function render(lines) {
    output.textContent = lines.join("\n");
  }

  function stopPolling() {
    if (pollTimer) {
      clearTimeout(pollTimer);
      pollTimer = null;
    }
  }

  async function handlePollResult(attemptId, intervalMs, result) {
    if (!result.ok) {
      clearQr();
      render([`轮询失败（${result.status}）：${result.error && result.error.message ? result.error.message : "unknown"}`]);
      stopPolling();
      return;
    }
    const body = result.data || {};
    const status = body.status || "unknown";
    if (status === "waiting" || status === "slow_down") {
      const wait = (body.interval ? body.interval * 1000 : intervalMs);
      pollTimer = setTimeout(() => pollOnce(attemptId, intervalMs), wait);
      render([`状态：${status}（继续轮询）`, `attempt_id：${attemptId}`, "在平台上完成扫码/确认后此处会自动推进。"]);
      return;
    }
    if (status === "verification_required") {
      verifyForm.hidden = false;
      actionsBox.hidden = false;
      render([`状态：需要二次验证码（连错 ${body.verify_failure || 0}/${body.verify_max || 3}）。`, "输入验证码后点 verify。"]);
      return;
    }
    if (status === "overwrite_required") {
      const label = `${body.channel || "-"}/${body.account_id || "-"}`;
      const confirmed = typeof window.confirm === "function" &&
        window.confirm(`账号 ${label} 已存在且凭据不同，是否覆盖原有配置？`);
      if (!confirmed) {
        clearQr();
        verifyForm.hidden = true;
        actionsBox.hidden = false;
        render(["已取消覆盖，原账号保持不变。", `attempt_id：${attemptId}`]);
        return;
      }
      let overwritten;
      try {
        overwritten = await api("/api/v1/onboarding.poll", {
          method: "POST",
          body: { attempt_id: attemptId, overwrite: true },
        });
      } catch (err) {
        render([`覆盖请求失败：${err.message || err}`]);
        return;
      }
      return handlePollResult(attemptId, intervalMs, overwritten);
    }
    if (status === "authorized" || status === "accepted" || status === "unverified" || status === "duplicate") {
      clearQr();
      verifyForm.hidden = true;
      actionsBox.hidden = false;
      const lines = [`落地状态：${status}`, `渠道/账号：${body.channel || "-"}/${body.account_id || "-"}`, `ok：${body.ok}`, `message：${body.message || "-"}`];
      lines.push(`reload：${body.reload || "skipped"}（applied=运行态已生效；failed=配置已写盘但热更新未接受；skipped=未触发）`);
      if (body.reload === "failed" && Array.isArray(body.reload_errors) && body.reload_errors.length) {
        lines.push("reload_errors：");
        for (const item of body.reload_errors) lines.push(`  - ${item}`);
      }
      if (Array.isArray(body.restart_required) && body.restart_required.length) {
        lines.push(`需重启项：${body.restart_required.join(", ")}`);
      }
      render(lines);
      return;
    }
    // denied / expired / cancelled / failed 终态
    clearQr();
    verifyForm.hidden = true;
    actionsBox.hidden = false;
    render([`状态：${status}${body.message ? `（${body.message}）` : ""}`, "未写凭据或账号；可重新 begin。"]);
  }

  async function pollOnce(attemptId, intervalMs) {
    let result;
    try {
      result = await api("/api/v1/onboarding.poll", { method: "POST", body: { attempt_id: attemptId } });
    } catch (err) {
      render([`轮询失败：${err.message || err}`]);
      return;
    }
    return handlePollResult(attemptId, intervalMs, result);
  }

  onbForm.addEventListener("submit", async (event) => {
    event.preventDefault();
    stopPolling();
    clearQr();
    verifyForm.hidden = true;
    actionsBox.hidden = true;
    render(["begin 中…"]);
    const channel = document.getElementById("onb-channel").value;
    const accountId = document.getElementById("onb-account").value.trim();
    const agentInput = document.getElementById("onb-agent").value.trim();
    if (!accountId) {
      render(["account_id 必填"]);
      return;
    }
    let result;
    try {
      result = await api("/api/v1/onboarding.begin", {
        method: "POST",
        body: onboardingBeginBody(channel, accountId, agentInput),
      });
    } catch (err) {
      render([`begin 失败：${err.message || err}`]);
      return;
    }
    if (!result.ok) {
      const msg = result.error && result.error.message ? result.error.message : "unknown";
      render([`begin 失败（${result.status}）：${msg}`]);
      return;
    }
    const body = result.data || {};
    attemptId = body.attempt_id;
    renderQrSvg(body.qr_matrix);
    const qrHint = channel === "qqbot"
      ? "请用手机 QQ 扫描上方二维码并在手机上确认（绑定已有 QQ 机器人，AppID/AppSecret 自动落 vault，不上传第三方服务）。"
      : "请用手机扫描上方二维码确认，或复制下方链接到浏览器打开；轮询自动推进（URL 不写日志）。";
    const lines = [
      `attempt_id：${attemptId}`,
      qrHint,
      `verification_url：${body.verification_url || "-"}`,
    ];
    render(lines);
    pollOnce(attemptId, (body.interval || 3) * 1000);
  });

  verifyForm.addEventListener("submit", async (event) => {
    event.preventDefault();
    if (!attemptId) return;
    const code = document.getElementById("onb-code").value.trim();
    if (!code) return;
    let result;
    try {
      result = await api("/api/v1/onboarding.verify", { method: "POST", body: { attempt_id: attemptId, code } });
    } catch (err) {
      render([`verify 失败：${err.message || err}`]);
      return;
    }
    document.getElementById("onb-code").value = ""; // 验证码不回显不保存
    if (!result.ok) {
      const msg = result.error && result.error.message ? result.error.message : "unknown";
      render([`verify 失败（${result.status}）：${msg}`]);
      return;
    }
    const status = (result.data || {}).status;
    if (status === "verification_required") {
      render([`验证码被平台拒绝（连错 ${(result.data || {}).verify_failure}/${(result.data || {}).verify_max}），可重试或 cancel。`]);
      return;
    }
    if (status === "failed") {
      clearQr();
      verifyForm.hidden = true;
      render([`验证码连续错误达上限，会话已收口：${(result.data || {}).message || ""}`]);
      return;
    }
    render([`验证码受理，回到轮询（${status}）。`]);
    pollOnce(attemptId, 3000);
  });

  document.getElementById("onb-cancel").addEventListener("click", async () => {
    stopPolling();
    clearQr();
    verifyForm.hidden = true;
    if (!attemptId) return;
    try {
      await api("/api/v1/onboarding.cancel", { method: "POST", body: { attempt_id: attemptId } });
    } catch (_) {
      // 忽略 cancel 网络错误：会话过期同样收口。
    }
    render([`已取消：${attemptId}`]);
    attemptId = null;
  });
})();
}
