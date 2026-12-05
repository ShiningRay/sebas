# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "yaml"
require_relative "../support/repo_paths"

# 超时必须是失败（核验 B2 的延伸）：
# 真机实测发现 Windows 上 `Process.kill("KILL", pid)` 对 `crystal` 包装进程不生效，
# 超时线程打印了 `[超时]`，但子进程继续跑完**并把 JUnit 写完**（看起来 1 passed），
# 入口于是报了 PASS。这里用「先写一份全绿的 JUnit、再睡到超时」的假 crystal 钉住这条：
# 只有当入口真的把超时当失败（`!timed_out` 参与 ok 判定）时，测试才会绿。
class RunnerTimeoutTest < Minitest::Test
  SCRIPT = File.join(RepoPaths::ROOT, "e2e", "bin", "run")

  def test_timeout_is_a_failure_even_when_the_child_writes_a_green_junit
    Dir.mktmpdir("sebas-e2e-timeout-") do |dir|
      config = File.join(dir, "config.yaml")
      File.write(config, YAML.dump(
        "google" => {
          "enabled" => true,
          "calendar_id" => "e2e@example.com",
          "access_token_env" => "SEBAS_E2E_GOOGLE_ACCESS_TOKEN",
          "allow_write" => false
        },
        "limits" => { "max_api_calls" => 5, "max_runtime_seconds" => 1 }
      ))

      env = {
        "PATH" => ENV.fetch("PATH", ""),
        "CRYSTAL_BIN" => slow_crystal(dir),
        "SEBAS_E2E_GOOGLE_ACCESS_TOKEN" => "probe-token"
      }
      out, err, status = Open3.capture3(env, "ruby", SCRIPT, "--config", config, "--provider", "google")
      combined = out + err

      assert_equal 1, status.exitstatus, "超时必须退出 1：#{combined}"
      assert_includes combined, "[超时]"
      assert_includes combined, "FAIL"
      refute_includes combined, " PASS"
    end
  end

  private

  # 假 crystal：解析 `--junit_output <path>`，先写一份 1 passed 的 JUnit，再睡到触发超时。
  def slow_crystal(dir)
    child = File.join(dir, "slow_child.rb")
    File.write(child, <<~'RUBY')
      junit = ARGV.each_cons(2).find { |a, _b| a == "--junit_output" }&.last
      if junit
        File.write(junit, '<?xml version="1.0"?><testsuite tests="1" failures="0" errors="0" skipped="0">' \
                          '<testcase name="fake"/></testsuite>')
      end
      sleep 5
      exit 0
    RUBY

    if Gem.win_platform?
      path = File.join(dir, "slow_crystal.bat")
      File.write(path, %(@echo off\r\nruby "#{child}" %*\r\n))
    else
      path = File.join(dir, "slow_crystal.sh")
      File.write(path, %(#!/bin/sh\nexec ruby "#{child}" "$@"\n))
      File.chmod(0o755, path)
    end
    path
  end
end
