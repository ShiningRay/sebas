require "spec"
require "file_utils"
require "log/spec"
require "../support/plugins_spec_helper"
require "./runner_script/spec_helper"

# 终态可诊断回归（#546）：Windows CI 偶发 `outcome.ok == false`（`spec/plugins/dispatch_spec.cr`
# 的 hook 派发用例），但 CallOutcome 只有 ok=false 时无法区分三类原因——
#   * timeout          （解释器启动/执行超出预算，被 watchdog 终止）
#   * plugin_crash     （解释器非零退出，没吐 result 帧）
#   * plugin_no_result （退出码 0/nil，同样没吐 result 帧）
# 这里用「脚本解释器」把三类终态钉死：错误码 + 诊断(stderr) + 消息必须可区分，
# 防止后续改动把「超时」和「派发错误」都糊成 ok=false。
module Sebas
  describe "plugin runner 终态诊断（#546）" do
    it "解释器非零退出、没吐 result → plugin_crash，且 stderr 进诊断" do
      pending "需要 ruby 解释器" unless RunnerScriptHelper.ruby
      outcome = RunnerScriptHelper.run_script(
        %q($stderr.puts "exploded-before-result"; exit 3))
      outcome.ok.should be_false
      outcome.error_code.should eq("plugin_crash")
      outcome.error_message.to_s.should contain("code 3")
      outcome.diagnostics.to_s.should contain("exploded-before-result")
    end

    it "退出码 0 但没吐 result → plugin_no_result（与崩溃可区分）" do
      pending "需要 ruby 解释器" unless RunnerScriptHelper.ruby
      outcome = RunnerScriptHelper.run_script("exit 0")
      outcome.ok.should be_false
      outcome.error_code.should eq("plugin_no_result")
      outcome.error_message.to_s.should contain("without a result frame")
    end

    it "no-result 终态留宿主侧 WARN，且 exit 0 与 nil 可区分" do
      pending "需要 ruby 解释器" unless RunnerScriptHelper.ruby
      # 交付面之一：崩溃/无 result 此前完全静默，CI 里只剩一句断言失败。
      RunnerScriptHelper.with_runner_log do |logs|
        RunnerScriptHelper.run_script("exit 0")
        logs.check(:warn, /plugin produced no result frame/)
      end

      # nil 路径不靠伪造进程终态：直接钉住渲染函数本身——`to_s` 会把它变成
      # 空串，与「干净退出」长得一样，正好抹掉这条 WARN 的意义。
      ::Sebas::Plugins::Runner.describe_exit_code(nil).should_not eq("")
      ::Sebas::Plugins::Runner.describe_exit_code(nil).should contain("nil")
      ::Sebas::Plugins::Runner.describe_exit_code(0).should eq("0")
      ::Sebas::Plugins::Runner.describe_exit_code(3).should eq("3")
    end

    it "超出预算 → timeout（错误码与崩溃/无结果正交）" do
      pending "需要 ruby 解释器" unless RunnerScriptHelper.ruby
      started = Time.instant
      outcome = RunnerScriptHelper.run_script("sleep 30", timeout_ms: 200_i64)
      elapsed = (Time.instant - started).total_milliseconds
      outcome.ok.should be_false
      outcome.error_code.should eq("timeout")
      outcome.error_message.to_s.should contain("200ms")
      elapsed.should be < 5_000.0 # 预算生效，不真的等 30s
    end

    it "正常路径对照：吐 registered+result → ok，且无错误码" do
      pending "需要 ruby 解释器" unless RunnerScriptHelper.ruby
      code = <<-RUBY
        $stdout.sync = true
        request = JSON.parse($stdin.gets.to_s)
        $stdout.puts JSON.generate({"type" => "registered", "actions" => [], "hooks" => []})
        $stdout.puts JSON.generate({"type" => "result", "request_id" => request["request_id"],
                                    "ok" => true, "value" => {"ran" => "ok"}})
        exit 0
        RUBY
      outcome = RunnerScriptHelper.run_script(code)
      outcome.ok.should be_true,
        "code=#{outcome.error_code} message=#{outcome.error_message} stderr=#{outcome.diagnostics.inspect}"
      outcome.value.as(JSON::Any)["ran"].as_s.should eq("ok")
    end
  end
end
