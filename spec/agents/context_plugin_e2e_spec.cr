require "spec"
require "file_utils"
require "json"
require "log/spec"
require "../support/plugins_spec_helper"
require "../platform/cli/context_wiring_support"
require "../../src/plugins/context_bridge"
require "../../src/plugins/context_gateway_wiring"
require "../../src/sessions/compaction/context_compactor"

# M12.7-WP5 #1158：示例策略「摘要 + 最近消息 + FTS5 检索」端到端验收
# （Gateway 显式 resolver seam + CompactionRuntime.resolve seam）。

private def cpe_yaml(plugin_root : Path, interpreter : Array(String),
                     builder : String? = "plugin:context-strategy",
                     compactor : String? = "plugin:context-strategy",
                     on_error : String = "fail_closed") : String
  lines = [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
    "plugins:",
    "  dir: #{plugin_root.to_s.to_json}",
    "  interpreter: #{interpreter[0].to_json}",
    "  interpreter_args: [#{interpreter[1..].map(&.to_json).join(", ")}]",
  ]
  if builder || compactor
    lines << "context:"
    lines << "  builder: #{builder}" if builder
    lines << "  compactor: #{compactor}" if compactor
    lines << "  on_error: #{on_error}"
  end
  lines.concat([
    "channels:",
    "  email:",
    "    accounts:",
    "      - id: test-acc",
    "        platform: 127.0.0.1",
    "        receive: imap-idle",
    "        smtp: { port: 2525, tls: none }",
    "        credentials: { user: me@example.com, password: p }",
    "agents:",
    "  main:",
    "    model: fake/chat",
    "    memory:",
    "      window: 4",
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ])
  lines.join('\n')
end

private def cpe_plugins_root(tmp : Path) : Path
  root = tmp / "plugins"
  FileUtils.mkdir_p(root)
  FileUtils.cp_r(PluginSpecSupport::EXAMPLES_DIR / "context-strategy", root / "context-strategy")
  root
end

private def cpe_bridge(plugins_dir : Path, data_dir : Path,
                       interpreter : Array(String),
                       store : ::Sebas::Platform::Store::Store? = nil,
                       limits : ::Sebas::Context::RetrievalLimits = ::Sebas::Context::RetrievalLimits.new,
                       recent_messages : Int32 = 1) : ::Sebas::Plugins::ContextBridge
  registry = ::Sebas::Plugins::Registry.new
  report = registry.load_dir(plugins_dir)
  report.errors.should be_empty
  runner = ::Sebas::Plugins::Runner.new(interpreter, global_timeout_ms: 5000_i64)
  dispatch = ::Sebas::Plugins::Dispatch.new(registry, runner)
  config_json = JSON.parse(%({"recent_messages": #{recent_messages}, "max_retrieval_items": 2}))
  dispatch.config_provider = ->(_plugin_id : String) { config_json }
  catalog = ::Sebas::Plugins::ContextExtensions::Catalog.load(
    data_dir: data_dir, plugins_dir: plugins_dir)
  ::Sebas::Plugins::ContextBridge.new(dispatch, catalog, store: store,
    retrieval_limits: limits)
end

private def cpe_interpreter : Array(String)
  PluginSpecSupport.interpreter || raise "ruby interpreter unavailable for plugin context specs"
end

private class CpeLegacyCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    ::Sebas::Sessions::Compaction::CompactionResult.new("legacy builtin summary", 4, 0)
  end
end

private def cpe_compaction_input(session_key : String) : ::Sebas::Context::SessionCompactorInput
  messages = [
    ::Sebas::Context::TranscriptMessage.new("m1", "user", "alpha message"),
    ::Sebas::Context::TranscriptMessage.new("m2", "assistant", "beta message"),
    ::Sebas::Context::TranscriptMessage.new("m3", "user", "gamma message"),
  ]
  scope = ::Sebas::Context::TrustedScope.new(session_key, "main", account_id: "test-acc")
  ::Sebas::Context::SessionCompactorInput.new(
    ::Sebas::Context::MessageRange.new(messages),
    ::Sebas::Context::TokenBudget.new,
    scope,
  )
end

describe "上下文扩展点插件端到端（M12.7-WP5 #1158 E13/E14）" do
  it "E14 Gateway 显式 resolver：示例策略摘要+最近消息+FTS5 检索端到端生效，默认 builtin 不静默替换" do
    dir = gateway_tmp_dir("cpe-example")
    root = cpe_plugins_root(dir)
    cwe_write_memory(dir)
    interpreter = cpe_interpreter
    config = ::Sebas::Platform::Config::Loader.from_content(
      cpe_yaml(root, interpreter), config_dir: dir)
    ::Sebas::Context::Settings.resolve(config, "main").builder_plugin_id.should eq("context-strategy")
    ::Sebas::Context::Settings.resolve(config, "main").builtin_builder?.should be_false

    builtin_config = ::Sebas::Platform::Config::Loader.from_content(
      cpe_yaml(root, interpreter, builder: nil, compactor: nil), config_dir: dir)
    ::Sebas::Context::Settings.resolve(builtin_config, "main").builtin_builder?.should be_true

    provider = CweProvider.new(["first plugin reply", "second plugin reply"])
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = cwe_gateway(config, dir, provider, smtp)
    gateway.store.index_memory("memory", "main:db", "PostgreSQL database context marker")
    FileUtils.mkdir_p(dir / "plugin-config")
    File.write(dir / "plugin-config" / "context-strategy.yaml",
      "recent_messages: 1\nmax_retrieval_items: 2\n", encoding: "UTF-8")
    begin
      cwe_send(gateway, "cpe-happy@example.com", "cpe-e14-1", "PostgreSQL database")
      wait_for(15.seconds) { provider.seen.size >= 1 }.should be_true
      wait_for(15.seconds) { gateway.store.task_status?("turn:cpe-e14-1") == "done" }.should be_true
      cwe_send(gateway, "cpe-happy@example.com", "cpe-e14-2", "database PostgreSQL")
      wait_for(15.seconds) { provider.seen.size >= 2 }.should be_true
      wait_for(15.seconds) { gateway.store.task_status?("turn:cpe-e14-2") == "done" }.should be_true

      first = provider.seen[0]
      first.any?(&.content.includes?("soul memory marker")).should be_true
      first.any?(&.content.includes?("PostgreSQL database context marker")).should be_true
      first.count { |message| message.role == "user" && message.content.includes?("PostgreSQL database") }.should eq(1)

      second = provider.seen[1]
      second.any?(&.content.includes?("Earlier conversation summary")).should be_true
      second.any?(&.content.includes?("Retrieved context:")).should be_true
      second.any?(&.content.includes?("PostgreSQL database context marker")).should be_true
      second.count { |message| message.role == "user" && message.content.includes?("database PostgreSQL") }.should eq(1)
      second.first.role.should eq("system")
    ensure
      gateway.shutdown
      smtp.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E13 Gateway 插件检索失败：默认 fail-closed 不调用 Provider/无静默 builtin；on_error=builtin 可见回退" do
    dir = gateway_tmp_dir("cpe-fail")
    root = cpe_plugins_root(dir)
    cwe_write_memory(dir)
    interpreter = cpe_interpreter
    fail_config = ::Sebas::Platform::Config::Loader.from_content(
      cpe_yaml(root, interpreter, on_error: "fail_closed"), config_dir: dir)
    provider = CweProvider.new(["must not be called"])
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = cwe_gateway(fail_config, dir, provider, smtp)
    bridge = cpe_bridge(root, dir, interpreter)
    gateway.context_builder_resolver = bridge.builder_resolver
    begin
      ::Log.capture("sebas.agents.context.runtime", :error) do |logs|
        cwe_send(gateway, "cpe-fail@example.com", "cpe-e13-fail", "PostgreSQL database")
        wait_for(15.seconds) { gateway.store.task_status?("turn:cpe-e13-fail") == "done" }.should be_true
        provider.seen.should be_empty
        text = cwe_mail_text(smtp)
        text.should contain("(context error: retrieval_unavailable)")
        logs.check(:error, /audit: context failure.*retrieval_unavailable/)
        logs.entry.message.should_not contain("PostgreSQL database context marker")
        logs.entry.message.should_not contain("PostgreSQL database")
      end
    ensure
      gateway.shutdown
      smtp.close
    end

    fallback_config = ::Sebas::Platform::Config::Loader.from_content(
      cpe_yaml(root, interpreter, on_error: "builtin"), config_dir: dir)
    fallback_provider = CweProvider.new(["fallback answer"])
    fallback_smtp = FakeSmtpServer.new
    fallback_smtp.serve
    fallback_gateway = cwe_gateway(fallback_config, dir, fallback_provider, fallback_smtp)
    fallback_bridge = cpe_bridge(root, dir, interpreter)
    fallback_gateway.context_builder_resolver = fallback_bridge.builder_resolver
    begin
      ::Log.capture("sebas.agents.context.runtime", :warn) do |logs|
        cwe_send(fallback_gateway, "cpe-fallback@example.com", "cpe-e13-fallback",
          "PostgreSQL database")
        wait_for(15.seconds) { fallback_provider.seen.size >= 1 }.should be_true
        wait_for(15.seconds) { fallback_gateway.store.task_status?("turn:cpe-e13-fallback") == "done" }.should be_true
        fallback_provider.seen.size.should eq(1)
        seen = fallback_provider.seen.first
        seen.any?(&.content.includes?("soul memory marker")).should be_true
        seen.none?(&.content.includes?("Retrieved context:")).should be_true
        text = cwe_mail_text(fallback_smtp)
        text.should contain("[context fallback: builtin after retrieval_unavailable]")
        logs.check(:warn, /audit: context fallback.*retrieval_unavailable/)
      end
    ensure
      fallback_gateway.shutdown
      fallback_smtp.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E14 SessionCompactor 插件经 CompactionRuntime.resolve seam 端到端：版本/来源/审计可见" do
    dir = gateway_tmp_dir("cpe-compaction")
    root = cpe_plugins_root(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "e2e.db")
    interpreter = cpe_interpreter
    begin
      plugin_yaml = "plugins:\n  dir: #{root.to_s.to_json}\n" \
                    "  interpreter: #{interpreter[0].to_json}\n" \
                    "  interpreter_args: [#{interpreter[1..].map(&.to_json).join(", ")}]\n" \
                    "context:\n  compactor: plugin:context-strategy\n  on_error: fail_closed\n" \
                    "agents:\n  main:\n    model: fake/chat\n"
      plugin_config = ::Sebas::Platform::Config::Loader.from_content(plugin_yaml, config_dir: dir)
      session_key = "agent:main:acc:email:cpe-compact@example.com"
      bridge = cpe_bridge(root, dir, interpreter, store: store)
      legacy = CpeLegacyCompactor.new
      runtime = ::Sebas::Context::CompactionRuntime.resolve(plugin_config, "main", legacy,
        resolver: bridge.compactor_resolver, store: store)
      outcome = runtime.run(cpe_compaction_input(session_key),
        ::Sebas::Context::CompactionTask.new(session_key, agent_id: "main",
          segment_id: "cpe-seg-1", anchor: 3_i64, source: "e2e"))
      outcome.ok?.should be_true
      legacy.calls.should eq(0)
      outcome.compactor_id.should eq("plugin:context-strategy")
      outcome.plugin_version.should eq("0.1.0")
      outcome.summary.should contain("Summary of 3 messages")
      audit = outcome.audit_record || raise "plugin compaction audit missing"
      audit.summary_version.should eq("context-strategy.compactor.v1")
      audit.plugin_id.should eq("context-strategy")
      audit.plugin_version.should eq("0.1.0")
      audit.source_message_ids.should eq(%(["m1","m2","m3"]))

      builtin_yaml = "plugins:\n  dir: #{root.to_s.to_json}\n" \
                     "agents:\n  main:\n    model: fake/chat\n"
      builtin_config = ::Sebas::Platform::Config::Loader.from_content(builtin_yaml, config_dir: dir)
      builtin_legacy = CpeLegacyCompactor.new
      builtin_runtime = ::Sebas::Context::CompactionRuntime.resolve(builtin_config, "main",
        builtin_legacy, store: store)
      builtin_outcome = builtin_runtime.run(cpe_compaction_input(session_key),
        ::Sebas::Context::CompactionTask.new(session_key, agent_id: "main",
          segment_id: "cpe-seg-builtin", anchor: 3_i64, source: "e2e"))
      builtin_outcome.ok?.should be_true
      builtin_legacy.calls.should eq(1)
      builtin_outcome.summary.should eq("legacy builtin summary")
      builtin_outcome.compactor_id.should eq("builtin")
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end
end
