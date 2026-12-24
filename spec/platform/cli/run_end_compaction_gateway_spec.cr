require "spec"
require "file_utils"
require "http/client"
require "log/spec"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"

# 该 spec 通过 Gateway 的隔离实例验证 M11.7-WP2 #1213 的 run 终态封口装配与
# 端到端行为（子项 B：E1–E8、E13–E17 的核心路径与故障注入）。
def rge_config(idle_min_tokens : Int32 = 1,
               scribe_min_tokens : Int32 = 1,
               token_enabled : Bool = false,
               scribe_enabled : Bool = true) : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\n" + <<-YAML
    channels:
      email:
        accounts:
          - id: test-acc
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: me@example.com, password: p }
    agents:
      main:
        model: fake/chat
        compaction:
          idle: {min_tokens: #{idle_min_tokens}}
          token: {enabled: #{token_enabled}}
      scribe:
        model: fake/chat
        compaction:
          idle: {enabled: #{scribe_enabled}, min_tokens: #{scribe_min_tokens}}
          token: {enabled: #{token_enabled}}
    bindings:
      - { channel: email, account: test-acc, peer: "*", agent: main }
      - { channel: email, account: test-acc, peer: "*", agent: scribe }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

class RgeProvider < ::Sebas::Providers::Provider
  getter compaction_requests = [] of Array(::Sebas::Providers::Message)
  getter fork_requests = 0
  property? fail_compaction = false
  property summary = "rge 终态摘要"

  def initialize
    super("fake/chat")
    @mutex = Mutex.new
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @mutex.synchronize do
      if messages.first?.try(&.content).to_s.includes?("你是会话压缩器")
        @compaction_requests << messages
        if @fail_compaction
          ::Sebas::Providers::Completion.error("compactor down")
        else
          ::Sebas::Providers::Completion.new(@summary, nil)
        end
      else
        @fork_requests += 1
        ::Sebas::Providers::Completion.new("fork member done", nil)
      end
    end
  end
end

module RgeConfigGuard
  class_property previous : ::Sebas::Platform::Config::Config? = nil
end

def rge_write_workflow(dir : Path, id : String, action : String,
                       agent : String? = nil, compaction : String? = nil) : Nil
  FileUtils.mkdir_p(dir / "workflows")
  agent_line = agent ? "agent: #{agent}\n" : ""
  compaction_line = compaction ? "compaction:\n  seal_on_run_end: #{compaction}\n" : ""
  args = case action
         when "fork"
           "    args:\n      task: \"summarize\"\n      count: 1\n      mode: allSettled\n      deadline: 60\n"
         else
           "    args: { key: \"rge-key\", body: \"rge-body\" }\n"
         end
  File.write(dir / "workflows" / "#{id}.yaml", <<-YAML)
    id: #{id}
    enabled: true
    trigger:
      type: cron
      schedule: "0 9 * * *"
    #{agent_line}#{compaction_line}actions:
      - id: a0
        tool: #{action}
    #{args}
    YAML
end

def rge_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                provider : RgeProvider) : ::Sebas::Platform::CLI::Gateway
  ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
    provider.as(::Sebas::Providers::Provider)
  end
end

module Sebas
  describe "run 终态封口 gateway 装配（M11.7-WP2 #1213，契约 §6）" do
    before_each do
      RgeConfigGuard.previous = ::Sebas::Platform::Config::CURRENT.get
    end

    after_each do
      if previous = RgeConfigGuard.previous
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "E1/E5 cron 带 fork 的 run done 后封口出摘要，会话 dormant、无 open 段" do
      dir = gateway_tmp_dir("rge-e1")
      rge_write_workflow(dir, "rge-e1", "fork")
      provider = RgeProvider.new
      gateway = rge_gateway(rge_config(1), dir, provider)
      session = "agent:main:engine:orchestration"
      begin
        wf = gateway.engine.workflows["rge-e1"]
        wf.should_not be_nil
        run_id = nil
        ::Log.capture("sebas.gateway", :info) do |logs|
          run_id = gateway.engine.start(wf, "evt-rge-e1")
          run_id.should_not be_nil
          wait_for(10.seconds) do
            !gateway.store.sealed_topic_segments(session, 5).empty?
          end.should be_true
          sleep 30.milliseconds
          logs.check(:info, /run-end compaction evaluated run=run:rge-e1:evt-rge-e1 .*result=sealed segment=seg/)
        end
        gateway.store.task_status?(run_id.to_s).should eq("done")
        provider.compaction_requests.size.should eq(1)
        sealed = gateway.store.sealed_topic_segments(session, 5)
        sealed.size.should eq(1)
        sealed.first.status.should eq("sealed")
        sealed.first.summary_text.should eq("rge 终态摘要")
        sealed.first.summary_tokens.should_not be_nil
        gateway.store.open_topic_segment(session).should be_nil
        row = gateway.lifecycle_store.get(session)
        row.should_not be_nil
        row.try(&.status).should eq("dormant")
        row.try(&.agent_id).should eq("main")
        row.try(&.kind).should eq("user")
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E4 小段：min_tokens 高于估算时不调压缩器，直接封口且摘要为空" do
      dir = gateway_tmp_dir("rge-e4")
      rge_write_workflow(dir, "rge-e4", "fork")
      provider = RgeProvider.new
      gateway = rge_gateway(rge_config(100_000), dir, provider)
      session = "agent:main:engine:orchestration"
      begin
        wf = gateway.engine.workflows["rge-e4"]
        wf.should_not be_nil
        run_id = gateway.engine.start(wf, "evt-rge-e4")
        run_id.should_not be_nil
        wait_for(10.seconds) { !gateway.store.sealed_topic_segments(session, 5).empty? }.should be_true
        gateway.store.task_status?(run_id.to_s).should eq("done")
        provider.compaction_requests.should be_empty
        sealed = gateway.store.sealed_topic_segments(session, 5)
        sealed.size.should eq(1)
        sealed.first.summary_text.should be_nil
        sealed.first.summary_tokens.should be_nil
        sealed.first.last_transcript_id.should eq(gateway.store.last_transcript_id(session))
        gateway.store.open_topic_segment(session).should be_nil
        gateway.lifecycle_store.get(session).try(&.status).should eq("dormant")
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E6/E7 空段跳过保持 open；后续有写入的 run 写进同一段并逐 run 封口" do
      dir = gateway_tmp_dir("rge-e6")
      rge_write_workflow(dir, "rge-empty", "memory.save")
      rge_write_workflow(dir, "rge-write", "fork")
      provider = RgeProvider.new
      gateway = rge_gateway(rge_config(1), dir, provider)
      session = "agent:main:engine:orchestration"
      begin
        empty_wf = gateway.engine.workflows["rge-empty"]
        write_wf = gateway.engine.workflows["rge-write"]
        empty_wf.should_not be_nil
        write_wf.should_not be_nil

        empty_run = gateway.engine.start(empty_wf, "evt-empty-1")
        empty_run.should_not be_nil
        wait_for(5.seconds) { gateway.store.task_status?(empty_run.to_s) == "done" }.should be_true
        open_after_empty = gateway.store.open_topic_segment(session)
        open_after_empty.should_not be_nil
        gateway.store.sealed_topic_segments(session, 5).should be_empty
        provider.compaction_requests.should be_empty
        gateway.lifecycle_store.get(session).try(&.status).should eq("active")

        write_run = gateway.engine.start(write_wf, "evt-write-1")
        write_run.should_not be_nil
        wait_for(10.seconds) { !gateway.store.sealed_topic_segments(session, 5).empty? }.should be_true
        gateway.store.task_status?(write_run.to_s).should eq("done")
        sealed1 = gateway.store.sealed_topic_segments(session, 5)
        sealed1.size.should eq(1)
        sealed1.first.segment_id.should eq(open_after_empty.try(&.segment_id))
        sealed1.first.first_transcript_id.should eq(open_after_empty.try(&.first_transcript_id))
        first_last = sealed1.first.last_transcript_id

        write_run2 = gateway.engine.start(write_wf, "evt-write-2")
        write_run2.should_not be_nil
        wait_for(10.seconds) { gateway.store.sealed_topic_segments(session, 5).size >= 2 }.should be_true
        gateway.store.task_status?(write_run2.to_s).should eq("done")
        write_run3 = gateway.engine.start(write_wf, "evt-write-3")
        write_run3.should_not be_nil
        wait_for(10.seconds) { gateway.store.sealed_topic_segments(session, 5).size >= 3 }.should be_true
        gateway.store.task_status?(write_run3.to_s).should eq("done")

        sealed_all = gateway.store.sealed_topic_segments(session, 10)
        sealed_all.size.should eq(3)
        ordered = sealed_all.sort_by(&.seq)
        last_ids = ordered.map(&.last_transcript_id)
        last_ids.uniq!
        last_ids.size.should eq(3)
        ordered.first.last_transcript_id.should eq(first_last)
        ordered.each do |segment|
          rows = gateway.store.transcripts(session, segment.first_transcript_id - 1)
            .select { |row| row.id <= segment.last_transcript_id }
          rows.size.should eq(1)
          rows.first.content.should contain("join.report")
        end
        (1...ordered.size).each do |i|
          ordered[i].first_transcript_id.should eq(ordered[i - 1].last_transcript_id + 1)
        end
        gateway.store.open_topic_segment(session).should be_nil
        gateway.lifecycle_store.get(session).try(&.status).should eq("dormant")
        provider.compaction_requests.size.should eq(3)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E15 压缩器失败：run 仍 done，段保持 open、无摘要，错误只记 warn" do
      dir = gateway_tmp_dir("rge-e15")
      rge_write_workflow(dir, "rge-e15", "fork")
      provider = RgeProvider.new
      provider.fail_compaction = true
      gateway = rge_gateway(rge_config(1), dir, provider)
      session = "agent:main:engine:orchestration"
      begin
        wf = gateway.engine.workflows["rge-e15"]
        wf.should_not be_nil
        run_id = gateway.engine.start(wf, "evt-rge-e15")
        run_id.should_not be_nil
        ::Log.capture("sebas.gateway", :warn) do |logs|
          wait_for(10.seconds) { provider.compaction_requests.size == 1 }.should be_true
          wait_for(5.seconds) { gateway.store.task_status?(run_id.to_s) == "done" }.should be_true
          sleep 30.milliseconds
          logs.check(:warn, /run-end compaction evaluated run=run:rge-e15:evt-rge-e15 .*result=failed/)
        end
        gateway.store.task_status?(run_id.to_s).should eq("done")
        gateway.store.sealed_topic_segments(session, 5).should be_empty
        gateway.store.open_topic_segment(session).should_not be_nil
        gateway.lifecycle_store.get(session).try(&.status).should eq("active")
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E10 webhook agent 非 main：hook 会话登记 agent_id 为 workflow agent" do
      previous_token = ENV["SEBAS_HTTP_TOKEN"]?
      ENV["SEBAS_HTTP_TOKEN"] = "rge-token"
      dir = gateway_tmp_dir("rge-e10")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "rge-hook.yaml", <<-YAML)
        id: rge-hook
        enabled: true
        agent: scribe
        trigger:
          type: webhook
          source: rge-hook
        actions:
          - id: a0
            tool: fork
            args:
              task: "summarize"
              count: 1
              mode: allSettled
              deadline: 60
        YAML
      provider = RgeProvider.new
      gateway = rge_gateway(rge_config(1, 1), dir, provider)
      begin
        gateway.run
        base = "http://127.0.0.1:#{gateway.http.port}"
        response = HTTP::Client.post("#{base}/hooks/rge-hook", headers: HTTP::Headers{
          "Authorization" => "Bearer rge-token",
        }, body: "{}")
        response.status_code.should eq(202)
        hook_session = "agent:scribe:hooks:webhook:rge-hook"
        wait_for(10.seconds) do
          !gateway.store.sealed_topic_segments(hook_session, 5).empty?
        end.should be_true
        row = gateway.lifecycle_store.get(hook_session)
        row.should_not be_nil
        row.try(&.agent_id).should eq("scribe")
        row.try(&.kind).should eq("user")
        sealed = gateway.store.sealed_topic_segments(hook_session, 5)
        sealed.size.should eq(1)
        sealed.first.summary_text.should eq("rge 终态摘要")
        settings = ::Sebas::Sessions::Compaction::Settings.resolve(
          rge_config(1, 1), row.try(&.agent_id).to_s)
        settings.enabled.should be_true
        ::Sebas::Sessions::Compaction::LLMCompactor.agent_of(hook_session).should eq("scribe")
      ensure
        gateway.shutdown
        ENV["SEBAS_HTTP_TOKEN"] = previous_token if previous_token
        ENV.delete("SEBAS_HTTP_TOKEN") unless previous_token
        FileUtils.rm_rf(dir)
      end
    end

    it "E11 workflow 关闭开关：不登记、不封口，日志记 not_applicable" do
      dir = gateway_tmp_dir("rge-e11")
      rge_write_workflow(dir, "rge-e11", "fork", compaction: "false")
      provider = RgeProvider.new
      gateway = rge_gateway(rge_config(1), dir, provider)
      session = "agent:main:engine:orchestration"
      begin
        wf = gateway.engine.workflows["rge-e11"]
        wf.should_not be_nil
        run_id = nil
        ::Log.capture("sebas.gateway", :info) do |logs|
          run_id = gateway.engine.start(wf, "evt-rge-e11")
          run_id.should_not be_nil
          wait_for(10.seconds) { gateway.store.task_status?(run_id.to_s) == "done" }.should be_true
          sleep 30.milliseconds
          logs.check(:info, /run-end compaction evaluated run=run:rge-e11:evt-rge-e11 .*result=not_applicable/)
        end
        gateway.store.sealed_topic_segments(session, 5).should be_empty
        gateway.store.open_topic_segment(session).should be_nil
        gateway.lifecycle_store.get(session).should be_nil
        provider.compaction_requests.should be_empty
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E12 agent 级 compaction enabled=false：不登记、不封口，日志记 not_applicable" do
      dir = gateway_tmp_dir("rge-e12")
      rge_write_workflow(dir, "rge-e12", "fork", agent: "scribe")
      provider = RgeProvider.new
      gateway = rge_gateway(rge_config(1, 1, scribe_enabled: false), dir, provider)
      session = "agent:scribe:engine:orchestration"
      begin
        wf = gateway.engine.workflows["rge-e12"]
        wf.should_not be_nil
        run_id = nil
        ::Log.capture("sebas.gateway", :info) do |logs|
          run_id = gateway.engine.start(wf, "evt-rge-e12")
          run_id.should_not be_nil
          wait_for(10.seconds) { gateway.store.task_status?(run_id.to_s) == "done" }.should be_true
          sleep 30.milliseconds
          logs.check(:info, /run-end compaction evaluated run=run:rge-e12:evt-rge-e12 .*result=not_applicable/)
        end
        gateway.store.sealed_topic_segments(session, 5).should be_empty
        gateway.store.open_topic_segment(session).should be_nil
        gateway.lifecycle_store.get(session).should be_nil
        provider.compaction_requests.should be_empty
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E13 显式传对话会话键：不登记、终态不封口，原 open 段保持不变" do
      dir = gateway_tmp_dir("rge-e13")
      rge_write_workflow(dir, "rge-e13", "memory.save")
      provider = RgeProvider.new
      gateway = rge_gateway(rge_config(1), dir, provider)
      convo = "agent:main:email:test-acc:peer@example.com"
      begin
        gateway.lifecycle_store.touch(convo, "main", "user")
        gateway.store.append_transcript(convo, "user", "existing conversation row")
        original_open = gateway.store.open_topic_segment(convo)
        original_open.should_not be_nil
        original_segment_id = original_open.try(&.segment_id)
        wf = gateway.engine.workflows["rge-e13"]
        wf.should_not be_nil
        run_id = gateway.engine.start(wf, "evt-rge-e13", ctx_session: convo)
        run_id.should_not be_nil
        wait_for(10.seconds) { gateway.store.task_status?(run_id.to_s) == "done" }.should be_true
        gateway.store.open_topic_segment(convo).try(&.segment_id).should eq(original_segment_id)
        gateway.store.sealed_topic_segments(convo, 5).should be_empty
        gateway.lifecycle_store.get(convo).try(&.status).should eq("active")
        provider.compaction_requests.should be_empty
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "E14 重放 run 各自封口：replay 到达终态再封一次" do
      dir = gateway_tmp_dir("rge-e14")
      rge_write_workflow(dir, "rge-e14", "fork")
      provider = RgeProvider.new
      gateway = rge_gateway(rge_config(1), dir, provider)
      session = "agent:main:engine:orchestration"
      begin
        wf = gateway.engine.workflows["rge-e14"]
        wf.should_not be_nil
        replay_id = gateway.engine.replay(wf, "run:rge-e14:evt-rge-e14:replay:1",
          "run:rge-e14:evt-rge-e14", 1, "evt-rge-e14")
        replay_id.should_not be_nil
        wait_for(10.seconds) { !gateway.store.sealed_topic_segments(session, 5).empty? }.should be_true
        gateway.store.task_status?(replay_id.to_s).should eq("done")
        gateway.store.sealed_topic_segments(session, 5).size.should eq(1)
        provider.compaction_requests.size.should eq(1)
        gateway.lifecycle_store.get(session).should_not be_nil
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end
  end
end
