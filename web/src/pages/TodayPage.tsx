// 今天视图（契约 WP6 补记）：today.view 三组呈现（今日固定 / 任务 / 收件箱）
// + 日终四操作（complete / reschedule / narrow / to_inbox）。
// reschedule 需 new_planned_at、narrow 需 completion_condition，缺失前端拦截
// 不发请求；非法 op / 未知承诺由服务端 400 / 404 兜底，错误原文回显。

import { useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { todayDayend, todayView } from '../api/commands'
import type { TodayRow } from '../api/types'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

const TODAY_LABELS: Record<string, string> = {
  complete: '完成',
  reschedule: '改期',
  narrow: '收窄',
  to_inbox: '退回收件箱',
}

// 终态（completed / cancelled）不再给动作；to_inbox 的落点是 dormant。
function todayActions(state: string | null | undefined): string[] {
  const value = String(state ?? '')
  if (value === 'completed' || value === 'cancelled') return []
  return ['complete', 'reschedule', 'narrow', 'to_inbox']
}

type Section = { key: string; label: string; items: TodayRow[] }

function todaySections(payload: {
  current?: TodayRow[]
  tasks?: TodayRow[]
  inbox?: TodayRow[]
}): Section[] {
  const pick = (value?: TodayRow[]) => (Array.isArray(value) ? value : [])
  return [
    { key: 'current', label: '今日固定', items: pick(payload.current) },
    { key: 'tasks', label: '任务', items: pick(payload.tasks) },
    { key: 'inbox', label: '收件箱', items: pick(payload.inbox) },
  ].filter((section) => section.items.length > 0)
}

function TodayItemRow({ item, onDayend, pending }: {
  item: TodayRow
  onDayend: (input: { id: string; op: string; new_planned_at?: string; completion_condition?: string }) => void
  pending: boolean
}) {
  const [condition, setCondition] = useState('')
  const [plannedAt, setPlannedAt] = useState('')
  const [localError, setLocalError] = useState('')

  function act(op: string) {
    setLocalError('')
    if (op === 'reschedule' && !plannedAt) {
      setLocalError('改期需要 new_planned_at')
      return
    }
    if (op === 'narrow' && !condition.trim()) {
      setLocalError('收窄需要 completion_condition')
      return
    }
    onDayend({
      id: String(item.id),
      op,
      new_planned_at: op === 'reschedule' ? plannedAt : undefined,
      completion_condition: op === 'narrow' ? condition.trim() : undefined,
    })
  }

  return (
    <li className="rounded border border-neutral-800 bg-neutral-900 px-2.5 py-2">
      <div className="flex flex-wrap items-center gap-2">
        <strong className="text-sm text-neutral-100">{String(item.outcome ?? item.id)}</strong>
        <Badge tone={item.paused === true ? 'warn' : 'muted'}>{String(item.state ?? '')}</Badge>
        <span className="text-[11px] text-neutral-500">{String(item.due_at ?? '')}</span>
      </div>
      <div className="mt-1.5 flex flex-wrap items-center gap-1.5">
        {todayActions(item.state).map((op) => (
          <Btn key={op} tone={op === 'complete' ? 'primary' : 'default'} disabled={pending} onClick={() => act(op)}>
            {TODAY_LABELS[op] ?? op}
          </Btn>
        ))}
        <input
          type="datetime-local"
          value={plannedAt}
          onChange={(event) => setPlannedAt(event.target.value)}
          className="rounded border border-neutral-700 bg-neutral-950 px-2 py-1 text-xs text-neutral-100"
          aria-label="改期目标时间"
        />
        <input
          type="text"
          value={condition}
          placeholder="narrow 条件"
          onChange={(event) => setCondition(event.target.value)}
          className="w-44 rounded border border-neutral-700 bg-neutral-950 px-2 py-1 text-xs text-neutral-100"
        />
      </div>
      {localError && <ErrorAlert>{localError}</ErrorAlert>}
    </li>
  )
}

export function TodayPage() {
  const queryClient = useQueryClient()
  const query = useQuery({ queryKey: ['today'], queryFn: () => todayView(), retry: false })

  const dayend = useMutation({
    mutationFn: (input: { id: string; op: string; new_planned_at?: string; completion_condition?: string }) =>
      todayDayend(input as Parameters<typeof todayDayend>[0]),
    onSuccess: () => queryClient.invalidateQueries({ queryKey: ['today'] }),
  })

  const payload = query.data
  const sections = payload ? todaySections(payload) : []
  const total = sections.reduce((sum, section) => sum + section.items.length, 0)

  return (
    <div className="space-y-3">
      <Panel
        title="今天"
        actions={
          payload ? (
            <span className="text-[11px] text-neutral-500">
              {sections.map((section) => `${section.label} ${section.items.length}`).join(' · ') || '今天没有待办承诺'}
            </span>
          ) : undefined
        }
      >
        {query.isLoading && <Loading />}
        {query.isError && (
          <>
            <ErrorAlert>{errorText(query.error)}</ErrorAlert>
            <p className="mt-1 text-[11px] text-neutral-500">today.view 在 token 闸后；请先在「设置」页填入管理 token。</p>
          </>
        )}
        {payload && total === 0 && <Empty>今天没有待办承诺</Empty>}
        <div className="space-y-4">
          {sections.map((section) => (
            <div key={section.key}>
              <h3 className="mb-1.5 text-xs font-medium text-neutral-400">{section.label}</h3>
              <ul className="space-y-1.5">
                {section.items.map((item) => (
                  <TodayItemRow
                    key={String(item.id)}
                    item={item}
                    pending={dayend.isPending}
                    onDayend={(input) => dayend.mutate(input)}
                  />
                ))}
              </ul>
            </div>
          ))}
        </div>
        {dayend.isError && <ErrorAlert>{errorText(dayend.error)}</ErrorAlert>}
      </Panel>
      {payload && (
        <Panel title="今日画像（只读）">
          <div className="grid gap-3 text-xs md:grid-cols-2">
            <div>
              <h4 className="mb-1 text-neutral-400">下一个固定承诺</h4>
              {payload.next_fixed ? (
                <p className="text-neutral-200">
                  {String(payload.next_fixed.outcome ?? payload.next_fixed.id)} · {String(payload.next_fixed.due_at ?? '')}
                </p>
              ) : (
                <p className="text-neutral-500">无</p>
              )}
              <h4 className="mb-1 mt-2 text-neutral-400">风险</h4>
              {payload.risks.length === 0 ? (
                <p className="text-neutral-500">无</p>
              ) : (
                <ul className="list-inside list-disc text-neutral-300">
                  {payload.risks.map((risk, index) => (
                    <li key={index}>{typeof risk === 'string' ? risk : JSON.stringify(risk)}</li>
                  ))}
                </ul>
              )}
            </div>
            <div>
              <h4 className="mb-1 text-neutral-400">工作会话（投影）</h4>
              {payload.work_sessions.length === 0 ? (
                <p className="text-neutral-500">无</p>
              ) : (
                <ul className="space-y-1 text-neutral-300">
                  {payload.work_sessions.map((proj, index) => (
                    <li key={index} className="font-mono text-[11px]">
                      {proj.commitment_id} · {proj.planned_window} → {proj.actual}
                    </li>
                  ))}
                </ul>
              )}
            </div>
          </div>
        </Panel>
      )}
    </div>
  )
}
