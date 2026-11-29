# frozen_string_literal: true

# 固定 JSON 快照夹具。sebas-process 的选卡/依赖/证据判定都吃快照，
# 各测试文件原先各自复制一份 issue/automation/evidence 构造器，字段一改就
# 多处漂移；统一到这里，字段形态只有一处定义。
require "json"
require "socket"

module SnapshotHelpers
  # 工作包卡面：automation 块前放可选的前置依赖散文，供 prose↔automation 对账用例使用。
  def automation(kind: "work_package", order: [1], depends_on: [], external: [], prose: nil, scope: nil)
    prose_section = prose ? "\n## 前置依赖\n\n#{prose}\n" : ""
    body = <<~MD
      ## 目标
      测试
      #{prose_section}
      ```json automation
      #{" "}
      MD
    block = {
      "schema" => 1,
      "kind" => kind,
      "order" => order,
      "depends_on" => depends_on,
      "external" => external
    }
    block["scope"] = scope unless scope.nil?
    body.sub("#{" "}\n", "") + JSON.pretty_generate(block) + "\n```\n"
  end

  def evidence(subject:, status: "accepted", ready: nil, merged: true, untested: [],
    gate_status: nil, evidence_path: nil, source: "maintainer")
    block = {
      "schema" => 1,
      "subject" => subject,
      "status" => status,
      "source" => source,
      "source_ref" => "https://github.com/o/r/issues/1#issuecomment-1",
      "pr" => 10,
      "merge_commit" => "abc123",
      "merged_into_main" => merged,
      "checks" => "https://ci/1",
      "gate_status" => gate_status,
      "evidence_path" => evidence_path,
      "untested" => untested,
      "ready" => ready
    }
    "```json evidence\n#{JSON.pretty_generate(block)}\n```\n"
  end

  def issue(number, body: "", labels: [], milestone: 2, state: "OPEN", state_reason: nil, blocked_by: [],
    status: nil, type: nil)
    {
      "number" => number,
      "title" => "issue #{number}",
      "state" => state,
      "state_reason" => state_reason,
      "body" => body,
      "labels" => labels,
      "milestone" => milestone,
      "assignees" => [],
      "blocked_by" => blocked_by,
      "status" => status,
      "type" => type
    }
  end

  def milestone(number:, order:, track:, open_issues: 0, state: "open")
    {
      "number" => number,
      "title" => "M#{order}",
      "state" => state,
      "order" => order,
      "track" => track,
      "open_issues" => open_issues,
      "description" => "order: #{order}\ntrack: #{track}\n"
    }
  end

  # 「可合并」夹具显式具备当前五项必检；nil（未取回）与 []（取回但缺失）
  # 仍由具体测试显式给出，不在通用 snapshot 中自动补全。
  def successful_required_checks
    SebasAgents::AdvisoryChecks::REQUIRED_CONTEXTS.map do |name|
      {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
    end
  end

  def snapshot(issues:, milestones: nil, pull_requests: [], maintainers: ["ShiningRay"],
    source_authors: nil, gates: {}, externals: {}, trusted_bots: [], source_bodies: {},
    capacity: nil)
    data = {
      "repo" => "o/r",
      "main_sha" => "deadbeef",
      "milestones" => milestones || [
        milestone(number: 2, order: "4", track: "main", open_issues: issues.length),
        milestone(number: 1, order: "4x", track: "parallel", open_issues: 5)
      ],
      "issues" => issues,
      "pull_requests" => pull_requests,
      "maintainers" => maintainers,
      "source_authors" => source_authors || {
        "https://github.com/o/r/issues/1#issuecomment-1" => "ShiningRay"
      },
      "gates" => gates,
      "externals" => externals,
      "trusted_bots" => trusted_bots,
      "source_bodies" => source_bodies
    }
    # 缺省容量省略字段：from_hash 按缺键回落 1，不依赖非法值降级路径。
    data["capacity"] = capacity if capacity
    data
  end


  # records：per-issue 多租约（§4.1 逐租约路由）。record 保留为单条兼容入口。
  #
  # 入参默认补齐「worker 已失联」的证据（本机 host + 过期心跳 + 已不存在的
  # pid）。F5 契约只允许有心跳过期 + pid 不在的证据时才自动续做，否则一律
  # `wait`。绝大多数用例想测的是路由的其他分支，不该每条都重述这套证据；
  # 需要测 F5 本身的用例显式传 record/records，不经过这里。
  def select(data, record: nil, records: [])
    SebasAgents::Policy::Selection.select_action(
      SebasAgents::Model::Snapshot.from_hash(data),
      record: dead_worker_record(record), records: Array(records).map { |r| dead_worker_record(r) }.compact)
  end

  def plan(data, record: nil, records: [])
    SebasAgents::Policy::Selection.plan(
      SebasAgents::Model::Snapshot.from_hash(data),
      record: dead_worker_record(record), records: Array(records).map { |r| dead_worker_record(r) }.compact)
  end

  # 把记录补成「worker 已失联」：本机 host、过期心跳、已不存在的 pid。
  # 已有 pid 的用例不动它——那是用例自己声明了存活状态。
  def dead_worker_record(record)
    return record unless record.is_a?(Hash)
    return record if record.key?("pid")

    record.merge(
      "host" => Socket.gethostname,
      "pid" => 999_999,
      "last_heartbeat_at" => "2020-01-01T00:00:00Z"
    )
  end
end
