# frozen_string_literal: true

# 租约释放写段（F12 + CR-4）与 #285 回退分支回归。
#
# release_lease_comment! 的主路径按本地记录的 lease_id 对账；记录缺失或缺
# lease_id 时走「按卡扫描有效凭据」回退。#285：回退曾把凭据 body 里的
# lease_id（UUID）当评论 id 去 PATCH → 404，凭据残留 active。评论 id 永远
# 是数字，回退必须找回承载凭据的评论取其数字 id。
#
# ReleaseStore 是只覆盖释放路径所需端点的假 gh：PATCH 处理器只认数字评论
# id 端点——UUID 端点不会命中任何评论，凭据原样留在卡上，用例据此判错。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class ReleaseStore
  attr_reader :comments, :patched_endpoints

  def initialize
    @comments = []
    @patched_endpoints = []
    @next_id = 900
  end

  def call(argv)
    joined = argv.join(" ")
    # PATCH 评论：端点形状 `repos/o/r/issues/comments/<数字id>`（argv[4]）。
    if argv[0] == "gh" && argv[1] == "api" && argv[2] == "-X" && argv[3] == "PATCH" &&
       (m = argv[4].to_s.match(%r{repos/o/r/issues/comments/(\d+)\z}))
      @patched_endpoints << argv[4]
      body_arg = argv.find { |arg| arg.to_s.start_with?("body=") }
      comment = @comments.find { |item| item["id"] == m[1].to_i }
      return JSON.generate({id: nil}) unless comment

      comment["body"] = body_arg.to_s.sub(/\Abody=/, "")
      return JSON.generate({id: comment["id"]})
    end
    # GET 评论（分页首页即够用：测试数据远小于一页）。
    if argv[0] == "gh" && argv[1] == "api" && argv[2] != "-X" &&
       (m = joined.match(%r{repos/o/r/issues/(\d+)/comments\?}))
      list = @comments.select { |item| item[:issue_number] == Regexp.last_match(1).to_i }
      return JSON.generate(list)
    end

    ""
  end

  # 测试直塞凭据（模拟「记录缺失/对不上账但卡上有外来租约」）。
  def manual_post(issue_number, body, login: "ShiningRay")
    @next_id += 1
    @comments << {"id" => @next_id, "user" => {"login" => login},
                  "body" => body, :issue_number => issue_number}
    @next_id
  end

  def active_lease_count(issue_number)
    @comments.count do |item|
      item[:issue_number] == issue_number && item["body"].include?('"state": "active"')
    end
  end
end

class LeaseReleaseTest < Minitest::Test
  def make_fake(store)
    fake = Class.new(SebasAgents::CommandRunner)
    fake.define_method(:run!) { |*argv, chdir: Dir.pwd| store.call(argv) }
    fake
  end

  def with_coordinator_repo
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p(".github")
        File.write(".github/agents.yml", "coordinators:\n  - ShiningRay\n", encoding: "UTF-8")
        yield
      end
    end
  end

  def active_body(lease_id: "0ffccafc-6f5e-4b8e-9f3d-1d2c3a4b5c6d")
    SebasAgents::Lease.comment_body(
      lease_id: lease_id, issue: 63, branch: "feat/63", base_sha: "abc123",
      coordinator_id: "coord-a", host: "host-a", claimed_at: "2026-11-27T00:00:00Z"
    )
  end

  def release(store, record, issue_number: 63)
    fake = make_fake(store)
    gateway = SebasAgents::GithubGateway.new(fake.new(dry_run: false), repo: "o/r")
    cli = SebasAgents::CLI.new(out: StringIO.new, err: StringIO.new)
    payload = {"ok" => false, "reasons" => []}
    cli.send(:release_lease_comment!, gateway, issue_number, record, payload)
    payload
  end

  # #285：本地记录缺 lease_id 时回退释放，PATCH 必须落在承载凭据评论的
  # 数字 id 上（UUID 端点打不中任何评论，凭据残留 active）。
  def test_fallback_release_patches_numeric_comment_id_not_lease_uuid
    with_coordinator_repo do
      store = ReleaseStore.new
      comment_id = store.manual_post(63, active_body)
      record = {"schema" => 2, "issue" => 63, "phase" => "claimed"}

      payload = release(store, record)

      assert_equal 0, store.active_lease_count(63), "回退释放后卡上不得残留 active 凭据"
      assert_equal ["repos/o/r/issues/comments/#{comment_id}"], store.patched_endpoints
      refute_equal "aborted", payload["status"], payload.inspect
      released = store.comments.first["body"]
      assert_includes released, '"state": "released"'
      # 凭据身份不变：释放只改 state，lease_id 保持原 UUID。
      assert_includes released, "0ffccafc-6f5e-4b8e-9f3d-1d2c3a4b5c6d"
    end
  end

  # 本地记录整个缺失（跨 worktree / CWD 错位场景）同样走回退且能释放。
  def test_fallback_release_with_missing_record_releases_remote_lease
    with_coordinator_repo do
      store = ReleaseStore.new
      store.manual_post(63, active_body)

      payload = release(store, nil)

      assert_equal 0, store.active_lease_count(63)
      refute_equal "aborted", payload["status"], payload.inspect
    end
  end

  # 记录 lease_id 与卡上凭据对不上账（换机恢复/历史残留）也走回退释放。
  def test_fallback_release_with_mismatched_lease_id_releases_remote_lease
    with_coordinator_repo do
      store = ReleaseStore.new
      store.manual_post(63, active_body)
      record = {"schema" => 2, "issue" => 63, "phase" => "claimed",
                "lease_id" => "another-lease-uuid"}

      payload = release(store, record)

      assert_equal 0, store.active_lease_count(63)
      refute_equal "aborted", payload["status"], payload.inspect
    end
  end

  # 回退内按凭据 lease_id 找承载评论失败（无法绑定）：fail-closed 置
  # aborted——不发 PATCH，卡上凭据原样保留待人工核对。该分支对同一
  # comments 数组纯数据不可达（active_lease 与 find_by_lease_id 共用
  # 同一 parse+authorize 路径，必能互相绑定），故在测试内替换方法强制命中。
  def test_fallback_unbindable_lease_id_aborts_without_patch
    with_coordinator_repo do
      store = ReleaseStore.new
      store.manual_post(63, active_body)
      record = {"schema" => 2, "issue" => 63, "phase" => "claimed",
                "lease_id" => "another-lease-uuid"}

      original = SebasAgents::Lease.method(:find_by_lease_id)
      SebasAgents::Lease.define_singleton_method(:find_by_lease_id) do |*_args, **_kw|
        nil
      end
      begin
        payload = release(store, record)
      ensure
        SebasAgents::Lease.define_singleton_method(:find_by_lease_id, original)
      end

      assert_equal "aborted", payload["status"], payload.inspect
      assert_includes payload["reasons"].last, "需人工核对"
      assert_empty store.patched_endpoints, "aborted 分支不得发送 PATCH"
      assert_equal 1, store.active_lease_count(63), "aborted 后凭据须原样保留"
    end
  end

  # 卡上本无凭据（从未认领或已释放）：放行收尾，不发 PATCH、不 aborted。
  def test_no_remote_lease_passes_through_without_write
    with_coordinator_repo do
      store = ReleaseStore.new
      record = {"schema" => 2, "issue" => 63, "phase" => "claimed",
                "lease_id" => "never-posted"}

      payload = release(store, record)

      assert_empty store.patched_endpoints
      assert_nil payload["status"]
    end
  end
end
