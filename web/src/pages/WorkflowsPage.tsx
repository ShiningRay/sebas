// 工作流视图：workflows.list（含 directory.skipped：目录里有但没装载的文件 +
// 原因，运维能看「我加的 workflow 为什么没生效」）+ create/update/delete/enable
// 写命令（source 为 DSL 全文，update 带 if_revision 乐观并发）。

import { useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import {
  workflowsCreate,
  workflowsDelete,
  workflowsEnable,
  workflowsList,
  workflowsUpdate,
} from '../api/commands'
import type { WorkflowEntry } from '../api/types'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

function triggerTone(type: string): 'ok' | 'warn' | 'error' | 'muted' | 'info' {
  if (type === 'cron') return 'info'
  if (type === 'event') return 'ok'
  if (type === 'webhook') return 'warn'
  return 'muted'
}

function TriggerBadge({ entry }: { entry: WorkflowEntry }) {
  return (
    <Badge tone={triggerTone(entry.trigger.type)}>
      {entry.trigger.type}
      {entry.trigger.schedule ? ` ${entry.trigger.schedule}` : ''}
    </Badge>
  )
}

export function WorkflowsPage() {
  const queryClient = useQueryClient()
  const query = useQuery({ queryKey: ['workflows'], queryFn: workflowsList })
  const [editingId, setEditingId] = useState<string | null>(null)
  const [source, setSource] = useState('')
  const [newSource, setNewSource] = useState('')
  const [opError, setOpError] = useState('')
  const [opNotice, setOpNotice] = useState('')

  const invalidate = async () => {
    await queryClient.invalidateQueries({ queryKey: ['workflows'] })
  }

  const createMutation = useMutation({
    mutationFn: () => workflowsCreate(newSource),
    onSuccess: async (receipt) => {
      setOpError('')
      setOpNotice(`已创建 ${String((receipt as { id?: string }).id ?? '')}`)
      setNewSource('')
      await invalidate()
    },
    onError: (error) => {
      setOpNotice('')
      setOpError(errorText(error))
    },
  })

  const updateMutation = useMutation({
    mutationFn: (input: { id: string; revision: string | null }) =>
      workflowsUpdate(input.id, source, input.revision ?? undefined),
    onSuccess: async (receipt) => {
      setOpError('')
      setOpNotice(`已更新 ${String((receipt as { id?: string }).id ?? editingId ?? '')}`)
      await invalidate()
    },
    onError: (error) => {
      setOpNotice('')
      setOpError(errorText(error))
    },
  })

  const deleteMutation = useMutation({
    mutationFn: (id: string) => workflowsDelete(id),
    onSuccess: async () => {
      setOpError('')
      setOpNotice(`已删除 ${editingId ?? ''}`)
      setEditingId(null)
      await invalidate()
    },
    onError: (error) => {
      setOpNotice('')
      setOpError(errorText(error))
    },
  })

  const enableMutation = useMutation({
    mutationFn: (input: { id: string; enabled: boolean }) => workflowsEnable(input.id, input.enabled),
    onSuccess: async () => {
      setOpError('')
      await invalidate()
    },
    onError: (error) => {
      setOpNotice('')
      setOpError(errorText(error))
    },
  })

  const workflows = query.data?.workflows ?? []
  const skipped = query.data?.directory.skipped ?? []
  const editing = workflows.find((entry) => entry.id === editingId) ?? null

  function startEdit(entry: WorkflowEntry) {
    setEditingId(entry.id)
    setSource('')
    setOpError('')
    setOpNotice('')
  }

  return (
    <div className="space-y-3">
      <Panel title={`工作流${query.data ? `（${workflows.length}）` : ''}`}>
        {query.isLoading && <Loading />}
        {query.isError && <ErrorAlert>{errorText(query.error)}</ErrorAlert>}
        {query.data && workflows.length === 0 && <Empty>没有已装载的工作流</Empty>}
        <ul className="space-y-1.5">
          {workflows.map((entry) => (
            <li key={entry.id} className="rounded border border-neutral-800 bg-neutral-900 px-2.5 py-2">
              <div className="flex flex-wrap items-center gap-2">
                <strong className="text-sm text-neutral-100">{entry.id}</strong>
                <Badge tone={entry.enabled ? 'ok' : 'muted'}>{entry.enabled ? 'enabled' : 'disabled'}</Badge>
                <TriggerBadge entry={entry} />
                <span className="text-[11px] text-neutral-500">{entry.actions_count} actions · rev {entry.revision?.slice(0, 8) ?? '—'}</span>
                <span className="ml-auto flex items-center gap-1.5">
                  <Btn tone="ghost" onClick={() => startEdit(entry)}>编辑</Btn>
                  <Btn
                    disabled={enableMutation.isPending}
                    onClick={() => enableMutation.mutate({ id: entry.id, enabled: !entry.enabled })}
                  >
                    {entry.enabled ? '停用' : '启用'}
                  </Btn>
                  <Btn
                    tone="danger"
                    disabled={deleteMutation.isPending}
                    onClick={() => {
                      if (window.confirm(`确认删除工作流 ${entry.id}？`)) deleteMutation.mutate(entry.id)
                    }}
                  >
                    删除
                  </Btn>
                </span>
              </div>
              {entry.description && <p className="mt-1 text-xs text-neutral-400">{entry.description}</p>}
            </li>
          ))}
        </ul>
        {skipped.length > 0 && (
          <div className="mt-3 rounded border border-amber-900 bg-amber-950/40 px-2.5 py-2">
            <h3 className="text-xs font-medium text-amber-300">目录中未装载（{skipped.length}）</h3>
            <ul className="mt-1 space-y-1">
              {skipped.map((item) => (
                <li key={item.file} className="text-[11px] text-amber-200/80">
                  <code>{item.file}</code> — {item.reason}
                </li>
              ))}
            </ul>
          </div>
        )}
        {opNotice && <p className="mt-2 text-xs text-emerald-400">{opNotice}</p>}
        {opError && <ErrorAlert>{opError}</ErrorAlert>}
      </Panel>

      <Panel title={editing ? `编辑工作流 · ${editing.id}` : '新建工作流（DSL 源文）'}>
        {editing ? (
          <>
            <p className="mb-2 text-[11px] text-neutral-500">
              提交全文替换；revision {editing.revision?.slice(0, 12) ?? '—'} 作为 if_revision 乐观并发依据。
            </p>
            <textarea
              value={source}
              rows={10}
              onChange={(event) => setSource(event.target.value)}
              className="w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 font-mono text-xs text-neutral-100"
            />
            <div className="mt-2 flex items-center gap-2">
              <Btn
                tone="primary"
                disabled={updateMutation.isPending || source.trim() === ''}
                onClick={() => updateMutation.mutate({ id: editing.id, revision: editing.revision })}
              >
                保存
              </Btn>
              <Btn tone="ghost" onClick={() => setEditingId(null)}>取消</Btn>
            </div>
          </>
        ) : (
          <>
            <textarea
              value={newSource}
              rows={10}
              placeholder="workflow DSL 全文（id / trigger / actions …）"
              onChange={(event) => setNewSource(event.target.value)}
              className="w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 font-mono text-xs text-neutral-100"
            />
            <div className="mt-2">
              <Btn
                tone="primary"
                disabled={createMutation.isPending || newSource.trim() === ''}
                onClick={() => createMutation.mutate()}
              >
                创建
              </Btn>
            </div>
          </>
        )}
      </Panel>
    </div>
  )
}

// 触发器视图：从 workflows.list 派生（workflow.trigger 是唯一已接线来源）。
export function TriggersPage() {
  const query = useQuery({ queryKey: ['workflows'], queryFn: workflowsList })
  const workflows = query.data?.workflows ?? []

  return (
    <Panel title={`触发器（从工作流派生 · ${workflows.length}）`}>
      {query.isLoading && <Loading />}
      {query.isError && <ErrorAlert>{errorText(query.error)}</ErrorAlert>}
      {query.data && workflows.length === 0 && <Empty>没有已装载的工作流触发器</Empty>}
      <ul className="space-y-1.5">
        {workflows.map((entry) => (
          <li key={entry.id} className="flex flex-wrap items-center gap-2 rounded border border-neutral-800 bg-neutral-900 px-2.5 py-2">
            <TriggerBadge entry={entry} />
            <strong className="text-sm text-neutral-100">{entry.id}</strong>
            {entry.trigger.source && <code className="text-[11px] text-neutral-500">{entry.trigger.source}</code>}
            <span className="ml-auto text-[11px] text-neutral-500">{entry.enabled ? '启用中' : '已停用'}</span>
          </li>
        ))}
      </ul>
      <p className="mt-2 text-[11px] text-neutral-500">
        触发器由 workflow DSL 定义（cron / event / webhook / account），经 workflows.list 只读派生；
        修改触发器即编辑对应工作流源文。
      </p>
    </Panel>
  )
}
