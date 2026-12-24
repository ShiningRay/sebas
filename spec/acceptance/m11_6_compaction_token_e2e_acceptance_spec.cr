# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅在临时目录、临时 SQLite、本地回环 SMTP/IPC 运行，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "log/spec"
require "../support/m11_6_acceptance_support"

def m116_run_turns(config : ::Sebas::Platform::Config::Config, name : String,
                   peer : String, inputs : Array(String)) : NamedTuple(
  turns: Array(Array({String, String})), compactions: Int32, sealed: Int32)
  provider = M116Provider.new
  turns = [] of Array({String, String})
  compactions = 0
  sealed = 0
  M116Acc.with_gateway(name, provider, config) do |env|
    inputs.each_with_index do |content, index|
      M116Acc.send_message(env.gateway, peer, "#{name}-#{index}", content)
    end
    turns = M116Acc.normalized_stream_turns(provider)
    compactions = provider.compaction_requests.size
    session = ::Sebas::Agents.session_key("main", "test-acc", "email", peer)
    sealed = env.gateway.store.sealed_topic_segments(session, 10).size
  end
  {turns: turns, compactions: compactions, sealed: sealed}
end

module Sebas
  describe "M11.6 compaction token 触发独立验收（#984，隔离实例）" do
    it "E1/E2 触发封口并保留触发消息：锚点取倒数第二条，摘要列表含新段、open 首条为触发消息" do
      provider = M116Provider.new
      config = M116Acc.config("{idle: {min_tokens: 1}, token: {threshold_tokens: 20}}")
      peer = "e1@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      M116Acc.with_gateway("e1", provider, config) do |env|
        M116Acc.send_message(env.gateway, peer, "e1-1", "hello one")
        env.gateway.store.sealed_topic_segments(session, 10).should be_empty
        provider.compaction_requests.size.should eq(0)
        trigger_id = M116Acc.unwrap(env.gateway.store.last_transcript_id(session)) + 1

        M116Acc.send_message(env.gateway, peer, "e1-2", "trigger message")
        env.gateway.store.task_status?("turn:e1-2").should eq("done")
        provider.compaction_requests.size.should eq(1)
        prompt = provider.compaction_requests[0].last.content
        prompt.should contain("会话共 2 条转写")
        prompt.should contain("hello one")
        prompt.should contain("turn-reply")
        prompt.should_not contain("trigger message")

        sealed = env.gateway.store.sealed_topic_segments(session, 10)
        sealed.size.should eq(1)
        sealed.first.status.should eq("sealed")
        sealed.first.summary_text.should eq("token 摘要")
        sealed.first.last_transcript_id.should eq(trigger_id - 1)
        open = M116Acc.unwrap(env.gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
        env.gateway.lifecycle_store.get(session).try(&.status).should eq("active")

        provider.stream_requests.size.should eq(2)
        second = provider.stream_requests[1]
        second[0].role.should eq("system")
        second[1].role.should eq("system")
        second[1].content.should contain("token 摘要")
        open_messages = second[2..]
        open_messages.size.should eq(1)
        open_messages.first.content.should contain("trigger message")
        open_messages.any?(&.content.includes?("hello one")).should be_false
      end
    end

    it "E3 不触发四情形：不封口、不调压缩器，首轮消息与对照组一致" do
      control_off = m116_run_turns(
        M116Acc.config("{idle: {min_tokens: 1}, token: {enabled: false, threshold_tokens: 20}}"),
        "e3-ctl-off", "e3@example.com", ["hello one", "second"])
      control_high = m116_run_turns(
        M116Acc.config("{idle: {min_tokens: 1}, token: {threshold_tokens: 100000}}"),
        "e3-ctl-high", "e3@example.com", ["hello one", "second"])
      control_single = m116_run_turns(
        M116Acc.config("{idle: {min_tokens: 1}, token: {enabled: false, threshold_tokens: 20}}"),
        "e3-ctl-single", "e3-single@example.com", ["only one"])

      below = m116_run_turns(
        M116Acc.config("{idle: {min_tokens: 1}, token: {threshold_tokens: 100000}}"),
        "e3-below", "e3@example.com", ["hello one", "second"])
      below[:compactions].should eq(0)
      below[:sealed].should eq(0)
      below[:turns].should eq(control_high[:turns])

      disabled = m116_run_turns(
        M116Acc.config("{idle: {min_tokens: 1}, token: {enabled: false, threshold_tokens: 20}}"),
        "e3-disabled", "e3@example.com", ["hello one", "second"])
      disabled[:compactions].should eq(0)
      disabled[:sealed].should eq(0)
      disabled[:turns].should eq(control_high[:turns])

      single = m116_run_turns(
        M116Acc.config("{idle: {min_tokens: 1}, token: {threshold_tokens: 20}}"),
        "e3-single", "e3-single@example.com", ["only one"])
      single[:compactions].should eq(0)
      single[:sealed].should eq(0)
      single[:turns].should eq(control_single[:turns])

      min_blocked = m116_run_turns(
        M116Acc.config("{idle: {min_tokens: 100000}, token: {threshold_tokens: 20}}"),
        "e3-min", "e3@example.com", ["hello one", "second"])
      min_blocked[:compactions].should eq(0)
      min_blocked[:sealed].should eq(0)
      min_blocked[:turns].should eq(control_high[:turns])
      control_off[:compactions].should eq(0)
      control_off[:sealed].should eq(0)
    end

    it "E4 fork_child 会话不触发" do
      provider = M116Provider.new
      config = M116Acc.config("{idle: {min_tokens: 1}, token: {threshold_tokens: 20}}")
      fork_key = "agent:main:test-acc:email:parent@example.com:internal:fork:f1"
      M116Acc.with_gateway("e4", provider, config) do |env|
        env.gateway.lifecycle_store.touch(fork_key, "main", "fork_child", "f1")
        M116Acc.send_message(env.gateway, "fork@example.com", "e4-1", "hello fork", fork_key)
        provider.compaction_requests.size.should eq(0)
        env.gateway.store.sealed_topic_segments(fork_key, 10).should be_empty
        env.gateway.store.open_topic_segment(fork_key).should be_nil
        provider.stream_requests.size.should eq(1)
        provider.stream_requests[0].size.should eq(2)
        env.gateway.store.task_status?("turn:e4-1").should eq("done")
      end
    end

    it "E8 配置继承与校验：默认值、gateway→models→agent 逐字段覆盖、显式阈值与非法值拒绝" do
      defaults = Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main: { model: fake/chat }
        YAML
      resolved = Sessions::Compaction::Settings.resolve(defaults, "main")
      resolved.token_enabled.should be_true
      resolved.token_ratio.should eq(0.8)
      resolved.token_context_window.should eq(32000)
      resolved.token_threshold_tokens.should eq(25600)

      inherited = Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          compaction:
            token:
              enabled: false
              ratio: 0.5
              context_window: 10000
              models:
                "fake/chat": { context_window: 200000 }
                "fake/other": { context_window: 50000 }
        agents:
          main: { model: fake/chat }
          other: { model: fake/other }
          tuned:
            model: fake/chat
            compaction:
              token: { enabled: true, ratio: 0.25 }
        YAML
      main = Sessions::Compaction::Settings.resolve(inherited, "main")
      main.token_enabled.should be_false
      main.token_ratio.should eq(0.5)
      main.token_context_window.should eq(200000)
      main.token_threshold_tokens.should eq(100000)
      other = Sessions::Compaction::Settings.resolve(inherited, "other")
      other.token_enabled.should be_false
      other.token_ratio.should eq(0.5)
      other.token_context_window.should eq(50000)
      other.token_threshold_tokens.should eq(25000)
      tuned = Sessions::Compaction::Settings.resolve(inherited, "tuned")
      tuned.token_enabled.should be_true
      tuned.token_ratio.should eq(0.25)
      tuned.token_context_window.should eq(200000)
      tuned.token_threshold_tokens.should eq(50000)

      explicit = Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          compaction:
            token:
              ratio: 0.8
              context_window: 1000
              threshold_tokens: 900
              models:
                "fake/chat": { threshold_tokens: 700 }
        agents:
          main: { model: fake/chat }
          tuned:
            model: fake/chat
            compaction:
              token: { threshold_tokens: 500 }
        YAML
      Sessions::Compaction::Settings.resolve(explicit, "main").token_threshold_tokens.should eq(700)
      Sessions::Compaction::Settings.resolve(explicit, "tuned").token_threshold_tokens.should eq(500)

      [
        {"gateway:\n  compaction:\n    token:\n      ratio: 0\nagents:\n  main: { model: fake/chat }\n",
         "compaction.token.ratio"},
        {"gateway:\n  compaction:\n    token:\n      context_window: 0\nagents:\n  main: { model: fake/chat }\n",
         "compaction.token.context_window"},
        {"gateway:\n  compaction:\n    token:\n      threshold_tokens: 0\nagents:\n  main: { model: fake/chat }\n",
         "compaction.token.threshold_tokens"},
        {"gateway:\n  compaction:\n    token:\n      models:\n        \"fake/chat\": { context_window: 0 }\nagents:\n  main: { model: fake/chat }\n",
         "compaction.token.models.fake/chat.context_window"},
        {"gateway:\n  compaction:\n    token:\n      models:\n        \"\": { context_window: 1 }\nagents:\n  main: { model: fake/chat }\n",
         "compaction.token.models 键不能为空"},
      ].each do |yaml, fragment|
        err = expect_raises(Platform::Config::ValidationError) do
          Platform::Config::Loader.from_content(yaml)
        end
        err.errors.join("; ").should contain(fragment)
      end

      manifest = Platform::Config::AgentManifestParser.parse(<<-YAML, filename_id: "writer")
        amf: v1
        id: writer
        model: fake/chat
        compaction:
          token:
            enabled: false
            ratio: 0.5
            context_window: 100000
            threshold_tokens: 50000
        YAML
      mapped = manifest.to_agent_config.compaction.as(Platform::Config::CompactionConfig)
        .token.as(Platform::Config::CompactionTokenConfig)
      mapped.enabled.should be_false
      mapped.ratio.should eq(0.5)
      mapped.context_window.should eq(100000)
      mapped.threshold_tokens.should eq(50000)
      bad_amf = expect_raises(Platform::Config::AgentManifestError) do
        Platform::Config::AgentManifestParser.parse(<<-YAML, filename_id: "writer")
          amf: v1
          id: writer
          model: fake/chat
          compaction:
            token:
              mystery: true
          YAML
      end
      bad_amf.message.to_s.should contain("compaction.token.mystery: unknown field")
    end

    it "E9 校准：首轮 usage=3×估算让下一 turn 触发封口；无样本对照不触发；夹取 [0.5,4.0]" do
      samples = Platform::CLI::UsageCalibration::Samples.new
      usage = ->(total : Int64) do
        Providers::Usage.new(input_tokens: total, output_tokens: 10_i64, total_input_tokens: total)
      end
      M116Acc.unwrap(samples.record("s", 1, "fake/chat", usage.call(3000_i64), 1000_i64, "fake/chat"))
        .ratio.should be_close(3.0, 1e-9)
      M116Acc.unwrap(samples.record("s-low", 1, "fake/chat", usage.call(200_i64), 1000_i64, "fake/chat"))
        .ratio.should be_close(0.5, 1e-9)
      M116Acc.unwrap(samples.record("s-high", 1, "fake/chat", usage.call(10_000_i64), 1000_i64, "fake/chat"))
        .ratio.should be_close(4.0, 1e-9)
      samples.get("s", "fake/other").should be_nil

      high = "{idle: {enabled: false, min_tokens: 1}, token: {threshold_tokens: 100000}}"
      peer = "e9@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      boundary_estimate = 0_i64
      learn_provider = M116Provider.new
      M116Acc.with_gateway("e9-learn", learn_provider, M116Acc.config(high)) do |env|
        M116Acc.send_message(env.gateway, peer, "e9-l1", "hello one")
        M116Acc.send_message(env.gateway, peer, "e9-l2", "second message")
        env.gateway.store.sealed_topic_segments(session, 10).should be_empty
        learn_provider.stream_requests.size.should eq(2)
        boundary_estimate = Sessions::Compaction::TokenEstimate.estimate_messages(learn_provider.stream_requests[1])
        boundary_estimate.should be > 0
      end
      target = (boundary_estimate * 2).to_i32
      calibrated = M116Acc.config(
        "{idle: {enabled: false, min_tokens: 1}, token: {threshold_tokens: #{target}}}")

      calibrated_provider = M116Provider.new
      calibrated_provider.usage_mode = :x3_each
      M116Acc.with_gateway("e9-cal", calibrated_provider, M116Acc.config(high)) do |env|
        M116Acc.send_message(env.gateway, peer, "e9-a1", "hello one")
        sample = M116Acc.unwrap(env.gateway.usage_samples.get(session, "fake/chat"))
        sample.ratio.should be_close(3.0, 1e-9)
        sample.model.should eq("fake/chat")
        env.gateway.store.sealed_topic_segments(session, 10).should be_empty
        # 通过替换进程配置模拟热更新阈值（同 E13 的实际 reload 路径由独立用例覆盖）
        Platform::Config::CURRENT.set(calibrated)
        trigger_id = M116Acc.unwrap(env.gateway.store.last_transcript_id(session)) + 1
        M116Acc.send_message(env.gateway, peer, "e9-a2", "second message")
        env.gateway.store.sealed_topic_segments(session, 10).size.should eq(1)
        calibrated_provider.compaction_requests.size.should eq(1)
        open = M116Acc.unwrap(env.gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
        env.gateway.store.task_status?("turn:e9-a2").should eq("done")
      end

      control_provider = M116Provider.new
      M116Acc.with_gateway("e9-ctl", control_provider, M116Acc.config(high)) do |env|
        M116Acc.send_message(env.gateway, peer, "e9-c1", "hello one")
        env.gateway.usage_samples.get(session, "fake/chat").should be_nil
        Platform::Config::CURRENT.set(calibrated)
        M116Acc.send_message(env.gateway, peer, "e9-c2", "second message")
        control_provider.stream_requests.size.should eq(2)
        Sessions::Compaction::TokenEstimate.estimate_messages(
          control_provider.stream_requests[1]).should eq(boundary_estimate)
        env.gateway.store.sealed_topic_segments(session, 10).should be_empty
        control_provider.compaction_requests.size.should eq(0)
        env.gateway.store.task_status?("turn:e9-c2").should eq("done")
      end
    end

    it "E10 样本不采用：首轮失败、usage 缺失、备用模型接棒与工具轮/模型不一致均不更新" do
      samples = Platform::CLI::UsageCalibration::Samples.new
      usage = ->(total : Int64?) do
        Providers::Usage.new(input_tokens: total, output_tokens: 10_i64, total_input_tokens: total)
      end
      M116Acc.unwrap(samples.record("s", 1, "fake/chat", usage.call(3000_i64), 1000_i64, "fake/chat"))
      samples.record("s", 2, "fake/chat", usage.call(10_000_i64), 1000_i64, "fake/chat").should be_nil
      samples.record("s", 1, "fake/chat", usage.call(3000_i64), 0_i64, "fake/chat").should be_nil
      samples.record("s", 1, "fake/backup", usage.call(3000_i64), 1000_i64, "fake/chat").should be_nil
      samples.record("s", 1, "fake/chat", usage.call(nil), 1000_i64, "fake/chat").should be_nil
      M116Acc.unwrap(samples.get("s", "fake/chat")).ratio.should be_close(3.0, 1e-9)

      high = "{idle: {enabled: false, min_tokens: 1}, token: {threshold_tokens: 100000}}"
      peer = "e10@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      provider = M116Provider.new
      provider.usage_mode = :x3_each
      M116Acc.with_gateway("e10", provider, M116Acc.config(high)) do |env|
        M116Acc.send_message(env.gateway, peer, "e10-1", "hello one")
        M116Acc.unwrap(env.gateway.usage_samples.get(session, "fake/chat")).ratio.should be_close(3.0, 1e-9)
        provider.fail_next = true
        M116Acc.send_message(env.gateway, peer, "e10-2", "second message")
        M116Acc.unwrap(env.gateway.usage_samples.get(session, "fake/chat")).ratio.should be_close(3.0, 1e-9)
        provider.usage_mode = :none
        M116Acc.send_message(env.gateway, peer, "e10-3", "third message")
        M116Acc.unwrap(env.gateway.usage_samples.get(session, "fake/chat")).ratio.should be_close(3.0, 1e-9)
        provider.stream_requests.size.should eq(3)
      end

      primary = M116Provider.new
      primary.always_fail = true
      secondary = M116Provider.new
      secondary.usage_mode = :x3_each
      resilient = Providers::ResilientProvider.new(
        [primary.as(Providers::Provider), secondary.as(Providers::Provider)],
        Providers::RetryPolicy.new(1, 1.millisecond, 2.milliseconds),
        ->(_delay : Time::Span) { nil })
      M116Acc.with_gateway("e10-fb", resilient, M116Acc.config(high)) do |env|
        M116Acc.send_message(env.gateway, peer, "e10-fb1", "hello one")
        primary.stream_requests.size.should eq(1)
        secondary.stream_requests.size.should eq(1)
        env.gateway.usage_samples.get(session, "fake/chat").should be_nil
      end
    end

    it "E11 usage 出口独立于 TUI：仅 on_usage 走流式并到达；两者都未装配保持非流式 complete" do
      M116Acc.with_store("e11") do |store|
        channels = Channels::Registry.new
        executor = Tools::Executor.new(Tools.default_registry(channels), channels)
        provider = Providers::FakeProvider.new("fake/chat", ["complete-reply"])
        provider.stream_script = [["stream-reply"]]
        provider.stream_usage = Providers::Usage.new(input_tokens: 300_i64, output_tokens: 10_i64,
          total_input_tokens: 300_i64)
        runtime = Agents::AgentRuntime.new(store, nil)
        calls = [] of Tuple(String, Int32, String, Providers::Usage)
        runtime.on_usage = ->(session : String, round : Int32, model : String, usage : Providers::Usage) do
          calls << {session, round, model, usage}
          nil
        end
        task = store.create_task("turn:e11-on", "turn", payload: "")
        turn = Agents::TurnContext.new("agent:main:acc:email:e11@example.com", "turn:e11-on", 1_i64)
        reply = runtime.run("agent:main:acc:email:e11@example.com", turn, provider, executor,
          [Providers::Message.new("user", "hi")], task.id, "e11-on")
        reply.should eq("stream-reply")
        provider.calls.should eq(1)
        calls.size.should eq(1)
        calls.first[1].should eq(1)
        calls.first[2].should eq("fake/chat")
        calls.first[3].total_input_tokens.should eq(300_i64)

        off_provider = Providers::FakeProvider.new("fake/chat", ["complete-reply"])
        off_provider.stream_script = [["stream-reply"]]
        off_provider.stream_usage = Providers::Usage.new(input_tokens: 300_i64, output_tokens: 10_i64,
          total_input_tokens: 300_i64)
        off_runtime = Agents::AgentRuntime.new(store, nil)
        task2 = store.create_task("turn:e11-off", "turn", payload: "")
        turn2 = Agents::TurnContext.new("agent:main:acc:email:e11@example.com", "turn:e11-off", 1_i64)
        reply2 = off_runtime.run("agent:main:acc:email:e11@example.com", turn2, off_provider, executor,
          [Providers::Message.new("user", "hi")], task2.id, "e11-off")
        reply2.should eq("complete-reply")
        off_provider.calls.should eq(1)
      end
    end

    it "E12 工具轮不入样本：含 3 轮工具调用的 turn 只保留首轮样本" do
      tool_call = "```json\n{\"tool\": \"session.read\", \"args\": {}}\n```"
      provider = M116Provider.new
      provider.usage_mode = :x3_first
      provider.script = [tool_call, tool_call, tool_call, "final answer"]
      high = "{idle: {enabled: false, min_tokens: 1}, token: {threshold_tokens: 100000}}"
      peer = "e12@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      M116Acc.with_gateway("e12", provider, M116Acc.config(high)) do |env|
        M116Acc.send_message(env.gateway, peer, "e12-1", "hello one")
        env.gateway.store.task_status?("turn:e12-1").should eq("done")
        provider.stream_requests.size.should eq(4)
        sample = M116Acc.unwrap(env.gateway.usage_samples.get(session, "fake/chat"))
        sample.ratio.should be_close(3.0, 1e-9)
        env.gateway.store.sealed_topic_segments(session, 10).should be_empty
      end
    end

    it "E13 热更新：改 ratio 后下一 turn 用新阈值触发，无需重启" do
      config_a_yaml = M116Acc.config_yaml(
        "{idle: {min_tokens: 1}, token: {context_window: 100000, ratio: 0.9}}")
      config_b_yaml = M116Acc.config_yaml(
        "{idle: {min_tokens: 1}, token: {context_window: 100000, ratio: 0.0001}}")
      config_a = Platform::Config::Loader.from_content(config_a_yaml)
      config_b = Platform::Config::Loader.from_content(config_b_yaml)
      Sessions::Compaction::Settings.resolve(config_a, "main").token_threshold_tokens.should eq(90000)
      Sessions::Compaction::Settings.resolve(config_b, "main").token_threshold_tokens.should eq(10)

      provider = M116Provider.new
      peer = "e13@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      M116Acc.with_gateway("e13", provider, config_a, config_yaml: config_a_yaml) do |env|
        M116Acc.send_message(env.gateway, peer, "e13-1", "hello one")
        env.gateway.store.sealed_topic_segments(session, 10).should be_empty
        provider.compaction_requests.size.should eq(0)
        trigger_id = M116Acc.unwrap(env.gateway.store.last_transcript_id(session)) + 1

        File.write(env.config_path, config_b_yaml)
        reload = env.gateway.trigger_reload
        reload["accepted"].as_bool.should be_true
        M116Acc.send_message(env.gateway, peer, "e13-2", "trigger after reload")
        provider.compaction_requests.size.should eq(1)
        env.gateway.store.sealed_topic_segments(session, 10).size.should eq(1)
        open = M116Acc.unwrap(env.gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
      end
    end

    it "E14 既有路径回归：闲置封口、/new、归档封口与三个旧估算入口不变" do
      Sessions::Compaction::TokenEstimate.estimate("中文四字").should eq(4)
      Sessions::Compaction::IdleSealer.estimate_tokens(["中文四字", "abcd"]).should eq(5)
      Sessions::Compaction::LLMCompactor.estimate_tokens("中文四字").should eq(4)
      Sessions::Compaction::LLMCompactor.estimate_tokens(["中文四字", "abcd"]).should eq(5)
      Agents::RequestMetrics.estimate_tokens("abcd").should eq(1_i64)

      # 闲置封口
      idle_provider = M116Provider.new
      idle_config = M116Acc.config("{idle: {min_tokens: 1}, token: {enabled: false}}")
      idle_peer = "e14-idle@example.com"
      idle_session = Agents.session_key("main", "test-acc", "email", idle_peer)
      M116Acc.with_gateway("e14-idle", idle_provider, idle_config) do |env|
        M116Acc.send_message(env.gateway, idle_peer, "e14-idle-1", "idle line")
        M116Acc.backdate_session(env.gateway.store, idle_session, 40.minutes)
        compactor = M116FixedCompactor.new
        sealer = Sessions::Compaction::IdleSealer.new(env.gateway.store, env.gateway.lifecycle_store,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { env.gateway.config })
        sealer.scan_once.should eq(1)
        compactor.calls.should eq(1)
        sealed = env.gateway.store.sealed_topic_segments(idle_session, 5)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("控制摘要 2 条")
        env.gateway.store.open_topic_segment(idle_session).should be_nil
        env.gateway.lifecycle_store.get(idle_session).try(&.status).should eq("dormant")
      end

      # /new
      new_provider = M116Provider.new
      new_config = M116Acc.config("{idle: {min_tokens: 1}, token: {enabled: false}}")
      new_peer = "e14-new@example.com"
      new_session = Agents.session_key("main", "test-acc", "email", new_peer)
      M116Acc.with_gateway("e14-new", new_provider, new_config) do |env|
        M116Acc.send_message(env.gateway, new_peer, "e14-new-1", "hello new")
        M116Acc.send_message(env.gateway, new_peer, "e14-new-2", "/new")
        env.smtp.mails.any?(&.[:payload].includes?("sealed segment ")).should be_true
        sealed = env.gateway.store.sealed_topic_segments(new_session, 5)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("token 摘要")
        env.gateway.store.open_topic_segment(new_session).should be_nil
        M116Acc.send_message(env.gateway, new_peer, "e14-new-3", "next topic")
        open = M116Acc.unwrap(env.gateway.store.open_topic_segment(new_session))
        open.first_transcript_id.should eq(sealed.first.last_transcript_id + 1)
      end

      # 归档封口
      archive_provider = M116Provider.new
      archive_config = M116Acc.config("{idle: {min_tokens: 1}, token: {enabled: false}}")
      archive_peer = "e14-archive@example.com"
      archive_session = Agents.session_key("main", "test-acc", "email", archive_peer)
      M116Acc.with_gateway("e14-archive", archive_provider, archive_config) do |env|
        M116Acc.send_message(env.gateway, archive_peer, "e14-archive-1", "archive content")
        env.gateway.lifecycle_store.archive(archive_session).should be_true
        archive_provider.compaction_requests.size.should eq(1)
        env.gateway.lifecycle_store.get(archive_session).try(&.status).should eq("archived")
        rows = env.gateway.store.transcripts(archive_session)
        rows.any? { |row| row.role == "compaction" && row.content.includes?("token 摘要") }.should be_true
      end
    end

    it "对照组：session.read/topics/topic_read 与 sessions.list/read 不回归" do
      dir = M116Acc.tmp_dir("e14-controls")
      store = Platform::Store::Store.new(dir / "sebas.db")
      begin
        key = "agent:main:acc:email:control@example.com"
        source = Platform::Bus::MessageSource.new("email", "acc", "control", subject: "Re: control")
        now = Time.utc.to_rfc3339(fraction_digits: 9)
        store.db.exec(
          "INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) " \
          "VALUES (?, 'main', 'user', 'active', ?, ?)",
          key, now, now)
        store.ensure_open_topic_segment(key)
        store.append_transcript(key, "user", "control transcript alpha", source: source)
        store.append_transcript(key, "agent", "control transcript beta")
        store.index_memory("memory", "MEMORY.md", "control memory concise")
        store.seal_topic_segment(key, M116Acc.unwrap(store.last_transcript_id(key)),
          Platform::Store::TopicSegmentSummary.new("段1 摘要", 10, "主题1", false))
        ctx = Tools::ToolContext.new(key, "acc", "evt-control", store)

        read = Tools::SessionReadTool.new.run(JSON.parse("{}"), ctx)
        read.ok?.should be_true
        read.output.should contain("control transcript alpha")
        read.output.should contain(source.tag)
        Tools::SessionReadTool.new.run(
          JSON.parse(%({"session_key": "agent:main:acc:email:other"})), ctx).code.should eq("scope_denied")
        topics = Tools::SessionTopicsTool.new.run(JSON.parse("{}"), ctx)
        topics.ok?.should be_true
        topics.output.should contain("#1 · 主题1")
        topic_read = Tools::SessionTopicReadTool.new.run(JSON.parse(%({"seq": 1})), ctx)
        topic_read.ok?.should be_true
        topic_read.output.should contain("control transcript alpha")
        mem = Tools::MemorySearchTool.new.run(JSON.parse(%({"query": "concise"})), ctx)
        mem.ok?.should be_true
        mem.output.should eq("[memory] MEMORY.md: control memory concise")

        ipc = Admin::IPC::Server.new(store, dir, port: 0, token: M116Acc::TOKEN) { {} of String => JSON::Any }
        ipc.listen
        begin
          list = M116Acc.ipc_request(ipc.port, M116Acc::TOKEN, "sessions.list", {} of String => JSON::Any)
          list["ok"].as_bool.should be_true
          list["payload"]["sessions"].as_a.any?(&.as_s.==(key)).should be_true
          read_res = M116Acc.ipc_request(ipc.port, M116Acc::TOKEN, "sessions.read",
            {"session_key" => JSON::Any.new(key)})
          read_res["ok"].as_bool.should be_true
          entries = read_res["payload"]["entries"].as_a.map { |raw| JSON.parse(raw.as_s) }
          entries.any? { |entry| entry["content"].as_s == "control transcript alpha" }.should be_true
        ensure
          ipc.close
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E15 文档同步：spec 06/13、M4x/M11.3 衔接、提案 §11、README 与 CHANGELOG" do
      root = Path[__DIR__, "..", ".."]
      spec06 = File.read(root / "docs/design/spec/06-session-memory.md")
      spec06.should contain("compaction-token-trigger.md")
      spec06.should contain("TokenEstimate")
      spec06.should contain("GatewayTopic#token_trigger_messages")
      spec06.should contain("SegmentSealer.seal")
      spec06.should contain("UsageCalibration::Samples")
      spec06.should contain("reason=token_threshold")
      spec13 = File.read(root / "docs/design/spec/13-module-layout.md")
      %w[token_estimate.cr token_trigger.cr segment_sealer.cr usage_calibration.cr].each do |file|
        spec13.should contain(file)
      end
      tsc = File.read(root / "docs/design/proposals/topic-segment-compaction.md")
      tsc.should contain("compaction-token-trigger.md")
      tsc.should contain("活跃 turn 边界")
      memory_layers = File.read(root / "docs/design/proposals/agent-memory-layers.md")
      memory_layers.should contain("TokenEstimate")
      proposal = File.read(root / "docs/design/proposals/compaction-token-trigger.md")
      proposal.should contain("## 11.")
      proposal.should contain("M11.6-WP4 #983")
      readme = File.read(root / "docs/design/README.md")
      readme.should contain("compaction-token-trigger.md")
      readme.should contain("#983")
      changelog = File.read(root / "CHANGELOG.md")
      changelog.should contain("M11.6-WP4 #983")
      changelog.should contain("M11.6-WP3 #982")
      changelog.should contain("TokenEstimate")
    end
  end
end
