// 指标视图：llm.metrics.snapshot（按 session_key 匿名查）+ metrics.scheduling
// （token 闸后）。会话键从 sessions.list 取。

import { useState } from 'react'
import { useQuery } from '@tanstack/react-query'
import { metricsScheduling, metricsSnapshot, sessionsList } from '../api/commands'
import { Badge, Empty, ErrorAlert, Loading, Panel, Row, errorText } from '../components/ui'

export function MetricsPage() {
  const sessionsQuery = useQuery({ queryKey: ['sessions'], queryFn: () => sessionsList() })
  const [sessionKey, setSessionKey] = useState('')
  const snapshotQuery = useQuery({
    queryKey: ['metrics', sessionKey],
    queryFn: () => metricsSnapshot(sessionKey),
    enabled: sessionKey !== '',
    retry: false,
  })
  const schedulingQuery = useQuery({
    queryKey: ['metrics', 'scheduling'],
    queryFn: () => metricsScheduling(),
    retry: false,
  })

  const entries = sessionsQuery.data?.entries ?? []
  const snapshot = snapshotQuery.data

  return (
    <div className="grid gap-3 lg:grid-cols-[320px_1fr]">
      <Panel title="选择会话">
        <select
          value={sessionKey}
          onChange={(event) => setSessionKey(event.target.value)}
          className="w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
          aria-label="选择会话"
        >
          <option value="">（选择会话键）</option>
          {entries.map((entry) => (
            <option key={entry.session_key} value={entry.session_key}>{entry.session_key}</option>
          ))}
        </select>
        <p className="mt-2 text-[11px] text-neutral-500">
          llm.metrics.snapshot 按会话键返回注册表快照；调度侧全局指标在右侧下方。
        </p>
        {schedulingQuery.isError && (
          <p className="mt-1 text-[11px] text-neutral-500">调度指标需要 token：{errorText(schedulingQuery.error)}</p>
        )}
      </Panel>

      <div className="space-y-3">
        <Panel title={sessionKey ? `LLM 指标快照 · ${sessionKey}` : 'LLM 指标快照'}>
          {sessionKey === '' ? (
            <Empty>先选择一个会话键</Empty>
          ) : snapshotQuery.isLoading ? (
            <Loading />
          ) : snapshotQuery.isError ? (
            <ErrorAlert>{errorText(snapshotQuery.error)}</ErrorAlert>
          ) : (
            <div>
              {Object.entries(snapshot ?? {}).map(([key, value]) => (
                <Row key={key} label={key}>
                  {typeof value === 'string' ? value : JSON.stringify(value)}
                </Row>
              ))}
              {Object.keys(snapshot ?? {}).length === 0 && <Empty>该会话尚无指标记录</Empty>}
            </div>
          )}
        </Panel>

        <Panel title="调度指标（全局）">
          {schedulingQuery.isLoading ? (
            <Loading />
          ) : schedulingQuery.isError ? (
            <ErrorAlert>{errorText(schedulingQuery.error)}</ErrorAlert>
          ) : (
            <div>
              {Object.entries(schedulingQuery.data ?? {}).map(([key, value]) => (
                <Row key={key} label={key}>
                  {typeof value === 'string' ? value : JSON.stringify(value)}
                </Row>
              ))}
            </div>
          )}
        </Panel>
      </div>
    </div>
  )
}

export function MetricsBadge() {
  return <Badge tone="muted">按会话查询</Badge>
}
