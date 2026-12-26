require "spec"
require "file_utils"
require "json"
require "log/spec"
require "./context_wiring_support"

# WP3 Gateway 每轮接线与失败/快照边界（M12.7-WP3 #1156 E7–E9）。
describe "Gateway 每轮上下文接线（M12.7-WP3 #1156 E7–E9）" do
  it "E7 首轮与 ReAct 迭代均经 ContextBuilder；工具结果与 steer 作为不可删输入保留" do
    dir = gateway_tmp_dir("cwe-react")
    plugins = cwe_plugin_root(dir)
    cwe_write_memory(dir)
    config = ::Sebas::Platform::Config::Loader.from_content(
      cwe_yaml(plugins, steer: true), config_dir: dir)
    builder = CweCaptureBuilder.new
    provider = CweProvider.new([
      "checking\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"cwe\", \"body\": \"r1\"}}\n```",
      "final after steer",
    ])
    provider.block_first = true
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = cwe_gateway(config, dir, provider, smtp)
    gateway.context_builder_resolver = ->(plugin_id : String) {
      plugin_id.should eq("ctx-test")
      ::Sebas::Context::BuilderSnapshot.plugin(plugin_id, builder, "1.0.0")
    }
    session = ::Sebas::Agents.session_key("main", "test-acc", "email", "e7@example.com")
    begin
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cwe-e7-1", "email", "test-acc", "e7@example.com", "run tool round"))
      gateway.run
      wait_for(10.seconds) { provider.seen.size >= 1 }.should be_true
      lease_ready = wait_for(10.seconds) { !gateway.steer_registry.lease(session).nil? }
      lease_ready.should be_true
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "cwe-e7-2", "email", "test-acc", "e7@example.com", "/steer 改用中文"))
      provider.release.send(nil)
      ok = wait_for(15.seconds) do
        provider.seen.size >= 2 && gateway.store.session_steers(session, "injected").size == 1
      end
      done = wait_for(15.seconds) { gateway.store.task_status?("turn:cwe-e7-1") == "done" }
      ok.should be_true
      done.should be_true
      provider.seen.size.should eq(2)
      builder.calls.size.should eq(2)
      builder.calls.map { |call| call[:round] }.should eq([1, 2])
      builder.calls[0][:mandatory].should contain("identity")
      builder.calls[0][:mandatory].should contain("soul")
      builder.calls[0][:mandatory].should contain("approval")
      builder.calls[0][:mandatory].should contain("security")
      builder.calls[0][:react].should be_empty
      builder.calls[1][:react].size.should eq(3)
      builder.calls[1][:react][0].should contain("memory.save")
      builder.calls[1][:react][1].should start_with("tool result (memory.save):")
      builder.calls[1][:react][2].should start_with("[steer")

      first = provider.seen[0]
      first.first.role.should eq("system")
      first.first.content.should contain("soul memory marker")
      first.first.content.should contain("user profile marker")
      first.count { |message| message.role == "user" && message.content.includes?("run tool round") }.should eq(1)

      second = provider.seen[1]
      second.last(3).map(&.content).should eq(builder.calls[1][:react])
      second.count(&.content.includes?("run tool round")).should eq(1)
      second.none?(&.content.includes?("builder:")).should be_true
    ensure
      gateway.shutdown
      smtp.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E8 插件失败默认 fail-closed：Provider 不调用、结构化错误回复、审计可见且不含正文" do
    dir = gateway_tmp_dir("cwe-fail")
    plugins = cwe_plugin_root(dir)
    config = ::Sebas::Platform::Config::Loader.from_content(
      cwe_yaml(plugins, on_error: "fail_closed"), config_dir: dir)
    builder = CweCaptureBuilder.new
    builder.fail_code = "invalid_output"
    provider = CweProvider.new(["should not run"])
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = cwe_gateway(config, dir, provider, smtp)
    gateway.context_builder_resolver = ->(plugin_id : String) {
      ::Sebas::Context::BuilderSnapshot.plugin(plugin_id, builder, "1.0.0")
    }
    begin
      ::Log.capture("sebas.agents.context.runtime", :error) do |logs|
        cwe_send(gateway, "e8a@example.com", "cwe-e8a-1", "sensitive input marker")
        provider.seen.should be_empty
        text = cwe_mail_text(smtp)
        text.should contain("(context error: invalid_output)")
        logs.check(:error, /audit: context failure.*invalid_output/)
        logs.entry.message.should_not contain("sensitive input marker")
        logs.entry.message.should_not contain("identity block")
      end
      builder.calls.size.should eq(1)
    ensure
      gateway.shutdown
      smtp.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E8 on_error=builtin 有界回退：Provider 收到内置消息、回复含可见尾注、审计记录 fallback_used" do
    dir = gateway_tmp_dir("cwe-fallback")
    plugins = cwe_plugin_root(dir)
    cwe_write_memory(dir)
    config = ::Sebas::Platform::Config::Loader.from_content(
      cwe_yaml(plugins, on_error: "builtin"), config_dir: dir)
    builder = CweCaptureBuilder.new
    builder.fail_code = "contract_unavailable"
    provider = CweProvider.new(["fallback answer"])
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = cwe_gateway(config, dir, provider, smtp)
    gateway.context_builder_resolver = ->(plugin_id : String) {
      ::Sebas::Context::BuilderSnapshot.plugin(plugin_id, builder, "1.0.0")
    }
    begin
      ::Log.capture("sebas.agents.context.runtime", :warn) do |logs|
        cwe_send(gateway, "e8b@example.com", "cwe-e8b-1", "fallback input marker")
        provider.seen.size.should eq(1)
        seen = provider.seen.first
        seen.first.role.should eq("system")
        seen.first.content.should contain("soul memory marker")
        seen.count { |message| message.role == "user" && message.content.includes?("fallback input marker") }.should eq(1)
        text = cwe_mail_text(smtp)
        text.should contain("fallback answer")
        text.should contain("[context fallback: builtin after contract_unavailable]")
        logs.check(:warn, /audit: context fallback.*contract_unavailable/)
        logs.entry.message.should_not contain("fallback input marker")
        logs.entry.message.should_not contain("soul memory marker")
      end
    ensure
      gateway.shutdown
      smtp.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E8 插件删除当前用户输入被拒绝：默认 fail-closed，不静默丢最新输入" do
    dir = gateway_tmp_dir("cwe-drop")
    plugins = cwe_plugin_root(dir)
    config = ::Sebas::Platform::Config::Loader.from_content(
      cwe_yaml(plugins, on_error: "fail_closed"), config_dir: dir)
    builder = CweCaptureBuilder.new
    builder.drop_current = true
    provider = CweProvider.new(["should not run"])
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = cwe_gateway(config, dir, provider, smtp)
    gateway.context_builder_resolver = ->(plugin_id : String) {
      ::Sebas::Context::BuilderSnapshot.plugin(plugin_id, builder, "1.0.0")
    }
    begin
      ::Log.capture("sebas.agents.context.runtime", :error) do |logs|
        cwe_send(gateway, "e8c@example.com", "cwe-e8c-1", "latest must survive")
        provider.seen.should be_empty
        cwe_mail_text(smtp).should contain("(context error: authority_violation)")
        logs.check(:error, /audit: context failure.*authority_violation/)
      end
    ensure
      gateway.shutdown
      smtp.close
      FileUtils.rm_rf(dir)
    end
  end

  it "E8 未配置插件派发（WP5 seam 缺省）：fail-closed 拒绝；on_error=builtin 回退可见" do
    dir = gateway_tmp_dir("cwe-unwired")
    plugins = cwe_plugin_root(dir)
    provider = CweProvider.new(["should not run"])
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = cwe_gateway(
      ::Sebas::Platform::Config::Loader.from_content(
        cwe_yaml(plugins, on_error: "fail_closed"), config_dir: dir),
      dir, provider, smtp)
    begin
      ::Log.capture("sebas.agents.context.runtime", :error) do |logs|
        cwe_send(gateway, "e8d@example.com", "cwe-e8d-1", "unwired input")
        provider.seen.should be_empty
        cwe_mail_text(smtp).should contain("(context error: contract_unavailable)")
        logs.check(:error, /audit: context failure.*contract_unavailable/)
      end
    ensure
      gateway.shutdown
    end

    fallback_dir = gateway_tmp_dir("cwe-unwired-fallback")
    fallback_plugins = cwe_plugin_root(fallback_dir)
    fallback_provider = CweProvider.new(["unwired fallback answer"])
    fallback_smtp = FakeSmtpServer.new
    fallback_smtp.serve
    fallback_gateway = cwe_gateway(
      ::Sebas::Platform::Config::Loader.from_content(
        cwe_yaml(fallback_plugins, on_error: "builtin"), config_dir: fallback_dir),
      fallback_dir, fallback_provider, fallback_smtp)
    begin
      ::Log.capture("sebas.agents.context.runtime", :warn) do |logs|
        cwe_send(fallback_gateway, "e8e@example.com", "cwe-e8e-1", "unwired fallback input")
        fallback_provider.seen.size.should eq(1)
        fallback_provider.seen.first.count do |message|
          message.role == "user" && message.content.includes?("unwired fallback input")
        end.should eq(1)
        text = cwe_mail_text(fallback_smtp)
        text.should contain("unwired fallback answer")
        text.should contain("[context fallback: builtin after contract_unavailable]")
        logs.check(:warn, /audit: context fallback.*contract_unavailable/)
        logs.entry.message.should_not contain("unwired fallback input")
      end
    ensure
      fallback_gateway.shutdown
      fallback_smtp.close
      smtp.close
      FileUtils.rm_rf(dir)
      FileUtils.rm_rf(fallback_dir)
    end
  end

  it "E9 同 turn 固定配置与插件版本快照；热更新下一次 turn 生效" do
    dir = gateway_tmp_dir("cwe-snapshot")
    plugins = cwe_plugin_root(dir)
    yaml_a = cwe_yaml(plugins, on_error: "fail_closed", budget: 5000, memory_window: 50)
    yaml_b = cwe_yaml(plugins, on_error: "fail_closed", budget: 12000, memory_window: 5)
    config_path = dir / "config.yaml"
    File.write(config_path, yaml_a)
    config = ::Sebas::Platform::Config::Loader.from_content(yaml_a, config_dir: dir)
    builder_a = CweCaptureBuilder.new
    builder_a.stamp = "builder:v1"
    builder_b = CweCaptureBuilder.new
    builder_b.stamp = "builder:v2"
    provider = CweProvider.new([
      "checking\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"snap\", \"body\": \"v\"}}\n```",
      "turn one final",
      "turn two final",
    ])
    provider.block_first = true
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = cwe_gateway(config, dir, provider, smtp, config_path.to_s)
    gateway.context_builder_resolver = ->(plugin_id : String) {
      ::Sebas::Context::BuilderSnapshot.plugin(plugin_id, builder_a, "1.0.0")
    }
    session = ::Sebas::Agents.session_key("main", "test-acc", "email", "e9@example.com")
    begin
      spawn do
        gateway.lifecycle_store.touch(session, "main", "user")
        gateway.process_message(::Sebas::Platform::Bus::InboundMessage.new(
          "cwe-e9-1", "email", "test-acc", "e9@example.com", "turn one input"))
      end
      wait_for(10.seconds) { provider.seen.size >= 1 }.should be_true
      result = gateway.reload_manager.try(&.reload_from_content(yaml_b))
      result.try(&.accepted).should be_true
      gateway.context_builder_resolver = ->(plugin_id : String) {
        ::Sebas::Context::BuilderSnapshot.plugin(plugin_id, builder_b, "2.0.0")
      }
      provider.release.send(nil)
      wait_for(15.seconds) { gateway.store.task_status?("turn:cwe-e9-1") == "done" }.should be_true
      provider.seen.size.should eq(2)
      builder_a.calls.size.should eq(2)
      builder_b.calls.should be_empty
      builder_a.calls.map { |call| call[:budget] }.should eq([5000, 5000])
      builder_a.calls.map { |call| call[:window] }.should eq([50, 50])
      provider.seen[1].any? { |message| message.content == "builder:v1" }.should be_true
      provider.seen[1].none? { |message| message.content == "builder:v2" }.should be_true

      cwe_send(gateway, "e9@example.com", "cwe-e9-2", "turn two input")
      provider.seen.size.should eq(3)
      builder_b.calls.size.should eq(1)
      builder_b.calls.first[:budget].should eq(12000)
      builder_b.calls.first[:window].should eq(5)
      builder_a.calls.size.should eq(2)
      provider.seen[2].any? { |message| message.content == "builder:v2" }.should be_true
      provider.seen[2].none? { |message| message.content == "builder:v1" }.should be_true
    ensure
      gateway.shutdown
      smtp.close
      FileUtils.rm_rf(dir)
    end
  end
end
