// 承诺视图：commitments.list（token 闸后）。状态过滤 + 全字段表格；
// 状态操作走「今天」页的日终入口（承诺状态只经矩阵入口，服务端 update 不触碰 state）。

import { useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { commitmentsList } from '../api/commands'
import { Badge, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

const STATES = ['', 'active', 'dormant', 'paused', 'completed', 'cancelled']

function stateTone(state: string): 'ok' | 'warn' | 'error' | 'muted' | 'info' {
  if (state === 'active') return 'info'
  if (state === 'completed') return 'ok'
  if (state === 'paused') return 'warn'
  if (state === 'cancelled') return 'error'
  return 'muted'
}

export function CommitmentsPage() {
  const [state, setState] = useState('')
  const query = useQuery({
    queryKey: ['commitments', state],
    queryFn: () => commitmentsList(state ? { state } : undefined),
    retry: false,
  })
  const rows = query.data?.commitments ?? []

  return (
    <Panel
      title={`承诺${query.data ? `（${rows.length}）` : ''}`}
      actions={
        <select
          value={state}
          onChange={(event) => setState(event.target.value)}
          className="rounded border border-neutral-700 bg-neutral-950 px-2 py-1 text-xs text-neutral-100"
          aria-label="状态过滤"
        >
          {STATES.map((value) => (
            <option key={value} value={value}>{value === '' ? '全部状态' : value}</option>
          ))}
        </select>
      }
    >
      {query.isLoading && <Loading />}
      {query.isError && <ErrorAlert>{errorText(query.error)}</ErrorAlert>}
      {query.data && rows.length === 0 && <Empty>没有承诺</Empty>}
      {rows.length > 0 && (
        <div className="overflow-x-auto">
          <table className="w-full text-left text-xs">
            <thead>
              <tr className="text-neutral-500">
                <th className="px-2 py-1">id</th>
                <th className="px-2 py-1">outcome</th>
                <th className="px-2 py-1">state</th>
                <th className="px-2 py-1">owner</th>
                <th className="px-2 py-1">due_at</th>
                <th className="px-2 py-1">next_wake_at</th>
                <th className="px-2 py-1">paused</th>
                <th className="px-2 py-1">source</th>
              </tr>
            </thead>
            <tbody>
              {rows.map((row, index) => (
                <tr key={String(row.id ?? index)} className="border-t border-neutral-800">
                  <td className="px-2 py-1 font-mono text-[11px] text-neutral-400">{String(row.id ?? '')}</td>
                  <td className="max-w-64 truncate px-2 py-1 text-neutral-100" title={String(row.outcome ?? '')}>
                    {String(row.outcome ?? '')}
                  </td>
                  <td className="px-2 py-1"><Badge tone={stateTone(String(row.state ?? ''))}>{String(row.state ?? '')}</Badge></td>
                  <td className="px-2 py-1 text-neutral-400">{String(row.owner ?? '')}</td>
                  <td className="px-2 py-1 text-neutral-400">{String(row.due_at ?? '')}</td>
                  <td className="px-2 py-1 text-neutral-400">{String(row.next_wake_at ?? '')}</td>
                  <td className="px-2 py-1">{row.paused === true ? <Badge tone="warn">已暂停</Badge> : ''}</td>
                  <td className="max-w-48 truncate px-2 py-1 text-neutral-500" title={String(row.source ?? '')}>
                    {String(row.source ?? '')}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      <p className="mt-2 text-[11px] text-neutral-500">
        状态变更走「今天」页的日终操作（complete / reschedule / narrow / to_inbox）；本页只读呈现。
      </p>
    </Panel>
  )
}
