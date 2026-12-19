# frozen_string_literal: true

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents/worktree_cache"
require_relative "../../agents/lib/sebas_agents/worktree_cache/windows_native" if Gem.win_platform?

class SebasWorktreeWindowsTest < Minitest::Test
  def setup
    skip "Windows-only integration" unless Gem.win_platform?

    @dir = Dir.mktmpdir("sebas worktree & windows")
    @repo = File.join(@dir, "repo & main")
    @state_root = File.join(@dir, "state")
    @cache_root = File.join(@dir, "cache")
    @old_env = %w[SEBAS_CACHE_ROOT SEBAS_LANE_ROOT].to_h { |key| [key, ENV[key]] }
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
    @drive = ("D".."Z").find { |letter| SebasAgents::WorktreeCache::WindowsNative.query_dos_device("#{letter}:").nil? }
    skip "no free drive letter" unless @drive

    @service = SebasAgents::WorktreeCache::Service.new(root: @repo, state_root: @state_root)
  end

  def teardown
    return unless @dir

    @old_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    FileUtils.rm_rf(@dir)
  end

  def test_windows_prepare_run_and_cleanup_preserves_main_lib
    state = @service.prepare(branch: "feat/windows-probe", lane: @drive.downcase, apply: true)
    worktree = state.fetch("worktree")
    assert_equal "#{@drive}:", state.fetch("stable_path")
    assert File.directory?(File.join(worktree, "lib"))
    assert SebasAgents::WorktreeCache::WindowsNative.junction_target(File.join(worktree, "lib"))

    result = @service.run(
      lane: @drive.downcase,
      command: ["ruby", "-e", "puts ENV['CRYSTAL_CACHE_DIR']"]
    )
    assert_equal "run", result.fetch(:action)
    @service.cleanup(worktree: worktree, lane: @drive.downcase, apply: true)
    refute File.exist?(worktree)
    assert_nil SebasAgents::WorktreeCache::WindowsNative.query_dos_device("#{@drive}:")
    assert File.file?(File.join(@repo, "lib", "foo", "src", "foo.cr"))
  end

  private

  def git(*args)
    out, err, status = Open3.capture3("git", *args, chdir: @repo)
    raise "git #{args.join(' ')} failed: #{err}" unless status.success?

    out
  end
end
