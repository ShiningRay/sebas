// 会话视图（契约 §5.3 / WP4-WP5 补记）：
// - 三分区列表（运行中 / Fork 运行中 / 归档），与 sessions.list 过滤口径一致。
// - 转录：先拉快照再按 after_cursor 增量；归档会话拒绝游标 → 整份回放；
//   PAGE_SIZE=200，DOM 窗口 800（更早条目只留计数）。
// - 提交：只有 agent:<id>:local:tui:<peer> 会话可输入；200 只表示已入 bus，
//   终态看 tui.submissions.get 与 tui.admission 事件；幂等键复用，conflict 不换键重发。
// - 生命周期：归档（单会话）；休眠与 GC 是批量运维操作，放工具条。

import { useCallback, useEffect, useRef, useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { sessionsArchive, sessionsDormant, sessionsGc, sessionsList, sessionsRead } from '../api/commands'
import type { SessionEntry, SubmissionRecord, TranscriptEntry } from '../api/types'
import {
  SubmissionTracker,
  isTuiSession,
  partitionSessions,
  submissionView,
} from '../lib/semantics'
import { eventFeed } from '../lib/sse'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

const PAGE_SIZE = 200
const VIRTUAL_THRESHOLD = 800

export function SessionsPage() {
  const queryClient = useQueryClient()
  const listQuery = useQuery({ queryKey: ['sessions'], queryFn: () => sessionsList() })
  const entries = listQuery.data?.entries ?? []
  const partitions = partitionSessions(entries)

  const [selected, setSelected] = useState<{ key: string; archived: boolean } | null>(null)
  const [transcript, setTranscript] = useState<TranscriptEntry[]>([])
  const [cursor, setCursor] = useState<number | null>(null)
  const [hasMore, setHasMore] = useState(false)
  const [transcriptError, setTranscriptError] = useState('')
  const [opsError, setOpsError] = useState('')

  // 选中后加载转录（快照 + 分页游标）。
  const loadTranscript = useCallback(
    async (key: string, archived: boolean, afterCursor: number | null) => {
      try {
        const payload = await sessionsRead({
          session_key: key,
          limit: archived ? undefined : PAGE_SIZE,
          after_cursor: archived || afterCursor === null ? undefined : afterCursor,
        })
        // entries 是 JSON 字符串数组（服务层 to_json），此处二次解析为对象。
        const incoming = (payload.entries ?? []).map((entry) =>
          typeof entry === 'string' ? (JSON.parse(entry) as TranscriptEntry) : entry,
        )
        setTranscript((prev) => (afterCursor === null ? incoming : [...prev, ...incoming]))
        const last = incoming.at(-1)
        if (last && typeof last.cursor === 'number') setCursor(last.cursor)
        setHasMore(payload.has_more === true)
        setTranscriptError('')
      } catch (error) {
        setTranscriptError(errorText(error))
      }
    },
    [],
  )

  function selectSession(entry: SessionEntry) {
    const archived = entry.status === 'archived'
    setSelected({ key: entry.session_key, archived })
    setTranscript([])
    setCursor(null)
    setHasMore(false)
    setTranscriptError('')
    void loadTranscript(entry.session_key, archived, null)
  }

  // SSE 批次到达 → 对账当前会话（SSE 只作提示，权威仍是查询）。
  useEffect(() => {
    const unsubscribe = eventFeed.addBatchListener(() => {
      if (selected) void loadTranscript(selected.key, selected.archived, cursor)
      void queryClient.invalidateQueries({ queryKey: ['sessions'] })
    })
    return unsubscribe
  }, [selected, cursor, loadTranscript, queryClient])

  // 生命周期操作（token 闸后；服务端错误原文回显）。
  const archiveMutation = useMutation({
    mutationFn: (key: string) => sessionsArchive(key),
    onSuccess: async () => {
      setOpsError('')
      await queryClient.invalidateQueries({ queryKey: ['sessions'] })
    },
    onError: (error) => setOpsError(errorText(error)),
  })
  const dormantMutation = useMutation({
    mutationFn: (days: number) => sessionsDormant(days),
    onSuccess: async () => {
      setOpsError('')
      await queryClient.invalidateQueries({ queryKey: ['sessions'] })
    },
    onError: (error) => setOpsError(errorText(error)),
  })
  const gcMutation = useMutation({
    mutationFn: () => sessionsGc(true),
    onSuccess: async () => {
      setOpsError('')
      await queryClient.invalidateQueries({ queryKey: ['sessions'] })
    },
    onError: (error) => setOpsError(errorText(error)),
  })

  function renderPartition(id: string, label: string, items: SessionEntry[]) {
    return (
      <div key={id} data-partition={id}>
        <h3 className="mb-1 text-xs font-medium text-neutral-400">{label}（{items.length}）</h3>
        {items.length === 0 ? (
          <p className="px-1 py-1 text-[11px] text-neutral-600">无</p>
        ) : (
          <ul className="space-y-1">
            {items.map((entry) => {
              const active = selected?.key === entry.session_key
              return (
                <li key={entry.session_key}>
                  <button
                    type="button"
                    aria-selected={active}
                    onClick={() => selectSession(entry)}
                    className={`w-full rounded border px-2 py-1.5 text-left transition-colors ${
                      active
                        ? 'border-emerald-700 bg-emerald-950/40'
                        : 'border-neutral-800 bg-neutral-900 hover:bg-neutral-800'
                    }`}
                  >
                    <span className="block truncate text-xs text-neutral-100">{entry.session_key}</span>
                    <span className="block text-[11px] text-neutral-500">
                      {[entry.agent_id, entry.kind, entry.status].filter(Boolean).join(' · ')}
                    </span>
                  </button>
                </li>
              )
            })}
          </ul>
        )}
      </div>
    )
  }

  const visible = transcript.slice(-VIRTUAL_THRESHOLD)
  const dropped = transcript.length - visible.length

  return (
    <div className="grid gap-3 lg:grid-cols-[320px_1fr]">
      <div className="space-y-3">
        <Panel
          title="会话"
          actions={
            <div className="flex items-center gap-1.5">
              <Btn
                tone="ghost"
                disabled={dormantMutation.isPending}
                onClick={() => dormantMutation.mutate(14)}
                title="把 14 天前不活跃的会话标记为休眠（批量）"
              >
                {'休眠>14d'}
              </Btn>
              <Btn
                tone="ghost"
                disabled={gcMutation.isPending}
                onClick={() => {
                  if (window.confirm('确认 GC 已归档会话导出目录？（confirm=true）')) gcMutation.mutate()
                }}
              >
                GC
              </Btn>
            </div>
          }
        >
          {listQuery.isLoading && <Loading />}
          {listQuery.isError && <ErrorAlert>{errorText(listQuery.error)}</ErrorAlert>}
          <div className="space-y-3">
            {renderPartition('active', '运行中', partitions.active)}
            {renderPartition('fork', 'Fork 运行中', partitions.fork)}
            {renderPartition('archived', '归档', partitions.archived)}
          </div>
          {opsError && <ErrorAlert>{opsError}</ErrorAlert>}
        </Panel>
      </div>

      <div className="space-y-3">
        {selected ? (
          <>
            <Panel
              title={<span className="break-all">{selected.key}</span>}
              actions={
                <div className="flex items-center gap-1.5">
                  {selected.archived && <Badge tone="warn">归档只读 · 整份回放</Badge>}
                  {!selected.archived && <Badge tone="ok">可增量</Badge>}
                  {!selected.archived && (
                    <Btn
                      tone="danger"
                      disabled={archiveMutation.isPending}
                      onClick={() => archiveMutation.mutate(selected.key)}
                    >
                      归档
                    </Btn>
                  )}
                </div>
              }
            >
              <div className="mb-1 flex items-center justify-between text-[11px] text-neutral-500">
                <span>
                  {transcript.length} 条{dropped > 0 ? ` · 更早 ${dropped} 条未渲染` : ''}
                </span>
                {hasMore && cursor !== null && !selected.archived && (
                  <Btn tone="ghost" onClick={() => void loadTranscript(selected.key, false, cursor)}>
                    加载更早（下一页）
                  </Btn>
                )}
              </div>
              {transcriptError && <ErrorAlert>{transcriptError}</ErrorAlert>}
              <div className="h-[46vh] overflow-auto rounded bg-neutral-950 px-3 py-2">
                {visible.length === 0 ? (
                  <Empty>没有转录条目</Empty>
                ) : (
                  visible.map((entry) => (
                    <div key={entry.cursor} className="border-b border-neutral-900 py-1.5 last:border-b-0">
                      <div className="flex items-center gap-2 text-[11px] text-neutral-500">
                        <Badge tone={entry.role === 'user' ? 'info' : 'muted'}>{entry.role}</Badge>
                        <span>{entry.created_at}</span>
                        <span className="ml-auto">cursor {entry.cursor}</span>
                      </div>
                      <p className="mt-0.5 whitespace-pre-wrap break-words text-xs text-neutral-200">{entry.content}</p>
                    </div>
                  ))
                )}
              </div>
            </Panel>
            <Composer
              sessionKey={selected.key}
              archived={selected.archived}
              onSettled={() => {
                if (selected) void loadTranscript(selected.key, selected.archived, cursor)
              }}
            />
          </>
        ) : (
          <Panel title="转录">
            <Empty>从左侧选择一个会话</Empty>
          </Panel>
        )}
      </div>
    </div>
  )
}

// ---- 提交状态机（M9.1-WP5）：与页面解耦的状态都收在 Composer 内 ----

function Composer({
  sessionKey,
  archived,
  onSettled,
}: {
  sessionKey: string
  archived: boolean
  onSettled: () => void
}) {
  const queryClient = useQueryClient()
  const trackerRef = useRef(new SubmissionTracker())
  const [record, setRecord] = useState<SubmissionRecord | null>(null)
  const [composerError, setComposerError] = useState('')
  const [input, setInput] = useState('')
  const pollRef = useRef<ReturnType<typeof setInterval> | null>(null)

  const tui = isTuiSession(sessionKey)

  // 刷新恢复：先按持久快照找回，再以服务端状态覆盖；非终态则继续轮询。
  useEffect(() => {
    setRecord(null)
    setComposerError('')
    if (!tui) return
    const tracker = trackerRef.current
    void tracker.restore(sessionKey).then((restored) => {
      if (restored) {
        setRecord(restored)
        if (!submissionView(restored.status).terminal) startPoll(restored)
      }
    })
    return () => stopPoll()
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [sessionKey])

  function stopPoll() {
    if (pollRef.current) clearInterval(pollRef.current)
    pollRef.current = null
  }

  function startPoll(from: SubmissionRecord) {
    stopPoll()
    pollRef.current = setInterval(() => {
      void trackerRef.current.refresh(from).then((next) => {
        if (!next) {
          stopPoll()
          setRecord(null)
          return
        }
        setRecord(next)
        if (submissionView(next.status).terminal) {
          stopPoll()
          // 终态后对账一次转录（SSE 事件路径另有批次对账，这里是轮询路径）。
          onSettled()
          void queryClient.invalidateQueries({ queryKey: ['sessions'] })
        }
      })
    }, 1000)
  }

  // SSE admission 事件到达 → 立即更新（权威仍是轮询与查询）。
  useEffect(() => {
    const unsubscribe = eventFeed.addBatchListener((events) => {
      for (const event of events) {
        if (event.type !== 'event.tui.admission') continue
        const payload = (event.parsed as { payload?: Record<string, unknown> } | null)?.payload
        setRecord((current) => {
          if (!current) return current
          if (String(payload?.client_submission_id ?? '') !== current.clientSubmissionId) return current
          const next: SubmissionRecord = {
            ...current,
            status: String(payload?.status ?? current.status),
            reason: (payload?.reason as string | undefined) ?? current.reason,
          }
          if (submissionView(next.status).terminal) stopPoll()
          return next
        })
      }
    })
    return unsubscribe
  }, [])

  async function send(reuseId: string | null) {
    const content = input.trim()
    if (content === '') return
    const tracker = trackerRef.current
    const result = await tracker.submit(sessionKey, content, reuseId)
    if (result.kind === 'ok') {
      setComposerError('')
      setInput('')
      setRecord(result.record)
      if (!submissionView(result.record.status).terminal) startPoll(result.record)
    } else if (result.kind === 'conflict') {
      // 同键不同文：如实呈现，不静默换键重发（换键等于二次入 bus）。
      setComposerError('client_submission_conflict · 同一提交键内容不同，未重发')
    } else {
      setComposerError(`发送失败：${result.error}（可重试，复用同一提交键）`)
    }
  }

  const view = record ? submissionView(record.status, record.reason) : null
  const canRetry = record !== null && record.status === 'error' && record.content === input.trim()

  if (archived) {
    return (
      <Panel title="对话输入">
        <Empty>归档会话只读，不能提交</Empty>
      </Panel>
    )
  }

  return (
    <Panel title="对话输入">
      {!tui ? (
        <Empty>该会话不是 tui 本地会话（agent:&lt;id&gt;:local:tui:&lt;peer&gt;），不能提交</Empty>
      ) : (
        <>
          <div className="flex items-end gap-2">
            <textarea
              value={input}
              rows={2}
              disabled={false}
              placeholder="Enter 发送；Shift+Enter 换行"
              onChange={(event) => setInput(event.target.value)}
              onKeyDown={(event) => {
                if (event.key === 'Enter' && !event.shiftKey) {
                  event.preventDefault()
                  void send(canRetry ? record!.clientSubmissionId : null)
                }
              }}
              className="min-w-0 flex-1 resize-y rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
            />
            <Btn
              tone="primary"
              disabled={input.trim() === ''}
              onClick={() => void send(canRetry ? record!.clientSubmissionId : null)}
            >
              发送
            </Btn>
          </div>
          <div className="mt-1.5 flex items-center gap-2 text-[11px]">
            {view ? (
              <Badge tone={view.tone === 'ok' ? 'ok' : view.tone === 'error' ? 'error' : 'warn'}>
                {view.label}
                {view.detail ? ` · ${view.detail}` : ''}
              </Badge>
            ) : (
              <span className="text-neutral-500">打开状态只代表「已入 bus」，终态看准入状态</span>
            )}
            {record && <span className="text-neutral-600">{record.clientSubmissionId}</span>}
          </div>
          {composerError && <ErrorAlert>{composerError}</ErrorAlert>}
        </>
      )}
    </Panel>
  )
}

// 订阅经 eventFeed.addBatchListener（多订阅者安全）；页面卸载即退订。
