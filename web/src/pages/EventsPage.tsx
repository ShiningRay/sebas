// 事件视图：SSE 原始事件尾流（共享 eventFeed）。只作提示展示；权威状态
// 一律由各视图的查询承载。事件流在 token 闸后——401 时给出去设置页的指引。

import { useSyncExternalStore } from 'react'
import { eventFeed } from '../lib/sse'
import { Badge, Btn, Empty, Panel } from '../components/ui'

export function EventsPage() {
  const snapshot = useSyncExternalStore(eventFeed.subscribe, eventFeed.getSnapshot.bind(eventFeed))
  const status = snapshot.status

  const statusTone =
    status === 'live' ? 'ok' : status === 'retry' || status === 'connecting' ? 'warn' : status === 'needs-token' ? 'error' : 'muted'

  return (
    <Panel
      title="事件流（SSE）"
      actions={
        <div className="flex items-center gap-1.5">
          <Badge tone={statusTone}>
            {status === 'live'
              ? '实时'
              : status === 'connecting'
                ? '连接中'
                : status === 'retry'
                  ? '重连中（指数退避）'
                  : status === 'needs-token'
                    ? '需要 token'
                    : status === 'stopped'
                      ? '已停止'
                      : '未连接'}
          </Badge>
          <Btn tone="ghost" onClick={() => eventFeed.clear()}>清屏</Btn>
        </div>
      }
    >
      {status === 'needs-token' && (
        <p className="mb-2 text-xs text-amber-300">
          事件流在 token 闸后：请到「设置」页填入管理 token（SEBAS_HTTP_TOKEN）。
        </p>
      )}
      {snapshot.events.length === 0 ? (
        <Empty>暂无事件（连接后新的到达事件会实时出现在这里）</Empty>
      ) : (
        <ul className="max-h-[60vh] space-y-1 overflow-auto">
          {snapshot.events.map((event) => (
            <li key={event.id} className="rounded bg-neutral-950 px-2 py-1.5">
              <div className="flex items-center gap-2 text-[11px] text-neutral-500">
                <Badge tone="muted">{event.type}</Badge>
                <span className="ml-auto">{new Date(event.at).toLocaleTimeString()}</span>
              </div>
              <pre className="mt-0.5 overflow-hidden text-[11px] whitespace-pre-wrap text-neutral-300">
                {event.raw.length > 400 ? `${event.raw.slice(0, 400)}…` : event.raw}
              </pre>
            </li>
          ))}
        </ul>
      )}
      <p className="mt-2 text-[11px] text-neutral-500">
        断线退避 1s→2s→…→30s；重连成功后自动对账一次（SSE 只发提示与游标，权威状态走持久快照）。
      </p>
    </Panel>
  )
}
