# frozen_string_literal: true

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents/worktree_cache"

class SebasWorktreeLockTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("sebas-worktree-lock")
    @lock = File.join(@dir, "s.lock")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def test_cross_process_lock_excludes_second_holder
    File.open(@lock, "a") do |holder|
      holder.flock(File::LOCK_EX)
      _out, _err, status = Open3.capture3(
        RbConfig.ruby,
        "-e",
        'File.open(ARGV.fetch(0), "a") { |f| exit(f.flock(File::LOCK_EX | File::LOCK_NB) ? 0 : 1) }',
        @lock
      )
      assert_equal 1, status.exitstatus
    end
    _out, _err, status = Open3.capture3(
      RbConfig.ruby,
      "-e",
      'File.open(ARGV.fetch(0), "a") { |f| exit(f.flock(File::LOCK_EX | File::LOCK_NB) ? 0 : 1) }',
      @lock
    )
    assert_equal 0, status.exitstatus
  end
end
