# frozen_string_literal: true

# main 必需检查等待器（#313 / WP #326）：Evidence 串行点退场后的纯判定单元。
#
# 覆盖验收要求的确定行为：成功、失败、取消、超时、必检上下文缺失、
# 形状非法数据与 sha 无法匹配。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class MainChecksTest < Minitest::Test
  REQUIRED = ["spec / ubuntu-latest", "ameba", "verify"].freeze
  NOW = Time.iso8601("2026-11-29T12:00:00Z")

  def run_check(required: REQUIRED, runs: nil, statuses: [], merged_at: nil,
    now: NOW, timeout: SebasAgents::MainChecks::TIMEOUT_SECONDS)
    runs ||= REQUIRED.map do |name|
      {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
    end
    SebasAgents::MainChecks.evaluate(
      required: required,
      check_runs: {"check_runs" => runs},
      statuses: {"statuses" => statuses},
      merged_at: merged_at, now: now, timeout: timeout
    )
  end

  # 全部必检成功 → green。
  def test_green_when_all_required_success
    assert run_check.green?
  end

  # commit status 形态（context 索引 + state=success，无 status/conclusion）同样算成功。
  def test_status_context_success_by_state
    result = run_check(runs: [], statuses: REQUIRED.map do |name|
      {"name" => name, "context" => name, "state" => "success"}
    end)
    assert result.green?
  end

  # statuses 用 context 索引（REST 字段名与 check runs 的 name 不同）：
  # 只有 name 没有 context 的 status 节点会被丢弃（#336 review）。
  def test_status_indexed_by_context_not_name
    result = run_check(runs: [], statuses: REQUIRED.map do |name|
      {"name" => name, "state" => "success"}
    end)
    assert_equal "pending", result.state
    assert_equal REQUIRED.sort, result.missing.sort
  end

  # 失败 / 取消 / 超时结论都是 failed：停队，不得直接合下一张。
  def test_failed_cancelled_and_timed_out_are_failed
    %w[FAILURE CANCELLED TIMED_OUT ACTION_REQUIRED].each do |conclusion|
      result = run_check(runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => conclusion}])
      assert_equal "failed", result.state, conclusion
      assert_includes result.failed, "ameba"
      assert_includes result.reason, "不得直接合下一张"
    end
  end

  # commit status 的 context=failure 同样判 failed（statuses 无 conclusion 字段）。
  def test_status_context_failure_by_state
    result = run_check(runs: [], statuses: [{"name" => "ameba", "context" => "ameba", "state" => "failure"}])
    assert_equal "failed", result.state
  end

  # 同名 context 的两路（check run + commit status）都须通过（#336 review）：
  # check run 成功而同名 status 失败 → failed，不得假绿。
  def test_same_name_status_failure_overrides_successful_check_run
    result = run_check(runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      statuses: [{"name" => "ameba", "context" => "ameba", "state" => "failure"}])
    assert_equal "failed", result.state
    assert_includes result.failed, "ameba"
  end

  # 任一路未完成 → pending，即使另一路已成功。
  def test_same_name_pending_status_keeps_waiting
    result = run_check(runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      statuses: [{"name" => "ameba", "context" => "ameba", "state" => "pending"}])
    assert_equal "pending", result.state
    assert_includes result.pending, "ameba"
    refute_includes result.failed, "ameba"
  end

  # 两路都成功 → green（夹具给齐全套必检，仅 ameba 叠加同名 status）。
  def test_same_name_both_success_is_green
    result = run_check(
      statuses: [{"name" => "ameba", "context" => "ameba", "state" => "success"}])
    assert result.green?
  end

  # 同名多份运行取最新（#336 review round 2）：旧失败在前、新成功在后 → green。
  def test_same_name_latest_run_wins_regardless_of_order_success
    result = run_check(
      runs: REQUIRED.map do |name|
        {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS",
         "completed_at" => "2026-11-29T09:00:00Z"}
      end + [
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "FAILURE",
         "completed_at" => "2026-11-29T10:00:00Z"},
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS",
         "completed_at" => "2026-11-29T11:00:00Z"}
      ])
    assert result.green?
  end

  # 旧成功在前、新失败在后 → failed（顺序反转结论随之反转，不靠数组位置）。
  def test_same_name_latest_run_wins_regardless_of_order_failure
    result = run_check(
      runs: [
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS",
         "completed_at" => "2026-11-29T10:00:00Z"},
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "FAILURE",
         "completed_at" => "2026-11-29T11:00:00Z"}
      ])
    assert_equal "failed", result.state
    assert_includes result.failed, "ameba"
  end

  # 时间戳缺失或相同无法定序 → 该必检保持未放行（pending），绝不假绿。
  def test_same_name_unorderable_timestamps_stay_pending
    result = run_check(
      runs: [
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "FAILURE"},
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}
      ])
    assert_equal "pending", result.state
    assert_includes result.pending, "ameba"
    refute_includes result.failed, "ameba"

    tied = run_check(
      runs: [
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "FAILURE",
         "completed_at" => "2026-11-29T10:00:00Z"},
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS",
         "completed_at" => "2026-11-29T10:00:00Z"}
      ])
    assert_equal "pending", tied.state
  end

  # AMBIGUOUS 粘滞（#336 review round 3/4）：并列之后的更旧运行不得翻案；
  # 但唯一更新的运行可以替换歧义。三组排列各自结论一致。
  def test_ambiguous_is_sticky_across_permutations
    runs = [
      {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "FAILURE",
       "completed_at" => "2026-11-29T11:00:00Z"},
      {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS",
       "completed_at" => "2026-11-29T11:00:00Z"},
      {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS",
       "completed_at" => "2026-11-29T10:00:00Z"}
    ]
    runs.permutation.to_a.each do |order|
      result = run_check(
        runs: REQUIRED.map do |name|
          next {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS",
                "completed_at" => "2026-11-29T09:00:00Z"} unless name == "ameba"

          order
        end.flatten)
      assert_equal "pending", result.state,
        "最大时间并列的排列 #{order.map { |r| r['conclusion'] }.join('/')} 不得翻案为 #{result.state}"
    end
  end

  # 历史并列 + 唯一最新成功（round 4 反例）：歧义只属于最大时间戳，
  # 更新的唯一运行替换歧义——两种输入顺序结论一致为 green。
  def test_older_tie_resolved_by_unique_newer_run
    runs = [
      {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "FAILURE",
       "completed_at" => "2026-11-29T10:00:00Z"},
      {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS",
       "completed_at" => "2026-11-29T10:00:00Z"},
      {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS",
       "completed_at" => "2026-11-29T11:00:00Z"}
    ]
    runs.permutation.to_a.each do |order|
      result = run_check(
        runs: REQUIRED.map do |name|
          next {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS",
                "completed_at" => "2026-11-29T09:00:00Z"} unless name == "ameba"

          order
        end.flatten)
      assert result.green?,
        "唯一最新成功应放行：排列 #{order.map { |r| r['conclusion'] }.join('/')} 得 #{result.state}"
    end
  end

  # 缺 status 字段的 check run 不是成功（#336 review round 3）：元数据缺失
  # 必须保持未放行，不得静默当已完成。
  def test_check_run_without_status_field_is_not_success
    result = run_check(runs: [{"name" => "ameba", "conclusion" => "success"}])
    assert_equal "pending", result.state
    assert_includes result.pending, "ameba"

    result = run_check(runs: [{"name" => "ameba", "status" => "COMPLETED"}])
    assert_equal "pending", result.state
  end

  # main push 侧别名（ci.yml macos 矩阵按事件切 runner 名）：分支保护名单
  # 叫 spec / macos-latest，main merge commit（push 侧）实际落名 macos-ci。
  # 等待器必须认别名，否则永久超时（真机实测拦截案例）。
  def test_macos_push_alias_satisfies_required_context
    full = ["spec / ubuntu-latest", "spec / macos-latest", "spec / windows-latest", "ameba", "verify"]
    result = run_check(
      required: full,
      runs: [
        {"name" => "spec / ubuntu-latest", "status" => "COMPLETED", "conclusion" => "SUCCESS"},
        {"name" => "spec / macos-ci", "status" => "COMPLETED", "conclusion" => "SUCCESS"},
        {"name" => "spec / windows-latest", "status" => "COMPLETED", "conclusion" => "SUCCESS"},
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"},
        {"name" => "verify", "status" => "COMPLETED", "conclusion" => "SUCCESS"}
      ])
    assert result.green?, "macos-ci 别名应满足 macos-latest 必检：#{result.to_h}"

    # 别名的失败同样判 failed。
    failed_alias = run_check(
      required: full,
      runs: [{"name" => "spec / macos-ci", "status" => "COMPLETED", "conclusion" => "FAILURE"}])
    assert_equal "failed", failed_alias.state
    assert_includes failed_alias.failed, "spec / macos-latest"
  end

  # App 绑定（#336 review round 3/4）：绑定 App 的必检只认该 App 的 check
  # run（真实 REST 形状 app.id 嵌套），其他 App 的同名成功项不放行；
  # 筛选发生在取最新之前——绑定 App 的较早成功不被较新外来运行遮蔽。
  def test_app_pinned_required_check_ignores_foreign_app_run
    entries = [{"context" => "ameba", "app_id" => 1}]
    result = SebasAgents::MainChecks.evaluate(
      required: entries,
      check_runs: {"check_runs" => [{"name" => "ameba", "status" => "COMPLETED",
                                     "conclusion" => "success", "app" => {"id" => 999}}]},
      statuses: {"statuses" => []},
      merged_at: nil, now: NOW)
    assert_equal "pending", result.state

    own = SebasAgents::MainChecks.evaluate(
      required: entries,
      check_runs: {"check_runs" => [{"name" => "ameba", "status" => "COMPLETED",
                                     "conclusion" => "success", "app" => {"id" => 1}}]},
      statuses: {"statuses" => []},
      merged_at: nil, now: NOW)
    assert own.green?
  end

  # 绑定 App 的较早成功 + 外来较新成功并存 → 以绑定 App 的运行为准 → green。
  def test_app_pinned_own_success_not_shadowed_by_newer_foreign_run
    result = SebasAgents::MainChecks.evaluate(
      required: [{"context" => "ameba", "app_id" => 1}],
      check_runs: {"check_runs" => [
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "success",
         "app" => {"id" => 1}, "completed_at" => "2026-11-29T10:00:00Z"},
        {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "success",
         "app" => {"id" => 999}, "completed_at" => "2026-11-29T11:00:00Z"}
      ]},
      statuses: {"statuses" => []},
      merged_at: nil, now: NOW)
    assert result.green?, "外来较新运行不得遮蔽绑定 App 的成功：#{result.to_h}"
  end

  # 绑定 App 的必检不得由无来源的 commit status 满足（round 4 安全项）。
  def test_app_pinned_required_check_not_satisfied_by_status
    result = SebasAgents::MainChecks.evaluate(
      required: [{"context" => "ameba", "app_id" => 1}],
      check_runs: {"check_runs" => []},
      statuses: {"statuses" => [{"name" => "ameba", "context" => "ameba", "state" => "success"}]},
      merged_at: nil, now: NOW)
    assert_equal "pending", result.state
  end

  # 同名 context 的两路并存时「都须完成」：check run 未完成即 pending，
  # 即使另一路 status 已成功（#336 review：GitHub 要求两路都通过）。
  def test_pending_check_run_keeps_waiting_despite_successful_status
    result = run_check(runs: [{"name" => "ameba", "status" => "IN_PROGRESS", "conclusion" => nil}],
      statuses: [{"name" => "ameba", "context" => "ameba", "state" => "success"}])
    assert_equal "pending", result.state
    assert_includes result.pending, "ameba"
    refute_includes result.missing, "ameba"
  end

  # 必检上下文缺失 → missing（未超时为 pending 等待，可观察）。
  def test_missing_required_context_is_pending_before_timeout
    result = run_check(runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}])
    assert_equal "pending", result.state
    assert_includes result.missing, "verify"
    assert_includes result.reason, "等待 main 必检完成"
  end

  # 超时（merged_at 距 now 超过窗口仍缺项）→ timeout，fail-closed 等人工。
  def test_missing_beyond_timeout_is_timeout
    result = run_check(
      runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      merged_at: NOW - (SebasAgents::MainChecks::TIMEOUT_SECONDS + 60))
    assert_equal "timeout", result.state
    assert_includes result.reason, "人工"
  end

  # 窗口边界内不误判超时。
  def test_within_timeout_stays_pending
    result = run_check(
      runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      merged_at: NOW - 60)
    assert_equal "pending", result.state
  end

  # merged_at 缺失或非法：不判超时（等待优于误判死锁），保持 pending。
  def test_unparseable_merged_at_never_times_out
    result = run_check(
      runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      merged_at: "not-a-timestamp")
    assert_equal "pending", result.state

    result = run_check(
      runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      merged_at: nil)
    assert_equal "pending", result.state
  end

  # 必检清单为空（分支保护读取失败）→ failed：fail-closed，绝不放行。
  def test_empty_required_is_failed
    result = run_check(required: [])
    assert_equal "failed", result.state
    assert_includes result.reason, "分支保护"
  end

  # 清单含非法项（空名/未知形状）→ 拒绝整份清单（round 5）：
  # 合法项已成功也不得缩小集合后放行。
  def test_malformed_entry_rejects_whole_list
    result = run_check(required: ["ameba", ""])
    assert_equal "failed", result.state
    assert_includes result.reason, "拒绝整份清单"

    result = run_check(required: ["ameba", 42])
    assert_equal "failed", result.state

    result = run_check(required: ["ameba", {"app_id" => 1}])
    assert_equal "failed", result.state
  end

  # 数据形状非法（非对象、缺数组键、节点缺 name）按缺失处理，不产出假绿。
  def test_malformed_payloads_fail_closed
    result = SebasAgents::MainChecks.evaluate(
      required: REQUIRED, check_runs: "garbage", statuses: nil, merged_at: nil, now: NOW)
    assert_equal "pending", result.state
    assert_equal REQUIRED.sort, result.missing.sort

    result = SebasAgents::MainChecks.evaluate(
      required: REQUIRED,
      check_runs: {"check_runs" => [{"status" => "COMPLETED", "conclusion" => "SUCCESS"}]},
      statuses: {}, merged_at: nil, now: NOW)
    assert_equal "pending", result.state
  end

  # 非必检（advisory）的失败不进判定：等待器只认分支保护清单。
  def test_advisory_failure_does_not_disturb_verdict
    result = run_check(runs: REQUIRED.map do |name|
      {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
    end + [{"name" => "CodeRabbit", "status" => "COMPLETED", "conclusion" => "CANCELLED"}])
    assert result.green?
  end
end

class PendingMainChecksTest < Minitest::Test
  include SnapshotHelpers

  SHA = ("c" * 40).freeze

  # 假 gateway：可注入数据或失败。
  FakeFetch = Data.define(:payload, :error) do
    def fetch_commit_required_checks(_sha)
      raise error if error

      payload
    end
  end

  def merged_pr(number: 60, issue: 1, sha: SHA)
    {"number" => number, "state" => "MERGED", "merged" => true,
     "head_ref_name" => "feat/#{issue}", "base_ref_name" => "main",
     "head_sha" => "head#{number}", "merge_state_status" => "CLEAN",
     "checks" => [], "review_threads" => [],
     "closing_issues" => [issue], "foreign_issues" => [],
     "merge_commit" => sha}
  end

  def green_payload
    {"required" => ["ameba"],
     "check_runs" => {"check_runs" => [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}]},
     "statuses" => {"statuses" => []},
     "commit_date" => "2026-11-29T11:00:00Z"}
  end

  def record(issue: 1, pr: 60, sha: SHA, phase: "merging", merged_at: "2026-11-29T11:00:00Z")
    {"issue" => issue, "pr" => pr, "phase" => phase, "merge_commit" => sha,
     "merged_at" => merged_at}
  end

  def cli_run(snap, records, gateway: nil)
    SebasAgents::CLI.new(out: StringIO.new, err: StringIO.new)
      .send(:pending_main_checks, snap, records, gateway: gateway)
  end

  def test_green_result_is_dropped
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    assert_empty cli_run(snap, [record], gateway: FakeFetch.new(green_payload, nil))
  end

  # 非 green（失败）保留：队列按串行点阻塞。
  def test_failed_result_is_kept
    payload = {"required" => ["ameba"],
               "check_runs" => {"check_runs" => [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "FAILURE"}]},
               "statuses" => {"statuses" => []}}
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    entries = cli_run(snap, [record], gateway: FakeFetch.new(payload, nil))
    assert_equal 1, entries.length
    assert_equal "failed", entries.first[:state]
    assert_includes entries.first[:reason], "必检已失败"
  end

  # released 记录不入列：串行点已随释放解除。
  def test_released_record_is_ignored
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    assert_empty cli_run(snap, [record(phase: "released")], gateway: FakeFetch.new(green_payload, nil))
  end

  # PR 未合并的记录不入列。
  def test_unmerged_record_is_ignored
    open_pr = merged_pr.merge("state" => "OPEN", "merged" => false)
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [open_pr]))
    assert_empty cli_run(snap, [record], gateway: FakeFetch.new(green_payload, nil))
  end

  # 记录与快照都缺 merge commit：unknown_commit 入列（fail-closed，不猜 sha）。
  def test_unknown_merge_commit_is_fail_closed
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr(sha: "")]))
    entries = cli_run(snap, [record(sha: "")], gateway: FakeFetch.new(green_payload, nil))
    assert_equal "unknown_commit", entries.first[:state]
    assert_includes entries.first[:reason], "无法匹配 merge commit"
  end

  # 记录缺 merge_commit 时回退读快照：快照有合法 sha 即照常判定。
  def test_snapshot_sha_used_when_record_sha_empty
    other = ("d" * 40)
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr(sha: other)]))
    entries = cli_run(snap, [record(sha: "")], gateway: FakeFetch.new(green_payload, nil))
    assert_empty entries
  end

  # 离线（gateway nil）：unfetched 入列，绝不假绿。
  def test_offline_snapshot_is_unfetched
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    entries = cli_run(snap, [record], gateway: nil)
    assert_equal "unfetched", entries.first[:state]
    assert_includes entries.first[:reason], "离线快照"
  end

  # 抓取异常向上冒泡：调用方（queue/plan）按 CommandError 拒绝本轮，不静默放行。
  def test_fetch_error_propagates
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    assert_raises SebasAgents::CommandError do
      cli_run(snap, [record],
        gateway: FakeFetch.new(nil, SebasAgents::CommandError.new("branches API 失败", command: ["gh"])))
    end
  end

  # 等待起点兜底（#336 review）：记录缺 merged_at（旧记录/写段失败）时用
  # commit 的 committer date——起点必须存在，缺项才能升级为 timeout，
  # 串行点才有「人工恢复」出口，而不是无限 pending。
  def test_commit_date_backfills_missing_merged_at_for_timeout
    stale = green_payload.merge("commit_date" => "2026-11-01T00:00:00Z")
    payload = stale.merge(
      "required" => ["ameba", "verify"],
      "check_runs" => {"check_runs" => [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}]})
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    entries = cli_run(snap, [record(sha: "", merged_at: nil)], gateway: FakeFetch.new(payload, nil))
    assert_equal 1, entries.length
    assert_equal "timeout", entries.first[:state]
    assert_includes entries.first[:reason], "人工"
  end

  # 记录有 merged_at 时优先于 commit_date（起点不受重跑 commit 读取影响）。
  def test_record_merged_at_takes_precedence
    fresh = green_payload.merge("commit_date" => "2026-11-01T00:00:00Z")
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    assert_empty cli_run(snap, [record], gateway: FakeFetch.new(fresh, nil))
  end
end

# 可见性回归（#336 review）：fetch_commit_required_checks / fetch_main_sha
# 必须能通过真实 GithubGateway 实例公开调用——private 段里定义会让生产路径
# NoMethodError，而 FakeFetch 类的替身测试发现不了。
class GatewayMainChecksVisibilityTest < Minitest::Test
  SHA = ("e" * 40).freeze

  # 顺序回放式 runner：按脚本依次返回 json! 结果。
  class ScriptRunner
    def initialize(script)
      @script = script
    end

    def json!(*_args)
      raise SebasAgents::CommandError.new("脚本耗尽", command: ["script"]) if @script.empty?

      @script.shift
    end
  end

  def test_fetch_commit_required_checks_is_public_on_real_gateway
    gateway = SebasAgents::GithubGateway.new(ScriptRunner.new([
      {"contexts" => ["ameba"]},                                        # 分支保护必检
      {"total_count" => 1, "check_runs" => [{"name" => "ameba"}]},      # check-runs 第 1 页
      {"total_count" => 0, "statuses" => []},                           # combined status 第 1 页
      {"commit" => {"committer" => {"date" => "2026-11-29T11:00:00Z"}}} # commit
    ]), repo: "o/r")

    data = gateway.fetch_commit_required_checks(SHA)
    assert_equal ["ameba"], data["required"]
    assert_equal "2026-11-29T11:00:00Z", data["commit_date"]
    assert_equal 1, data["check_runs"]["check_runs"].length
  end

  # 分页收齐（#336 review round 2）：两页 check-runs 全量收集。
  def test_fetch_collects_all_pages
    page1 = {"total_count" => 101, "check_runs" => Array.new(100) { |i| {"name" => "c#{i}"} }}
    page2 = {"total_count" => 101, "check_runs" => [{"name" => "c100"}]}
    gateway = SebasAgents::GithubGateway.new(ScriptRunner.new([
      {"contexts" => ["ameba"]}, page1, page2,
      {"total_count" => 0, "statuses" => []},
      {"commit" => {"committer" => {"date" => ""}}}
    ]), repo: "o/r")

    data = gateway.fetch_commit_required_checks(SHA)
    assert_equal 101, data["check_runs"]["check_runs"].length
  end

  # 收齐数量与 total_count 不符 → 拒绝判定（fail-closed，不产出不完整清单）。
  def test_truncated_collection_is_refused
    gateway = SebasAgents::GithubGateway.new(ScriptRunner.new([
      {"contexts" => ["ameba"]},
      {"total_count" => 3, "check_runs" => [{"name" => "a"}]}, # 声称 3 项实给 1 项且未满页
      {"commit" => {"committer" => {"date" => ""}}}
    ]), repo: "o/r")

    assert_raises SebasAgents::CommandError do
      gateway.fetch_commit_required_checks(SHA)
    end
  end

  def test_fetch_main_sha_is_public_and_fresh
    first = "1" * 40
    second = "2" * 40
    gateway = SebasAgents::GithubGateway.new(ScriptRunner.new([{"sha" => first}, {"sha" => second}]), repo: "o/r")

    # 两次调用都发请求：合并门禁不能复用缓存（#336 review）。
    assert_equal first, gateway.fetch_main_sha
    assert_equal second, gateway.fetch_main_sha
  end

  def test_main_sha_cache_stays_untouched_by_fetch_main_sha
    cached = "3" * 40
    gateway = SebasAgents::GithubGateway.new(ScriptRunner.new([{"sha" => cached}, {"sha" => "4" * 40}]), repo: "o/r")
    assert_equal cached, gateway.main_sha
    # 快照缓存语义不变：main_sha 仍读缓存，fetch_main_sha 现读。
    assert_equal cached, gateway.main_sha
  end
end
