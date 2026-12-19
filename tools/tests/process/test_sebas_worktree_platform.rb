# frozen_string_literal: true

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents/worktree_cache"

class SebasWorktreePlatformTest < Minitest::Test
  Platform = SebasAgents::WorktreeCache::Platform

  def setup
    @dir = Dir.mktmpdir("sebas-worktree-platform")
    @runner = SebasAgents::WorktreeCache::Runner.new
    @posix = Platform::Posix.new(runner: @runner)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def test_posix_map_refuses_real_directory
    stable = File.join(@dir, "lane")
    FileUtils.mkdir_p(stable)
    assert_raises(SebasAgents::WorktreeCache::Error) do
      @posix.map(@dir, stable)
    end
    assert File.directory?(stable)
  end

  def test_posix_unmap_refuses_wrong_target
    worktree = File.join(@dir, "worktree")
    other = File.join(@dir, "other")
    FileUtils.mkdir_p([worktree, other])
    stable = File.join(@dir, "lane")
    @posix.map(other, stable)
    assert_raises(SebasAgents::WorktreeCache::Error) do
      @posix.unmap(stable, worktree)
    end
    assert File.symlink?(stable)
  end

  def test_posix_cleanup_removes_only_link
    repo_lib = File.join(@dir, "repo", "lib")
    worktree = File.join(@dir, "worktree")
    FileUtils.mkdir_p(repo_lib)
    FileUtils.mkdir_p(worktree)
    canary = File.join(repo_lib, "canary")
    File.write(canary, "keep")
    link = File.join(worktree, "lib")
    @posix.link_lib(repo_lib, link)
    assert @posix.lib_shared?(link, repo_lib)
    assert @posix.unlink_lib(link, repo_lib)
    refute File.symlink?(link)
    assert File.file?(canary)
  end

  def test_runner_passes_environment_without_shell
    output = @runner.capture!("ruby", "-e", "print ENV.fetch('SEBAS_TEST_ENV')", env: { "SEBAS_TEST_ENV" => "ok" })
    assert_equal "ok", output
  end
end
