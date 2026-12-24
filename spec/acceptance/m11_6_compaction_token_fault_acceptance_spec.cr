# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅在临时目录、临时 SQLite 与本地回环 SMTP 运行，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "log/spec"
require "../support/m11_6_acceptance_support"

module Sebas
  describe "M11.6 compaction token 触发故障注入验收（#984，隔离实例）" do
    it "E5 压缩器失败/空摘要不阻塞 turn：段保持 open、无摘要、回复不变、无 compact.after" do
      peer = "e5@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      config = M116Acc.config("{idle: {min_tokens: 1}, token: {threshold_tokens: 20}}")

      provider = M116Provider.new
      provider.fail_compaction = true
      M116Acc.with_gateway("e5-fail", provider, config) do |env|
        M116Acc.send_message(env.gateway, peer, "e5-1", "hello one")
        M116Acc.send_message(env.gateway, peer, "e5-2", "second message")
        env.gateway.store.task_status?("turn:e5-2").should eq("done")
        provider.compaction_requests.size.should eq(1)
        env.gateway.store.sealed_topic_segments(session, 10).should be_empty
        open = M116Acc.unwrap(env.gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(1_i64)
        env.gateway.lifecycle_store.get(session).try(&.status).should eq("active")
        provider.stream_requests.size.should eq(2)
        second = provider.stream_requests[1]
        second.size.should eq(4)
        second.none?(&.content.includes?("话题摘要")).should be_true
        second[3].content.should contain("second message")
        env.smtp.mails.last[:payload].should contain("turn-reply")
      end

      empty_provider = M116Provider.new
      empty_provider.empty_summary = true
      M116Acc.with_gateway("e5-empty", empty_provider, config) do |env|
        M116Acc.send_message(env.gateway, peer, "e5-e1", "hello one")
        M116Acc.send_message(env.gateway, peer, "e5-e2", "second message")
        env.gateway.store.task_status?("turn:e5-e2").should eq("done")
        empty_provider.compaction_requests.size.should eq(1)
        env.gateway.store.sealed_topic_segments(session, 10).should be_empty
        M116Acc.unwrap(env.gateway.store.open_topic_segment(session)).first_transcript_id.should eq(1_i64)
        env.gateway.lifecycle_store.get(session).try(&.status).should eq("active")
      end

      dir = M116Acc.tmp_dir("e5-hooks")
      store = Platform::Store::Store.new(dir / "sebas.db")
      lifecycle = Sessions::Lifecycle::Store.new(store, dir)
      begin
        key = "agent:main:test-acc:email:e5-hook@example.com"
        lifecycle.touch(key, "main", "user")
        store.append_transcript(key, "user", "row1")
        open = M116Acc.unwrap(store.open_topic_segment(key))
        anchor = M116Acc.unwrap(store.last_transcript_id(key))
        rec = M116RecordingHookDispatch.new
        dispatcher = Plugins::HookDispatcher.new
        dispatcher.dispatch = rec
        manifest = Plugins::Manifest.parse(
          %({"schema_version":1,"id":"m116-hooks","version":"1.0.0","api_version":"1","hooks":["session.compact.before","session.compact.after"],"capabilities":["hooks.sensitive"]}))
        dispatcher.subscribe("session.compact.before", manifest, "m116-hooks")
        dispatcher.subscribe("session.compact.after", manifest, "m116-hooks")
        runner = Sessions::Compaction::CompactionRunner.new(Plugins::HookBus.new(dispatcher))
        expect_raises(Sessions::Compaction::CompactionError, /compactor down/) do
          Sessions::Compaction::SegmentSealer.seal(store, lifecycle, runner,
            M116FailingCompactor.new, key, open, anchor, ["row1"])
        end
        M116Acc.wait_until(2.seconds) { rec.hooks_seen.size >= 1 }.should be_true
        sleep 50.milliseconds
        rec.hooks_seen.should eq(["session.compact.before"])
        store.sealed_topic_segments(key, 5).should be_empty
        store.open_topic_segment(key).should_not be_nil
        lifecycle.get(key).try(&.status).should eq("active")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E6 锚点竞态：闲置压缩在途时新消息命中 token 路径，只落一条摘要且段首尾相接" do
      provider = M116Provider.new
      config = M116Acc.config("{idle: {min_tokens: 1}, token: {threshold_tokens: 20}}")
      peer = "e6@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      M116Acc.with_gateway("e6-race", provider, config) do |env|
        M116Acc.send_message(env.gateway, peer, "e6-1", "first message")
        trigger_id = M116Acc.unwrap(env.gateway.store.last_transcript_id(session)) + 1
        M116Acc.backdate_session(env.gateway.store, session, 40.minutes)

        compactor = M116BlockingCompactor.new
        sealer = Sessions::Compaction::IdleSealer.new(env.gateway.store, env.gateway.lifecycle_store,
          Sessions::Compaction::CompactionRunner.new, compactor,
          clock: -> { ::Time.utc }, config_provider: -> { env.gateway.config })
        idle_result = Channel(Int32).new(1)
        spawn do
          idle_result.send(sealer.scan_once)
        end
        compactor.started.receive

        M116Acc.send_message(env.gateway, peer, "e6-2", "trigger during idle")
        env.gateway.store.sealed_topic_segments(session, 10).size.should eq(1)
        env.gateway.store.sealed_topic_segments(session, 10).first.summary_text.should eq("token 摘要")

        compactor.release.send(nil)
        idle_result.receive.should eq(0)
        compactor.calls.should eq(1)
        provider.compaction_requests.size.should eq(1)
        sealed = env.gateway.store.sealed_topic_segments(session, 10)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("token 摘要")
        sealed.first.last_transcript_id.should eq(trigger_id - 1)
        open = M116Acc.unwrap(env.gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
        open.first_transcript_id.should eq(sealed.first.last_transcript_id + 1)
        env.gateway.lifecycle_store.get(session).try(&.status).should eq("active")
      end
    end

    it "E7 封口后仍超阈值：本 turn 只封一次并记 warn，不二次封口" do
      provider = M116Provider.new
      config = M116Acc.config("{idle: {min_tokens: 1}, token: {threshold_tokens: 50}}")
      peer = "e7@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      M116Acc.with_gateway("e7", provider, config, soul: "人格" * 3000) do |env|
        M116Acc.send_message(env.gateway, peer, "e7-1", "hello one")
        trigger_id = M116Acc.unwrap(env.gateway.store.last_transcript_id(session)) + 1
        ::Log.capture("sebas.gateway", :warn) do |logs|
          M116Acc.send_message(env.gateway, peer, "e7-2", "trigger huge system")
          logs.check(:warn, /prefix still over threshold after seal/)
        end
        provider.compaction_requests.size.should eq(1)
        env.gateway.store.sealed_topic_segments(session, 10).size.should eq(1)
        open = M116Acc.unwrap(env.gateway.store.open_topic_segment(session))
        open.first_transcript_id.should eq(trigger_id)
        env.gateway.store.task_status?("turn:e7-2").should eq("done")
      end
    end

    it "热更新中途变更阈值：当前 turn 用判定快照完成，下一 turn 用新配置；非法热更新被拒" do
      low_yaml = M116Acc.config_yaml("{idle: {min_tokens: 1}, token: {threshold_tokens: 20}}")
      high_yaml = M116Acc.config_yaml("{idle: {min_tokens: 1}, token: {threshold_tokens: 100000}}")
      low = Platform::Config::Loader.from_content(low_yaml)
      provider = M116Provider.new
      peer = "hot@example.com"
      session = Agents.session_key("main", "test-acc", "email", peer)
      reload_results = [] of Hash(String, JSON::Any)
      M116Acc.with_gateway("hot-mid", provider, low, config_yaml: low_yaml) do |env|
        provider.on_compaction = -> do
          File.write(env.config_path, high_yaml)
          reload_results << env.gateway.trigger_reload
          nil
        end
        M116Acc.send_message(env.gateway, peer, "hot-1", "hello one")
        M116Acc.send_message(env.gateway, peer, "hot-2", "trigger with reload")
        env.gateway.store.task_status?("turn:hot-2").should eq("done")
        reload_results.size.should eq(1)
        reload_results.first["accepted"].as_bool.should be_true
        provider.compaction_requests.size.should eq(1)
        sealed = env.gateway.store.sealed_topic_segments(session, 10)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("token 摘要")

        M116Acc.send_message(env.gateway, peer, "hot-3", "next turn high threshold")
        env.gateway.store.task_status?("turn:hot-3").should eq("done")
        provider.compaction_requests.size.should eq(1)
        env.gateway.store.sealed_topic_segments(session, 10).size.should eq(1)

        File.write(env.config_path, "gateway:\n  compaction:\n    token:\n      ratio: 0\nagents:\n  main: { model: fake/chat }\n")
        bad = env.gateway.trigger_reload
        bad["accepted"].as_bool.should be_false
        bad["errors"].as_a.join("; ").should contain("compaction.token.ratio")
        M116Acc.send_message(env.gateway, peer, "hot-4", "invalid reload kept old config")
        provider.compaction_requests.size.should eq(1)
        env.gateway.store.sealed_topic_segments(session, 10).size.should eq(1)
      end
    end
  end
end
