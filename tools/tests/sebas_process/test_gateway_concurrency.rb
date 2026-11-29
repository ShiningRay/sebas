# frozen_string_literal: true

# 快照读取的并发契约：顶层读取真并发、单流失败整体 fail-closed。
# （评论索引已随 Evidence 状态机清退，#328；并发窗口断言只覆盖顶层四读。）
#
# 判据不用「全程峰值」：全程峰值只能证明「某处曾达 3」，分不清是哪几条请求
# 重叠。这里给每条请求打标签，记录所有「同时出现过的标签集合」，断言落在
# 具体的组合上。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class SnapshotConcurrencyTest < Minitest::Test
  include SnapshotHelpers

  # 按最长前缀匹配响应；记录标签、峰值与所有并发窗口。
  class TaggedRunner
    attr_reader :paths, :overlaps, :peak

    def initialize(payloads, delay: 0.15)
      @payloads = payloads
      @delay = delay
      @paths = []
      @overlaps = []
      @in_flight = []
      @peak = 0
      @lock = Mutex.new
    end

    def json!(*argv)
      path = argv.find { |arg| arg.start_with?("repos/") } || "graphql"
      # 最长前缀优先：具体路径先于目录前缀匹配。
      key = @payloads.keys.sort_by { |candidate| -candidate.length }
        .find { |candidate| path.start_with?(candidate) }
      raise "未预期的请求" if key.nil?

      # GraphQL 一次承载多个查询，按 query 正文区分逻辑标签；
      # REST 路径映射回与断言一致的逻辑名。
      tag = if key == "graphql"
        joined = argv.join(" ")
        joined.include?("pullRequests") ? :pull_requests : :blocked_by
      elsif key.include?("commits/main") then :main_sha
      elsif key.include?("/milestones") then :milestones
      elsif key.end_with?("/issues") then :issues
      else key
      end
      @lock.synchronize do
        @paths << key
        @in_flight << tag
        @peak = [@peak, @in_flight.length].max
        @overlaps << @in_flight.dup if @in_flight.length > 1
      end
      sleep @delay
      JSON.parse(@payloads.fetch(key))
    ensure
      @lock.synchronize { @in_flight.delete(tag) if tag && @in_flight.include?(tag) }
    end

    # 指定的这几个标签是否曾同时出现在飞。
    def overlapped?(*wanted)
      @overlaps.any? { |set| (wanted - set).empty? }
    end
  end

  def raw_issue(number, body)
    {"number" => number, "title" => "issue #{number}", "state" => "OPEN",
     "body" => body, "labels" => [], "milestone" => {"number" => 2},
     "assignees" => [], "html_url" => "https://github.com/o/r/issues/#{number}"}
  end

  def payloads(issue_body: nil)
    {
      "repos/o/r/milestones" => JSON.generate([milestone(number: 2, order: 4, track: "main", open_issues: 0)]),
      "repos/o/r/issues" => JSON.generate([raw_issue(1, issue_body || automation)]),
      "repos/o/r/commits/main" => JSON.generate({"sha" => "abc123"}),
      "graphql" => JSON.generate({"data" => {"repository" => {
        "b0" => {"number" => 1, "blockedBy" => {"totalCount" => 0, "nodes" => []}},
        "pullRequests" => {"pageInfo" => {"hasNextPage" => false}, "nodes" => []}
      }}})
    }
  end

  def test_top_level_reads_run_concurrently
    runner = TaggedRunner.new(payloads)
    gateway = SebasAgents::GithubGateway.new(runner, repo: "o/r")
    snapshot = gateway.snapshot

    top_level = %i[milestones issues pull_requests main_sha]
    assert runner.overlapped?(*top_level),
      "四条顶层读取未同时出现在飞（观测到的并发窗口：#{runner.overlaps.inspect}）"
    assert_equal "abc123", snapshot.main_sha
    assert_equal 1, snapshot.issues.length
    assert_equal 1, snapshot.milestones.length
  end

  # issue 流先失败、其他流仍在跑时，清理阶段不得用兄弟线程的异常顶替原始异常，
  # 也不得因某个已失败线程的 join 提前中断清理。
  def test_original_error_survives_cleanup_when_streams_fail_independently
    # issue 流立即失败并已终止；milestone 流稍晚失败但先于清理完成。
    # 旧实现的清理 `each { join }` 会在遇到已终止且带异常的线程时重抛，
    # 用它自己的异常顶替 issue 流的原始失败。
    double_failure = Class.new(TaggedRunner) do
      def json!(*argv)
        joined = argv.join(" ")
        if joined =~ %r{repos/o/r/issues(\?|$)}
          raise SebasAgents::CommandError.new("issue-stream-boom", command: argv)
        end
        if joined.include?("milestones")
          sleep 0.05
          raise SebasAgents::CommandError.new("milestone-stream-boom", command: argv)
        end

        super
      end
    end

    gateway = SebasAgents::GithubGateway.new(double_failure.new(payloads), repo: "o/r")
    error = assert_raises(SebasAgents::CommandError) { gateway.snapshot }
    assert_includes error.message, "issue-stream-boom",
      "清理阶段不得用兄弟流的异常顶替原始失败（实际：#{error.message}）"
  end


  def test_stream_failure_fails_closed
    broken = Class.new(TaggedRunner) do
      def json!(*argv)
        raise SebasAgents::CommandError.new("boom", command: argv) if argv.join(" ").include?("commits/main")

        super
      end
    end
    gateway = SebasAgents::GithubGateway.new(broken.new(payloads), repo: "o/r")
    error = assert_raises(SebasAgents::CommandError) { gateway.snapshot }
    assert_includes error.message, "boom"
  end
end
