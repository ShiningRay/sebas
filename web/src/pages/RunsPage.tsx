// 运行视图：runs.list?state=（token 闸后）+ runs.get 详情 + runs.cancel/replay。

import { useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { runsCancel, runsGet, runsList, runsReplay } from '../api/commands'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, Row, errorText } from '../components/ui'

// 服务端枚举（RunsView::STATES）：unfinished / terminal / all，缺省 unfinished。
const STATES = ['unfinished', 'terminal', 'all']

function runIdOf(run: Record<string, unknown>): string {
  return String(run.run_id ?? run.id ?? '')
}

export function RunsPage() {
  const queryClient = useQueryClient()
  const [state, setState] = useState('unfinished')
  const [selectedId, setSelectedId] = useState('')
  const [opError, setOpError] = useState('')

  const listQuery = useQuery({
    queryKey: ['runs', state],
    queryFn: () => runsList(state),
    retry: false,
    refetchInterval: 10_000,
  })
  const detailQuery = useQuery({
    queryKey: ['runs', 'detail', selectedId],
    queryFn: () => runsGet(selectedId),
    enabled: selectedId !== '',
    retry: false,
  })

  const cancelMutation = useMutation({
    mutationFn: (input: { runId: string; force: boolean }) => runsCancel(input.runId, input.force),
    onSuccess: async () => {
      setOpError('')
      await queryClient.invalidateQueries({ queryKey: ['runs'] })
    },
    onError: (error) => setOpError(errorText(error)),
  })
  const replayMutation = useMutation({
    mutationFn: (runId: string) => runsReplay(runId),
    onSuccess: async () => {
      setOpError('')
      await queryClient.invalidateQueries({ queryKey: ['runs'] })
    },
    onError: (error) => setOpError(errorText(error)),
  })

  const runs = listQuery.data?.runs ?? []

  return (
    <div className="grid gap-3 lg:grid-cols-[1fr_380px]">
      <Panel
        title={`运行${listQuery.data ? `（${runs.length}）` : ''}`}
        actions={
          <select
            value={state}
            onChange={(event) => setState(event.target.value)}
            className="rounded border border-neutral-700 bg-neutral-950 px-2 py-1 text-xs text-neutral-100"
            aria-label="状态过滤"
          >
            {STATES.map((value) => (
              <option key={value} value={value}>{value}</option>
            ))}
          </select>
        }
      >
        {listQuery.isLoading && <Loading />}
        {listQuery.isError && <ErrorAlert>{errorText(listQuery.error)}</ErrorAlert>}
        {listQuery.data && runs.length === 0 && <Empty>没有运行记录</Empty>}
        <ul className="space-y-1.5">
          {runs.map((run, index) => {
            const id = runIdOf(run)
            const active = id !== '' && id === selectedId
            return (
              <li key={id || index}>
                <button
                  type="button"
                  onClick={() => setSelectedId(id)}
                  className={`flex w-full flex-wrap items-center gap-2 rounded border px-2.5 py-2 text-left transition-colors ${
                    active ? 'border-emerald-700 bg-emerald-950/40' : 'border-neutral-800 bg-neutral-900 hover:bg-neutral-800'
                  }`}
                >
                  <code className="text-xs text-neutral-100">{id}</code>
                  {typeof run.state === 'string' && (
                    <Badge tone={run.state === 'unfinished' ? 'info' : run.state === 'failed' ? 'error' : 'muted'}>
                      {run.state}
                    </Badge>
                  )}
                  <span className="ml-auto flex items-center gap-1.5">
                    {run.state === 'unfinished' && (
                      <Btn
                        tone="danger"
                        disabled={cancelMutation.isPending}
                        onClick={(event) => {
                          event.stopPropagation()
                          cancelMutation.mutate({ runId: id, force: false })
                        }}
                      >
                        取消
                      </Btn>
                    )}
                    <Btn
                      tone="ghost"
                      disabled={replayMutation.isPending}
                      onClick={(event) => {
                        event.stopPropagation()
                        replayMutation.mutate(id)
                      }}
                    >
                      重放
                    </Btn>
                  </span>
                </button>
              </li>
            )
          })}
        </ul>
        {opError && <ErrorAlert>{opError}</ErrorAlert>}
      </Panel>

      <Panel title="运行详情">
        {selectedId === '' ? (
          <Empty>从左侧选择一次运行</Empty>
        ) : detailQuery.isLoading ? (
          <Loading />
        ) : detailQuery.isError ? (
          <ErrorAlert>{errorText(detailQuery.error)}</ErrorAlert>
        ) : (
          <div>
            {Object.entries(detailQuery.data ?? {}).map(([key, value]) => (
              <Row key={key} label={key}>
                {typeof value === 'string' ? value : JSON.stringify(value)}
              </Row>
            ))}
          </div>
        )}
      </Panel>
    </div>
  )
}
