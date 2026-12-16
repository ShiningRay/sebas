// 设置视图：管理 token 录入（契约 Q5：只存页面内存，刷新即失效重填；
// 不进 URL、不进 localStorage、不落日志）+ 连接状态总览。

import { useQuery } from '@tanstack/react-query'
import { useSyncExternalStore, useState } from 'react'
import { hasToken, setToken, subscribeToken } from '../lib/api'
import { eventFeed } from '../lib/sse'
import { sessionsList } from '../api/commands'
import { Badge, Btn, Panel } from '../components/ui'

function useToken() {
  return useSyncExternalStore(subscribeToken, hasToken, hasToken)
}

export function SettingsPage() {
  const tokenSet = useToken()
  const [value, setValue] = useState('')
  const feedSnapshot = useSyncExternalStore(eventFeed.subscribe, eventFeed.getSnapshot.bind(eventFeed))
  const probeQuery = useQuery({
    queryKey: ['probe', tokenSet],
    queryFn: () => sessionsList('active'),
    retry: false,
    refetchInterval: 30_000,
  })

  function submit() {
    setToken(value)
    setValue('')
    if (tokenSet) eventFeed.start()
  }

  const connTone = probeQuery.isError ? 'error' : probeQuery.data ? 'ok' : 'muted'

  return (
    <div className="space-y-3">
      <Panel title="管理 token">
        <p className="mb-2 text-xs text-neutral-400">
          token 只存在本页内存（模块作用域），刷新即失效重填；不写 URL、不写 localStorage、不落日志。
          服务端来源：<code className="text-neutral-300">SEBAS_HTTP_TOKEN</code> 环境变量（gateway 启动时读取）。
        </p>
        <div className="flex items-center gap-2">
          <input
            type="password"
            value={value}
            placeholder={tokenSet ? '（已录入，输入可替换）' : '粘贴管理 token'}
            onChange={(event) => setValue(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === 'Enter') submit()
            }}
            className="min-w-0 flex-1 rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 text-xs text-neutral-100"
          />
          <Btn tone="primary" disabled={value.trim() === ''} onClick={submit}>
            录入
          </Btn>
        </div>
        <div className="mt-2 flex items-center gap-2 text-xs">
          <Badge tone={tokenSet ? 'ok' : 'warn'}>{tokenSet ? '已录入' : '未录入'}</Badge>
          <span className="text-neutral-500">
            读命令（agents/sessions/approvals/能力面）匿名可用；写命令、审批决策、事件流与平台面需要 token。
          </span>
        </div>
      </Panel>

      <Panel title="连接状态">
        <div className="space-y-1.5 text-xs">
          <div className="flex items-center gap-2">
            <Badge tone={connTone}>
              {probeQuery.isError ? '网关不可达' : probeQuery.data ? '网关已连接' : '检查中'}
            </Badge>
            <span className="text-neutral-500">GET /api/v1/sessions.list（匿名探针）</span>
          </div>
          <div className="flex items-center gap-2">
            <Badge tone={feedSnapshot.status === 'live' ? 'ok' : feedSnapshot.status === 'needs-token' ? 'warn' : 'muted'}>
              SSE {feedSnapshot.status}
            </Badge>
            <span className="text-neutral-500">GET /api/v1/events（token 闸后）</span>
          </div>
          {probeQuery.isError && (
            <p className="text-[11px] text-neutral-500">
              探针失败：{probeQuery.error instanceof Error ? probeQuery.error.message : String(probeQuery.error)}。
              本地联调先起 gateway（crystal run src/main.cr -- --config …），Vite 已把 /api 代理到 127.0.0.1:18790。
            </p>
          )}
        </div>
      </Panel>
    </div>
  )
}
