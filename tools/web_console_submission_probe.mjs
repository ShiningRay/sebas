// 对话提交状态机探针（M9.1-WP5 #681）。
//
// 不启浏览器：直接 import 面板导出的 SubmissionTracker / submissionView /
// isTuiSession，用一个实现服务端语义的假 api 驱动。断言的是四条验收：
// ok 只表示「已入 bus」、同键同文幂等、同键不同文报 client_submission_conflict、
// 刷新后按持久快照找回。退出码非 0 即失败。
import { SubmissionTracker, isTuiSession, submissionView, PENDING_STORAGE_PREFIX } from "../src/admin/web/static/app.js";

const checks = [];
function check(name, pass, detail = "") {
  checks.push({ name, pass: Boolean(pass), detail });
  console.log(`${pass ? "PASS" : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
}

function view(row) {
  return {
    event_id: `tui:operator:${row.id}`,
    client_submission_id: row.id,
    session_key: row.session_key,
    status: row.status,
    reason: row.reason,
  };
}

// 假服务端：只实现 tui.input 的幂等三件套与 tui.submissions.get。
function fakeServer() {
  const rows = new Map();
  const api = async (path, { method = "GET", params = null, body = null } = {}) => {
    if (path === "/api/v1/tui.input") {
      const id = body.client_submission_id;
      const content = body.content;
      const sessionKey = body.session_key;
      const existing = rows.get(id);
      if (existing) {
        if (existing.content !== content) {
          return { status: 400, payload: { ok: false, error: "client_submission_conflict" } };
        }
        return { status: 200, payload: { ok: true, payload: view(existing) } };
      }
      const row = { id, content, session_key: sessionKey, status: "pending", reason: null };
      rows.set(id, row);
      return { status: 200, payload: { ok: true, payload: view(row) } };
    }
    if (path === "/api/v1/tui.submissions.get") {
      const row = rows.get(params.client_submission_id);
      if (!row) return { status: 400, payload: { ok: false, error: "tui submission not found" } };
      return { status: 200, payload: { ok: true, payload: view(row) } };
    }
    throw new Error(`unexpected path ${path}`);
  };
  return { api, rows };
}

function fakeStorage() {
  const map = new Map();
  return {
    getItem: (key) => (map.has(key) ? map.get(key) : null),
    setItem: (key, value) => map.set(key, String(value)),
    removeItem: (key) => map.delete(key),
    size: () => map.size,
  };
}

const TUI_SESSION = "agent:ops:local:tui:operator";

check("tui 会话文法：五段通过", isTuiSession(TUI_SESSION) === true);
check("tui 会话文法：非 tui 键拒绝", isTuiSession("agent:ops:local:email:operator") === false);
check("pending 不是完成态", submissionView("pending").label === "已入 bus" && submissionView("pending").terminal === false);
check("admitted 是完成态", submissionView("admitted").terminal === true);
check("rejected 带原因与错误色", submissionView("rejected", "duplicate_input").terminal && submissionView("rejected", "x").tone === "error");

const server = fakeServer();
const storage = fakeStorage();
const tracker = new SubmissionTracker({ api: server.api, storage });

// 1. 首次发送：200 只代表已入 bus
const first = await tracker.submit(TUI_SESSION, "你好");
check("首次提交返回 pending（已入 bus）", first.kind === "ok" && first.record.status === "pending");
const submissionId = first.record.clientSubmissionId;
check("服务端只有一条提交记录", server.rows.size === 1);
check("待决快照落盘（刷新可找回）", storage.getItem(PENDING_STORAGE_PREFIX + TUI_SESSION) !== null);

// 2. 同键同文重发：返回既有状态，不二次入 bus
const resend = await tracker.submit(TUI_SESSION, "你好", submissionId);
check("同键同文重发返回既有状态", resend.kind === "ok" && resend.record.status === "pending");
check("同键同文没有新增记录", server.rows.size === 1);

// 3. 同键不同文：client_submission_conflict 且记录不变
const conflict = await tracker.submit(TUI_SESSION, "不一样的正文", submissionId);
check("同键不同文报 client_submission_conflict", conflict.kind === "conflict" && conflict.error.includes("client_submission_conflict"));
check("冲突不新增记录", server.rows.size === 1);

// 4. 状态找回：admission 终态以查询为准
server.rows.get(submissionId).status = "admitted";
const admitted = await tracker.refresh({ clientSubmissionId: submissionId, sessionKey: TUI_SESSION, content: "你好", status: "pending", reason: null });
check("查询拿到 admitted 终态", admitted.status === "admitted" && submissionView(admitted.status).terminal);
check("终态后清掉待决快照", storage.getItem(PENDING_STORAGE_PREFIX + TUI_SESSION) === null);

// 5. 刷新恢复：pending 期间从快照找回并刷新为服务端状态
const second = await tracker.submit(TUI_SESSION, "第二条", null);
server.rows.get(second.record.clientSubmissionId).status = "handled";
const restored = await tracker.restore(TUI_SESSION);
check("刷新后按快照找回并刷新为 handled", restored !== null && restored.status === "handled" && restored.clientSubmissionId === second.record.clientSubmissionId);

// 6. 记录不存在：清掉本地快照，不伪造状态
const ghostStorage = fakeStorage();
ghostStorage.setItem(PENDING_STORAGE_PREFIX + TUI_SESSION, JSON.stringify({ clientSubmissionId: "web-ghost", sessionKey: TUI_SESSION, content: "x", status: "pending" }));
const ghostTracker = new SubmissionTracker({ api: server.api, storage: ghostStorage });
const ghost = await ghostTracker.restore(TUI_SESSION);
check("服务端查不到的提交不伪造状态", ghost === null && ghostStorage.getItem(PENDING_STORAGE_PREFIX + TUI_SESSION) === null);

const failed = checks.filter((entry) => !entry.pass);
console.log(JSON.stringify({ checks: checks.length, failed: failed.length, results: checks }, null, 2));
if (failed.length > 0) process.exitCode = 1;
