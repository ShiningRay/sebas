require "spec"
require "file_utils"
require "json"
require "../support/plugins_spec_helper"
require "../../src/plugins/context_bridge"

# M12.7-WP5 #1158：§12 插件派发桥（builder/compactor 动作协议、active 版本
# 快照、capability 双重授权、有界 FTS5 检索、超时/崩溃/超限/无效输出）、
# 示例插件组合策略与 Q3 失败语义。

private def cbx_manifest(id : String, version : String = "1.0.0",
                         provides : Array(String) = ["context.builder"],
                         actions : Array(String) = ["context.build"],
                         capabilities : Array(String) = ["context.retrieval"],
                         timeout_ms : Int32 = 2000) : String
  {
    "schema_version" => 1,
    "id"             => id,
    "version"        => version,
    "api_version"    => "1",
    "entrypoint"     => "plugin.rb",
    "provides"       => provides,
    "actions"        => actions,
    "capabilities"   => capabilities,
    "timeout_ms"     => timeout_ms,
  }.to_json
end

private def cbx_write_plugin(root : Path, id : String, manifest : String,
                             script : String) : Nil
  cbx_write_plugin_at(root / id, manifest, script)
end

private def cbx_write_plugin_at(plugin_dir : Path, manifest : String,
                                script : String) : Nil
  FileUtils.mkdir_p(plugin_dir)
  File.write(plugin_dir / "manifest.json", manifest, encoding: "UTF-8")
  File.write(plugin_dir / "plugin.rb", script, encoding: "UTF-8")
end

private def cbx_tmp(& : Path -> Nil) : Nil
  tmp = Path[Dir.tempdir, "sebas-context-bridge-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(tmp)
  begin
    yield tmp
  ensure
    FileUtils.rm_rf(tmp)
  end
end

private def cbx_interpreter : Array(String)
  PluginSpecSupport.interpreter || raise "ruby interpreter unavailable for plugin context specs"
end

private def cbx_bridge(plugins_dir : Path, data_dir : Path? = nil,
                       store : ::Sebas::Platform::Store::Store? = nil,
                       limits : ::Sebas::Context::RetrievalLimits = ::Sebas::Context::RetrievalLimits.new,
                       global_timeout_ms : Int64 = 5000_i64,
                       interpreter : Array(String) = cbx_interpreter,
                       catalog : ::Sebas::Plugins::ContextExtensions::Catalog? = nil) : ::Sebas::Plugins::ContextBridge
  registry = ::Sebas::Plugins::Registry.new
  report = registry.load_dir(plugins_dir)
  report.errors.should be_empty
  runner = ::Sebas::Plugins::Runner.new(interpreter, global_timeout_ms: global_timeout_ms)
  dispatch = ::Sebas::Plugins::Dispatch.new(registry, runner)
  loaded_catalog = catalog || ::Sebas::Plugins::ContextExtensions::Catalog.load(
    data_dir: data_dir, plugins_dir: plugins_dir)
  ::Sebas::Plugins::ContextBridge.new(dispatch, loaded_catalog, store: store,
    retrieval_limits: limits)
end

private def cbx_store : ::Sebas::Platform::Store::Store
  store = PluginSpecSupport.spec_store
  store.index_memory("memory", "main:db", "PostgreSQL database context marker")
  store
end

private def cbx_scope : ::Sebas::Context::TrustedScope
  ::Sebas::Context::TrustedScope.new("agent:main:acc:email:ctx@example.com", "main",
    account_id: "acc", turn_id: "turn:ctx-1")
end

private def cbx_input(current_input : String = "PostgreSQL database",
                      history_size : Int32 = 4,
                      mandatory : Array(::Sebas::Context::MandatorySegment)? = nil,
                      react : Array(::Sebas::Context::ContextMessage)? = nil,
                      budget_tokens : Int32 = 0) : ::Sebas::Context::ContextBuilderInput
  history = [] of ::Sebas::Context::TranscriptMessage
  index = 1
  while index <= history_size
    role = index.odd? ? "user" : "assistant"
    history << ::Sebas::Context::TranscriptMessage.new("h#{index}", role, "history #{index} content")
    index += 1
  end
  segments = mandatory || [
    ::Sebas::Context::MandatorySegment.new("identity", "identity block", "system", "host:identity"),
    ::Sebas::Context::MandatorySegment.new("system", "topic summary block", "system", "topic-summary"),
  ]
  ::Sebas::Context::ContextBuilderInput.new(
    cbx_scope, current_input,
    history: history,
    model: ::Sebas::Context::ModelContext.new("fake", "chat"),
    budget: ::Sebas::Context::TokenBudget.new(budget_tokens, 0),
    mandatory_segments: segments,
    react_messages: react || [] of ::Sebas::Context::ContextMessage,
    history_window: 2,
  )
end

private def cbx_example_root(tmp : Path) : Path
  root = tmp / "plugins"
  FileUtils.mkdir_p(root)
  FileUtils.cp_r(PluginSpecSupport::EXAMPLES_DIR / "context-strategy", root / "context-strategy")
  root
end

describe "上下文扩展点插件派发桥（M12.7-WP5 #1158）" do
  it "E14 示例插件 context.build：摘要 + 最近消息 + FTS5 检索 + 当前输入/ReAct" do
    cbx_tmp do |tmp|
      root = cbx_example_root(tmp)
      store = cbx_store
      bridge = cbx_bridge(root, store: store)
      snapshot = bridge.builder_snapshot("context-strategy")
      snapshot.ok?.should be_true
      snapshot.id.should eq("plugin:context-strategy")
      snapshot.plugin_id.should eq("context-strategy")
      snapshot.version.should eq("0.1.0")
      builder = snapshot.builder || raise "builder missing"
      builder.should be_a(::Sebas::Plugins::PluginContextBuilder)
      react = [::Sebas::Context::ContextMessage.new("assistant", "react middle", message_id: "react:1")]
      input = cbx_input(react: react)
      output = builder.build(input)
      output.messages[0].content.should eq("identity block")
      output.messages[0].mandatory?.should be_true
      output.messages[1].content.should eq("topic summary block")
      summary = output.messages.find(&.message_id.==("plugin:summary"))
      summary.should_not be_nil
      summary.try(&.content).to_s.should contain("Earlier conversation summary (2 messages)")
      retrieval = output.messages.find(&.message_id.==("plugin:retrieval"))
      retrieval.should_not be_nil
      retrieval.try(&.content).to_s.should contain("PostgreSQL database context marker")
      output.messages.select { |message| message.message_id == "h1" || message.message_id == "h2" }.should be_empty
      output.messages.count { |message| message.message_id == "h3" || message.message_id == "h4" }.should eq(2)
      current = output.messages.find { |message| message.role == "user" && message.content == "PostgreSQL database" }
      current.should_not be_nil
      output.messages.last.content.should eq("react middle")
      output.referenced_memory_ids.should be_empty
      ::Sebas::Context.validate_context_output!(input, output)
    end
  end

  it "E14 示例插件 context.compact：确定性摘要 + 保留边界 + 来源/版本审计" do
    cbx_tmp do |tmp|
      root = cbx_example_root(tmp)
      bridge = cbx_bridge(root, store: cbx_store)
      snapshot = bridge.compactor_snapshot("context-strategy")
      snapshot.ok?.should be_true
      snapshot.version.should eq("0.1.0")
      compactor = snapshot.compactor || raise "compactor missing"
      messages = [
        ::Sebas::Context::TranscriptMessage.new("m1", "user", "first message marker"),
        ::Sebas::Context::TranscriptMessage.new("m2", "assistant", "second message marker"),
        ::Sebas::Context::TranscriptMessage.new("m3", "user", "third message marker"),
      ]
      input = ::Sebas::Context::SessionCompactorInput.new(
        ::Sebas::Context::MessageRange.new(messages),
        ::Sebas::Context::TokenBudget.new,
        cbx_scope,
      )
      output = compactor.compact(input)
      output.summary.should contain("Summary of 3 messages")
      output.summary.should contain("third message marker")
      output.summary_version.should eq("context-strategy.compactor.v1")
      output.retention_boundary.retained_messages.should eq(2)
      output.retention_boundary.dropped_messages.should eq(1)
      output.retention_boundary.first_retained_message_id.should eq("m2")
      output.source_message_ids.should eq(["m1", "m2", "m3"])
      output.audit_metadata.plugin_id.should eq("context-strategy")
      output.audit_metadata.plugin_version.should eq("0.1.0")
      ::Sebas::Context.validate_compaction_output!(input, output)
    end
  end

  it "E13 active 版本快照：在途轮固定旧版本目录，热更新后新快照切至新版本" do
    cbx_tmp do |tmp|
      data_dir = tmp / "data"
      root = data_dir / "plugins"
      versions_root = root / "installed" / "ctx-ver" / "versions"
      cbx_write_plugin_at(versions_root / "1.0.0",
        cbx_manifest("ctx-ver", version: "1.0.0"),
        "on_action \"context.build\" do |payload|\n" \
        "  {\"messages\" => [{\"role\" => \"user\", \"content\" => \"from v1\"}]}\n" \
        "end\n")
      cbx_write_plugin_at(versions_root / "1.1.0",
        cbx_manifest("ctx-ver", version: "1.1.0"),
        "on_action \"context.build\" do |payload|\n" \
        "  {\"messages\" => [{\"role\" => \"user\", \"content\" => \"from v2\"}]}\n" \
        "end\n")
      version_info = {"sha256" => "x", "manifest_sha256" => "x", "api_version" => "1",
                      "capabilities" => ["context.retrieval"], "features" => [] of String,
                      "installed_at" => "2026-12-26T00:00:00Z"}
      registry_json = {
        "schema_version" => 1,
        "ctx-ver"        => {
          "schema_version"        => 1,
          "versions"              => {"1.0.0" => version_info, "1.1.0" => version_info},
          "active_version"        => "1.0.0",
          "enabled"               => true,
          "approved_capabilities" => ["context.retrieval"],
        },
      }
      File.write(root / "registry.json", registry_json.to_json, encoding: "UTF-8")
      catalog = ::Sebas::Plugins::ContextExtensions::Catalog.load(data_dir: data_dir, plugins_dir: nil)
      catalog.error.should be_nil
      FileUtils.mkdir_p(tmp / "empty-plugins")
      bridge = cbx_bridge(tmp / "empty-plugins", data_dir: data_dir, catalog: catalog)
      old_snapshot = bridge.builder_snapshot("ctx-ver")
      old_snapshot.version.should eq("1.0.0")

      # 直接重写 active_version 指针并重载 catalog；旧快照仍绑定 1.0.0 目录。
      updated = {
        "schema_version" => 1,
        "ctx-ver"        => {
          "schema_version"        => 1,
          "versions"              => {"1.0.0" => version_info, "1.1.0" => version_info},
          "active_version"        => "1.1.0",
          "enabled"               => true,
          "approved_capabilities" => ["context.retrieval"],
        },
      }
      File.write(root / "registry.json", updated.to_json, encoding: "UTF-8")
      bridge.catalog = ::Sebas::Plugins::ContextExtensions::Catalog.load(data_dir: data_dir, plugins_dir: nil)
      new_snapshot = bridge.builder_snapshot("ctx-ver")
      new_snapshot.version.should eq("1.1.0")

      old_input = cbx_input(mandatory: [] of ::Sebas::Context::MandatorySegment)
      old_output = (old_snapshot.builder || raise "old builder").build(old_input)
      old_output.messages.last.content.should eq("from v1")
      new_output = (new_snapshot.builder || raise "new builder").build(old_input)
      new_output.messages.last.content.should eq("from v2")
      # 旧快照在新一轮之后仍不混用新版本。
      (old_snapshot.builder || raise "old builder").build(old_input).messages.last.content.should eq("from v1")
    end
  end

  it "E13 未声明 action 直接拒绝且不 spawn 解释器；未批准 capability 选择拒绝" do
    cbx_tmp do |tmp|
      root = tmp / "plugins"
      cbx_write_plugin(root, "no-action", cbx_manifest("no-action", actions: [] of String),
        "raise 'must not run'\n")
      bridge = cbx_bridge(root, interpreter: ["definitely-not-an-interpreter"])
      snapshot = bridge.builder_snapshot("no-action")
      snapshot.ok?.should be_true
      ex = expect_raises(::Sebas::Context::ContractError) do
        (snapshot.builder || raise "builder").build(cbx_input)
      end
      ex.code.should eq("contract_unavailable")

      manifest = ::Sebas::Plugins::Manifest.parse(cbx_manifest("ctx-unapproved"))
      state = ::Sebas::Plugins::ContextExtensions::PluginState.new(
        "ctx-unapproved", true, "1.0.0", manifest, [] of String, "registry",
        nil, (root / "no-action").to_s)
      catalog = ::Sebas::Plugins::ContextExtensions::Catalog.new({"ctx-unapproved" => state})
      unapproved_bridge = cbx_bridge(root, catalog: catalog)
      rejected = unapproved_bridge.builder_snapshot("ctx-unapproved")
      rejected.ok?.should be_false
      rejected.error_code.should eq("contract_unavailable")
      rejected.error_message.to_s.should contain("unapproved_capability")
    end
  end

  it "E13 未授权 capability 调用拒绝（manifest 未声明 / 批准快照缺失）" do
    cbx_tmp do |tmp|
      root = tmp / "plugins"
      script = "on_action \"context.build\" do |_payload|\n" \
               "  capability(\"context.retrieval\", {\"query\" => \"SENSITIVE-QUERY-MARKER\"})\n" \
               "  {\"messages\" => []}\n" \
               "end\n"
      cbx_write_plugin(root, "ctx-unauth", cbx_manifest("ctx-unauth",
        capabilities: [] of String), script)
      bridge = cbx_bridge(root, store: cbx_store)
      snapshot = bridge.builder_snapshot("ctx-unauth")
      builder = snapshot.builder || raise "builder"
      ex = expect_raises(::Sebas::Context::ContractError) do
        builder.build(cbx_input)
      end
      ex.code.should eq("authority_violation")
      ex.message.to_s.should_not contain("SENSITIVE-QUERY-MARKER")

      # 纵深防御：已声明/已批准但在派发时批准快照被清空，runner 第二重授权拒绝。
      cbx_write_plugin(root, "ctx-revoked", cbx_manifest("ctx-revoked"), script)
      approved_root = tmp / "plugins-revoked"
      cbx_write_plugin(approved_root, "ctx-revoked", cbx_manifest("ctx-revoked"), script)
      revoked_bridge = cbx_bridge(approved_root, store: cbx_store)
      revoked = revoked_bridge.builder_snapshot("ctx-revoked")
      plugin_builder = (revoked.builder || raise "builder").as(::Sebas::Plugins::PluginContextBuilder)
      plugin_builder.approved_capabilities.clear
      revoked_ex = expect_raises(::Sebas::Context::ContractError) do
        plugin_builder.build(cbx_input)
      end
      revoked_ex.code.should eq("authority_violation")
    end
  end

  it "E13 插件异常/崩溃/超时按契约失败码收敛且不泄漏异常文本" do
    cbx_tmp do |tmp|
      root = tmp / "plugins"
      cbx_write_plugin(root, "ctx-crash", cbx_manifest("ctx-crash"),
        "raise Exception.new(\"SENSITIVE-CRASH-MARKER\")\n")
      crash_bridge = cbx_bridge(root)
      crash_snapshot = crash_bridge.builder_snapshot("ctx-crash")
      crash_ex = expect_raises(::Sebas::Context::ContractError) do
        (crash_snapshot.builder || raise "builder").build(cbx_input)
      end
      crash_ex.code.should eq("contract_unavailable")
      crash_ex.message.to_s.should_not contain("SENSITIVE-CRASH-MARKER")

      slow_root = tmp / "plugins-slow"
      cbx_write_plugin(slow_root, "ctx-slow", cbx_manifest("ctx-slow", timeout_ms: 50),
        "on_action \"context.build\" do |_payload|\n  while true\n  end\nend\n")
      slow_bridge = cbx_bridge(slow_root)
      slow_snapshot = slow_bridge.builder_snapshot("ctx-slow")
      started = Time.instant
      slow_ex = expect_raises(::Sebas::Context::ContractError) do
        (slow_snapshot.builder || raise "builder").build(cbx_input)
      end
      slow_ex.code.should eq("contract_unavailable")
      (Time.instant - started).should be < 3.seconds
    end
  end

  it "E13 输出非法/越权由插件协议层与宿主契约层拒绝（invalid_output / authority_violation）" do
    cbx_tmp do |tmp|
      root = tmp / "plugins"
      cbx_write_plugin(root, "ctx-bad-shape", cbx_manifest("ctx-bad-shape"),
        "on_action \"context.build\" do |_payload|\n" \
        "  {\"messages\" => \"not-an-array\"}\n" \
        "end\n")
      bridge = cbx_bridge(root)
      snapshot = bridge.builder_snapshot("ctx-bad-shape")
      shape_ex = expect_raises(::Sebas::Context::ContractError) do
        (snapshot.builder || raise "builder").build(cbx_input)
      end
      shape_ex.code.should eq("invalid_output")

      drop_root = tmp / "plugins-drop"
      cbx_write_plugin(drop_root, "ctx-drop", cbx_manifest("ctx-drop"),
        "on_action \"context.build\" do |_payload|\n" \
        "  {\"messages\" => [{\"role\" => \"user\", \"content\" => \"PostgreSQL database\"}]}\n" \
        "end\n")
      drop_bridge = cbx_bridge(drop_root, store: cbx_store)
      drop_snapshot = drop_bridge.builder_snapshot("ctx-drop")
      output = (drop_snapshot.builder || raise "builder").build(cbx_input)
      authority_ex = expect_raises(::Sebas::Context::ContractError) do
        ::Sebas::Context.validate_context_output!(cbx_input, output)
      end
      authority_ex.code.should eq("authority_violation")

      ref_root = tmp / "plugins-ref"
      cbx_write_plugin(ref_root, "ctx-ref", cbx_manifest("ctx-ref"),
        "on_action \"context.build\" do |_payload|\n" \
        "  {\"messages\" => [{\"role\" => \"user\", \"content\" => \"PostgreSQL database\"}], " \
        "\"referenced_memory_ids\" => [\"forged:memory\"]}\n" \
        "end\n")
      ref_bridge = cbx_bridge(ref_root, store: cbx_store)
      ref_snapshot = ref_bridge.builder_snapshot("ctx-ref")
      ref_output = (ref_snapshot.builder || raise "builder").build(cbx_input)
      ref_ex = expect_raises(::Sebas::Context::ContractError) do
        ::Sebas::Context.validate_context_output!(cbx_input, ref_output)
      end
      ref_ex.code.should eq("authority_violation")
    end
  end

  it "E13 有界检索：超 query 字节/call 上限/无 driver 返回稳定 retrieval_* 错误码" do
    cbx_tmp do |tmp|
      root = cbx_example_root(tmp)
      limits = ::Sebas::Context::RetrievalLimits.new(max_query_bytes: 16)
      limited_bridge = cbx_bridge(root, store: cbx_store, limits: limits)
      limited_snapshot = limited_bridge.builder_snapshot("context-strategy")
      long_query = "PostgreSQL database " + ("x" * 64)
      long_ex = expect_raises(::Sebas::Context::ContractError) do
        (limited_snapshot.builder || raise "builder").build(cbx_input(current_input: long_query))
      end
      long_ex.code.should eq("retrieval_invalid_query")

      zero_calls = ::Sebas::Context::RetrievalLimits.new(max_calls: 0)
      zero_bridge = cbx_bridge(root, store: cbx_store, limits: zero_calls)
      zero_snapshot = zero_bridge.builder_snapshot("context-strategy")
      call_ex = expect_raises(::Sebas::Context::ContractError) do
        (zero_snapshot.builder || raise "builder").build(cbx_input)
      end
      call_ex.code.should eq("retrieval_calls_exhausted")

      no_store_bridge = cbx_bridge(root)
      no_store_snapshot = no_store_bridge.builder_snapshot("context-strategy")
      unavailable_ex = expect_raises(::Sebas::Context::ContractError) do
        (no_store_snapshot.builder || raise "builder").build(cbx_input)
      end
      unavailable_ex.code.should eq("retrieval_unavailable")
    end
  end

  it "E13 插件 capability 调用超上限（>64）拒绝并映射 budget_exceeded" do
    cbx_tmp do |tmp|
      root = tmp / "plugins"
      script = "on_action \"context.build\" do |_payload|\n" \
               "  i = 0\n" \
               "  while i < 70\n" \
               "    capability(\"context.retrieval\", {\"query\" => \"x\"})\n" \
               "    i = i + 1\n" \
               "  end\n" \
               "  {\"messages\" => []}\n" \
               "end\n"
      cbx_write_plugin(root, "ctx-many-calls", cbx_manifest("ctx-many-calls",
        timeout_ms: 3000), script)
      bridge = cbx_bridge(root, store: cbx_store)
      snapshot = bridge.builder_snapshot("ctx-many-calls")
      ex = expect_raises(::Sebas::Context::ContractError) do
        (snapshot.builder || raise "builder").build(cbx_input)
      end
      ex.code.should eq("budget_exceeded")
    end
  end

  it "E13 compactor 插件失败映射 compaction_failed/compaction_timeout，并保留快照版本" do
    cbx_tmp do |tmp|
      root = tmp / "plugins"
      cbx_write_plugin(root, "ctx-compact-fail", cbx_manifest("ctx-compact-fail",
        provides: ["session.compactor"], actions: ["context.compact"],
        capabilities: [] of String, timeout_ms: 50),
        "on_action \"context.compact\" do |_payload|\n  while true\n  end\nend\n")
      bridge = cbx_bridge(root)
      snapshot = bridge.compactor_snapshot("ctx-compact-fail")
      snapshot.ok?.should be_true
      snapshot.version.should eq("1.0.0")
      input = ::Sebas::Context::SessionCompactorInput.new(
        ::Sebas::Context::MessageRange.new([
          ::Sebas::Context::TranscriptMessage.new("m1", "user", "hello"),
        ]), ::Sebas::Context::TokenBudget.new, cbx_scope)
      ex = expect_raises(::Sebas::Context::ContractError) do
        (snapshot.compactor || raise "compactor").compact(input)
      end
      ex.code.should eq("compaction_timeout")

      bad_root = tmp / "plugins-bad-compact"
      cbx_write_plugin(bad_root, "ctx-compact-bad", cbx_manifest("ctx-compact-bad",
        provides: ["session.compactor"], actions: ["context.compact"],
        capabilities: [] of String),
        "on_action \"context.compact\" do |_payload|\n  {\"summary\" => \"\"}\nend\n")
      bad_bridge = cbx_bridge(bad_root)
      bad_snapshot = bad_bridge.compactor_snapshot("ctx-compact-bad")
      bad_input = ::Sebas::Context::SessionCompactorInput.new(
        ::Sebas::Context::MessageRange.new([
          ::Sebas::Context::TranscriptMessage.new("m1", "user", "hello"),
        ]), ::Sebas::Context::TokenBudget.new, cbx_scope)
      bad_ex = expect_raises(::Sebas::Context::ContractError) do
        (bad_snapshot.compactor || raise "compactor").compact(bad_input)
      end
      bad_ex.code.should eq("invalid_output")
    end
  end
end
