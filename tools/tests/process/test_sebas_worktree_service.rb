# frozen_string_literal: true

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents/worktree_cache"

class SebasWorktreeServiceTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("sebas-worktree-service")
    @repo = File.join(@dir, "repo")
    @state_root = File.join(@dir, "state")
    @lane_root = File.join(@dir, "lanes")
    @cache_root = File.join(@dir, "cache")
    @old_env = %w[SEBAS_LANE_ROOT SEBAS_CACHE_ROOT GIT_DIR GIT_WORK_TREE].to_h { |key| [key, ENV[key]] }
    ENV["SEBAS_LANE_ROOT"] = @lane_root
    ENV["SEBAS_CACHE_ROOT"] = @cache_root
    FileUtils.mkdir_p(File.join(@repo, "lib", "foo", "src"))
    File.write(File.join(@repo, "shard.yml"), "name: probe\nversion: 0.1.0\ndependencies: {}\n")
    File.write(File.join(@repo, "shard.lock"), "version: 1\n")
    File.write(File.join(@repo, "lib", "foo", "src", "foo.cr"), "module Foo; end\n")
    File.write(File.join(@repo, "main.cr"), "puts \"probe\"\n")
    File.write(File.join(@repo, ".gitignore"), "lib/\nbin/\n")
    git("init", "-b", "main", "-q")
    git("config", "user.email", "test@example.com")
    git("config", "user.name", "Test")
    git("add", ".")
    git("commit", "-qm", "init")
    git("remote", "add", "origin", @repo)
    @service = SebasAgents::WorktreeCache::Service.new(root: @repo, state_root: @state_root)
  end

  def teardown
    @old_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    FileUtils.rm_rf(@dir)
  end

  def test_ensure_mapping_retries_transient_unmapped_window
    service = SebasAgents::WorktreeCache::Service.new(root: @repo, state_root: @state_root)
    fake = Object.new
    fake.define_singleton_method(:mapped_worktree) do |_path|
      @calls = (@calls || 0) + 1
      @calls < 3 ? nil : @target
    end
    fake.define_singleton_method(:same_path?) { |a, b| a == b }
    target = File.join(@repo, "mapped-wt")
    fake.instance_variable_set(:@target, target)
    service.instance_variable_set(:@platform, fake)
    state = { "lane" => "e", "worktree" => target }
    service.send(:ensure_mapping!, state, target, timeout_s: 1.0, interval_s: 0.01)
    assert_operator fake.instance_variable_get(:@calls), :>=, 3
  end

  def test_ensure_mapping_still_raises_after_timeout
    service = SebasAgents::WorktreeCache::Service.new(root: @repo, state_root: @state_root)
    fake = Object.new
    fake.define_singleton_method(:mapped_worktree) { |_path| nil }
    service.instance_variable_set(:@platform, fake)
    state = { "lane" => "e", "worktree" => "/expected" }
    error = assert_raises(SebasAgents::WorktreeCache::Error) do
      service.send(:ensure_mapping!, state, "/expected", timeout_s: 0.05, interval_s: 0.01)
    end
    assert_includes error.message, "稳定路径未指向"
  end

  def test_prepare_dry_run_has_no_side_effects
    plan = @service.prepare(branch: "feat/probe", lane: "s", apply: false)
    assert_equal false, plan[:apply]
    refute File.exist?(plan[:worktree])
    refute File.exist?(@state_root)
    refute File.exist?(File.join(@lane_root, "s"))
  end

  def test_prepare_apply_creates_owned_links_and_state
    state = @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    worktree = state.fetch("worktree")
    assert File.directory?(worktree)
    assert File.symlink?(File.join(worktree, "lib"))
    assert File.symlink?(File.join(@lane_root, "s"))
    assert_equal true, state.fetch("lib_owned")
    assert File.file?(File.join(@repo, "lib", "foo", "src", "foo.cr"))
    assert_equal 1, @service.status(lane: "s").length
  end

  def test_prepare_is_idempotent_and_keeps_link_ownership
    first = @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    second = @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    assert_equal first.fetch("worktree"), second.fetch("worktree")
    assert_equal true, second.fetch("lib_owned")
    assert File.symlink?(File.join(second.fetch("worktree"), "lib"))
  end

  def test_run_uses_stable_path_and_scrubs_git_env
    state = @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    ENV["GIT_DIR"] = "/poison"
    ENV["GIT_WORK_TREE"] = "/poison"
    result = @service.run(
      lane: "s",
      command: ["ruby", "-e", "puts Dir.pwd; puts ENV['CRYSTAL_CACHE_DIR'].inspect; puts ENV['GIT_DIR'].inspect"]
    )
    assert_equal "run", result.fetch(:action)
    assert_equal state.fetch("worktree"), File.realpath(result.fetch(:worktree))
  end

  def test_cleanup_refuses_dirty_worktree_unless_forced
    state = @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    worktree = state.fetch("worktree")
    File.write(File.join(worktree, "user.txt"), "keep\n")
    error = assert_raises(SebasAgents::WorktreeCache::Error) do
      @service.cleanup(worktree: worktree, lane: "s", apply: true)
    end
    assert_includes error.message, "未提交改动"
    @service.cleanup(worktree: worktree, lane: "s", force: true, apply: true)
    refute File.exist?(worktree)
    assert File.file?(File.join(@repo, "lib", "foo", "src", "foo.cr"))
  end

  # 残留清理（M10.6 实测：目录先删/手工 remove 后，cleanup 不再被
  # ensure_worktree! 早退——释放稳定路径映射并注销 lane，盘符不再悬空）
  def test_cleanup_rescues_deleted_worktree_registration
    state = @service.prepare(branch: "feat/probe", lane: "r", apply: true)
    worktree = state.fetch("worktree")
    FileUtils.rm_rf(worktree)

    dry = @service.cleanup(worktree: worktree, lane: "r", apply: false)
    assert_equal true, dry[:rescued]

    plan = @service.cleanup(worktree: worktree, lane: "r", apply: true)
    assert_equal true, plan[:rescued]
    refute File.exist?(worktree)
    assert_empty @service.status(lane: "r")
    refute_includes git("worktree", "list", "--porcelain"), worktree
  end

  def test_cleanup_rescued_dry_run_does_not_unregister
    state = @service.prepare(branch: "feat/probe", lane: "u", apply: true)
    worktree = state.fetch("worktree")
    FileUtils.rm_rf(worktree)
    dry = @service.cleanup(worktree: worktree, lane: "u", apply: false)
    assert_equal true, dry[:rescued]
    # dry-run 不注销：lane 状态仍在
    refute_empty @service.status(lane: "u")
  end

  def test_path_dependency_prevents_lib_sharing
    File.write(File.join(@repo, "shard.yml"), "name: probe\nversion: 0.1.0\ndependencies:\n  foo:\n    path: lib/foo\n")
    git("add", "shard.yml")
    git("commit", "-qm", "path dep")
    state = @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    assert_equal false, state.fetch("lib_shared")
    refute File.symlink?(File.join(state.fetch("worktree"), "lib"))
  end

  def test_dependency_mismatch_prevents_lib_sharing
    state = @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    File.write(File.join(state.fetch("worktree"), "shard.yml"), "name: changed\n")
    assert_raises(SebasAgents::WorktreeCache::Error) do
      @service.run(lane: "s", command: ["true"])
    end
  end

  def test_shared_lib_rejects_shards_install
    @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    error = assert_raises(SebasAgents::WorktreeCache::Error) do
      @service.run(lane: "s", command: ["shards", "install"])
    end
    assert_includes error.message, "禁止"
  end

  def test_failed_run_releases_lane_lock
    @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    assert_raises(SebasAgents::WorktreeCache::Error) do
      @service.run(lane: "s", command: ["ruby", "-e", "exit 3"])
    end
    result = @service.run(lane: "s", command: ["ruby", "-e", "exit 0"])
    assert_equal "run", result.fetch(:action)
  end

  def test_status_does_not_change_state_file
    @service.prepare(branch: "feat/probe", lane: "s", apply: true)
    path = File.join(@state_root, "s.json")
    before = File.binread(path)
    @service.status(lane: "s")
    assert_equal before, File.binread(path)
  end

  def test_use_switches_lane_to_second_worktree
    first = @service.prepare(branch: "feat/probe-a", lane: "s", apply: true)
    second_path = File.join(@dir, "second")
    git("worktree", "add", "-b", "feat/probe-b", second_path, "origin/main")
    second = @service.use(worktree: second_path, lane: "s", apply: true)
    assert_equal File.realpath(second_path), File.realpath(File.join(@lane_root, "s"))
    assert_equal File.realpath(second_path), second.fetch("worktree")
    refute_equal first.fetch("worktree"), second.fetch("worktree")
  end

  def test_state_symlink_is_rejected
    FileUtils.mkdir_p(@state_root)
    target = File.join(@dir, "target.json")
    File.write(target, "{}")
    File.symlink(target, File.join(@state_root, "s.json"))
    assert_raises(SebasAgents::WorktreeCache::Error) do
      @service.status(lane: "s")
    end
  end

  private

  def git(*args)
    out, err, status = Open3.capture3("git", *args, chdir: @repo)
    raise "git #{args.join(' ')} failed: #{err}" unless status.success?

    out
  end
end
