// 账号视图：accounts.list（未装配控制面时仍是注册表只读投影）+
// channels.probe / enable / disable / rotate-credential（token）。

import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { useState } from 'react'
import { accountAction, accountsList, channelsProbe } from '../api/commands'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

const HEALTH_TONES: Record<string, 'ok' | 'warn' | 'error' | 'muted'> = {
  healthy: 'ok',
  degraded: 'warn',
  unhealthy: 'error',
}

export function AccountsPage() {
  const queryClient = useQueryClient()
  const query = useQuery({ queryKey: ['accounts'], queryFn: accountsList, retry: false })
  const [probeResult, setProbeResult] = useState<string | null>(null)
  const [opError, setOpError] = useState('')

  const probeMutation = useMutation({
    mutationFn: (input?: { channel: string; account_id: string }) => channelsProbe(input?.channel, input?.account_id),
    onSuccess: (receipt) => {
      setOpError('')
      setProbeResult(JSON.stringify(receipt, null, 2))
    },
    onError: (error) => {
      setOpError(errorText(error))
      setProbeResult(null)
    },
  })

  const opMutation = useMutation({
    mutationFn: (input: { command: 'disable' | 'enable' | 'rotate-credential'; channel: string; account_id: string }) =>
      accountAction(input.command, { channel: input.channel, account_id: input.account_id }),
    onSuccess: async () => {
      setOpError('')
      await queryClient.invalidateQueries({ queryKey: ['accounts'] })
    },
    onError: (error) => setOpError(errorText(error)),
  })

  const accounts = query.data?.accounts ?? []

  return (
    <div className="space-y-3">
      <Panel title={`渠道账号（${accounts.length}）`}>
        {query.isLoading && <Loading />}
        {query.isError && <ErrorAlert>{errorText(query.error)}</ErrorAlert>}
        {query.data && accounts.length === 0 && <Empty>没有已配置账号</Empty>}
        <ul className="space-y-1.5">
          {accounts.map((account, index) => (
            <li key={`${account.channel}-${account.account_id}-${index}`} className="flex flex-wrap items-center gap-2 rounded border border-neutral-800 bg-neutral-900 px-2.5 py-2">
              <strong className="text-sm text-neutral-100">{String(account.channel)}</strong>
              <code className="text-[11px] text-neutral-400">{String(account.account_id)}</code>
              <Badge tone={HEALTH_TONES[String(account.health)] ?? 'muted'}>{String(account.health)}</Badge>
              <span className="ml-auto flex items-center gap-1.5">
                <Btn
                  tone="ghost"
                  disabled={probeMutation.isPending}
                  onClick={() => probeMutation.mutate({ channel: String(account.channel), account_id: String(account.account_id) })}
                >
                  探测
                </Btn>
                <Btn
                  disabled={opMutation.isPending}
                  onClick={() => opMutation.mutate({ command: 'enable', channel: String(account.channel), account_id: String(account.account_id) })}
                >
                  启用
                </Btn>
                <Btn
                  tone="danger"
                  disabled={opMutation.isPending}
                  onClick={() => opMutation.mutate({ command: 'disable', channel: String(account.channel), account_id: String(account.account_id) })}
                >
                  停用
                </Btn>
                <Btn
                  tone="ghost"
                  disabled={opMutation.isPending}
                  onClick={() => opMutation.mutate({ command: 'rotate-credential', channel: String(account.channel), account_id: String(account.account_id) })}
                >
                  轮换凭据
                </Btn>
              </span>
            </li>
          ))}
        </ul>
        {opError && <ErrorAlert>{opError}</ErrorAlert>}
        <p className="mt-2 text-[11px] text-neutral-500">
          启用/停用/轮换/探测均需 token；凭据本体不出服务端，凭据轮换只触发 keyring 更新。
        </p>
      </Panel>

      {probeResult && (
        <Panel title="探测结果">
          <pre className="max-h-64 overflow-auto rounded bg-neutral-950 px-2 py-1.5 text-[11px] text-neutral-300">
            {probeResult}
          </pre>
        </Panel>
      )}
    </div>
  )
}
