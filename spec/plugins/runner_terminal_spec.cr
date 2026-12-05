require "spec"
require "file_utils"
require "../support/plugins_spec_helper"

# 终态可诊断回归（#546）：Windows CI 偶发 `outcome.ok == false`（`spec/plugins/dispatch_spec.cr`
# 的 hook 派发用例），但 CallOutcome 只有 ok=false 时无法区分三类原因——
#   * timeout          （解释器启动/执行超出预算，被 watchdog 终止）
#   * plugin_crash     （解释器非零退出，没吐 result 帧）
#   * plugin_no_result （退出码 0/nil，同样没吐 result 帧）
# 这里用「脚本解释器」把三类终态钉死：错误码 + 诊断(stderr) + 消息必须可区分，
# 防止后续改动把「超时」和「派发错误」都糊成 ok=false。
module RunnerTerminalHelpers
  extend self

  TIMEOUT_BUDGET_MS = 800_i64

  def ruby : String?
    Process.find_executable("ruby")
  end

  def script_interpreter(code : String) : Array(String)
    path = ruby
    raise "需要 ruby 解释器" unless path
    [path, "-e", code]
  end

  # 合成最小 LoadedPlugin（runner 只读 entry_file 与 manifest 声明集合）。
  def stub_plugin : ::Sebas::Plugins::LoadedPlugin
    dir = Path[Dir.tempdir, "sebas-terminal-spec-#{Random::Secure.hex(6)}"]
    Dir.mkdir_p(dir)
    File.write(dir / "manifest.json",
      %({"schema_version":1,"id":"terminal","version":"1.0.0","api_version":"1","actions":["run"]}))
    File.write(dir / "plugin.rb", "")
    manifest = ::Sebas::Plugins::Manifest.parse(File.read(dir / "manifest.json"))
    ::Sebas::Plugins::LoadedPlugin.new(dir, manifest)
  end

  def request : ::Sebas::Plugins::Protocol::Request
    ::Sebas::Plugins::Protocol::Request.new(
      request_id: Random::Secure.hex(6),
      plugin_id: "terminal",
      action: "run",
      context: JSON.parse("{}"),
      payload: JSON.parse("{}"),
      config: JSON.parse("{}"),
      idempotency_key: nil,
    )
  end

  def run_script(code : String, timeout_ms : Int64 = TIMEOUT_BUDGET_MS) : ::Sebas::Plugins::CallOutcome
    runner = ::Sebas::Plugins::Runner.new(script_interpreter(code), global_timeout_ms: timeout_ms)
    runner.call(stub_plugin, request)
  end
end

module Sebas
  describe "plugin runner 终态诊断（#546）" do
    it "解释器非零退出、没吐 result → plugin_crash，且 stderr 进诊断" do
      pending "需要 ruby 解释器" unless RunnerTerminalHelpers.ruby
      outcome = RunnerTerminalHelpers.run_script(
        %q($stderr.puts "exploded-before-result"; exit 3))
      outcome.ok.should be_false
      outcome.error_code.should eq("plugin_crash")
      outcome.error_message.to_s.should contain("code 3")
      outcome.diagnostics.to_s.should contain("exploded-before-result")
    end

    it "退出码 0 但没吐 result → plugin_no_result（与崩溃可区分）" do
      pending "需要 ruby 解释器" unless RunnerTerminalHelpers.ruby
      outcome = RunnerTerminalHelpers.run_script("exit 0")
      outcome.ok.should be_false
      outcome.error_code.should eq("plugin_no_result")
      outcome.error_message.to_s.should contain("without a result frame")
    end

    it "超出预算 → timeout（错误码与崩溃/无结果正交）" do
      pending "需要 ruby 解释器" unless RunnerTerminalHelpers.ruby
      started = Time.instant
      outcome = RunnerTerminalHelpers.run_script("sleep 30", timeout_ms: 200_i64)
      elapsed = (Time.instant - started).total_milliseconds
      outcome.ok.should be_false
      outcome.error_code.should eq("timeout")
      outcome.error_message.to_s.should contain("200ms")
      elapsed.should be < 5_000.0 # 预算生效，不真的等 30s
    end

    it "正常路径对照：吐 registered+result → ok，且无错误码" do
      pending "需要 ruby 解释器" unless RunnerTerminalHelpers.ruby
      code = <<-RUBY
        require "json"
        $stdout.sync = true
        request = JSON.parse($stdin.gets.to_s)
        $stdout.puts JSON.generate({"type" => "registered", "actions" => [], "hooks" => []})
        $stdout.puts JSON.generate({"type" => "result", "request_id" => request["request_id"],
                                    "ok" => true, "value" => {"ran" => "ok"}})
        exit 0
        RUBY
      outcome = RunnerTerminalHelpers.run_script(code)
      outcome.ok.should be_true,
        "code=#{outcome.error_code} message=#{outcome.error_message} stderr=#{outcome.diagnostics.inspect}"
      outcome.value.as(JSON::Any)["ran"].as_s.should eq("ok")
    end
  end
end
