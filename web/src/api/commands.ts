// 各命令的调用封装（路径与参数与 src/admin/http/server.cr 的路由表逐条对应）。
// 鉴权分层（与后端 route() 一致）：
// - COMMAND_ROUTES 读命令匿名：agents.list / sessions.list / sessions.read /
//   approvals.pending / tui.submissions.get / workflows.list / tools.list /
//   skills.* / plugins.list,get / providers.list,get / llm.metrics.snapshot
// - COMMAND_ROUTES 写命令：AUTH_REQUIRED 表 → apiWrite
// - route_api / scheduling / commitment / projection 全组在 token 闸后 → apiAuth / apiWriteQuery

import { api, apiAuth, apiWrite, apiWriteQuery } from '../lib/api'
import type {
  AccountsListPayload,
  AgentEntry,
  AgentsListPayload,
  ApprovalsPendingPayload,
  ModelsListPayload,
  PluginsListPayload,
  ProvidersListPayload,
  RunsListPayload,
  SessionEntry,
  SessionsListPayload,
  SessionsReadPayload,
  SkillViewPayload,
  SkillsListPayload,
  TodayViewPayload,
  ToolsListPayload,
  WorkflowsListPayload,
} from './types'

// ---- agents ----

export function agentsList() {
  return api<AgentsListPayload>('/api/v1/agents.list')
}

export interface AgentCreateInput {
  agent_id: string
  template: string
  display_name?: string
  model?: string
  tags?: string[]
  persona_patch?: string
}

export function agentsCreate(input: AgentCreateInput) {
  return apiWrite<Record<string, unknown>>('/api/v1/agents.create', input)
}

export interface AgentUpdateInput {
  agent_id: string
  patch: Partial<Pick<AgentEntry, 'display_name' | 'model' | 'tags'> & { persona_file: string }>
}

export function agentsUpdate(input: AgentUpdateInput) {
  return apiWrite<Record<string, unknown>>('/api/v1/agents.update', input)
}

export function templatesList() {
  return apiAuth<{ templates: string[] }>('/api/v1/templates.list')
}

export function templatesClone(input: { template: string; new_id: string; persona_patch?: string }) {
  return apiWrite<{ id: string; persona: string }>('/api/v1/templates.clone', input)
}

// ---- sessions ----

// 缺省 active+dormant；archived 必须显式点名（服务层 §sessions.list 语义）。
export function sessionsList(status = 'active,dormant,archived') {
  return api<SessionsListPayload>('/api/v1/sessions.list', { params: { status } })
}

export function sessionsRead(input: {
  session_key: string
  after_cursor?: number
  limit?: number
}) {
  const params: Record<string, string | number> = { session_key: input.session_key }
  if (input.after_cursor !== undefined) params.after_cursor = input.after_cursor
  if (input.limit !== undefined) params.limit = input.limit
  return api<SessionsReadPayload>('/api/v1/sessions.read', { params })
}

export function sessionsLifecycle(status?: string) {
  const params: Record<string, string> = {}
  if (status) params.status = status
  return apiAuth<{ sessions: SessionEntry[] }>('/api/v1/sessions.lifecycle', { params })
}

export function sessionsDormant(olderThanDays = 14) {
  return apiWriteQuery<{ dormant: string[] }>('/api/v1/sessions.dormant', {
    older_than_days: olderThanDays,
  })
}

export function sessionsArchive(sessionKey: string) {
  return apiWriteQuery<{ archived: string }>('/api/v1/sessions.archive', {
    session_key: sessionKey,
  })
}

export function sessionsGc(confirm: boolean, archiveDir = 'archived') {
  return apiWriteQuery<{ collected: number }>('/api/v1/sessions.gc', {
    confirm,
    archive_dir: archiveDir,
  })
}

export function sessionsSteer(input: {
  session_key: string
  payload: string
  target_turn_id?: string
  target_generation?: number
}) {
  const { session_key, ...body } = input
  return apiAuth<{
    steer_id: string
    status: string
    reason: string
    turn_id: string | null
    generation: number | null
  }>('/api/v1/sessions.steer', { method: 'POST', params: { session_key }, body })
}

// ---- 对话提交（tui）----

export function tuiInput(input: { client_submission_id: string; session_key: string; content: string }) {
  return apiWrite<{ status: string; reason?: string }>('/api/v1/tui.input', input)
}

export function tuiSubmissionsGet(clientSubmissionId: string) {
  return api<{ status: string; reason?: string }>('/api/v1/tui.submissions.get', {
    params: { client_submission_id: clientSubmissionId },
  })
}

export function sessionsEnsure(input: { session_key: string }) {
  return apiWrite<Record<string, unknown>>('/api/v1/sessions.ensure', input)
}

// ---- fork / join ----

export function fork(input: Record<string, unknown>) {
  return apiWrite<{ result: Record<string, unknown> }>('/api/v1/fork', input)
}

export function join(input: Record<string, unknown>) {
  return apiWrite<{ result: Record<string, unknown> }>('/api/v1/join', input)
}

// ---- approvals ----

export function approvalsPending() {
  return api<ApprovalsPendingPayload>('/api/v1/approvals.pending')
}

export function approvalsApprove(id: string, by = 'operator') {
  return apiWrite<{ id: string; decision: string }>('/api/v1/approvals.approve', { id, by })
}

export function approvalsDeny(id: string, by = 'operator') {
  return apiWrite<{ id: string; decision: string }>('/api/v1/approvals.deny', { id, by })
}

// ---- today / commitments ----

export function todayView(owner = 'user', capacity = 1) {
  return apiAuth<TodayViewPayload>('/api/v1/today.view', { params: { owner, capacity } })
}

export function todayDayend(input: {
  id: string
  op: 'complete' | 'reschedule' | 'narrow' | 'to_inbox'
  new_planned_at?: string
  completion_condition?: string
}) {
  const body: Record<string, unknown> = { id: input.id, op: input.op }
  if (input.new_planned_at) body.new_planned_at = input.new_planned_at
  if (input.completion_condition) body.completion_condition = input.completion_condition
  return apiWrite<Record<string, unknown>>('/api/v1/today.dayend', body)
}

export function commitmentsList(params?: Record<string, string | number>) {
  return apiAuth<{ commitments: Array<Record<string, unknown>> }>('/api/v1/commitments.list', { params })
}

// ---- workflows / runs ----

export function workflowsList() {
  return api<WorkflowsListPayload>('/api/v1/workflows.list')
}

export function workflowsCreate(source: string) {
  return apiWrite<Record<string, unknown>>('/api/v1/workflows.create', { source })
}

export function workflowsUpdate(id: string, source: string, ifRevision?: string) {
  const body: Record<string, unknown> = { id, source }
  if (ifRevision) body.if_revision = ifRevision
  return apiWrite<Record<string, unknown>>('/api/v1/workflows.update', body)
}

export function workflowsDelete(id: string) {
  return apiWrite<Record<string, unknown>>('/api/v1/workflows.delete', { id })
}

export function workflowsEnable(id: string, enabled: boolean) {
  return apiWrite<Record<string, unknown>>('/api/v1/workflows.enable', { id, enabled })
}

export function runsList(state: string) {
  return apiAuth<RunsListPayload>('/api/v1/runs.list', { params: { state } })
}

export function runsGet(runId: string) {
  return apiAuth<Record<string, unknown>>('/api/v1/runs.get', { params: { run_id: runId } })
}

export function runsCancel(runId: string, force = false) {
  return apiWrite<Record<string, unknown>>('/api/v1/runs.cancel', { run_id: runId, force })
}

export function runsReplay(runId: string, operator = 'web-operator') {
  return apiWrite<Record<string, unknown>>('/api/v1/runs.replay', { run_id: runId, operator })
}

// ---- 能力面 ----

export function toolsList(agent?: string) {
  const params: Record<string, string> = {}
  if (agent) params.agent = agent
  return api<ToolsListPayload>('/api/v1/tools.list', { params })
}

export function skillsList() {
  return api<SkillsListPayload>('/api/v1/skills.list')
}

export function skillsView(name: string) {
  return api<SkillViewPayload>('/api/v1/skills.view', { params: { name } })
}

export function pluginsList() {
  return api<PluginsListPayload>('/api/v1/plugins.list')
}

export function pluginsGet(id: string) {
  return api<PluginsListPayload['plugins'][number]>('/api/v1/plugins.get', { params: { id } })
}

export function pluginAction(command: string, id: string, extra?: Record<string, unknown>) {
  return apiWrite<Record<string, unknown>>(`/api/v1/plugins.${command}`, { id, ...extra })
}

// ---- providers / models ----

export function providersList() {
  return api<ProvidersListPayload>('/api/v1/providers.list')
}

export function providersGet(name: string) {
  return api<ProvidersListPayload['providers'][number]>('/api/v1/providers.get', { params: { name } })
}

export function modelsList(provider: string) {
  return apiWrite<ModelsListPayload>('/api/v1/models.list', { provider })
}

export function modelsRefresh(provider: string) {
  return apiWrite<ModelsListPayload>('/api/v1/models.refresh', { provider })
}

// ---- 平台面 ----

export function accountsList() {
  return apiAuth<AccountsListPayload>('/api/v1/accounts.list')
}

export function channelsProbe(channel?: string, accountId?: string) {
  const params: Record<string, string> = {}
  if (channel) params.channel = channel
  if (accountId) params.account_id = accountId
  return apiAuth<Record<string, unknown>>('/api/v1/channels.probe', { params })
}

export function accountAction(
  command: 'disable' | 'enable' | 'rotate-credential',
  body: Record<string, unknown>,
) {
  return apiWrite<Record<string, unknown>>(`/api/v1/accounts.${command}`, body)
}

export function metricsSnapshot(sessionKey: string) {
  return api<Record<string, unknown>>('/api/v1/llm.metrics.snapshot', {
    params: { session_key: sessionKey },
  })
}

export function metricsScheduling() {
  return apiAuth<Record<string, unknown>>('/api/v1/metrics.scheduling')
}

export function schedulingConfigGet() {
  return apiAuth<Record<string, unknown>>('/api/v1/config.scheduling.get')
}

export function projectionsList(params?: Record<string, string | number>) {
  return apiAuth<{ projections?: unknown[] }>('/api/v1/projections.list', { params })
}

export function projectionsRevoke(body: Record<string, unknown>) {
  return apiWrite<Record<string, unknown>>('/api/v1/projections.revoke', body)
}

export function configReload() {
  return apiWrite<Record<string, unknown>>('/api/v1/config.reload', {})
}
