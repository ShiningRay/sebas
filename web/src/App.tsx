// 应用基座：顶栏（品牌 / 连接态 / 审批角标）+ 分组侧边导航（对齐原型信息架构）
// + HashRouter 路由（同源嵌入后服务器只有静态白名单，hash 路由免服务端回退）。
// SSE 连接随 App 挂载启动；每批事件到达后失效 react-query 缓存（SSE 只作提示，
// 权威状态走查询）。

import { useEffect, useSyncExternalStore } from 'react'
import { HashRouter, NavLink, Outlet, Route, Routes } from 'react-router-dom'
import { QueryClient, QueryClientProvider, useQuery } from '@tanstack/react-query'
import { eventFeed } from './lib/sse'
import { hasToken, subscribeToken } from './lib/api'
import { approvalsPending } from './api/commands'
import { AgentsPage } from './pages/AgentsPage'
import { SessionsPage } from './pages/SessionsPage'
import { ApprovalsPage } from './pages/ApprovalsPage'
import { TodayPage } from './pages/TodayPage'
import { CommitmentsPage } from './pages/CommitmentsPage'
import { WorkflowsPage, TriggersPage } from './pages/WorkflowsPage'
import { RunsPage } from './pages/RunsPage'
import { ForksPage } from './pages/ForksPage'
import { MemoryPage } from './pages/MemoryPage'
import { ToolsPage } from './pages/ToolsPage'
import { SkillsPage } from './pages/SkillsPage'
import { PluginsPage } from './pages/PluginsPage'
import { ModelsPage } from './pages/ModelsPage'
import { MetricsPage } from './pages/MetricsPage'
import { EventsPage } from './pages/EventsPage'
import { AccountsPage } from './pages/AccountsPage'
import { ConfigPage } from './pages/ConfigPage'
import { SettingsPage } from './pages/SettingsPage'
import { CoveragePage, NotWiredPage } from './pages/CoveragePage'
import { Badge } from './components/ui'

const NAV_GROUPS: { label: string; items: { to: string; label: string; icon: string }[] }[] = [
  {
    label: '主轴',
    items: [
      { to: '/agents', label: '智能体', icon: '◈' },
      { to: '/today', label: '今天', icon: '☀' },
      { to: '/commitments', label: '承诺', icon: '◷' },
    ],
  },
  {
    label: '会话与协作',
    items: [
      { to: '/sessions', label: '会话', icon: '💬' },
      { to: '/forks', label: '分叉 · 合并', icon: '⑂' },
      { to: '/approvals', label: '审批', icon: '⚑' },
      { to: '/memory', label: '记忆', icon: '▤' },
    ],
  },
  {
    label: '编排',
    items: [
      { to: '/workflows', label: '工作流', icon: '⧉' },
      { to: '/runs', label: '运行', icon: '▶' },
      { to: '/triggers', label: '触发器', icon: '⏱' },
    ],
  },
  {
    label: '接入',
    items: [
      { to: '/accounts', label: '账号', icon: '📮' },
      { to: '/bindings', label: '绑定', icon: '🔗' },
    ],
  },
  {
    label: '能力',
    items: [
      { to: '/tools', label: '工具', icon: '🔧' },
      { to: '/skills', label: '技能', icon: '📚' },
      { to: '/plugins', label: '插件', icon: '🧩' },
      { to: '/mcp', label: 'MCP', icon: '🔌' },
    ],
  },
  {
    label: '平台',
    items: [
      { to: '/metrics', label: '指标', icon: '📈' },
      { to: '/models', label: '模型', icon: '🧠' },
      { to: '/config', label: '配置', icon: '⚙️' },
      { to: '/security', label: '安全', icon: '🛡️' },
      { to: '/events', label: '事件', icon: '📡' },
      { to: '/settings', label: '设置', icon: '🧭' },
    ],
  },
  {
    label: '原型',
    items: [{ to: '/coverage', label: '覆盖矩阵', icon: '▦' }],
  },
]

function useTokenFlag(): boolean {
  return useSyncExternalStore(subscribeToken, hasToken, hasToken)
}

function ApprovalBadge() {
  const query = useQuery({
    queryKey: ['approvals'],
    queryFn: approvalsPending,
    refetchInterval: 20_000,
    retry: false,
  })
  const count = query.data?.pending.length ?? 0
  if (count === 0) return null
  return (
    <NavLink to="/approvals" className="flex items-center gap-1">
      <Badge tone="warn">⚑ {count}</Badge>
    </NavLink>
  )
}

function FeedStatusBadge() {
  const snapshot = useSyncExternalStore(eventFeed.subscribe, eventFeed.getSnapshot.bind(eventFeed))
  const status = snapshot.status
  const tone =
    status === 'live' ? 'ok' : status === 'connecting' || status === 'retry' ? 'warn' : status === 'needs-token' ? 'error' : 'muted'
  const label =
    status === 'live'
      ? '实时'
      : status === 'connecting'
        ? '连接中'
        : status === 'retry'
          ? '重连中'
          : status === 'needs-token'
            ? '事件流需 token'
            : status === 'stopped'
              ? '已停止'
              : '未连接'
  return <Badge tone={tone}>{label}</Badge>
}

function Layout() {
  const tokenSet = useTokenFlag()

  useEffect(() => {
    eventFeed.start()
    return () => eventFeed.stop()
  }, [])

  // token 变化后重启事件流（401 → needs-token 后填入 token 即恢复）。
  useEffect(() => {
    if (tokenSet) eventFeed.start()
  }, [tokenSet])

  return (
    <div className="flex min-h-screen flex-col">
      <header className="sticky top-0 z-10 flex items-center gap-3 border-b border-neutral-800 bg-neutral-900/95 px-3 py-2 backdrop-blur">
        <span className="flex h-7 w-7 items-center justify-center rounded bg-emerald-700 text-xs font-bold text-white">S</span>
        <strong className="text-sm text-neutral-100">Sebas Web 控制台</strong>
        <span className="hidden text-[11px] text-neutral-500 sm:inline">权威状态走持久快照 · 事件流是旁路提示</span>
        <span className="ml-auto flex items-center gap-2">
          <ApprovalBadge />
          <FeedStatusBadge />
          <Badge tone={tokenSet ? 'ok' : 'muted'}>{tokenSet ? 'token 已录入' : '匿名'}</Badge>
        </span>
      </header>
      <div className="flex min-h-0 flex-1">
        <nav aria-label="主导航" className="w-48 shrink-0 space-y-3 overflow-y-auto border-r border-neutral-800 bg-neutral-900/40 px-2 py-3 max-lg:hidden">
          {NAV_GROUPS.map((group) => (
            <div key={group.label}>
              <h2 className="px-2 pb-1 text-[11px] text-neutral-600">{group.label}</h2>
              <ul className="space-y-0.5">
                {group.items.map((item) => (
                  <li key={item.to}>
                    <NavLink
                      to={item.to}
                      className={({ isActive }) =>
                        `flex items-center gap-2 rounded px-2 py-1.5 text-xs transition-colors ${
                          isActive ? 'bg-emerald-900/40 text-emerald-200' : 'text-neutral-300 hover:bg-neutral-800'
                        }`
                      }
                    >
                      <span aria-hidden className="w-4 text-center">{item.icon}</span>
                      {item.label}
                    </NavLink>
                  </li>
                ))}
              </ul>
            </div>
          ))}
        </nav>
        {/* 窄屏：导航折叠为顶部横向滚动条 */}
        <nav aria-label="主导航（窄屏）" className="min-w-0 flex-1 overflow-y-auto">
          <div className="flex gap-1 overflow-x-auto border-b border-neutral-800 bg-neutral-900/60 px-2 py-2 lg:hidden">
            {NAV_GROUPS.flatMap((group) => group.items).map((item) => (
              <NavLink
                key={item.to}
                to={item.to}
                className={({ isActive }) =>
                  `shrink-0 rounded px-2 py-1 text-xs whitespace-nowrap ${
                    isActive ? 'bg-emerald-900/40 text-emerald-200' : 'text-neutral-300 hover:bg-neutral-800'
                  }`
                }
              >
                {item.label}
              </NavLink>
            ))}
          </div>
          <main className="mx-auto w-full max-w-6xl p-3">
            <Outlet />
          </main>
        </nav>
      </div>
    </div>
  )
}

const queryClient = new QueryClient({
  defaultOptions: {
    queries: { staleTime: 5_000, refetchOnWindowFocus: false },
  },
})

export function AppShell() {
  // SSE 批次 → 失效相关查询（审批/会话/智能体/运行），保持与零构建面板同口径。
  useEffect(() => {
    const unsubscribe = eventFeed.addBatchListener((events) => {
      if (events.length === 0) {
        void queryClient.invalidateQueries()
        return
      }
      const types = new Set(events.map((event) => event.type))
      if ([...types].some((type) => type.startsWith('event.approval'))) {
        void queryClient.invalidateQueries({ queryKey: ['approvals'] })
      }
      if ([...types].some((type) => type.startsWith('event.agent'))) {
        void queryClient.invalidateQueries({ queryKey: ['agents'] })
      }
      if ([...types].some((type) => type.startsWith('event.run') || type.startsWith('event.fork'))) {
        void queryClient.invalidateQueries({ queryKey: ['runs'] })
      }
      void queryClient.invalidateQueries({ queryKey: ['sessions'] })
    })
    return unsubscribe
  }, [])

  return (
    <QueryClientProvider client={queryClient}>
      <HashRouter>
        <Routes>
          <Route element={<Layout />}>
            <Route path="/" element={<AgentsPage />} />
            <Route path="/agents" element={<AgentsPage />} />
            <Route path="/today" element={<TodayPage />} />
            <Route path="/commitments" element={<CommitmentsPage />} />
            <Route path="/sessions" element={<SessionsPage />} />
            <Route path="/forks" element={<ForksPage />} />
            <Route path="/approvals" element={<ApprovalsPage />} />
            <Route path="/memory" element={<MemoryPage />} />
            <Route path="/workflows" element={<WorkflowsPage />} />
            <Route path="/runs" element={<RunsPage />} />
            <Route path="/triggers" element={<TriggersPage />} />
            <Route
              path="/accounts"
              element={<AccountsPage />}
            />
            <Route
              path="/bindings"
              element={
                <NotWiredPage
                  view="绑定"
                  note="绑定画布（渠道↔Agent 的 trigger→condition→action 编排连线）没有对应后端命令。"
                />
              }
            />
            <Route path="/tools" element={<ToolsPage />} />
            <Route path="/skills" element={<SkillsPage />} />
            <Route path="/plugins" element={<PluginsPage />} />
            <Route
              path="/mcp"
              element={
                <NotWiredPage
                  view="MCP"
                  note="MCP 服务端独立挂载在 /mcp（streamable-http，契约 §9.1），不属于管理命令面；插件域里的 mcp 能力走插件视图。"
                />
              }
            />
            <Route path="/metrics" element={<MetricsPage />} />
            <Route path="/models" element={<ModelsPage />} />
            <Route path="/config" element={<ConfigPage />} />
            <Route
              path="/security"
              element={
                <NotWiredPage
                  view="安全"
                  note="无专门安全命令：CSP/安全头由网关强制（§5.4），token 闸 fail-closed，密钥只存服务端与 OS keyring。"
                />
              }
            />
            <Route path="/events" element={<EventsPage />} />
            <Route path="/settings" element={<SettingsPage />} />
            <Route path="/coverage" element={<CoveragePage />} />
            <Route path="*" element={<AgentsPage />} />
          </Route>
        </Routes>
      </HashRouter>
    </QueryClientProvider>
  )
}
