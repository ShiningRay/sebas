// 交互语义纯函数（从已交付零构建面板 src/admin/web/static/app.js 逐条移植，
// 保持口径一致：分区、分类树、审批门控、fork 一级呈现、提交状态机）。

import { ApiError, errorText } from './api'
import { tuiInput, tuiSubmissionsGet } from '../api/commands'
import type { AgentEntry, SessionEntry, SubmissionRecord } from '../api/types'

export const UNCATEGORIZED = '未分类'

// 会话三分区：运行中（active/dormant 等）、fork 运行中（kind=fork_child 未归档）、
// 归档（status=archived）。与 sessions.list 过滤口径一致。
export interface SessionPartitions {
  active: SessionEntry[]
  fork: SessionEntry[]
  archived: SessionEntry[]
}

export function partitionSessions(entries: SessionEntry[] | null | undefined): SessionPartitions {
  const partitions: SessionPartitions = { active: [], fork: [], archived: [] }
  for (const entry of entries ?? []) {
    const status = String(entry.status ?? '')
    const kind = String(entry.kind ?? '')
    if (status === 'archived') partitions.archived.push(entry)
    else if (kind === 'fork_child') partitions.fork.push(entry)
    else partitions.active.push(entry)
  }
  return partitions
}

// 分类是前端派生视图（契约 §8：不引入父子分类字段）：category 缺省归
// 「未分类」并排最后，其余按 zh-CN 字典序。
export function categoryTree(agents: AgentEntry[]): { category: string; agents: AgentEntry[] }[] {
  const groups = new Map<string, AgentEntry[]>()
  for (const agent of agents) {
    const category =
      typeof agent.category === 'string' && agent.category.trim() !== '' ? agent.category : UNCATEGORIZED
    if (!groups.has(category)) groups.set(category, [])
    groups.get(category)!.push(agent)
  }
  const names = [...groups.keys()]
    .filter((name) => name !== UNCATEGORIZED)
    .sort((a, b) => a.localeCompare(b, 'zh-CN'))
  if (groups.has(UNCATEGORIZED)) names.push(UNCATEGORIZED)
  return names.map((category) => ({
    category,
    agents: [...groups.get(category)!].sort((a, b) => a.id.localeCompare(b.id)),
  }))
}

// 审批按钮态即约束（契约 §5.4）：deny_only 为真（服务端 args_complete 为假）
// 时唯一可用动作是 deny。
export function approvalActions(item: { deny_only: boolean }): ('approve' | 'deny')[] {
  return item.deny_only === true ? ['deny'] : ['approve', 'deny']
}

// 只呈现一级 fork：根会话（非 fork_child）+ 其一级 fork_child；条目不含父会话键，
// 一级归属按 agent_id 归组（契约 §7 WP4 补记）。
export function forkBranches(entries: SessionEntry[]) {
  const roots = entries.filter((entry) => entry.kind !== 'fork_child')
  const children = entries.filter((entry) => entry.kind === 'fork_child')
  return roots.map((root) => ({
    root,
    branches: children.filter((child) => child.agent_id === root.agent_id),
  }))
}

// ---- 对话提交状态机（M9.1-WP5 口径）----

export const SUBMISSION_TERMINAL = ['admitted', 'handled', 'duplicate', 'rejected', 'recovery_required']
const PENDING_STORAGE_PREFIX = 'sebas.pending.'
const TUI_SESSION_PATTERN = /^agent:[^:]+:local:tui:[^:]+$/

// 只有 `agent:<agent>:local:tui:<peer>` 五段会话可提交（GatewayTui 同一文法）。
export function isTuiSession(sessionKey: string | null | undefined): boolean {
  return TUI_SESSION_PATTERN.test(String(sessionKey ?? ''))
}

// 幂等键：浏览器侧生成一次、重试复用；同键同文不二次入 bus，同键不同文 conflict。
export function newSubmissionId(now = Date.now, random = Math.random): string {
  return `web-${now().toString(36)}-${Math.floor(random() * 1e9).toString(36)}`
}

export interface SubmissionView {
  label: string
  detail: string
  terminal: boolean
  tone: 'queued' | 'ok' | 'error'
}

// pending 只说「已入 bus」，终态才说完成。
export function submissionView(status: string | null | undefined, reason?: string | null): SubmissionView {
  const value = String(status ?? '')
  if (value === 'pending') return { label: '已入 bus', detail: '等待准入（未完成）', terminal: false, tone: 'queued' }
  if (value === 'admitted') return { label: '已准入', detail: '', terminal: true, tone: 'ok' }
  if (value === 'handled') return { label: '已处理（命令）', detail: '', terminal: true, tone: 'ok' }
  if (value === 'duplicate') return { label: '重复提交（已受理过）', detail: '', terminal: true, tone: 'ok' }
  if (value === 'rejected') return { label: '被拒', detail: String(reason ?? ''), terminal: true, tone: 'error' }
  if (value === 'recovery_required')
    return { label: '需人工恢复', detail: String(reason ?? ''), terminal: true, tone: 'error' }
  return { label: value || '未知', detail: '', terminal: false, tone: 'queued' }
}

// 刷新恢复用 sessionStorage 快照（契约 §5.2 / WP5 补记）：只存幂等键、正文与状态，
// 不含 token；关标签即清；服务端 400（not found）时清掉本地快照。
function safeSessionStorage(): Storage | null {
  try {
    const storage = globalThis.sessionStorage
    if (!storage) return null
    const probe = '__sebas_storage_probe__'
    storage.setItem(probe, '1')
    storage.removeItem(probe)
    return storage
  } catch {
    return null
  }
}

export class SubmissionTracker {
  private storage: Storage | null

  constructor() {
    this.storage = safeSessionStorage()
  }

  async submit(sessionKey: string, content: string, clientSubmissionId: string | null): Promise<
    | { kind: 'ok'; record: SubmissionRecord; clientSubmissionId: string }
    | { kind: 'conflict'; error: string; clientSubmissionId: string }
    | { kind: 'error'; status: number; error: string; clientSubmissionId: string }
  > {
    const id = clientSubmissionId ?? newSubmissionId()
    try {
      const data = await tuiInput({ client_submission_id: id, session_key: sessionKey, content })
      const record: SubmissionRecord = {
        clientSubmissionId: id,
        sessionKey,
        content,
        status: String(data.status ?? ''),
        reason: data.reason ?? null,
      }
      this.remember(record)
      return { kind: 'ok', record, clientSubmissionId: id }
    } catch (error) {
      const status = error instanceof ApiError ? error.status : 0
      const text = errorText(error)
      if (status === 400 && text.includes('client_submission_conflict')) {
        return { kind: 'conflict', error: text, clientSubmissionId: id }
      }
      return { kind: 'error', status, error: text, clientSubmissionId: id }
    }
  }

  // 状态找回：先查持久快照（刷新恢复），再以服务端为准刷新一次。
  async restore(sessionKey: string): Promise<SubmissionRecord | null> {
    const saved = this.load(sessionKey)
    if (!saved) return null
    return (await this.refresh(saved)) ?? null
  }

  // 单次刷新；400（not found）视为记录不存在并清掉本地快照。
  async refresh(record: SubmissionRecord): Promise<SubmissionRecord | null> {
    try {
      const data = await tuiSubmissionsGet(record.clientSubmissionId)
      const next: SubmissionRecord = { ...record, status: String(data.status ?? ''), reason: data.reason ?? null }
      this.remember(next)
      return next
    } catch (error) {
      if (error instanceof ApiError && error.status === 400) this.forget(record)
      return null
    }
  }

  private remember(record: SubmissionRecord): void {
    if (!this.storage) return
    if (SUBMISSION_TERMINAL.includes(record.status)) {
      this.storage.removeItem(PENDING_STORAGE_PREFIX + record.sessionKey)
      return
    }
    this.storage.setItem(PENDING_STORAGE_PREFIX + record.sessionKey, JSON.stringify(record))
  }

  private forget(record: SubmissionRecord): void {
    this.storage?.removeItem(PENDING_STORAGE_PREFIX + record.sessionKey)
  }

  private load(sessionKey: string): SubmissionRecord | null {
    const raw = this.storage?.getItem(PENDING_STORAGE_PREFIX + sessionKey)
    if (!raw) return null
    try {
      const value = JSON.parse(raw) as SubmissionRecord
      return value && value.clientSubmissionId ? value : null
    } catch {
      return null
    }
  }
}

// ---- Agent 编辑语义（M9.1-WP6 口径）----

// 编辑补丁只收显式改动字段；agent_id 进补丁即拒（服务端 AgentAdmin 同样拒绝）。
export const AGENT_EDIT_FIELDS = ['display_name', 'model', 'tags', 'persona_file']

// model 目录按 "provider/model" 的 provider 段分组；无斜杠的归入「其它」。
export function modelGroupsOf(models: string[]): { provider: string; models: string[] }[] {
  const groups = new Map<string, Set<string>>()
  for (const raw of models ?? []) {
    const text = String(raw ?? '').trim()
    if (text === '') continue
    const slash = text.indexOf('/')
    const provider = slash > 0 ? text.slice(0, slash) : '其它'
    if (!groups.has(provider)) groups.set(provider, new Set())
    groups.get(provider)!.add(text)
  }
  return [...groups.entries()]
    .map(([provider, set]) => ({ provider, models: [...set].sort((a, b) => a.localeCompare(b)) }))
    .sort((a, b) => a.provider.localeCompare(b.provider))
}

export type AgentPatch = Partial<Pick<AgentEntry, 'display_name' | 'model' | 'tags'> & { persona_file: string }>

// 前置补丁构造：只收显式改动；agent_id 不一致直接报错，不发请求。
export function agentPatchOf(
  original: AgentEntry,
  form: { agent_id?: string; display_name?: string; model?: string; tags?: string; persona_file?: string },
): { patch: AgentPatch } | { error: string } {
  if (String(form.agent_id ?? '') !== String(original.id ?? '')) {
    return { error: 'agent_id 不可修改；需要新身份请用新建 Agent' }
  }
  const patch: AgentPatch = {}
  if (form.display_name !== undefined && form.display_name !== (original.display_name ?? '')) {
    patch.display_name = form.display_name
  }
  if (form.model !== undefined && form.model !== (original.model ?? '')) {
    patch.model = form.model
  }
  if (form.tags !== undefined) {
    const next = String(form.tags).split(',').map((tag) => tag.trim()).filter(Boolean)
    const before = (original.tags ?? []).map(String)
    if (next.join('\u0000') !== before.join('\u0000')) patch.tags = next
  }
  if (form.persona_file !== undefined && String(form.persona_file).trim() !== '') {
    patch.persona_file = String(form.persona_file).trim()
  }
  const unknown = Object.keys(patch).filter(
    (key) => !AGENT_EDIT_FIELDS.includes(key),
  )
  if (unknown.length > 0) return { error: `不可编辑字段：${unknown.join(', ')}` }
  return Object.keys(patch).length === 0 ? { error: '没有需要保存的改动' } : { patch }
}
