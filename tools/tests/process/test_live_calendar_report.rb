# frozen_string_literal: true

# tools/live_calendar_report.rb 的离线契约。
#
# 汇总脚本是门禁证据的唯一出口，它说「通过」就等于门禁记录说通过。所以这里把
# 「什么算合格证据」固定下来，不进网络、只喂合成证据文件。
#
# 重点回归一条真实事故：某轮 Google 证据里 baseline 落在 BitRabbit 日历
# （48istohm5h38acq0ppuucacuk4@…，30 条），after-mutation 落在主日历
# （shiningray.nirvana@gmail.com，23 条），两份快照互不相干，却被拼成
# 「九格齐全」。混集合的证据必须被显式拒绝，而不是安静地印进表格。

require_relative "../support/boot"
require "json"
require "tmpdir"
require "open3"

class LiveCalendarReportTest < Minitest::Test
  SCRIPT = RepoPaths.join("tools", "live_calendar_report.rb")

  def with_evidence(files)
    Dir.mktmpdir("live-report") do |dir|
      files.each do |name, payload|
        File.write(File.join(dir, "#{name}.json"), JSON.generate(payload))
      end
      yield dir
    end
  end

  def run_report(dir)
    env = { "SEBAS_LIVE_EVIDENCE_DIR" => dir }
    out, err, status = Open3.capture3(env, RbConfig.ruby, SCRIPT.to_s)
    [out, err, status]
  end

  def round_payload(collection_id, stage: "baseline", mode: "full", status: "synced",
                    resources: 7, upserted: 7, deleted: 0)
    {
      "provider" => "google",
      "collection_id" => collection_id,
      "stage" => stage,
      "report_status" => status,
      "report_mode" => mode,
      "upserted" => upserted,
      "deleted" => deleted,
      "generated_at" => "2026-12-04T05:00:00Z",
      "errors" => [],
      "resources" => Array.new(resources) { |i| "r#{i}" },
    }
  end

  def test_same_collection_evidence_passes
    same = "primary@example.com"
    files = {
      "google-baseline" => round_payload(same),
      "google-incremental" => round_payload(same, mode: "delta", upserted: 0),
    }
    with_evidence(files) do |dir|
      out, _err, status = run_report(dir)
      assert status.success?, "同集合证据不该被拒绝"
      assert_includes out, "均来自同一集合"
      refute_includes out, "口径不一致"
    end
  end

  # 这条是本次事故的回归：同一个 provider 的证据横跨两个集合时必须非零退出。
  def test_mixed_collections_are_rejected
    files = {
      "google-baseline" => round_payload("48istohm5h38acq0ppuucacuk4@group.calendar.google.com",
                                         resources: 30),
      "google-after-mutation" => round_payload("shiningray.nirvana@gmail.com",
                                               stage: "after-mutation", mode: "delta",
                                               resources: 23, upserted: 0),
    }
    with_evidence(files) do |dir|
      out, err, status = run_report(dir)
      refute status.success?, "混集合证据必须让脚本非零退出"
      assert_includes out, "口径不一致"
      assert_includes out, "本表不能作为验收证据"
      assert_includes err, "混用了多个集合"
      # 两张集合 id 都要点名，读者才能看出是哪两轮拼错了
      assert_includes out, "shiningray.nirvana@gmail.com"
      assert_includes out, "48istohm5h38acq0ppuucacuk4@group.calendar.google.com"
    end
  end

  # 每条证据都要在表里暴露自己的集合，避免再出现「看不出是哪一轮」的情况。
  def test_each_row_shows_its_collection
    same = "primary@example.com"
    files = { "google-baseline" => round_payload(same) }
    with_evidence(files) do |dir|
      out, _err, _status = run_report(dir)
      header = out.lines.find { |line| line.include?("| provider | 用例 |") }
      refute_nil header
      assert_includes header, "集合"
      assert_includes out, same
    end
  end

  # 分支类小载荷（没有 collection_id）不得被当成「另一个集合」触发误报。
  def test_branch_payload_without_collection_id_does_not_conflict
    same = "primary@example.com"
    files = {
      "google-baseline" => round_payload(same),
      "google-dst-gap-branch" => { "branch" => "accepted", "start_at" => "2026-03-08T07:30:00Z" },
    }
    with_evidence(files) do |dir|
      _out, _err, status = run_report(dir)
      assert status.success?, "缺 collection_id 的分支载荷不该触发口径冲突"
    end
  end

  # 「没有证据」必须印成「未实测」，不能用空白冒充通过。
  def test_missing_evidence_is_marked_not_measured
    with_evidence({}) do |dir|
      out, _err, _status = run_report(dir)
      assert_includes out, "未实测"
      assert_includes out, "0/24"
    end
  end

  # 辅助载荷（cancel-verdict / todo-verdict / capabilities）是结论备注，不是独立用例：
  # 把它们算进分子会让「x/24」虚高，等于用备注冒充证据数量。
  def test_auxiliary_payloads_do_not_inflate_the_evidence_count
    same = "primary@example.com"
    files = {
      "google-baseline" => round_payload(same),
      "google-cancel-verdict" => { "provider" => "google", "collection_id" => same,
                                   "branch" => "removed_by_delta", "deleted_this_round" => 1 },
      "google-todo-verdict" => { "provider" => "google", "collection_id" => same,
                                 "verdict" => "unsupported", "reason" => "no Tasks.Read" },
    }
    with_evidence(files) do |dir|
      out, _err, status = run_report(dir)
      assert status.success?
      assert_includes out, "1/24", "只有 baseline 是 EXPECTED_EVIDENCE 里的用例，比例必须是 1/24"
    end
  end
end
