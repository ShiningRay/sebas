// 审批视图（契约 §4.2 / §5.4 / WP6 补记）：
// - pending 列表：tool + args + deadline；deny_only 为真时只渲染 deny 按钮
//   （按钮态即约束，不靠后端拒绝兜底）。
// - 决策需 token；无待决时服务端 404 原文回显，不伪造成功。

import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { approvalsApprove, approvalsDeny, approvalsPending } from '../api/commands'
import type { ApprovalItem } from '../api/types'
import { approvalActions } from '../lib/semantics'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

export function ApprovalsPage() {
  const queryClient = useQueryClient()
  const query = useQuery({ queryKey: ['approvals'], queryFn: approvalsPending, refetchInterval: 15_000 })

  const decide = useMutation({
    mutationFn: async ({ item, action }: { item: ApprovalItem; action: 'approve' | 'deny' }) => {
      if (!approvalActions(item).includes(action)) throw new Error('该审批当前只允许 deny')
      return action === 'approve' ? approvalsApprove(item.id) : approvalsDeny(item.id)
    },
    onSuccess: () => queryClient.invalidateQueries({ queryKey: ['approvals'] }),
  })

  const pending = query.data?.pending ?? []

  return (
    <Panel title={`待决审批${query.data ? `（${pending.length}）` : ''}`}>
      {query.isLoading && <Loading />}
      {query.isError && <ErrorAlert>{errorText(query.error)}</ErrorAlert>}
      {query.data && pending.length === 0 && <Empty>没有待决审批</Empty>}
      <ul className="space-y-2">
        {pending.map((item) => (
          <li key={item.id} className="rounded border border-neutral-800 bg-neutral-900 px-2.5 py-2">
            <div className="flex flex-wrap items-center gap-2">
              <strong className="text-sm text-neutral-100">{item.tool}</strong>
              <Badge tone={item.deny_only ? 'warn' : 'muted'}>{item.deny_only ? '仅可拒绝' : '可批准'}</Badge>
              <code className="text-[11px] text-neutral-500">{item.run_id}</code>
              <span className="ml-auto text-[11px] text-neutral-500">deadline {item.deadline}</span>
            </div>
            <pre className="mt-1 max-h-32 overflow-auto rounded bg-neutral-950 px-2 py-1.5 text-[11px] text-neutral-300">
              {item.args}
            </pre>
            <div className="mt-1.5 flex items-center gap-1.5">
              {approvalActions(item).includes('approve') && (
                <Btn
                  tone="primary"
                  disabled={decide.isPending}
                  onClick={() => decide.mutate({ item, action: 'approve' })}
                >
                  批准
                </Btn>
              )}
              <Btn
                tone="danger"
                disabled={decide.isPending}
                onClick={() => decide.mutate({ item, action: 'deny' })}
              >
                拒绝
              </Btn>
              {decide.variables?.item.id === item.id && decide.isError && (
                <ErrorAlert>{errorText(decide.error)}</ErrorAlert>
              )}
            </div>
          </li>
        ))}
      </ul>
    </Panel>
  )
}
