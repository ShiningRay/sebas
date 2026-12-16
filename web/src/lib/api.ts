// API 客户端（契约 web-agent-console.md §5.2）：
// - token 只存模块内存，刷新即失效重填；不进 URL、不进 localStorage、不落日志。
// - 写命令一律 Authorization: Bearer；读命令匿名可调。
// - 错误回显服务端原文（error / message 字段优先），不吞错、不编造文案。

let token = ''
const tokenListeners = new Set<() => void>()

export function getToken(): string {
  return token
}

export function hasToken(): boolean {
  return token !== ''
}

export function setToken(next: string): void {
  token = next.trim()
  tokenListeners.forEach((listener) => listener())
}

export function subscribeToken(listener: () => void): () => void {
  tokenListeners.add(listener)
  return () => tokenListeners.delete(listener)
}

export function serverErrorText(status: number, payload: unknown): string {
  const record = payload as { error?: unknown; message?: unknown } | null
  const text = record?.error ?? record?.message
  if (typeof text === 'string' && text.trim() !== '') return text
  return `HTTP ${status}`
}

export class ApiError extends Error {
  readonly status: number
  readonly payload: unknown

  constructor(status: number, payload: unknown) {
    super(serverErrorText(status, payload))
    this.name = 'ApiError'
    this.status = status
    this.payload = payload
  }
}

// 统一把任意错误转成可读文本（ApiError 服务端原文优先）。
export function errorText(error: unknown): string {
  if (error instanceof ApiError) return serverErrorText(error.status, error.payload)
  if (error instanceof Error && error.message) return error.message
  return String(error)
}

interface ApiOptions {
  method?: 'GET' | 'POST'
  params?: Record<string, string | number | boolean>
  body?: unknown
}

export async function api<T = unknown>(path: string, options: ApiOptions = {}): Promise<T> {
  const url = new URL(path, window.location.origin)
  if (options.params) {
    for (const [key, value] of Object.entries(options.params)) {
      url.searchParams.set(key, String(value))
    }
  }
  const headers: Record<string, string> = { Accept: 'application/json' }
  if (token) headers.Authorization = `Bearer ${token}`
  if (options.body !== undefined) headers['Content-Type'] = 'application/json'
  const response = await fetch(url, {
    method: options.method ?? 'GET',
    headers,
    body: options.body !== undefined ? JSON.stringify(options.body) : null,
  })
  const text = await response.text()
  let payload: unknown = null
  try {
    payload = text === '' ? null : JSON.parse(text)
  } catch {
    payload = { raw: text }
  }
  if (!response.ok) throw new ApiError(response.status, payload)
  return payload as T
}

// 写命令前置闸：无 token 直接拒绝，不发请求（与后端 401 语义一致但省一次往返）。
export async function apiWrite<T = unknown>(
  path: string,
  body: unknown,
  options: { method?: 'POST' } = {},
): Promise<T> {
  if (!hasToken()) {
    throw new ApiError(401, { error: '需要 token：请在「设置」页填入管理 token' })
  }
  return api<T>(path, { method: options.method ?? 'POST', body })
}

// POST + query 参数形态的写命令（sessions.archive / dormant / gc 等生命周期命令）。
export async function apiWriteQuery<T = unknown>(
  path: string,
  params: Record<string, string | number | boolean>,
): Promise<T> {
  if (!hasToken()) {
    throw new ApiError(401, { error: '需要 token：请在「设置」页填入管理 token' })
  }
  return api<T>(path, { method: 'POST', params })
}

// token 闸后的命令（route_api / scheduling / commitment / projection 组）：
// 服务端要求 Bearer，无 token 时前端先给出可读错误。
export async function apiAuth<T = unknown>(
  path: string,
  options: ApiOptions = {},
): Promise<T> {
  if (!hasToken()) {
    throw new ApiError(401, { error: '需要 token：请在「设置」页填入管理 token' })
  }
  return api<T>(path, options)
}
