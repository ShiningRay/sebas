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
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      out, err, status = Open3.capture3(env, "ruby", SCRIPT, "--config", config, "--provider", "google")
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      combined = out + err

      assert_equal 1, status.exitstatus, "超时必须退出 1：#{combined}"
      assert_includes combined, "[超时]"
      assert_includes combined, "FAIL"
      refute_includes combined, " PASS"
      assert_operator elapsed, :<, 4.5, "入口自己被卡住：耗时 #{elapsed.round(2)}s（预算 1s）"

      # 只看耗时不够：Windows 上 `Process.kill` 常能杀掉 `crystal` 包装进程，而真正的
      # 孙进程继续跑完。假 crystal 睡满 5 秒后会写 marker，marker 出现就说明树没杀干净。
      sleep 6
      refute File.exist?(survivor_marker(dir)),
             "超时后孙进程仍然活着（它在 5 秒后写出了 #{survivor_marker(dir)}）：进程树没被杀掉（核验 Y1）"
    end
  end

  private

  def survivor_marker(dir)
    File.join(dir, "survived.txt")
  end

  # 假 crystal：解析 `--junit_output <path>`，先写一份 1 passed 的 JUnit，再睡到触发超时，
  # 睡醒后写 marker（marker 存在 = 超时那一刻没把它杀掉）。
  def slow_crystal(dir)
    child = File.join(dir, "slow_child.rb")
    File.write(child, <<~RUBY)
      junit = ARGV.each_cons(2).find { |a, _b| a == "--junit_output" }&.last
      if junit
        File.write(junit, '<?xml version="1.0"?><testsuite tests="1" failures="0" errors="0" skipped="0">' \
                          '<testcase name="fake"/></testsuite>')
      end
      sleep 5
      File.write(#{survivor_marker(dir).inspect}, "还活着")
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

