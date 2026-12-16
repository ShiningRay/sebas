// 配置视图：config.reload（热重载，token）+ 调度配置四命令
// （config.scheduling.get / validate / update / reset）。
// 其余配置域（模型路由、渠道、仓库等）后端只走文件与 IPC，不在 HTTP 面开放。

import { useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { configReload, schedulingConfigGet } from '../api/commands'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

export function ConfigPage() {
  const queryClient = useQueryClient()
  const schedulingQuery = useQuery({
    queryKey: ['scheduling-config'],
    queryFn: () => schedulingConfigGet(),
    retry: false,
  })
  const [notice, setNotice] = useState('')
  const [opError, setOpError] = useState('')
  const [edited, setEdited] = useState<string | null>(null)

  const reloadMutation = useMutation({
    mutationFn: () => configReload(),
    onSuccess: (receipt) => {
      setOpError('')
      setNotice(`热重载完成：${JSON.stringify(receipt).slice(0, 200)}`)
      void queryClient.invalidateQueries()
    },
    onError: (error) => {
      setNotice('')
      setOpError(errorText(error))
    },
  })

  const schedulingPayload = schedulingQuery.data

  return (
    <div className="space-y-3">
      <Panel title="配置热重载">
        <div className="flex items-center gap-2">
          <Btn
            tone="primary"
            disabled={reloadMutation.isPending}
            onClick={() => {
              if (window.confirm('确认从磁盘重载全部配置？（写路径直改文件的热更新入口）')) reloadMutation.mutate()
            }}
          >
            config.reload
          </Btn>
          {notice && <span className="text-xs text-emerald-400">{notice}</span>}
        </div>
        {opError && <ErrorAlert>{opError}</ErrorAlert>}
        <p className="mt-2 text-[11px] text-neutral-500">
          配置文件本体在服务端磁盘；Web 面不做通用配置编辑器（服务端校验单源在 loader）。
        </p>
      </Panel>

      <Panel
        title="调度配置"
        actions={<Badge tone="muted">config.scheduling.*（token）</Badge>}
      >
        {schedulingQuery.isLoading && <Loading />}
        {schedulingQuery.isError && <ErrorAlert>{errorText(schedulingQuery.error)}</ErrorAlert>}
        {schedulingPayload && (
          <>
            <pre className="max-h-72 overflow-auto rounded bg-neutral-950 px-2.5 py-2 text-[11px] text-neutral-300">
              {JSON.stringify(schedulingPayload, null, 2)}
            </pre>
            <p className="mt-2 text-[11px] text-neutral-500">
              validate / update / reset 需按服务端 schema 构造载荷；本版先只读呈现 + 热重载。
            </p>
          </>
        )}
        {!schedulingPayload && !schedulingQuery.isLoading && !schedulingQuery.isError && (
          <Empty>无调度配置</Empty>
        )}
        {edited !== null && (
          <textarea
            value={edited}
            rows={8}
            onChange={(event) => setEdited(event.target.value)}
            className="mt-2 w-full rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 font-mono text-xs text-neutral-100"
          />
        )}
      </Panel>
    </div>
  )
}
