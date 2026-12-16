// 各命令响应形状的类型定义（与 src/admin/service/*.cr 的 JSON 载荷一一对应）。
// 未暴露字段显式 null（契约 §4.3）：前端区分「没有」与「未暴露」，不当空值吞掉。

export interface AgentEntry {
  id: string
  display_name: string | null
  model: string
  category: string | null
  tags: string[]
  avatar: string | null
  avatar_kind: 'emoji' | 'url' | null
  persona: null
  skills: null
}

export interface AgentsListPayload {
  agents: AgentEntry[]
}

export interface SessionEntry {
  session_key: string
  agent_id: string
  kind: string
  status: string
  last_active_at: string
  archived_path: string | null
}

export interface SessionsListPayload {
  sessions: string[]
  entries: SessionEntry[]
}

export interface TranscriptEntry {
  cursor: number
  created_at: string
  role: string
  content: string
}

export interface SessionsReadPayload {
  // 服务层把每条转录 to_json 后包成字符串（src/admin/service/sessions.cr），
  // HTTP 载荷里 entries 是 JSON 字符串数组；前端做二次解析。
  entries: (TranscriptEntry | string)[]
  has_more: boolean
  next_cursor?: number
}

export interface ApprovalItem {
  id: string
  tool: string
  args: string
  run_id: string
  deadline: string
  deny_only: boolean
}

export interface ApprovalsPendingPayload {
  pending: ApprovalItem[]
}

export interface TodayRow {
  id: string
  outcome: string
  state: string
  due_at: string
  [key: string]: unknown
}

export interface TodayViewPayload {
  current: TodayRow[]
  next_fixed: TodayRow | null
  tasks: TodayRow[]
  projections: { commitment_id: string; planned_window: string; actual: string }[]
  work_sessions: { commitment_id: string; planned_window: string; actual: string }[]
  inbox: TodayRow[]
  risks: unknown[]
  external_failures: unknown
  external_provider_verification: unknown
}

export interface WorkflowTrigger {
  type: string
  schedule: string | null
  source: string | null
}

export interface WorkflowEntry {
  id: string
  description: string
  enabled: boolean
  trigger: WorkflowTrigger
  actions_count: number
  revision: string | null
}

export interface WorkflowsListPayload {
  workflows: WorkflowEntry[]
  directory: { loaded: string[]; skipped: { file: string; reason: string }[] }
}

export interface RunEntry {
  [key: string]: unknown
  run_id?: string
  id?: string
  state?: string
}

export interface RunsListPayload {
  runs: RunEntry[]
}

export interface ToolEntry {
  name: string
  source: string
  side_effect: string
  risk: string
  included: boolean
  excluded_by?: string
}

export interface ToolsListPayload {
  agent: string
  allow: { raw: string[]; normalized: string | string[] }
  tools: ToolEntry[]
  excluded: { name: string; source: string; reason: string }[]
}

export interface SkillUsage {
  count: number
  last_activity: string | null
}

export interface SkillEntry {
  name: string
  description: string
  role: string
  path: string
  locked: boolean
  usage: SkillUsage
  stale: boolean
}

export interface SkillsListPayload {
  skills: SkillEntry[]
  usage_available: boolean
}

export interface SkillViewPayload {
  name: string
  body: string
  front_matter: Record<string, unknown>
  role: string
  path: string
  locked: boolean
}

export interface PluginEntry {
  id: string
  versions: string[]
  active: string | null
  enabled: boolean
  approved_capabilities: string[]
  version_details?: {
    version: string
    api_version: string | null
    capabilities: string[] | null
    hooks: string[] | null
    entry: string | null
    sha256: string | null
  }[]
}

export interface PluginsListPayload {
  plugins: PluginEntry[]
}

export interface ProviderEntry {
  name: string
  protocol: string
  base_url: string | null
  base_url_source: string
  allow_insecure_http: boolean
  api_key: { status: 'configured' | 'missing' }
}

export interface ProvidersListPayload {
  providers: ProviderEntry[]
}

export interface ModelEntry {
  id: string
  owned_by: string | null
}

export interface ModelsListPayload {
  provider: string
  base_url: string
  fetched_at: string
  cached: boolean
  models: ModelEntry[]
}

export interface AccountEntry {
  channel: string
  account_id: string
  health: string
  [key: string]: unknown
}

export interface AccountsListPayload {
  accounts: AccountEntry[]
}

export interface ProjectionEntry {
  [key: string]: unknown
}

export interface MetricsSnapshotPayload {
  [key: string]: unknown
}

export interface SubmissionRecord {
  clientSubmissionId: string
  sessionKey: string
  content: string
  status: string
  reason: string | null
}

export interface CommitmentRow {
  [key: string]: unknown
  id?: string
  outcome?: string
  state?: string
  planned_at?: string
}
