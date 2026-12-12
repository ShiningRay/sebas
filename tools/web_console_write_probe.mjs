// 管理台写路径探针（M9.1-WP6 #682）。
//
// 不启浏览器：直接 import 面板导出的纯函数，用与 Crystal 侧同一口径的输入驱动。
// 断言四条验收的可测部分：只提交显式改动的字段、agent_id 不可改、日终操作与
// 状态映射、失败错误取服务端原文。DOM 相关行为（失败保留草稿、行内报错）由
// `spec/admin/web_console_write_spec.cr` 的资产不变量断言覆盖——此处不重复造 DOM。
import {
  AGENT_EDIT_FIELDS,
  agentPatch,
  modelGroups,
  serverErrorText,
  todayActions,
  todaySections,
  approvalRequest,
} from "../src/admin/web/static/app.js";

const checks = [];
function check(name, pass, detail = "") {
  checks.push({ name, pass: Boolean(pass), detail });
  console.log(`${pass ? "PASS" : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
}

// 1) model 按 provider 分组：有斜杠的进各自组，没斜杠的进「其它」，组名有序。
{
  const groups = modelGroups(["openai/gpt-4o", "anthropic/claude", "openai/gpt-4", "gpt-local"]);
  const providers = groups.map((group) => group.provider);
  check("provider 分组齐全", providers.includes("openai") && providers.includes("anthropic") && providers.includes("其它"),
    providers.join(","));
  check("provider 顺序稳定", groups.map((group) => group.provider).join(",") ===
    [...groups.map((group) => group.provider)].sort((a, b) => a.localeCompare(b)).join(","),
    providers.join(","));
  const openai = groups.find((group) => group.provider === "openai");
  check("组内 model 有序", openai.models.join(",") === "openai/gpt-4,openai/gpt-4o", openai.models.join(","));
}

// 2) agentPatch 只收显式改动的字段；agent_id 变即拒；无改动即拒。
{
  const original = { id: "tpl", display_name: "Template", model: "openai/gpt-4", tags: ["seed"] };
  const unchanged = agentPatch(original, { agent_id: "tpl", display_name: "Template", model: "openai/gpt-4", tags: "seed" });
  check("无改动拒绝提交", Boolean(unchanged.error), unchanged.error ?? "");

  const renamed = agentPatch(original, { agent_id: "tpl", display_name: "Worker", model: "openai/gpt-4", tags: "seed" });
  check("只提交 display_name", !renamed.error && JSON.stringify(renamed.patch) === '{"display_name":"Worker"}',
    JSON.stringify(renamed.patch ?? renamed.error));

  const identity = agentPatch(original, { agent_id: "other", display_name: "Template", model: "openai/gpt-4", tags: "seed" });
  check("agent_id 改动被拒", Boolean(identity.error) && /agent_id/.test(identity.error), identity.error ?? "");

  const fields = AGENT_EDIT_FIELDS.join(",");
  check("显式字段集合固定", fields === "display_name,model,tags,persona_file", fields);
}

// 3) 失败原文：优先 error，其次 message，最后 HTTP 码。
{
  check("error 字段优先", serverErrorText(400, { error: "template is required" }) === "template is required");
  check("message 兜底", serverErrorText(500, { message: "boom" }) === "boom");
  check("空体回落到状态码", serverErrorText(502, {}) === "HTTP 502");
}

// 3.5) today.view 载荷分三组：current / tasks / inbox；空组不渲染。
{
  const sections = todaySections({
    current: [{ id: "a", state: "active" }],
    tasks: [],
    inbox: [{ id: "b", state: "dormant" }],
    projections: [{ commitment_id: "a" }],
    risks: ["r"],
  });
  check("today 三组只保留非空", sections.map((section) => section.key).join(",") === "current,inbox",
    sections.map((section) => section.key).join(","));
  check("空载荷无分组", todaySections({}).length === 0);
  check("非数组字段被忽略", todaySections({ current: "oops" }).length === 0);
}

// 4) 日终操作与状态映射：终态没有可执行操作。
{
  const active = todayActions("active");
  check("active 四操作齐全",
    active.join(",") === "complete,reschedule,narrow,to_inbox", active.join(","));
  check("completed 无操作", todayActions("completed").length === 0);
  check("cancelled 无操作", todayActions("cancelled").length === 0);
  check("snoozed 保留改期", todayActions("snoozed").includes("reschedule"));
}

// 5) 审批决策请求用字符串 id，走 approve/deny 两条固定路径。
{
  const approve = approvalRequest("approve", 42);
  check("approve 路径与字符串 id",
    approve.path === "/api/v1/approvals.approve" && approve.body.id === "42",
    `${approve.path} ${JSON.stringify(approve.body)}`);
  check("deny 路径", approvalRequest("deny", 7).path === "/api/v1/approvals.deny");
}

const failed = checks.filter((entry) => !entry.pass);
console.log(`\n${checks.length - failed.length}/${checks.length} checks passed`);
if (failed.length > 0) process.exitCode = 1;
