// 管理台外部会话分组视图探针（M11-WP5 #931，契约 §4.7 / E14）。
//
// 沿用 web_console_write_probe.mjs 的口径：不启浏览器，直接 import 面板导出的
// 纯函数，用 sessions.list.entries / sessions.read.entries 的契约形状驱动；
// DOM 渲染与只读行为由 spec/admin/web_console_views_spec.cr 的资产不变量 +
// 浏览器探针 web_console_group_dom_probe.mjs 覆盖。
import {
  CHANNEL_LABELS,
  CONVERSATION_LABELS,
  conversationLabel,
  externalSessionView,
  groupExternalSessions,
  partitionSessions,
  sourceDisplayTitle,
  sourceNotice,
  transcriptLine,
} from "../src/admin/web/static/app.js";

const checks = [];
function check(name, pass, detail = "") {
  checks.push({ name, pass: Boolean(pass), detail });
  console.log(`${pass ? "PASS" : "FAIL"} ${name}${detail ? ` — ${detail}` : ""}`);
}

const GROUP = {
  session_key: "agent:main:work:lark:oc_project",
  agent_id: "main",
  kind: "user",
  status: "active",
  last_active_at: "2026-12-19T10:00:00Z",
  source: {
    channel_type: "lark",
    account_id: "work",
    account_name: "工作飞书",
    conversation_type: "group",
    conversation_id: "oc_project",
    thread_id: null,
    title: "项目群",
  },
  last_message: { preview: "文件已上传", sender_id: "ou_alice", at: "2026-12-19T09:59:00Z" },
};
const P2P = {
  session_key: "agent:main:work:lark:ou_alice",
  agent_id: "main",
  kind: "user",
  status: "dormant",
  last_active_at: "2026-12-19T11:00:00Z",
  source: {
    channel_type: "lark",
    account_id: "work",
    account_name: "工作飞书",
    conversation_type: "p2p",
    conversation_id: "ou_alice",
    thread_id: null,
    title: null,
  },
  last_message: null,
};
const SLACK = {
  session_key: "agent:main:work:slack:C123",
  agent_id: "main",
  kind: "user",
  status: "archived",
  last_active_at: "2026-12-18T08:00:00Z",
  source: {
    channel_type: "slack",
    account_id: "work",
    account_name: null,
    conversation_type: "group",
    conversation_id: "C123",
    thread_id: null,
    title: "  ",
  },
  last_message: { preview: "deploy?", sender_id: "U1", at: "2026-12-18T07:59:00Z" },
};
const INTERNAL = {
  session_key: "agent:main:internal:subagent:subtask-1",
  agent_id: "main",
  kind: "fork_child",
  status: "active",
  last_active_at: "2026-12-19T12:00:00Z",
  source: null,
  last_message: null,
};

// 1) 只收 source 非 null 的条目；source:null 留在三分区。
{
  const groups = groupExternalSessions([GROUP, P2P, SLACK, INTERNAL]);
  const groupedKeys = groups.flatMap((agent) => agent.accounts.flatMap((account) =>
    account.channels.flatMap((channel) => channel.conversations.flatMap((conversation) =>
      conversation.sessions.map((entry) => entry.session_key)))));
  check("只分组外部会话（source:null 不进分组）",
    groupedKeys.length === 3 && !groupedKeys.includes(INTERNAL.session_key), groupedKeys.join(","));
  const partitions = partitionSessions([GROUP, P2P, SLACK, INTERNAL]);
  check("三分区对照：全部会话仍按旧口径分区",
    partitions.active.length === 2 && partitions.fork.length === 1 && partitions.archived.length === 1,
    `active=${partitions.active.length} fork=${partitions.fork.length} archived=${partitions.archived.length}`);
}

// 2) 层级 Agent → 账号 → 渠道 → 私聊 / 群聊；私聊在群聊之前。
{
  const groups = groupExternalSessions([GROUP, P2P, SLACK]);
  check("Agent 分组", groups.map((agent) => agent.agent_id).join(",") === "main",
    groups.map((agent) => agent.agent_id).join(","));
  const main = groups.find((agent) => agent.agent_id === "main");
  const larkAccount = main.accounts.find((account) => account.account_name === "工作飞书");
  const slackAccount = main.accounts.find((account) => account.account_name === "work");
  check("账号分组（account_name 回退 account_id）", Boolean(larkAccount) && Boolean(slackAccount),
    main.accounts.map((account) => account.account_name).join(","));
  check("渠道分组", larkAccount.channels[0].channel_type === "lark" && larkAccount.channels[0].channel_label === "飞书" &&
    slackAccount.channels[0].channel_type === "slack" && slackAccount.channels[0].channel_label === "Slack");
  const conversations = larkAccount.channels[0].conversations;
  check("私聊在群聊之前", conversations.map((item) => item.conversation_type).join(",") === "p2p,group",
    conversations.map((item) => item.conversation_type).join(","));
  check("形态标签", conversations[0].label === "私聊" && conversations[1].label === "群聊" &&
    conversationLabel("unknown") === "未知形态" && CONVERSATION_LABELS.group === "群聊");
}

// 3) 标题回退 conversation_id；空标题不留空。
{
  check("title 命中给平台名称", sourceDisplayTitle(GROUP.source) === "项目群");
  check("title 为 null 回退 conversation_id", sourceDisplayTitle(P2P.source) === "ou_alice");
  check("title 为空白回退 conversation_id", sourceDisplayTitle(SLACK.source) === "C123");
  check("conversation_id 也缺失给占位", sourceDisplayTitle({}) === "未知会话");
}

// 4) 来源提示：渠道中文名 · 账号名，Web 只读。
{
  check("来源提示（飞书）", sourceNotice(GROUP.source) === "来自 飞书·工作飞书，Web 只读，请前往原渠道回复",
    sourceNotice(GROUP.source));
  check("来源提示（账号回退 account_id）", sourceNotice(SLACK.source) === "来自 Slack·work，Web 只读，请前往原渠道回复",
    sourceNotice(SLACK.source));
  check("来源提示（未知渠道回退 channel_type）", sourceNotice({ channel_type: "matrix", account_id: "a1" }).includes("matrix·a1"));
  check("渠道中文名表存在", CHANNEL_LABELS.lark === "飞书" && CHANNEL_LABELS.email === "邮箱");
}

// 5) 行内字段：标题、最后消息摘要、最后活跃时间、状态、原始会话键。
{
  const view = externalSessionView(GROUP);
  check("行内字段齐全", view.title === "项目群" && view.preview === "文件已上传" &&
    view.lastActiveAt === "2026-12-19T10:00:00Z" && view.status === "active" && view.key === GROUP.session_key,
    JSON.stringify(view));
  const p2p = externalSessionView(P2P);
  check("无最后消息/时间回退", p2p.preview === "" && p2p.lastActiveAt === "2026-12-19T11:00:00Z" &&
    p2p.title === "ou_alice" && p2p.status === "dormant");
  const slack = externalSessionView(SLACK);
  check("last_message.at 可回退最后活跃时间", slack.preview === "deploy?" && slack.title === "C123");
}

// 6) 群聊转录前缀发送者显示名；缺失回退 sender_id；Agent 消息保留 Agent 身份。
{
  const userEntry = {
    role: "user", content: "你好",
    source: { conversation_type: "group", sender_id: "ou_alice" },
    sender: { id: "ou_alice", display_name: "爱丽丝" },
  };
  check("群聊用户消息前缀显示名", transcriptLine(userEntry) === "爱丽丝: 你好", transcriptLine(userEntry));
  const noName = { ...userEntry, sender: { id: "ou_alice", display_name: null } };
  check("display_name 缺失回退 sender_id", transcriptLine(noName) === "ou_alice: 你好", transcriptLine(noName));
  const noSender = { role: "user", content: "hi", source: { conversation_type: "group", sender_id: "ou_bob" }, sender: {} };
  check("sender.id 缺失回退 source.sender_id", transcriptLine(noSender) === "ou_bob: hi", transcriptLine(noSender));
  const noAny = { role: "user", content: "hi", source: { conversation_type: "group" }, sender: {} };
  check("发送者全缺失给占位", transcriptLine(noAny) === "未知发送者: hi", transcriptLine(noAny));
  const agentEntry = {
    role: "assistant", content: "收到",
    source: { conversation_type: "group", sender_id: "ou_alice" },
    sender: { id: "ou_alice", display_name: "爱丽丝" },
  };
  check("Agent 消息保留 Agent 身份", transcriptLine(agentEntry) === "Agent: 收到", transcriptLine(agentEntry));
  const p2pEntry = {
    role: "user", content: "私聊原文",
    source: { conversation_type: "p2p", sender_id: "ou_alice" },
    sender: { id: "ou_alice", display_name: "爱丽丝" },
  };
  check("私聊消息保持原文", transcriptLine(p2pEntry) === "私聊原文", transcriptLine(p2pEntry));
  check("无来源旧条目保持原文", transcriptLine({ role: "user", content: "旧条目" }) === "旧条目");
  check("字符串旧条目保持原文", transcriptLine("纯文本") === "纯文本");
}

// 7) 只读边界：分组视图不引入新的写入口（前端写入口仅 tui.input/审批/写命令既有路径）。
{
  const groups = groupExternalSessions([GROUP, P2P, SLACK, INTERNAL]);
  const flat = groups.flatMap((agent) => agent.accounts.flatMap((account) =>
    account.channels.flatMap((channel) => channel.conversations.flatMap((conversation) => conversation.sessions))));
  check("分组视图条目均为只读外部会话", flat.every((entry) => entry.source && entry.kind === "user"));
}

const failed = checks.filter((entry) => !entry.pass);
console.log(`\n${checks.length - failed.length}/${checks.length} checks passed`);
if (failed.length > 0) process.exitCode = 1;
