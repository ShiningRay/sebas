require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../../src/admin/tui/client"
require "../../support/gateway_spec_helper"

# TUI 本地渠道 e2e（M6.5-WP4 #267；提案 tui-conversational-console.md §2/§3）。
# 走真实 gateway + IPC server：tui.input 经认证连接进入、校验后幂等落库入 bus，
# 由 bus 消费端按冻结的 session_key admission，最后落在对应会话的 transcript。
class TuiScriptedProvider < ::Sebas::Providers::Provider
  getter calls : Int32 = 0

  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls += 1
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

def tui_gateway_config : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\n" + <<-YAML
    channels:
      tui:
        accounts:
          - id: local
    agents:
      main:
        model: fake/chat
    bindings:
      - { channel: tui, account: local, peer: a, agent: main }
      - { channel: tui, account: local, peer: b, agent: main }
      - { channel: tui, account: local, peer: c, agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

def tui_input_payload(client_submission_id : String, session_key : String,
                      peer : String, content : String) : Hash(String, ::JSON::Any)
  {
    "client_submission_id" => ::JSON::Any.new(client_submission_id),
    "session_key"          => ::JSON::Any.new(session_key),
    "peer"                 => ::JSON::Any.new(peer),
    "content"              => ::JSON::Any.new(content),
  }
end

module Sebas
  describe "TUI 本地渠道（M6.5-WP4 #267）" do
    it "tui.input 触发 agent turn 并把 transcript 落在该会话" do
      dir = gateway_tmp_dir("tui-input")
      provider = TuiScriptedProvider.new("fake/chat", "tui reply")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_gateway_config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      session = "agent:main:local:tui:a"

      response = client.request("tui.input",
        tui_input_payload("a-1", session, "a", "hello tui").map { |k, v| {k, v} }.to_h)
      response = response.should_not be_nil
      response["ok"].as_bool.should be_true
      payload = response["payload"].as_h
      payload["event_id"].as_s.should eq("tui:a:a-1")
      payload["status"].as_s.should eq("pending")

      wait_for(10.seconds) { gateway.store.transcripts(session).any? { |row| row.content == "hello tui" } }
      gateway.store.transcripts(session).map(&.content).should contain "hello tui"
      wait_for(10.seconds) { gateway.store.tui_submission("tui:a:a-1").try(&.status) == "admitted" }
      gateway.store.tui_submission("tui:a:a-1").try(&.status).should eq("admitted")
      wait_for(10.seconds) { gateway.store.transcripts(session).any? { |row| row.content == "tui reply" } }
      provider.calls.should eq(1)
      client.close
      gateway.shutdown
    end

    it "同键重发不二次入 bus；换正文返回 client_submission_conflict" do
      dir = gateway_tmp_dir("tui-idempotent")
      provider = TuiScriptedProvider.new("fake/chat", "once")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_gateway_config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      session = "agent:main:local:tui:a"
      body = tui_input_payload("a-2", session, "a", "first body")

      first = client.request("tui.input", body).should_not be_nil
      first["ok"].as_bool.should be_true
      wait_for(10.seconds) { gateway.store.tui_submission("tui:a:a-2").try(&.status) == "admitted" }

      again = client.request("tui.input", body).should_not be_nil
      again["ok"].as_bool.should be_true
      again["payload"].as_h["status"].as_s.should eq("admitted")

      conflict = client.request("tui.input", tui_input_payload("a-2", session, "a", "different body")).should_not be_nil
      conflict["ok"].as_bool.should be_false
      conflict["error"].as_s.should contain "client_submission_conflict"

      # 找回：sessions.list 之外，客户端按 client_submission_id 查询终态
      lookup = client.request("tui.submissions.get",
        {"peer" => ::JSON::Any.new("a"), "client_submission_id" => ::JSON::Any.new("a-2")}).should_not be_nil
      lookup["ok"].as_bool.should be_true
      lookup["payload"].as_h["status"].as_s.should eq("admitted")

      wait_for(5.seconds) { provider.calls >= 1 }
      sleep 200.milliseconds
      provider.calls.should eq(1)
      # 「不二次入 bus」的硬证据：调度面只受理过一次该 event_id
      # （只看 provider.calls 不够——scheduler 自身的去重也会把它压到 1）
      gateway.store.session_input?("tui:a:a-2").should be_true
      input_rows = gateway.store.db.query_one(
        "SELECT COUNT(*) FROM session_inputs WHERE event_id = ?", "tui:a:a-2", as: Int64)
      input_rows.should eq(1)
      client.close
      gateway.shutdown
    end

    it "非 TUI 会话与 binding 不一致的 agent 段被拒绝，且不建提交记录" do
      dir = gateway_tmp_dir("tui-reject")
      provider = TuiScriptedProvider.new("fake/chat", "never")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_gateway_config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil

      email_session = client.request("tui.input",
        tui_input_payload("x-1", "agent:main:test-acc:email:a@example.com", "a", "x")).should_not be_nil
      email_session["ok"].as_bool.should be_false
      email_session["error"].as_s.should contain "requires the selected tui session"

      wrong_agent = client.request("tui.input",
        tui_input_payload("x-2", "agent:other:local:tui:a", "a", "x")).should_not be_nil
      wrong_agent["ok"].as_bool.should be_false
      wrong_agent["error"].as_s.should contain "requires the selected tui session"

      gateway.store.tui_submission("tui:a:x-1").should be_nil
      gateway.store.tui_submission("tui:a:x-2").should be_nil
      client.close
      gateway.shutdown
    end

    it "bus 消费按冻结的 session_key admission，不按当前 binding 重新路由" do
      dir = gateway_tmp_dir("tui-frozen")
      provider = TuiScriptedProvider.new("fake/chat", "frozen reply")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_gateway_config, dir) { |_agent, _key| provider }
      gateway.run
      # 模拟「校验通过 → binding 热换 → bus 消费」：提交记录里的 peer 是 c，
      # 但冻结的 session_key 指向 b 的会话；事件上的 peer 段故意与记录不一致。
      # 消费端若按事件 peer 重新解析 binding，消息会落到 c 的会话——故这是一个
      # 能真正证伪「重新路由」的构造。
      session = "agent:main:local:tui:b"
      gateway.store.create_tui_submission("c", "hot-1", session, "frozen body", "tui:c:hot-1").should be_true
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "tui:c:hot-1", "tui", "local", "c", "frozen body", "hot-1"
      ))
      wait_for(10.seconds) { gateway.store.transcripts(session).any? { |row| row.content == "frozen body" } }
      gateway.store.transcripts(session).map(&.content).should contain "frozen body"
      gateway.store.transcripts("agent:main:local:tui:c").should be_empty
      wait_for(10.seconds) { gateway.store.tui_submission("tui:c:hot-1").try(&.status) == "admitted" }
      gateway.shutdown
    end

    it "启动重放：进程重启后 pending 提交被重投并转 admitted" do
      dir = gateway_tmp_dir("tui-replay")
      provider = TuiScriptedProvider.new("fake/chat", "replayed reply")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_gateway_config, dir) { |_agent, _key| provider }
      session = "agent:main:local:tui:a"
      # 在 run 之前留下 pending 记录（等价于「已入 bus 前崩溃」）
      gateway.store.create_tui_submission("a", "r-1", session, "replayed body", "tui:a:r-1").should be_true
      gateway.run
      wait_for(10.seconds) { gateway.store.transcripts(session).any? { |row| row.content == "replayed body" } }
      gateway.store.transcripts(session).map(&.content).should contain "replayed body"
      wait_for(10.seconds) { gateway.store.tui_submission("tui:a:r-1").try(&.status) == "admitted" }
      gateway.store.tui_submission("tui:a:r-1").try(&.status).should eq("admitted")
      gateway.shutdown
    end

    it "无法安全重放的记录转 recovery_required 并发 rejected 终态" do
      dir = gateway_tmp_dir("tui-recovery")
      provider = TuiScriptedProvider.new("fake/chat", "unused")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_gateway_config, dir) { |_agent, _key| provider }
      gateway.run
      events = gateway.ipc.tap.register("tui-recovery-spec")
      # 损坏记录：session_key 不是五段 TUI 会话键
      gateway.store.create_tui_submission("a", "bad-1", "not-a-tui-session", "broken", "tui:a:bad-1").should be_true
      gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
        "tui:a:bad-1", "tui", "local", "a", "broken", "bad-1"
      ))
      wait_for(10.seconds) { gateway.store.tui_submission("tui:a:bad-1").try(&.status) == "recovery_required" }
      gateway.store.tui_submission("tui:a:bad-1").try(&.status).should eq("recovery_required")
      provider.calls.should eq(0)

      rejected = nil.as(String?)
      wait_for(5.seconds) do
        select
        when line = events.receive
          payload = JSON.parse(line)
          if payload["type"]?.try(&.as_s?) == "event.tui.admission" &&
             payload["payload"].as_h["status"].as_s == "rejected"
            rejected = line
            true
          else
            false
          end
        when timeout 50.milliseconds
          false
        end
      end
      frame = JSON.parse(rejected.should_not be_nil)
      frame["payload"].as_h["reason"].as_s.should eq("recovery_required")
      gateway.ipc.tap.unregister("tui-recovery-spec")
      gateway.shutdown
    end

    it "sessions.ensure 预登记空历史会话：可列出、不写 transcript、不触发 turn" do
      dir = gateway_tmp_dir("tui-ensure")
      provider = TuiScriptedProvider.new("fake/chat", "unused")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_gateway_config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      session = "agent:main:local:tui:c"

      ensured = client.request("sessions.ensure", {"session_key" => ::JSON::Any.new(session)}).should_not be_nil
      ensured["ok"].as_bool.should be_true
      ensured["payload"].as_h["status"].as_s.should eq("active")

      listed = client.request("sessions.list").should_not be_nil
      listed["payload"].as_h["sessions"].as_a.map(&.as_s).should contain session
      gateway.store.transcripts(session).should be_empty
      provider.calls.should eq(0)

      rejected = client.request("sessions.ensure",
        {"session_key" => ::JSON::Any.new("agent:main:test-acc:email:a@example.com")}).should_not be_nil
      rejected["ok"].as_bool.should be_false
      rejected["error"].as_s.should contain "requires a tui session"
      client.close
      gateway.shutdown
    end

    it "agent 出站经 TUI 适配器推 tui.output 事件" do
      dir = gateway_tmp_dir("tui-output")
      provider = TuiScriptedProvider.new("fake/chat", "outbound reply")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_gateway_config, dir) { |_agent, _key| provider }
      gateway.run
      events = gateway.ipc.tap.register("tui-output-spec")
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      session = "agent:main:local:tui:c"
      client.request("tui.input", tui_input_payload("c-1", session, "c", "hello output")).should_not be_nil

      received = nil.as(String?)
      wait_for(10.seconds) do
        select
        when line = events.receive
          payload = JSON.parse(line)
          if payload["type"]?.try(&.as_s?) == "event.tui.output"
            received = line
            true
          else
            false
          end
        when timeout 50.milliseconds
          false
        end
      end
      line = received.should_not be_nil
      frame = JSON.parse(line)
      frame["payload"].as_h["peer"].as_s.should eq("c")
      frame["payload"].as_h["content"].as_s.should eq("outbound reply")
      gateway.ipc.tap.unregister("tui-output-spec")
      client.close
      gateway.shutdown
    end
  end

  # M7.3-WP0 #571：零配置默认化——不声明 channels.tui、不写 binding 也须可用。
  describe "TUI 零配置默认化（M7.3-WP0 #571）" do
    it "无 channels.tui、无 binding 时 tui.input 仍可用并落 transcript" do
      dir = gateway_tmp_dir("tui-zero-config")
      yaml = gw_random_port_yaml + "\n" + <<-YAML
        agents:
          main:
            model: fake/chat
        YAML
      config = ::Sebas::Platform::Config::Loader.from_content(yaml)
      provider = TuiScriptedProvider.new("fake/chat", "zero-config reply")
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil
      session = "agent:main:local:tui:operator"

      response = client.request("tui.input",
        tui_input_payload("z-1", session, "operator", "hello zero").map { |k, v| {k, v} }.to_h)
      response = response.should_not be_nil
      response["ok"].as_bool.should be_true

      wait_for(10.seconds) { gateway.store.transcripts(session).any? { |row| row.content == "hello zero" } }
      wait_for(10.seconds) { gateway.store.tui_submission("tui:operator:z-1").try(&.status) == "admitted" }
      gateway.store.tui_submission("tui:operator:z-1").try(&.status).should eq("admitted")
      client.close
      gateway.shutdown
    end

    it "不属于配置的 agent 段被拒绝，且不建提交记录" do
      dir = gateway_tmp_dir("tui-zero-ghost")
      yaml = gw_random_port_yaml + "\n" + <<-YAML
        agents:
          main:
            model: fake/chat
        YAML
      config = ::Sebas::Platform::Config::Loader.from_content(yaml)
      provider = TuiScriptedProvider.new("fake/chat", "never")
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) { |_agent, _key| provider }
      gateway.run
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      client.handshake.should_not be_nil

      response = client.request("tui.input",
        tui_input_payload("z-2", "agent:ghost:local:tui:operator", "operator", "x").map { |k, v| {k, v} }.to_h)
      response = response.should_not be_nil
      response["ok"].as_bool.should be_false
      response["error"].as_s.should contain "requires the selected tui session"
      gateway.store.tui_submission("tui:operator:z-2").should be_nil
      client.close
      gateway.shutdown
    end
  end
end
