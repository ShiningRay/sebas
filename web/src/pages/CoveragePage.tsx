// 覆盖矩阵页：每个原型视图对应的命令与真实接线状态（对照 src/admin/http/server.cr
// 路由表盘点，2026-12-15）。如实标注：HTTP 已接线 / token 闸后 / 未接线。

import { Badge, Panel } from '../components/ui'

type Row = {
  view: string
  commands: string
  status: 'wired' | 'token' | 'partial' | 'unwired'
  note?: string
}

const MATRIX: Row[] = [
  { view: '智能体', commands: 'agents.list / create / update · templates.list · templates.clone', status: 'wired' },
  { view: '今天', commands: 'today.view · today.dayend', status: 'token', note: 'token 闸后' },
  { view: '承诺', commands: 'commitments.list/get/create/update/pause/snooze/complete/cancel · checkpoints/deliveries', status: 'token', note: 'token 闸后' },
  { view: '会话', commands: 'sessions.list / read（匿名）· lifecycle/dormant/archive/gc/steer（token）', status: 'wired' },
  { view: '分叉·合并', commands: 'fork / join（token）+ sessions.list 派生', status: 'wired' },
  { view: '审批', commands: 'approvals.pending（匿名）· approve/deny（token）', status: 'wired' },
  { view: '记忆', commands: 'projections.list / revoke', status: 'token', note: '受控投影；agent 记忆域未单独接线' },
  { view: '工作流', commands: 'workflows.list（匿名）· create/update/delete/enable（token）', status: 'wired' },
  { view: '运行', commands: 'runs.list / get（token）· runs.cancel / replay（token）', status: 'token' },
  { view: '触发器', commands: 'workflows.list 的 trigger 派生（只读）', status: 'partial', note: '触发器经工作流 DSL 定义' },
  { view: '日历', commands: '—（承诺 planned_at 可派生）', status: 'unwired', note: '月历视图未实现' },
  { view: '账号', commands: 'accounts.list / channels.probe / enable / disable / rotate-credential', status: 'token' },
  { view: '绑定', commands: '—', status: 'unwired', note: '绑定画布无后端（#692–#697 后续提案）' },
  { view: '工具', commands: 'tools.list（匿名，turn 期真值 + allow 差集）', status: 'wired' },
  { view: '技能', commands: 'skills.list / skills.view（匿名）', status: 'wired' },
  { view: '插件', commands: 'plugins.list/get（匿名）· validate/install/enable/disable/activate/rollback/uninstall（token）', status: 'wired' },
  { view: 'MCP', commands: '—（/mcp 独立挂载，非管理命令）', status: 'unwired', note: '提案态' },
  { view: '指标', commands: 'llm.metrics.snapshot（匿名，按会话）· metrics.scheduling（token）', status: 'wired' },
  { view: '模型', commands: 'models.list / models.refresh（token）· providers.list/get（匿名）· providers 写命令（token）', status: 'wired' },
  { view: '配置', commands: 'config.reload · config.scheduling.get/validate/update/reset', status: 'partial', note: '通用配置编辑器不做（loader 单源校验）' },
  { view: '安全', commands: '—', status: 'unwired', note: '无专门命令；安全头/CSP/鉴权由网关强制' },
  { view: '事件', commands: 'GET /api/v1/events（SSE，token）', status: 'token' },
  { view: '设置', commands: '本地 token 录入（内存）', status: 'wired', note: '无后端命令' },
]

const TONES: Record<Row['status'], { label: string; tone: 'ok' | 'warn' | 'error' | 'info' | 'muted' }> = {
  wired: { label: '已接线', tone: 'ok' },
  token: { label: '已接线 · token', tone: 'info' },
  partial: { label: '部分接线', tone: 'warn' },
  unwired: { label: '未接线', tone: 'error' },
}

export function CoveragePage() {
  return (
    <Panel title="能力覆盖矩阵（对照后端路由实况）">
      <div className="overflow-x-auto">
        <table className="w-full text-left text-xs">
          <thead>
            <tr className="text-neutral-500">
              <th className="px-2 py-1">视图</th>
              <th className="px-2 py-1">命令</th>
              <th className="px-2 py-1">状态</th>
            </tr>
          </thead>
          <tbody>
            {MATRIX.map((row) => (
              <tr key={row.view} className="border-t border-neutral-800">
                <td className="px-2 py-1.5 text-neutral-100">{row.view}</td>
                <td className="px-2 py-1.5 font-mono text-[11px] text-neutral-400">{row.commands}</td>
                <td className="px-2 py-1.5">
                  <Badge tone={TONES[row.status].tone}>{TONES[row.status].label}</Badge>
                  {row.note && <span className="ml-1.5 text-[11px] text-neutral-500">{row.note}</span>}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <p className="mt-2 text-[11px] text-neutral-500">
        盘点基准：src/admin/http/server.cr COMMAND_ROUTES + route_api（2026-12-15）；未接线域按 #692–#697 后续提案排期，不在本面板伪造数据。
      </p>
    </Panel>
  )
}

// 未接线域的统一占位视图（如实标注，不 mock 数据）。
export function NotWiredPage({ view, note }: { view: string; note: string }) {
  return (
    <Panel title={`${view} · 未接线`}>
      <div className="rounded border border-amber-900 bg-amber-950/40 px-3 py-3 text-xs text-amber-200/90">
        <p>{note}</p>
        <p className="mt-1.5 text-amber-200/60">
          本视图在原型里是交互演示（mock 数据）；后端对应命令未在 HTTP 面开放，按不伪造数据原则呈现占位，
          待 #692–#697 后续提案接线后启用。
        </p>
      </div>
    </Panel>
  )
}
