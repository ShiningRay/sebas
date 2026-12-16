// 分叉·合并视图（契约 §7 WP4 补记）：只呈现一级——根会话 + 其 fork_child
// （按 agent_id 归组，条目不含父会话键）；fork / join 写命令需 token。

import { useState } from 'react'
import { useMutation, useQuery } from '@tanstack/react-query'
import { fork, join, sessionsList } from '../api/commands'
import type { SessionEntry } from '../api/types'
import { forkBranches } from '../lib/semantics'
import { Badge, Btn, Empty, ErrorAlert, Panel, errorText } from '../components/ui'

export function ForksPage() {
  const [result, setResult] = useState('')
  const [opError, setOpError] = useState('')
  const [task, setTask] = useState('')
  const [count, setCount] = useState('1')
  const [mode, setMode] = useState('allSettled')
  const [deadline, setDeadline] = useState('3600')
  const [role, setRole] = useState('')
  const [parentSession, setParentSession] = useState('')

  function buildPayload(): Record<string, unknown> {
    const body: Record<string, unknown> = { task: task.trim() }
    const parsedCount = Number.parseInt(count, 10)
    if (Number.isFinite(parsedCount) && parsedCount !== 1) body.count = parsedCount
    if (mode !== 'allSettled') body.mode = mode
    const parsedDeadline = Number.parseInt(deadline, 10)
    if (Number.isFinite(parsedDeadline) && parsedDeadline !== 3600) body.deadline = parsedDeadline
    if (role.trim() !== '') body.role = role.trim()
    if (parentSession.trim() !== '') body.parent_session = parentSession.trim()
    return body
  }

  const forkMutation = useMutation({
    mutationFn: () => fork(buildPayload()),
    onSuccess: (receipt) => {
      setOpError('')
      setResult(JSON.stringify(receipt, null, 2))
    },
    onError: (error) => {
      setOpError(errorText(error))
      setResult('')
    },
  })
  const joinMutation = useMutation({
    mutationFn: () => join(buildPayload()),
    onSuccess: (receipt) => {
      setOpError('')
      setResult(JSON.stringify(receipt, null, 2))
    },
    onError: (error) => {
      setOpError(errorText(error))
      setResult('')
    },
  })

  const sessionsQuery = useQuery({ queryKey: ['sessions'], queryFn: () => sessionsList() })
  const branches = sessionsQuery.data ? branchesOf(sessionsQuery.data.entries) : []

  return (
    <div className="grid gap-3 lg:grid-cols-[1fr_360px]">
      <Panel title="Fork 一级分支">
        {sessionsQuery.data && branches.length === 0 && <Empty>没有 fork 关系</Empty>}
        <ul className="space-y-2">
          {branches.map(({ root, branches: children }) => (
            <li key={root.session_key} className="rounded border border-neutral-800 bg-neutral-900 px-2.5 py-2">
              <div className="flex items-center gap-2">
                <code className="min-w-0 flex-1 truncate text-xs text-neutral-100">{root.session_key}</code>
                <Badge tone={root.status === 'archived' ? 'muted' : 'ok'}>{root.status}</Badge>
              </div>
              <ul className="mt-1.5 space-y-1 border-l border-neutral-700 pl-3">
                {children.map((child) => (
                  <li key={child.session_key} className="flex flex-wrap items-center gap-2">
                    <code className="min-w-0 flex-1 truncate text-[11px] text-neutral-300">{child.session_key}</code>
                    <Badge tone={child.status === 'archived' ? 'muted' : 'warn'}>{child.status}</Badge>
                    <span className="text-[11px] text-neutral-500">{child.last_active_at ?? ''}</span>
                  </li>
                ))}
              </ul>
            </li>
          ))}
        </ul>
        <p className="mt-2 text-[11px] text-neutral-500">
          二级 fork 不在此展开（由会话页承载）；fork 会话运行中只读，归档整份回放。
        </p>
      </Panel>

      <Panel title="发起 Fork / Join（token）">
        <div className="space-y-2">
          <label className="block text-xs text-neutral-400">
            task（必填，编排任务描述）
            <textarea
              value={task}
              rows={3}
              onChange={(event) => setTask(event.target.value)}
              className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
            />
          </label>
          <div className="grid grid-cols-2 gap-2">
            <label className="block text-xs text-neutral-400">
              count（分身数）
              <input
                type="number"
                min={1}
                value={count}
                onChange={(event) => setCount(event.target.value)}
                className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
              />
            </label>
            <label className="block text-xs text-neutral-400">
              mode
              <select
                value={mode}
                onChange={(event) => setMode(event.target.value)}
                className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
              >
                <option value="allSettled">allSettled</option>
                <option value="firstSuccess">firstSuccess</option>
              </select>
            </label>
            <label className="block text-xs text-neutral-400">
              deadline（秒）
              <input
                type="number"
                min={1}
                value={deadline}
                onChange={(event) => setDeadline(event.target.value)}
                className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
              />
            </label>
            <label className="block text-xs text-neutral-400">
              role（可选）
              <input
                value={role}
                onChange={(event) => setRole(event.target.value)}
                className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
              />
            </label>
          </div>
          <label className="block text-xs text-neutral-400">
            parent_session（可选，缺省 agent:main:internal:main:fork-cli）
            <input
              value={parentSession}
              onChange={(event) => setParentSession(event.target.value)}
              className="mt-1 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 font-mono text-xs text-neutral-100"
            />
          </label>
          <div className="flex items-center gap-2">
            <Btn
              tone="primary"
              disabled={forkMutation.isPending || task.trim() === ''}
              onClick={() => forkMutation.mutate()}
            >
              Fork
            </Btn>
            <Btn
              disabled={joinMutation.isPending || task.trim() === ''}
              onClick={() => joinMutation.mutate()}
            >
              Join
            </Btn>
          </div>
          {opError && <ErrorAlert>{opError}</ErrorAlert>}
          {result && (
            <pre className="max-h-48 overflow-auto rounded bg-neutral-950 px-2 py-1.5 text-[11px] text-neutral-300">
              {result}
            </pre>
          )}
        </div>
      </Panel>
    </div>
  )
}

function branchesOf(entries: SessionEntry[]) {
  return forkBranches(entries).filter(({ branches }) => branches.length > 0)
}
