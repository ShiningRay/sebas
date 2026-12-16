// 记忆视图：受控投影（projections.list / projections.revoke，token 闸后）。

import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { useState } from 'react'
import { projectionsList, projectionsRevoke } from '../api/commands'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

export function MemoryPage() {
  const queryClient = useQueryClient()
  const query = useQuery({ queryKey: ['projections'], queryFn: () => projectionsList(), retry: false })
  const [opError, setOpError] = useState('')
  const [opNotice, setOpNotice] = useState('')

  const revokeMutation = useMutation({
    mutationFn: (body: Record<string, unknown>) => projectionsRevoke(body),
    onSuccess: async () => {
      setOpError('')
      setOpNotice('已撤销')
      await queryClient.invalidateQueries({ queryKey: ['projections'] })
    },
    onError: (error) => {
      setOpNotice('')
      setOpError(errorText(error))
    },
  })

  const projections = Array.isArray(query.data?.projections) ? (query.data!.projections as Record<string, unknown>[]) : []

  return (
    <Panel title={`受控投影（${projections.length}）`}>
      {query.isLoading && <Loading />}
      {query.isError && <ErrorAlert>{errorText(query.error)}</ErrorAlert>}
      {query.data && projections.length === 0 && <Empty>没有受控投影</Empty>}
      <ul className="space-y-1.5">
        {projections.map((proj, index) => (
          <li key={index} className="rounded border border-neutral-800 bg-neutral-900 px-2.5 py-2">
            <div className="flex flex-wrap items-center gap-2">
              {Object.entries(proj)
                .filter(([key]) => key !== 'detail')
                .map(([key, value]) => (
                  <span key={key} className="text-xs">
                    <span className="text-neutral-500">{key}: </span>
                    <span className="text-neutral-200">{typeof value === 'string' ? value : JSON.stringify(value)}</span>
                  </span>
                ))}
              <span className="ml-auto">
                <Btn tone="danger" disabled={revokeMutation.isPending} onClick={() => revokeMutation.mutate(proj)}>
                  撤销
                </Btn>
              </span>
            </div>
          </li>
        ))}
      </ul>
      {opNotice && <p className="mt-2 text-xs text-emerald-400">{opNotice}</p>}
      {opError && <ErrorAlert>{opError}</ErrorAlert>}
      <p className="mt-2 text-[11px] text-neutral-500">
        撤销参数取自行内字段原文；服务端校验失败时原文回显。Agent 记忆（SOUL.md 之外的记忆域）后端尚未单独接线。
      </p>
      <Badge tone="muted">projections 域 · M7.1-WP2</Badge>
    </Panel>
  )
}
