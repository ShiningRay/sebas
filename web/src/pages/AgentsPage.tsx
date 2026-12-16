// 智能体视图（契约 §4.2 / §6 / WP4-WP6 补记）：
// - 列表按前端派生分类树分组；avatar 按 kind 渲染；persona/skills 显式「未暴露」。
// - 编辑只收 display_name / model / tags / persona_file 四字段；agent_id 不可改
//   （前端 agentPatch 拦一次，服务端 AgentAdmin 再拒一次）。
// - 新建走模板（templates.list）；model 选项按 provider 分组 + 自定义输入。

import { useMemo, useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { agentsCreate, agentsList, agentsUpdate, templatesList } from '../api/commands'
import type { AgentCreateInput } from '../api/commands'
import type { AgentEntry } from '../api/types'
import { agentPatchOf, categoryTree, AGENT_EDIT_FIELDS, modelGroupsOf } from '../lib/semantics'
import { Badge, Btn, Empty, ErrorAlert, FieldTag, Loading, Panel, errorText } from '../components/ui'

const PAGE_QUERY = ['agents'] as const

function Avatar({ agent }: { agent: AgentEntry }) {
  if (agent.avatar_kind === 'emoji') {
    return <span className="flex h-7 w-7 items-center justify-center rounded-full bg-neutral-800 text-base">{agent.avatar}</span>
  }
  if (agent.avatar_kind === 'url') {
    return (
      <img
        src={String(agent.avatar)}
        alt={`${agent.id} avatar`}
        loading="lazy"
        className="h-7 w-7 rounded-full border border-neutral-700 object-cover"
      />
    )
  }
  return (
    <span className="flex h-7 w-7 items-center justify-center rounded-full bg-neutral-800 text-xs text-neutral-400">
      {(agent.display_name || agent.id || '·').slice(0, 1).toUpperCase()}
    </span>
  )
}

interface FormState {
  agent_id: string
  template: string
  display_name: string
  model: string
  tags: string
  persona_file: string
}

const EMPTY_FORM: FormState = { agent_id: '', template: '', display_name: '', model: '', tags: '', persona_file: '' }

export function AgentsPage() {
  const queryClient = useQueryClient()
  const agentsQuery = useQuery({ queryKey: PAGE_QUERY, queryFn: agentsList })
  const templatesQuery = useQuery({ queryKey: ['templates'], queryFn: templatesList, retry: false })

  const [editingId, setEditingId] = useState<string | null>(null) // null = 新建模式
  const [form, setForm] = useState<FormState>(EMPTY_FORM)
  const [formError, setFormError] = useState('')
  const [modelCustom, setModelCustom] = useState(false)

  const agents = useMemo(() => agentsQuery.data?.agents ?? [], [agentsQuery.data])
  const groups = useMemo(() => categoryTree(agents), [agents])
  const modelOptions = useMemo(() => modelGroupsOf(agents.map((agent) => agent.model)), [agents])

  const saveMutation = useMutation({
    mutationFn: async () => {
      if (editingId === null) {
        if (form.agent_id.trim() === '' || form.template === '') {
          throw new Error('agent_id 与模板都必填')
        }
        const body: AgentCreateInput = {
          agent_id: form.agent_id.trim(),
          template: form.template,
        }
        if (form.display_name !== '') body.display_name = form.display_name.trim()
        if (form.model !== '') body.model = form.model.trim()
        if (form.tags.trim() !== '') body.tags = form.tags.split(',').map((tag) => tag.trim()).filter(Boolean)
        return agentsCreate(body)
      }
      const original = agents.find((agent) => agent.id === editingId)
      const built = agentPatchOf(original ?? { id: editingId } as AgentEntry, form)
      if ('error' in built) throw new Error(built.error)
      return agentsUpdate({ agent_id: editingId, patch: built.patch })
    },
    onSuccess: async (receipt: Record<string, unknown>) => {
      setFormError('')
      await queryClient.invalidateQueries({ queryKey: PAGE_QUERY })
      const savedId = String(receipt.agent_id ?? form.agent_id)
      const saved = agents.find((agent) => agent.id === savedId)
      if (saved) {
        setEditingId(saved.id)
        setForm({ ...EMPTY_FORM, agent_id: saved.id, display_name: saved.display_name ?? '', model: saved.model, tags: saved.tags.join(', ') })
        setFormError(`已保存 ${saved.id}`)
      } else {
        setEditingId(null)
        setForm(EMPTY_FORM)
        setFormError(`已创建 ${savedId}`)
      }
    },
    onError: (error) => {
      // 服务端原文回显；表单保留用户输入（失败不清空）。
      setFormError(errorText(error))
    },
  })

  function startEdit(agent: AgentEntry) {
    setEditingId(agent.id)
    setForm({
      ...EMPTY_FORM,
      agent_id: agent.id,
      display_name: agent.display_name ?? '',
      model: agent.model ?? '',
      tags: (agent.tags ?? []).join(', '),
    })
    setFormError('')
  }

  function startCreate() {
    setEditingId(null)
    setForm(EMPTY_FORM)
    setFormError('')
  }

  const isCreating = editingId === null

  return (
    <div className="grid gap-3 lg:grid-cols-[1fr_360px]">
      <Panel
        title={`智能体列表${agentsQuery.data ? `（${agents.length}）` : ''}`}
        actions={<Btn tone="primary" onClick={startCreate}>＋ New 智能体</Btn>}
      >
        {agentsQuery.isLoading && <Loading />}
        {agentsQuery.isError && <ErrorAlert>{errorText(agentsQuery.error)}</ErrorAlert>}
        {agentsQuery.data && agents.length === 0 && <Empty>没有 agent</Empty>}
        <div className="space-y-4">
          {groups.map((group) => (
            <div key={group.category}>
              <h3 className="mb-1.5 text-xs font-medium text-neutral-400">{group.category}</h3>
              <ul className="space-y-1.5">
                {group.agents.map((agent) => (
                  <li
                    key={agent.id}
                    className="rounded border border-neutral-800 bg-neutral-900 px-2.5 py-2"
                  >
                    <div className="flex items-center gap-2">
                      <Avatar agent={agent} />
                      <strong className="min-w-0 flex-1 truncate text-sm text-neutral-100">
                        {agent.display_name || agent.id}
                      </strong>
                      <code className="shrink-0 text-[11px] text-neutral-500">{agent.model}</code>
                      <Btn tone="ghost" onClick={() => startEdit(agent)}>编辑</Btn>
                    </div>
                    <div className="mt-1 flex flex-wrap items-center gap-1">
                      <FieldTag value={agent.persona} />
                      <FieldTag value={agent.skills} />
                      {(agent.tags ?? []).map((tag) => (
                        <Badge key={tag}>{tag}</Badge>
                      ))}
                    </div>
                  </li>
                ))}
              </ul>
            </div>
          ))}
        </div>
      </Panel>

      <Panel title={isCreating ? '新建 Agent' : `编辑 Agent · ${editingId}`}>
        <form
          className="space-y-2.5"
          onSubmit={(event) => {
            event.preventDefault()
            saveMutation.mutate()
          }}
        >
          <label className="block text-xs text-neutral-400">
            agent_id
            <input
              value={form.agent_id}
              readOnly={!isCreating}
              onChange={(event) => setForm({ ...form, agent_id: event.target.value })}
              className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100 disabled:opacity-50"
            />
          </label>
          <label className="block text-xs text-neutral-400">
            模板
            <select
              value={form.template}
              disabled={!isCreating}
              onChange={(event) => setForm({ ...form, template: event.target.value })}
              className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100 disabled:opacity-50"
            >
              <option value="">（选择模板）</option>
              {(templatesQuery.data?.templates ?? []).map((id) => (
                <option key={id} value={id}>{id}</option>
              ))}
            </select>
          </label>
          <label className="block text-xs text-neutral-400">
            display_name
            <input
              value={form.display_name}
              onChange={(event) => setForm({ ...form, display_name: event.target.value })}
              className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
            />
          </label>
          <label className="block text-xs text-neutral-400">
            model
            <select
              value={modelCustom ? '__custom__' : form.model}
              onChange={(event) => {
                const custom = event.target.value === '__custom__'
                setModelCustom(custom)
                if (!custom) setForm({ ...form, model: event.target.value })
              }}
              className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
            >
              <option value="">（沿用模板）</option>
              <option value="__custom__">自定义…</option>
              {modelOptions.map((group) => (
                <optgroup key={group.provider} label={group.provider}>
                  {group.models.map((model) => (
                    <option key={model} value={model}>{model}</option>
                  ))}
                </optgroup>
              ))}
            </select>
          </label>
          {modelCustom && (
            <input
              value={form.model}
              placeholder="自定义 model id"
              onChange={(event) => setForm({ ...form, model: event.target.value })}
              className="w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
            />
          )}
          <label className="block text-xs text-neutral-400">
            tags（逗号分隔）
            <input
              value={form.tags}
              onChange={(event) => setForm({ ...form, tags: event.target.value })}
              className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
            />
          </label>
          <label className="block text-xs text-neutral-400">
            persona_file{isCreating && '（新建后经编辑态设置）'}
            <input
              value={form.persona_file}
              disabled={isCreating}
              onChange={(event) => setForm({ ...form, persona_file: event.target.value })}
              className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100 disabled:opacity-50"
            />
          </label>
          <div className="flex items-center gap-2 pt-1">
            <Btn type="submit" tone="primary" disabled={saveMutation.isPending}>
              {saveMutation.isPending ? '提交中…' : isCreating ? '创建' : '保存'}
            </Btn>
            <Btn tone="ghost" onClick={startCreate}>重置</Btn>
            <span className="text-[11px] text-neutral-600">可编辑字段：{AGENT_EDIT_FIELDS.join(' / ')}</span>
          </div>
          {formError && <ErrorAlert>{formError}</ErrorAlert>}
          {templatesQuery.isError && (
            <p className="text-[11px] text-neutral-500">模板列表未加载（需要 token）——新建时手填模板 id 亦可。</p>
          )}
        </form>
      </Panel>
    </div>
  )
}
