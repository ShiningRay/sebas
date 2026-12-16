// SSE 事件流（契约 §5.3）：带 header 的 fetch 流式读取，不用 EventSource
// （后者无法设 Authorization，会把 token 逼到 query 上）。
// SSE 只作低延迟提示，不承担权威状态：重连成功后按游标/查询对账一次；
// 断线退避 1s→2s→…→30s 封顶。

import { getToken } from './api'

export const BACKOFF_BASE_MS = 1000
export const BACKOFF_MAX_MS = 30000

export function backoffDelay(attempt: number): number {
  const exp = Math.min(attempt, 5)
  return Math.min(BACKOFF_MAX_MS, BACKOFF_BASE_MS * 2 ** exp)
}

// 从 SSE 字节流缓冲里切出完整事件（以空行分隔）；返回剩余未完成部分。
export function parseSseChunk(buffer: string): { events: string[]; rest: string } {
  const events: string[] = []
  let rest = buffer
  let index: number
  while ((index = rest.indexOf('\n\n')) >= 0) {
    const block = rest.slice(0, index)
    rest = rest.slice(index + 2)
    const data: string[] = []
    for (const line of block.split('\n')) {
      if (line.startsWith('data:')) data.push(line.slice(5).trimStart())
    }
    if (data.length > 0) events.push(data.join('\n'))
  }
  return { events, rest }
}

export type FeedStatus = 'idle' | 'connecting' | 'live' | 'retry' | 'needs-token' | 'stopped'

export interface WireEvent {
  id: number
  type: string
  raw: string
  parsed: unknown
  at: number
}

type FeedListener = () => void
export type BatchListener = (events: WireEvent[]) => void

const MAX_EVENTS = 200

// 模块级单例：整站共享一条 SSE 连接；组件经 useSyncExternalStore 订阅状态，
// 经 addBatchListener 订阅事件批次（可多订阅者，互不覆盖）。
class EventFeed {
  private listeners = new Set<FeedListener>()
  private batchListeners = new Set<BatchListener>()
  private events: WireEvent[] = []
  private status: FeedStatus = 'idle'
  private attempt = 0
  private stopped = true
  private seq = 0
  private snapshot: { events: readonly WireEvent[]; status: FeedStatus } = { events: [], status: 'idle' }

  addBatchListener(listener: BatchListener): () => void {
    this.batchListeners.add(listener)
    return () => this.batchListeners.delete(listener)
  }

  getStatus(): FeedStatus {
    return this.status
  }

  getEvents(): readonly WireEvent[] {
    return this.events
  }

  getSnapshot() {
    return this.snapshot
  }

  subscribe = (listener: FeedListener): (() => void) => {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }

  private emit() {
    this.snapshot = { events: [...this.events], status: this.status }
    this.listeners.forEach((listener) => listener())
  }

  private notifyBatch(events: WireEvent[]) {
    this.batchListeners.forEach((listener) => listener(events))
  }

  private setStatus(status: FeedStatus) {
    if (this.status !== status) {
      this.status = status
      this.emit()
    }
  }

  start(): void {
    if (!this.stopped) return
    this.stopped = false
    void this.loop()
  }

  stop(): void {
    this.stopped = true
    this.setStatus('stopped')
  }

  clear(): void {
    this.events = []
    this.emit()
  }

  private append(raw: string): WireEvent | null {
    let parsed: unknown = null
    let type = 'event'
    try {
      parsed = JSON.parse(raw) as { type?: string }
      if (parsed && typeof parsed === 'object' && typeof (parsed as { type?: unknown }).type === 'string') {
        type = (parsed as { type: string }).type
      }
    } catch {
      // 非 JSON 事件原样展示
    }
    this.seq += 1
    const event: WireEvent = { id: this.seq, type, raw, parsed, at: Date.now() }
    this.events = [event, ...this.events].slice(0, MAX_EVENTS)
    return event
  }

  private async loop(): Promise<void> {
    while (!this.stopped) {
      try {
        this.setStatus('connecting')
        const headers: Record<string, string> = { Accept: 'text/event-stream' }
        if (getToken()) headers.Authorization = `Bearer ${getToken()}`
        const response = await fetch('/api/v1/events', { headers })
        if (response.status === 401) {
          // 退出事件循环：把 stopped 置回 true，让设置页录入 token 后的
          // start() 能重新入环（否则幂等闸会挡住重启）。
          this.stopped = true
          this.setStatus('needs-token')
          return
        }
        if (!response.ok || !response.body) throw new Error(`events ${response.status}`)
        this.setStatus('live')
        this.attempt = 0
        this.notifyBatch([]) // 重连成功 → 对账一次（SSE 不承担权威状态）
        const reader = response.body.getReader()
        const decoder = new TextDecoder()
        let buffer = ''
        for (;;) {
          const { value, done } = await reader.read()
          if (done) throw new Error('stream closed')
          buffer += decoder.decode(value, { stream: true })
          const parsed = parseSseChunk(buffer)
          buffer = parsed.rest
          if (parsed.events.length > 0) {
            const batch = parsed.events
              .map((raw) => this.append(raw))
              .filter((event): event is WireEvent => event !== null)
            this.emit()
            this.notifyBatch(batch)
          }
        }
      } catch (error) {
        if (this.stopped) return
        this.setStatus('retry')
        const delay = backoffDelay(this.attempt)
        this.attempt += 1
        await new Promise((resolve) => setTimeout(resolve, delay))
        void error // 断连原因不进 UI 常驻区；状态条已如实显示「重连中」
      }
    }
  }
}

export const eventFeed = new EventFeed()
