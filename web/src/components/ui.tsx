// 组件基件：面板 / 按钮 / 徽标 / 空态 / 错误条 / 加载态。
// 视觉语言对齐原型（暗色、紧凑、如实标注），交互语义对齐已交付契约。

import { errorText } from '../lib/api'
import type { ReactNode } from 'react'

export function Panel({
  title,
  actions,
  children,
  className = '',
}: {
  title?: ReactNode
  actions?: ReactNode
  children: ReactNode
  className?: string
}) {
  return (
    <section className={`rounded-lg border border-neutral-800 bg-neutral-900/60 ${className}`}>
      {(title !== undefined || actions !== undefined) && (
        <header className="flex items-center justify-between gap-2 border-b border-neutral-800 px-3 py-2">
          <h2 className="text-sm font-medium text-neutral-200">{title}</h2>
          {actions !== undefined && <div className="flex items-center gap-1.5">{actions}</div>}
        </header>
      )}
      <div className="p-3">{children}</div>
    </section>
  )
}

type BtnTone = 'default' | 'primary' | 'danger' | 'ghost'

export function Btn({
  children,
  tone = 'default',
  className = '',
  ...rest
}: React.ButtonHTMLAttributes<HTMLButtonElement> & { tone?: BtnTone }) {
  const tones: Record<BtnTone, string> = {
    default: 'bg-neutral-800 hover:bg-neutral-700 text-neutral-100 border-neutral-700',
    primary: 'bg-emerald-700 hover:bg-emerald-600 text-white border-emerald-600',
    danger: 'bg-red-900/80 hover:bg-red-800 text-red-100 border-red-800',
    ghost: 'bg-transparent hover:bg-neutral-800 text-neutral-300 border-transparent',
  }
  return (
    <button
      type="button"
      className={`rounded border px-2 py-1 text-xs transition-colors disabled:cursor-not-allowed disabled:opacity-40 ${tones[tone]} ${className}`}
      {...rest}
    >
      {children}
    </button>
  )
}

type BadgeTone = 'ok' | 'warn' | 'error' | 'muted' | 'info'

export function Badge({ children, tone = 'muted' }: { children: ReactNode; tone?: BadgeTone }) {
  const tones: Record<BadgeTone, string> = {
    ok: 'bg-emerald-900/60 text-emerald-300 border-emerald-800',
    warn: 'bg-amber-900/60 text-amber-300 border-amber-800',
    error: 'bg-red-900/60 text-red-300 border-red-800',
    muted: 'bg-neutral-800 text-neutral-400 border-neutral-700',
    info: 'bg-sky-900/60 text-sky-300 border-sky-800',
  }
  return (
    <span className={`inline-flex items-center rounded border px-1.5 py-0.5 text-[11px] leading-none ${tones[tone]}`}>
      {children}
    </span>
  )
}

export function Empty({ children = '无' }: { children?: ReactNode }) {
  return <p className="py-4 text-center text-xs text-neutral-500">{children}</p>
}

export function ErrorAlert({ children }: { children?: ReactNode }) {
  if (!children) return null
  return (
    <p role="alert" className="mt-1.5 rounded border border-red-900 bg-red-950/60 px-2 py-1 text-xs text-red-300">
      {String(children)}
    </p>
  )
}

export function Loading({ label = '加载中…' }: { label?: string }) {
  return <p className="py-4 text-center text-xs text-neutral-500">{label}</p>
}

// 未暴露字段显式标注（契约 §4.3）：null 是「未暴露」，不是「没有」。
export function FieldTag({ value, label }: { value: unknown; label?: string }) {
  if (value === null || value === undefined) {
    return <Badge tone="muted">{label ?? '未暴露'}</Badge>
  }
  return <Badge tone="info">{String(value)}</Badge>
}

// errorText 从 lib/api 引入（服务端原文优先），此处仅转发以便页面统一从 ui 取。
export { errorText }

export function Row({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="flex items-start gap-2 py-0.5 text-xs">
      <span className="w-24 shrink-0 text-neutral-500">{label}</span>
      <span className="min-w-0 flex-1 break-words text-neutral-200">{children}</span>
    </div>
  )
}
