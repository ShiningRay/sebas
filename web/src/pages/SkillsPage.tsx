// 技能视图：skills.list（五个字段 + usage + stale）+ skills.view 正文抽屉。
// 两条命令都不写 usage、不过审批门；stale 直接复用 Curator 判定结果。

import { useQuery } from '@tanstack/react-query'
import { useState } from 'react'
import { skillsList, skillsView } from '../api/commands'
import { Badge, Empty, ErrorAlert, Loading, Panel, errorText } from '../components/ui'

export function SkillsPage() {
  const [selected, setSelected] = useState<string | null>(null)
  const listQuery = useQuery({ queryKey: ['skills'], queryFn: skillsList })
  const viewQuery = useQuery({
    queryKey: ['skills', 'view', selected],
    queryFn: () => skillsView(selected!),
    enabled: selected !== null,
    retry: false,
  })

  const skills = listQuery.data?.skills ?? []
  const usageAvailable = listQuery.data?.usage_available === true

  return (
    <div className="grid gap-3 lg:grid-cols-[1fr_420px]">
      <Panel
        title={`技能库（${skills.length}）`}
        actions={
          usageAvailable ? (
            <Badge tone="ok">usage 可用</Badge>
          ) : (
            <Badge tone="muted">usage 读失败（不代表没用过）</Badge>
          )
        }
      >
        {listQuery.isLoading && <Loading />}
        {listQuery.isError && <ErrorAlert>{errorText(listQuery.error)}</ErrorAlert>}
        {listQuery.data && skills.length === 0 && <Empty>没有技能</Empty>}
        <ul className="space-y-1">
          {skills.map((skill) => (
            <li key={skill.name}>
              <button
                type="button"
                onClick={() => setSelected(skill.name)}
                className={`flex w-full flex-wrap items-center gap-2 rounded border px-2.5 py-1.5 text-left transition-colors ${
                  selected === skill.name
                    ? 'border-emerald-700 bg-emerald-950/40'
                    : 'border-neutral-800 bg-neutral-900 hover:bg-neutral-800'
                }`}
              >
                <code className="text-xs text-neutral-100">{skill.name}</code>
                <Badge tone="muted">{skill.role}</Badge>
                {skill.locked && <Badge tone="warn">locked</Badge>}
                {skill.stale && <Badge tone="warn">stale</Badge>}
                <span className="ml-auto text-[11px] text-neutral-500">
                  usage {skill.usage.count}
                  {skill.usage.last_activity ? ` · ${skill.usage.last_activity}` : ''}
                </span>
              </button>
            </li>
          ))}
        </ul>
      </Panel>

      <Panel title={selected ? `技能正文 · ${selected}` : '技能正文'}>
        {selected === null ? (
          <Empty>从左侧选择一个技能</Empty>
        ) : viewQuery.isLoading ? (
          <Loading />
        ) : viewQuery.isError ? (
          <ErrorAlert>{errorText(viewQuery.error)}</ErrorAlert>
        ) : (
          <div className="space-y-2">
            <div className="flex flex-wrap items-center gap-2">
              <Badge tone="muted">{viewQuery.data!.role}</Badge>
              {viewQuery.data!.locked && <Badge tone="warn">locked</Badge>}
              <code className="text-[11px] text-neutral-500">{viewQuery.data!.path}</code>
            </div>
            <pre className="max-h-[52vh] overflow-auto rounded bg-neutral-950 px-2.5 py-2 text-[11px] whitespace-pre-wrap text-neutral-200">
              {viewQuery.data!.body}
            </pre>
            <details>
              <summary className="cursor-pointer text-xs text-neutral-400">front_matter</summary>
              <pre className="mt-1 max-h-40 overflow-auto rounded bg-neutral-950 px-2 py-1.5 text-[11px] text-neutral-300">
                {JSON.stringify(viewQuery.data!.front_matter, null, 2)}
              </pre>
            </details>
          </div>
        )}
      </Panel>
    </div>
  )
}
