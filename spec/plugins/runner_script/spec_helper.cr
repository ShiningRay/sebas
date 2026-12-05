require "spec"
require "file_utils"
require "../../support/plugins_spec_helper"

# 「脚本解释器」共用夹具（#546 review）：`runner_wp5_spec.cr` 与
# `runner_terminal_spec.cr` 都要用「ruby -e 完全接管子进程行为」的方式
# 验证 runner 终态，此前两份 helper 几乎逐行重复（只差 `-rjson`）。
#
# 口径统一在这里，而不是 `spec/support/`：本卡的租约 scope 是
# `spec/plugins/` + `src/plugins/`，支撑文件放 scope 内才不构成越界。
module RunnerScriptHelper
  extend self

  # watchdog 预算（#368 / #546 review）：必须宽于解释器冷启动。
  # Windows 新二进制首跑（Defender 实时扫描）可让 ruby 启动超过 800ms；
  # 预算压到 400ms 级的用例会退化成假红 / 「通过但没测到」。
  # 实测（macOS + Crystal 1.22.3，包装脚本注入 600ms 启动延迟）：
  #   预算 400ms  → timeout，diagnostics 为空（复现 #368）
  #   预算 3000ms → 诊断行正常出现，断言成立
  # 要验的是「终态分类 / 进程树终止」，与预算绝对值无关；脚本自身 sleep 30s，
  # 3000ms 仍能秒级收口。故意验超时的用例自己传短预算（如 200ms）。
  TIMEOUT_BUDGET_MS = 3_000_i64

  # 需要 ruby 的用例统一用它挡：没有 ruby 就 pending，不抛异常。
  def ruby : String?
    Process.find_executable("ruby")
  end

  # `-rjson`：WP5 的脚本片段直接调 JSON.generate 而不自己 require，
  # 带上它对所有调用方都无副作用。
  def script_interpreter(code : String) : Array(String)
    [ruby.as(String), "-rjson", "-e", code]
  end

  # 合成最小 LoadedPlugin（runner 只读 entry_file 与 manifest 声明集合）。
  def stub_plugin(id : String = "scripted") : ::Sebas::Plugins::LoadedPlugin
    dir = Path[Dir.tempdir, "sebas-#{id}-spec-#{Random::Secure.hex(6)}"]
    Dir.mkdir_p(dir)
    File.write(dir / "manifest.json",
      %({"schema_version":1,"id":"#{id}","version":"1.0.0","api_version":"1","actions":["run"]}))
    File.write(dir / "plugin.rb", "")
    manifest = ::Sebas::Plugins::Manifest.parse(File.read(dir / "manifest.json"))
    ::Sebas::Plugins::LoadedPlugin.new(dir, manifest)
  end

  def request(id : String = "scripted") : ::Sebas::Plugins::Protocol::Request
    ::Sebas::Plugins::Protocol::Request.new(
      request_id: Random::Secure.hex(6),
      plugin_id: id,
      action: "run",
      context: JSON.parse("{}"),
      payload: JSON.parse("{}"),
      config: JSON.parse("{}"),
      idempotency_key: nil,
    )
  end

  # 一次脚本解释器调用，返回结构化终态。预算缺省即 TIMEOUT_BUDGET_MS。
  def run_script(code : String, timeout_ms : Int64 = TIMEOUT_BUDGET_MS,
                 limits : ::Sebas::Plugins::ResourceLimits? = nil) : ::Sebas::Plugins::CallOutcome
    runner = ::Sebas::Plugins::Runner.new(script_interpreter(code), global_timeout_ms: timeout_ms, limits: limits)
    runner.call(stub_plugin, request)
  end

  # 捕获 runner 的宿主侧 WARN（#546 的交付面之一）：没有这条日志，CI 里
  # 就只剩一句断言失败。用标准库的 `Log.capture`（临时 bind/unbind 一个
  # MemoryBackend），不碰进程级 Log 配置。
  def with_runner_log(&) : Nil
    Log.capture("sebas.plugins.runner", :warn) do |logs|
      yield logs
    end
  end
end
