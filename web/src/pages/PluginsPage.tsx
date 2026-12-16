// 插件视图：plugins.list / plugins.get（匿名只读 registry）+ 状态机写命令
// （validate/install/enable/disable/activate/rollback/uninstall，全部 token）。
// validate 按路径读服务器本地 manifest —— 路径存在性探测风险，所以要 token。

import { useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { pluginAction, pluginsGet, pluginsList } from '../api/commands'
import type { PluginEntry } from '../api/types'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, Row, errorText } from '../components/ui'

const ACTIONS = ['enable', 'disable', 'activate', 'rollback', 'uninstall'] as const

export function PluginsPage() {
  const queryClient = useQueryClient()
  const listQuery = useQuery({ queryKey: ['plugins'], queryFn: pluginsList })
  const [selected, setSelected] = useState<string | null>(null)
  const [validatePath, setValidatePath] = useState('')
  const [validateResult, setValidateResult] = useState<string | null>(null)
  const [opError, setOpError] = useState('')

  const detailQuery = useQuery({
    queryKey: ['plugins', 'detail', selected],
    queryFn: () => pluginsGet(selected!),
    enabled: selected !== null,
    retry: false,
  })

  const actionMutation = useMutation({
    mutationFn: (input: { command: string; id: string }) =>
      pluginAction(input.command, input.id),
    onSuccess: async () => {
      setOpError('')
      await queryClient.invalidateQueries({ queryKey: ['plugins'] })
    },
    onError: (error) => setOpError(errorText(error)),
  })

  const validateMutation = useMutation({
    mutationFn: (path: string) => pluginAction('validate', '', { path }),
    onSuccess: (receipt) => {
      setOpError('')
      setValidateResult(JSON.stringify(receipt, null, 2))
    },
    onError: (error) => {
      setOpError(errorText(error))
      setValidateResult(null)
    },
  })

  const plugins = listQuery.data?.plugins ?? []

  function renderEntry(entry: PluginEntry) {
    const active = selected === entry.id
    return (
      <li key={entry.id}>
        <button
          type="button"
          onClick={() => setSelected(entry.id)}
          className={`flex w-full flex-wrap items-center gap-2 rounded border px-2.5 py-1.5 text-left transition-colors ${
            active ? 'border-emerald-700 bg-emerald-950/40' : 'border-neutral-800 bg-neutral-900 hover:bg-neutral-800'
          }`}
        >
          <code className="text-xs text-neutral-100">{entry.id}</code>
          <Badge tone={entry.enabled ? 'ok' : 'muted'}>{entry.enabled ? 'enabled' : 'disabled'}</Badge>
          <span className="text-[11px] text-neutral-500">v{entry.active ?? '—'} · {entry.versions.length} 版本</span>
        </button>
      </li>
    )
  }

  return (
    <div className="grid gap-3 lg:grid-cols-[1fr_420px]">
      <div className="space-y-3">
        <Panel title={`插件（${plugins.length}）`}>
          {listQuery.isLoading && <Loading />}
          {listQuery.isError && <ErrorAlert>{errorText(listQuery.error)}</ErrorAlert>}
          {listQuery.data && plugins.length === 0 && <Empty>没有已安装插件</Empty>}
          <ul className="space-y-1">{plugins.map(renderEntry)}</ul>
          {opError && <ErrorAlert>{opError}</ErrorAlert>}
        </Panel>
        <Panel title="校验本地包目录（validate · token）">
          <div className="flex items-center gap-2">
            <input
              value={validatePath}
              placeholder="/absolute/path/to/plugin-package"
              onChange={(event) => setValidatePath(event.target.value)}
              className="min-w-0 flex-1 rounded border border-neutral-700 bg-neutral-950 px-2 py-1.5 font-mono text-xs text-neutral-100"
            />
            <Btn
              disabled={validateMutation.isPending || validatePath.trim() === ''}
              onClick={() => validateMutation.mutate(validatePath.trim())}
            >
              校验
            </Btn>
          </div>
          {validateResult && (
            <pre className="mt-2 max-h-56 overflow-auto rounded bg-neutral-950 px-2 py-1.5 text-[11px] text-neutral-300">
              {validateResult}
            </pre>
          )}
        </Panel>
      </div>

      <Panel title={selected ? `插件详情 · ${selected}` : '插件详情'}>
        {selected === null ? (
          <Empty>从左侧选择一个插件</Empty>
        ) : detailQuery.isLoading ? (
          <Loading />
        ) : detailQuery.isError ? (
          <ErrorAlert>{errorText(detailQuery.error)}</ErrorAlert>
        ) : (
          <div className="space-y-2">
            <Row label="active">{detailQuery.data!.active ?? '—'}</Row>
            <Row label="enabled">
              <Badge tone={detailQuery.data!.enabled ? 'ok' : 'muted'}>
                {detailQuery.data!.enabled ? 'enabled' : 'disabled'}
              </Badge>
            </Row>
            <Row label="versions">{detailQuery.data!.versions.join(', ')}</Row>
            <Row label="capabilities">{detailQuery.data!.approved_capabilities.join(', ') || '—'}</Row>
            <div className="flex flex-wrap items-center gap-1.5 pt-1">
              {ACTIONS.map((command) => (
                <Btn
                  key={command}
                  tone={command === 'uninstall' ? 'danger' : 'default'}
                  disabled={actionMutation.isPending}
                  onClick={() => selected !== null && actionMutation.mutate({ command, id: selected })}
                >
                  {command}
                </Btn>
              ))}
            </div>
            <details>
              <summary className="cursor-pointer text-xs text-neutral-400">版本明细</summary>
              <pre className="mt-1 max-h-56 overflow-auto rounded bg-neutral-950 px-2 py-1.5 text-[11px] text-neutral-300">
                {JSON.stringify(detailQuery.data!.version_details ?? [], null, 2)}
              </pre>
            </details>
          </div>
        )}
      </Panel>
    </div>
  )
}
