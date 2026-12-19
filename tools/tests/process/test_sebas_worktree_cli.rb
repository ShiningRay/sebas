# frozen_string_literal: true

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents/worktree_cache"

class SebasWorktreeCliTest < Minitest::Test
  SCRIPT = File.expand_path("../../sebas-worktree", __dir__)

  def setup
    @dir = Dir.mktmpdir("sebas-worktree-cli")
    @env = {
      "SEBAS_LANE_ROOT" => File.join(@dir, "lanes"),
      "SEBAS_CACHE_ROOT" => File.join(@dir, "cache")
    }
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def test_help_is_read_only
    out, err, status = Open3.capture3(@env, RbConfig.ruby, SCRIPT, "--help")
    assert status.success?, err
    assert_includes out, "prepare"
    refute File.exist?(File.join(@dir, "state"))
  end

  def test_unknown_command_is_usage_error
    _out, err, status = Open3.capture3(@env, RbConfig.ruby, SCRIPT, "nope")
    assert_equal 2, status.exitstatus
    assert_includes err, "usage_error"
  end

  def test_missing_required_option_is_usage_error
    _out, err, status = Open3.capture3(@env, RbConfig.ruby, SCRIPT, "prepare", "--lane", "s")
    assert_equal 2, status.exitstatus
    assert_includes err, "--branch"
  end

  def test_status_is_empty_and_read_only
    state = File.join(@dir, "state")
    out, err, status = Open3.capture3(@env, RbConfig.ruby, SCRIPT, "status", "--state-root", state)
    assert status.success?, err
    assert_equal "[]\n", out
    refute File.exist?(state)
  end

  def test_run_requires_command_after_separator
    _out, err, status = Open3.capture3(@env, RbConfig.ruby, SCRIPT, "run", "--lane", "s")
    assert_equal 2, status.exitstatus
    assert_includes err, "--"
  end
end
