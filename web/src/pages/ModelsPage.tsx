// 模型视图：providers.list 打底 → models.list（进程内缓存 600s）/
// models.refresh（恒拉取）。失败显式 unsupported/unauthorized/unreachable，
// 不以空清单冒充；密钥只回状态不回值。

import { useState } from 'react'
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query'
import { modelsList, modelsRefresh, providersList } from '../api/commands'
import { Badge, Btn, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

export function ModelsPage() {
  const queryClient = useQueryClient()
  const providersQuery = useQuery({ queryKey: ['providers'], queryFn: providersList, retry: false })
  const [provider, setProvider] = useState('')
  const [listError, setListError] = useState('')

  const modelsQuery = useQuery({
    queryKey: ['models', provider],
    queryFn: () => modelsList(provider),
    enabled: provider !== '',
    retry: false,
  })

  const refreshMutation = useMutation({
    mutationFn: () => modelsRefresh(provider),
    onSuccess: async (payload) => {
      setListError('')
      await queryClient.setQueryData(['models', provider], payload)
    },
    onError: (error) => setListError(errorText(error)),
  })

  const providers = providersQuery.data?.providers ?? []
  const models = modelsQuery.data?.models ?? []

  return (
    <div className="grid gap-3 lg:grid-cols-[320px_1fr]">
      <Panel title={`Providers（${providers.length}）`}>
        {providersQuery.isLoading && <Loading />}
        {providersQuery.isError && <ErrorAlert>{errorText(providersQuery.error)}</ErrorAlert>}
        <ul className="space-y-1">
          {providers.map((entry) => (
            <li key={entry.name}>
              <button
                type="button"
                onClick={() => {
                  setProvider(entry.name)
                  setListError('')
                }}
                className={`flex w-full flex-wrap items-center gap-2 rounded border px-2.5 py-1.5 text-left transition-colors ${
                  provider === entry.name
                    ? 'border-emerald-700 bg-emerald-950/40'
                    : 'border-neutral-800 bg-neutral-900 hover:bg-neutral-800'
                }`}
              >
                <code className="text-xs text-neutral-100">{entry.name}</code>
                <Badge tone="muted">{entry.protocol}</Badge>
                <Badge tone={entry.api_key.status === 'configured' ? 'ok' : 'warn'}>
                  key {entry.api_key.status}
                </Badge>
              </button>
            </li>
          ))}
        </ul>
        {providersQuery.data && providers.length === 0 && <Empty>没有已配置 provider</Empty>}
      </Panel>

      <Panel
        title={provider ? `模型清单 · ${provider}` : '模型清单'}
        actions={
          provider !== '' && (
            <Btn
              tone="ghost"
              disabled={refreshMutation.isPending}
              onClick={() => refreshMutation.mutate()}
            >
              {refreshMutation.isPending ? '拉取中…' : '强制刷新'}
            </Btn>
          )
        }
      >
        {provider === '' ? (
          <Empty>从左侧选择一个 provider</Empty>
        ) : modelsQuery.isLoading ? (
          <Loading label="拉取模型清单…" />
        ) : modelsQuery.isError ? (
          <ErrorAlert>{errorText(modelsQuery.error)}</ErrorAlert>
        ) : (
          <>
            <p className="mb-2 text-[11px] text-neutral-500">
              base_url {modelsQuery.data!.base_url} · fetched {modelsQuery.data!.fetched_at} ·{' '}
              {modelsQuery.data!.cached ? <Badge tone="info">缓存命中</Badge> : <Badge tone="ok">实时拉取</Badge>}
            </p>
            {listError && <ErrorAlert>{listError}</ErrorAlert>}
            {models.length === 0 ? (
              <Empty>清单为空</Empty>
            ) : (
              <ul className="max-h-[56vh] space-y-1 overflow-auto">
                {models.map((model) => (
                  <li key={model.id} className="flex items-center gap-2 rounded border border-neutral-800 bg-neutral-900 px-2.5 py-1.5">
                    <code className="min-w-0 flex-1 truncate text-xs text-neutral-100">{model.id}</code>
                    {model.owned_by && <span className="text-[11px] text-neutral-500">{model.owned_by}</span>}
                  </li>
                ))}
              </ul>
            )}
          </>
        )}
      </Panel>
    </div>
  )
}
