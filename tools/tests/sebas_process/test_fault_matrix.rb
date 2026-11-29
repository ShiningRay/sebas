# frozen_string_literal: true

# 故障矩阵覆盖（M4x-Parallel-WP3，#221 §5；续篇 §3 的 F1–F15）。
#
# 只测**纯函数可判定**的判据。F13（main CI 被取消）与 F14 的跨机部分需要真实
# 远端时序，其处置写在 docs/design/process/merge-queue.md，不在本文件伪造。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

require "socket"

class FaultMatrixTest < Minitest::Test
  include SnapshotHelpers

  def pr(number: 50, issue: 1, state: "OPEN", merged: false, base: "main",
    head: "sha", checks: [], threads: [], files: [{"filename" => "src/x.cr"}])
    {
      "number" => number, "head_ref_name" => "feat/#{issue}", "base_ref_name" => base,
      "head_sha" => head, "state" => state, "merged" => merged,
      "merge_state_status" => "CLEAN", "checks" => checks,
      "closing_issues" => [issue], "review_threads" => threads, "files" => files
    }
  end

  def snap(issues: [], prs: [], capacity: nil)
    data = snapshot(issues: issues, pull_requests: prs)
    data["capacity"] = capacity if capacity
    SebasAgents::Model::Snapshot.from_hash(data)
  end

  def view(snapshot, records)
    SebasAgents::Policy::Selection.plan(snapshot, records: records)
  end

  # --- F14：越界检测 ---

  def test_in_scope_changes_pass
    scope = SebasAgents::Policy::Scope
    assert_nil scope.violations([{"filename" => "src/store/x.cr"}], ["src/"])
  end

  def test_out_of_scope_changes_reported
    scope = SebasAgents::Policy::Scope
    violation = scope.violations(
      [{"filename" => "src/store/x.cr"}, {"filename" => "docs/a.md"}], ["src/"])
    refute_nil violation
    assert_includes violation, "docs/a.md"
  end

  # 缺 file 清单 → 不可判定，按越界处理（fail-closed）。
  def test_missing_file_list_fails_closed
    assert_includes SebasAgents::Policy::Scope.violations(nil, ["src/"]), "未取回"
  end

  # 租约缺 scope **不算**越界：Q4=A 的「独占容量」在认领侧生效，若这里也判
  # 越界，存量缺 scope 的租约永久 needs_human（不能开新卡也不能合并已有 PR）。
  def test_missing_lease_scope_is_not_a_violation
    scope = SebasAgents::Policy::Scope
    assert_nil scope.violations([{"filename" => "src/x"}], nil)
    # 没有越界可判，但清单形状仍必须先校验：缺 scope 不能成为绕过 fail-closed 的后门
    refute_nil scope.violations(nil, nil), "缺 scope 也要拒缺清单"
    refute_nil scope.violations({}, nil), "缺 scope 也要拒非数组"
    refute_nil scope.violations([{}], nil), "缺 scope 也要拒解析不出路径的条目"
  end

  # 非数组输入不能被 Array() 静默折成空数组：{} 会变成 [] = 零变更 = 放行。
  def test_non_array_files_fail_closed
    scope = SebasAgents::Policy::Scope
    refute_nil scope.violations({}, ["src/"])
    refute_nil scope.violations("src/a.cr", ["src/"])
    refute_nil scope.violations(42, ["src/"])
  end

  # 解析不出路径的条目不能静默跳过：无从判定即按越界计。
  def test_unparsable_entry_fails_closed
    scope = SebasAgents::Policy::Scope
    refute_nil scope.violations([{"patch" => "@@"}], ["src/"])
    refute_nil scope.violations([{}], ["src/"])
  end

  # 重命名的原路径也要在 scope 内：把别人的文件搬走同样是越界。
  def test_rename_previous_filename_is_checked
    scope = SebasAgents::Policy::Scope
    violation = scope.violations(
      [{"filename" => "src/store/new.cr", "previous_filename" => "docs/old.md"}], ["src/"])
    refute_nil violation
    assert_includes violation, "docs/old.md"

    # 两个路径都在 scope 内则放行
    assert_nil scope.violations(
      [{"filename" => "src/store/new.cr", "previous_filename" => "src/store/old.cr"}], ["src/"])
  end

  # PR 越界 → 本卡转 needs_human 且不推进合并。
  def test_out_of_scope_pr_goes_needs_human
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/store/"]), status: "In progress")],
      prs: [pr(files: [{"filename" => "docs/leak.md"}])],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "claimed", "branch" => "feat/1", "pr" => 50}])
    assert_equal "needs_human", result.next_action
    assert_includes result.excluded.first["reason"], "越界"
  end

  # 快照未取 files 也判不可判定 → needs_human。从而不把「没取到」当成「没违规」。
  # 真实快照对 open PR 一定取 files，所以这条只影响离线夹具与提案快照路径。
  def test_unknown_files_goes_needs_human
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      prs: [pr(files: nil)],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "claimed", "branch" => "feat/1", "pr" => 50}])
    assert_equal "needs_human", result.next_action
    assert_includes result.excluded.first["reason"], "无法判定越界"
  end

  # --- F15：合并中途崩溃（phase=merging）---

  def test_merging_record_with_merged_pr_awaits_release
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      prs: [pr(state: "MERGED", merged: true)],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "merging", "branch" => "feat/1", "pr" => 50}])
    assert_equal "release_ready", result.next_action
    # 命中的是路由分支：动作原因不经过 excluded，取 next_issue 与动作本身即可
    assert_equal 1, result.next_issue
  end

  def test_merging_record_with_open_pr_keeps_going
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      prs: [pr(files: [{"filename" => "src/x.cr"}])],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "merging", "branch" => "feat/1", "pr" => 50}])
    assert_equal "merge_ready", result.next_action,
      "PR 仍 open 时应从核验重来，而不是当成已完成"
  end

  def test_merging_record_with_wrong_base_is_invalid
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      prs: [pr(state: "MERGED", merged: true, base: "hotfix/0.2.1")],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "merging", "branch" => "feat/1", "pr" => 50}])
    assert_equal "invalid_plan", result.next_action
    assert_includes result.invalid_reason, "人工核对"
  end

  # worker 按流程自带 CHANGELOG.md（#309 方案 A）后，该文件出现在 pr.files 里
  # 不算越界——scope 声明的是卡的功能面，流程固定件不进 scope 预算。
  def test_carried_changelog_does_not_count_as_violation
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      prs: [pr(files: [{"filename" => "src/x.cr"}, {"filename" => "CHANGELOG.md"}])],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "claimed", "branch" => "feat/1", "pr" => 50}])
    assert_equal "merge_ready", result.next_action, "流程固定件 CHANGELOG.md 不是越界"
  end

  # 解析不出路径的条目不能被剔除过滤器当成流程固定件删掉——
  # `[].all?` 恒真会删掉它，剩下的空清单被当成「零变更」放行。
  def test_unparsable_entry_survives_shared_path_filter
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      prs: [pr(files: [{"filename" => "src/x.cr"}, {}])],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "claimed", "branch" => "feat/1", "pr" => 50}])
    assert_equal "needs_human", result.next_action, "解析不出路径的条目必须仍判不可判定"
    assert_includes result.excluded.first["reason"], "解析不出路径"
  end

  # scope 外的**其他**文件仍然算越界：剔除只针对流程固定件路径。
  def test_foreign_file_still_counts_outside_shared_paths
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      prs: [pr(files: [{"filename" => "src/x.cr"}, {"filename" => "Makefile"}])],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "claimed", "branch" => "feat/1", "pr" => 50}])
    assert_equal "needs_human", result.next_action
  end

  # 卡片被人工以 completed 关闭、但 PR 仍 open：不许被 settled 判成 release_ready。
  def test_completed_issue_with_open_merging_pr_is_invalid
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), state: "CLOSED",
        state_reason: "COMPLETED")],
      prs: [pr(files: [{"filename" => "src/x.cr"}])],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "merging", "branch" => "feat/1", "pr" => 50}])
    assert_equal "invalid_plan", result.next_action,
      "PR 未合并时不能因卡已 completed 就给 release_ready"
    assert_includes result.invalid_reason, "仍 open"
  end

  # base 缺失不构成放行理由：目标分支是安全边界，缺失即不可判定。
  def test_merging_record_with_missing_base_is_invalid
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      prs: [pr(state: "MERGED", merged: true, base: nil)],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "merging", "branch" => "feat/1", "pr" => 50}])
    assert_equal "invalid_plan", result.next_action
    assert_includes result.invalid_reason, "不可判定"
  end

  # 多条 merging 记录必须逐条对账：只取第一条会漏掉后面的那条。
  def test_second_merging_record_is_reconciled_when_first_is_inconclusive
    snapshot = snap(
      issues: [
        issue(1, body: automation(scope: ["src/store/"]), status: "In progress"),
        issue(2, body: automation(scope: ["src/keys/"]), status: "In progress")
      ],
      prs: [
        # 第一条：PR 仍 open → reconcile_merging 返回 nil，不能就此结束
        pr(number: 50, issue: 1, files: [{"filename" => "src/store/x.cr"}]),
        # 第二条：已合并 → 必须被对账到
        pr(number: 51, issue: 2, state: "MERGED", merged: true, files: [{"filename" => "src/keys/y.cr"}])
      ],
      capacity: 2
    )
    result = view(snapshot, [
      {"issue" => 1, "phase" => "merging", "branch" => "feat/1", "pr" => 50},
      {"issue" => 2, "phase" => "merging", "branch" => "feat/2", "pr" => 51}
    ])
    assert_equal "release_ready", result.next_action, "第二条 merging 记录不能被漏掉"
    assert_equal 2, result.next_issue
  end

  def test_merging_record_with_closed_unmerged_pr_is_invalid
    snapshot = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      prs: [pr(state: "CLOSED", merged: false)],
      capacity: 2
    )
    result = view(snapshot, [{"issue" => 1, "phase" => "merging", "branch" => "feat/1", "pr" => 50}])
    assert_equal "invalid_plan", result.next_action
    assert_includes result.invalid_reason, "人工裁决"
  end

  # --- F5：心跳过期 ---

  def test_heartbeat_missing_does_not_report_expired
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate({"schema" => 2, "issue" => 1, "phase" => "claimed"}), encoding: "UTF-8")
      record = SebasAgents::RunRecord.new(path: path)
      refute record.heartbeat_expired?(600), "老记录没有心跳字段，不应被判过期"
    end
  end

  def test_heartbeat_older_than_ttl_is_expired
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      old = (Time.now.utc - 3600).iso8601
      File.write(path, JSON.generate(
        {"schema" => 2, "issue" => 1, "phase" => "claimed", "last_heartbeat_at" => old}), encoding: "UTF-8")
      record = SebasAgents::RunRecord.new(path: path)
      assert record.heartbeat_expired?(600)
      refute record.heartbeat_expired?(7200)
    end
  end

  def test_heartbeat_write_updates_timestamp
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate({"schema" => 2, "issue" => 1, "phase" => "claimed"}), encoding: "UTF-8")
      record = SebasAgents::RunRecord.new(path: path)
      stamp = Time.utc(2026, 1, 1)
      data = record.heartbeat!(now: stamp)
      assert_equal stamp.iso8601, data["last_heartbeat_at"]
      assert_equal stamp.iso8601, JSON.parse(File.read(path))["last_heartbeat_at"]
    end
  end

  # 空字符串：字段存在但读不出时间，按过期处理（与「字段缺失」区分）。
  def test_empty_heartbeat_treated_as_expired
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate(
        {"schema" => 2, "issue" => 1, "phase" => "claimed", "last_heartbeat_at" => ""}),
        encoding: "UTF-8")
      assert SebasAgents::RunRecord.new(path: path).heartbeat_expired?(600),
        "字段存在但为空，按过期处理"
    end
  end

  # 活跃持有者（pid 存活）→ 跳过本次写入，且不删别人的锁。
  def test_heartbeat_skips_when_lock_held_by_live_process
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      original = {"schema" => 2, "issue" => 1, "phase" => "claimed"}
      File.write(path, JSON.generate(original), encoding: "UTF-8")
      # 用当前进程 pid：一定存活
      File.write("#{path}.lock", Process.pid.to_s)

      result = SebasAgents::RunRecord.new(path: path).heartbeat!(now: Time.utc(2026, 1, 1))
      assert_nil result, "锁被活跃进程持有时跳过心跳"
      assert_equal original, JSON.parse(File.read(path))
      assert File.exist?("#{path}.lock"), "别人持有的锁不能被删"
    end
  end

  # 残留锁（持有者已退出）→ 接管并完成心跳。否则一次崩溃就让心跳永久失效。
  def test_heartbeat_takes_over_stale_lock
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate({"schema" => 2, "issue" => 1, "phase" => "claimed"}), encoding: "UTF-8")
      # 几乎不可能存在的 pid
      File.write("#{path}.lock", "999999")

      stamp = Time.utc(2026, 1, 1)
      data = SebasAgents::RunRecord.new(path: path).heartbeat!(now: stamp)
      refute_nil data, "残留锁必须能被接管"
      assert_equal stamp.iso8601, JSON.parse(File.read(path))["last_heartbeat_at"]
      refute File.exist?("#{path}.lock")
    end
  end

  # 读不到 pid（刚创建、还没写入）→ 按活跃处理，保守不删。
  def test_heartbeat_treats_empty_lock_pid_as_active
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate({"schema" => 2, "issue" => 1, "phase" => "claimed"}), encoding: "UTF-8")
      File.write("#{path}.lock", "")

      assert_nil SebasAgents::RunRecord.new(path: path).heartbeat!(now: Time.utc(2026, 1, 1))
      assert File.exist?("#{path}.lock")
    end
  end

  def test_heartbeat_releases_lock_after_write
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate({"schema" => 2, "issue" => 1, "phase" => "claimed"}), encoding: "UTF-8")
      SebasAgents::RunRecord.new(path: path).heartbeat!(now: Time.utc(2026, 1, 1))
      refute File.exist?("#{path}.lock"), "写完必须释放锁"
    end
  end

  def test_malformed_heartbeat_treated_as_expired
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate(
        {"schema" => 2, "issue" => 1, "phase" => "claimed", "last_heartbeat_at" => "not-a-time"}),
        encoding: "UTF-8")
      assert SebasAgents::RunRecord.new(path: path).heartbeat_expired?(600),
        "时间戳非法按过期处理（fail-closed）"
    end
  end

  # --- F5：worker 存活判定（心跳 + pid 双证据）---

  # 本机 + 心跳过期 + pid 不存在 → 失联，可续做。
  def test_worker_gone_when_heartbeat_expired_and_pid_dead
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      now = Time.utc(2026, 1, 1, 12)
      File.write(path, JSON.generate({
        "schema" => 2, "issue" => 1, "phase" => "claimed", "branch" => "feat/1",
        "host" => Socket.gethostname,
        "last_heartbeat_at" => (now - 3600).iso8601, "pid" => 999_999
      }), encoding: "UTF-8")

      data = snap(
        issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
        capacity: 2
      )
      result = SebasAgents::Policy::Selection.plan(data,
        records: [JSON.parse(File.read(path))])
      assert_equal "resume_issue", result.next_action
      assert_includes result.leases.first.reason, "已失联"
    end
  end

  # 本机 + 心跳过期但 pid 仍存活 → 不接管（长跑中的 worker）。
  def test_worker_alive_blocks_takeover_even_if_heartbeat_stale
    now = Time.utc(2026, 1, 1, 12)
    data = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      capacity: 2
    )
    record = {
      "issue" => 1, "phase" => "claimed", "branch" => "feat/1",
      "host" => Socket.gethostname,
      "last_heartbeat_at" => (now - 3600).iso8601,
      # 用本进程 pid：一定存活
      "pid" => Process.pid
    }
    result = SebasAgents::Policy::Selection.plan(data, records: [record])
    # 逐租约判定：本卡 wait（不接管）；整体动作有容量空位时转为补位评估，
    # 因此断言落在 leases 上——next_action 在这里不是「等这张卡」的意思。
    assert_equal "wait", result.leases.first.action, "活着的 worker 不能被接管"
    assert_equal 1, result.leases.first.issue
    assert_includes result.leases.first.reason, "仍在运行"
  end

  # 新鲜心跳也算活着：pid 可能被复用，心跳是更直接的证据。
  def test_fresh_heartbeat_keeps_worker_alive
    now = Time.now.utc
    data = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      capacity: 2
    )
    record = {
      "issue" => 1, "phase" => "claimed", "branch" => "feat/1",
      "host" => Socket.gethostname,
      "last_heartbeat_at" => now.iso8601, "pid" => 999_999
    }
    result = SebasAgents::Policy::Selection.plan(data, records: [record])
    assert_equal "wait", result.leases.first.action
    assert_includes result.leases.first.reason, "仍在运行"
  end

  # 别的主机的租约不归本 coordinator（F6）：即使 pid 看起来已死也不接管。
  def test_foreign_host_lease_is_not_taken_over
    now = Time.now.utc
    data = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      capacity: 2
    )
    record = {
      "issue" => 1, "phase" => "claimed", "branch" => "feat/1",
      "host" => "some-other-host",
      "last_heartbeat_at" => (now - 3600).iso8601, "pid" => 999_999
    }
    result = SebasAgents::Policy::Selection.plan(data, records: [record])
    assert_equal "wait", result.leases.first.action
    assert_includes result.leases.first.reason, "非本机租约"
  end

  # 老记录没有心跳字段：不能据此判死（升级当次不许把在途卡全部判掉）。
  def test_legacy_record_without_heartbeat_is_not_declared_dead
    data = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      capacity: 2
    )
    record = {"issue" => 1, "phase" => "claimed", "branch" => "feat/1",
              "host" => Socket.gethostname, "pid" => 999_999}
    result = SebasAgents::Policy::Selection.plan(data, records: [record])
    # 不判死：缺心跳字段 → :unknown → wait（不是 resume_issue，也不是 invalid）
    assert_equal "wait", result.leases.first.action
    assert_includes result.leases.first.reason, "不可判定"
    refute_includes result.leases.first.reason.to_s, "已失联"
  end

  # heartbeat! 顺手记 pid：写心跳的就是 worker 自己，pid 即存活判据。
  def test_heartbeat_records_writer_pid
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate({"schema" => 2, "issue" => 1, "phase" => "claimed"}), encoding: "UTF-8")
      data = SebasAgents::RunRecord.new(path: path).heartbeat!
      assert_equal Process.pid, data["pid"]
    end
  end
  # --- F5 补充：锁内身份复核 / pid 口径 ---

  # 心跳写入前必须在锁内复核 lease_id：调用方读到写入之间卡可能被重新认领，
  # 不复核就会把旧 worker 的 pid 写进新租约的记录。
  def test_heartbeat_rejects_lease_mismatch
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate({
        "schema" => 2, "issue" => 1, "phase" => "claimed", "lease_id" => "L2"
      }), encoding: "UTF-8")
      record = SebasAgents::RunRecord.new(path: path)
      assert_nil record.heartbeat!(pid: 123, expect_lease_id: "L1")

      assert_equal "lease_mismatch", record.heartbeat_refusal
      # 记录未被污染
      refute JSON.parse(File.read(path)).key?("last_heartbeat_at")
    end
  end

  # 已释放的记录不写心跳。
  def test_heartbeat_rejects_released_record
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate({
        "schema" => 2, "issue" => 1, "phase" => "released", "lease_id" => "L1"
      }), encoding: "UTF-8")
      record = SebasAgents::RunRecord.new(path: path)
      assert_nil record.heartbeat!(pid: 123, expect_lease_id: "L1")
      assert_equal "released", record.heartbeat_refusal
    end
  end

  # 锁被占与身份不符必须分开报告：前者稍后重试，后者说明卡已换主。
  def test_heartbeat_reports_locked_separately
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      File.write(path, JSON.generate({"schema" => 2, "issue" => 1, "phase" => "claimed"}),
        encoding: "UTF-8")
      File.write("#{path}.lock", Process.pid.to_s)

      record = SebasAgents::RunRecord.new(path: path)
      assert_nil record.heartbeat!(pid: 123)
      assert_equal "locked", record.heartbeat_refusal
    end
  end

  # 字符串 "0" 与整数 0 同口径：`kill(0, 0)` 探测的是当前进程组，
  # 会把手误写的 0 当成「活着」。两者都必须归一为 nil。
  def test_zero_pid_is_not_treated_as_alive
    Dir.mktmpdir do |dir|
      path = File.join(dir, "1.json")
      ["0", 0, "000"].each do |pid|
        File.write(path, JSON.generate({
          "schema" => 2, "issue" => 1, "phase" => "claimed",
          "host" => Socket.gethostname, "pid" => pid,
          "last_heartbeat_at" => "2020-01-01T00:00:00Z"
        }), encoding: "UTF-8")
        assert_nil SebasAgents::Policy::Worker.pid_of(JSON.parse(File.read(path))),
          "pid #{pid.inspect} 必须被归一为 nil"
      end
    end
  end


  # 缺 host 的记录不能被判 :gone：本机 pid 不存在证明不了异机 worker 已停，
  # 判 gone 会派第二个 worker 写同一分支。
  def test_missing_host_never_yields_gone
    data = snap(
      issues: [issue(1, body: automation(scope: ["src/"]), status: "In progress")],
      capacity: 2
    )
    record = {"issue" => 1, "phase" => "claimed", "branch" => "feat/1",
              "pid" => 999_999, "last_heartbeat_at" => "2020-01-01T00:00:00Z"}
    result = SebasAgents::Policy::Selection.plan(data, records: [record])
    assert_equal "wait", result.leases.first.action
    assert_includes result.leases.first.reason, "缺 host"
  end

end
