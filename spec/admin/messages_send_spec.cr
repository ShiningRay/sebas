# spec-external-ok: messages.send 命令服务用例（M12.5-WP4 #1058；本地临时
# SQLite，无外部网络）。admission 走 stub 回调，Gateway 链路见
# gateway_cli_messages_spec；幂等/审计/错误矩阵逐条对齐 spec 09。
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/admin/service/messages"
require "../../src/platform/store/store"
require "../../src/platform/config/reload"

private def msg_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-messages-send", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def msg_config(agent_ids : Array(String)) : ::Sebas::Platform::Config::Config
  yaml = String.build do |io|
    io << "agents:\n"
    agent_ids.each do |id|
      io << "  " << id << ":\n    model: fake/" << id << "\n"
    end
    io << "gateway:\n  ipc: { port: 0 }\n  http: { port: 0 }\n"
  end
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

private def str(value : String) : JSON::Any
  JSON::Any.new(value)
end

module Sebas
  describe "messages.send 命令服务（M12.5-WP4 #1058）" do
    it "注册/路由/token 权威/未注入 501；cli 入保留注入集合且 notice 等仍不可注入" do
      Admin::Service::Commands.known?("messages.send").should be_true
      Admin::Service::Commands.auth_required?("messages.send").should be_true
      Admin::Service::Commands::REGISTRY.route_table["messages.send"].should eq(
        ["POST", "/api/v1/messages.send"])

      dir = msg_dir("register")
      store = Platform::Store::Store.new(dir / "sebas.db")
      begin
        unwired = Admin::Service::Commands.new(store, dir)
        result = unwired.call("messages.send", {"agent_id" => str("main"), "text" => str("hi")}).should_not be_nil
        result.status.should eq(501)
        result.error.to_s.should contain("not wired")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end

      ::Sebas::Sessions::Scheduling.injectable_source?("cli").should be_true
      ::Sebas::Sessions::Scheduling.reserved_source?("cli").should be_true
      ::Sebas::Sessions::Scheduling::RESERVED_SOURCES.should contain("notice")
      ::Sebas::Sessions::Scheduling.injectable_source?("notice").should be_false
      ::Sebas::Sessions::Scheduling.injectable_source?("webhook").should be_false
      ::Sebas::Sessions::Scheduling.injectable_source?("collaboration").should be_false
    end

    it "参数闭集与错误矩阵：未知字段/缺参/格式/超长/内部会话键/未知 agent（400/404，不触发 admission）" do
      dir = msg_dir("matrix")
      store = Platform::Store::Store.new(dir / "sebas.db")
      previous = Platform::Config::CURRENT.get
      begin
        Platform::Config::CURRENT.set(msg_config(["main"]))
        calls = 0
        service = Admin::Service::MessagesService.new(store, ->(_s : String, _a : String, _e : String, _p : String, _d : Bool) do
          calls += 1
          Admin::Service::MessagesService::AdmitOutcome::Accepted
        end)
        commands = Admin::Service::Commands.new(store, dir)
        commands.messages_service = service

        bad_cases = [
          {"text" => str("hi")},                                                                                    # 缺 agent_id
          {"agent_id" => str("main")},                                                                              # 缺 text
          {"agent_id" => str("main"), "text" => str("hi"), "extra" => str("x")},                                    # 未知字段
          {"agent_id" => str("Bad Id"), "text" => str("hi")},                                                       # 格式错
          {"agent_id" => str("-main"), "text" => str("hi")},                                                        # 格式错
          {"agent_id" => str("a" * 65), "text" => str("hi")},                                                       # 超长
          {"agent_id" => JSON::Any.new(5_i64), "text" => str("hi")},                                                # 类型错
          {"agent_id" => str("main"), "text" => str("")},                                                           # 空正文
          {"agent_id" => str("main"), "text" => str("   ")},                                                        # 纯空白
          {"agent_id" => str("main"), "text" => JSON::Any.new(7_i64)},                                              # 类型错
          {"agent_id" => str("main"), "text" => str("x" * 32_769)},                                                 # 超 32768 字节
          {"agent_id" => str("main"), "text" => str("hi"), "session_key" => str("main:internal:cli:local")},        # 非五段
          {"agent_id" => str("main"), "text" => str("hi"), "session_key" => str("agent:other:internal:cli:local")}, # 二段≠agent_id
          {"agent_id" => str("main"), "text" => str("hi"), "session_key" => str("agent:main:internal:notice:sys")}, # 内部 kind
          {"agent_id" => str("main"), "text" => str("hi"), "session_key" => str("agent:main:hooks:email:x")},       # hooks 账号
          {"agent_id" => str("main"), "text" => str("hi"), "session_key" => str("agent::internal:cli:local")},      # 空段
          {"agent_id" => str("main"), "text" => str("hi"), "idempotency_key" => str("   ")},                        # 空白键
          {"agent_id" => str("main"), "text" => str("hi"), "idempotency_key" => str("k" * 129)},                    # 超长键
        ]
        bad_cases.each do |params|
          result = commands.call("messages.send", params).should_not be_nil
          result.status.should eq(400), "expected 400 for #{params}"
          result.code.should eq("invalid_request")
        end
        result = commands.call("messages.send", {"agent_id" => str("ghost"), "text" => str("hi")}).should_not be_nil
        result.status.should eq(404)
        result.code.should eq("not_found")
        calls.should eq(0)
      ensure
        Platform::Config::CURRENT.set(previous)
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "admission 裁决映射与 canonical payload：accepted ACK/409/404/default_key/payload 形状" do
      dir = msg_dir("admit")
      store = Platform::Store::Store.new(dir / "sebas.db")
      previous = Platform::Config::CURRENT.get
      begin
        Platform::Config::CURRENT.set(msg_config(["main"]))
        seen = {} of String => Array(String)
        outcome_stack = [Admin::Service::MessagesService::AdmitOutcome::Accepted]
        service = Admin::Service::MessagesService.new(store, ->(session_key : String, agent_id : String, event_id : String, payload_json : String, default_key : Bool) do
          seen["session"] ||= [session_key]
          seen["agent"] ||= [agent_id]
          seen["event"] ||= [event_id]
          seen["payload"] ||= [payload_json]
          seen["default"] ||= [default_key.to_s]
          outcome_stack.shift
        end)
        commands = Admin::Service::Commands.new(store, dir)
        commands.messages_service = service

        result = commands.call("messages.send", {"agent_id" => str("main"), "text" => str("  hi  ")}).should_not be_nil
        result.status.should eq(200)
        payload = result.payload.should_not be_nil
        intent_id = payload["intent_id"].as_s
        intent_id.should start_with("cli:main:")
        payload["status"].as_s.should eq("accepted")
        payload["session_key"].as_s.should eq("agent:main:internal:cli:local")
        seen_session = seen["session"].should_not be_nil
        seen_session.first.should eq("agent:main:internal:cli:local")
        seen_agent = seen["agent"].should_not be_nil
        seen_agent.first.should eq("main")
        seen_event = seen["event"].should_not be_nil
        seen_event.first.should eq(intent_id)
        seen_default = seen["default"].should_not be_nil
        seen_default.first.should eq("true")
        seen_payload = seen["payload"].should_not be_nil
        message = ::Sebas::Platform::Bus::InboundMessage.from_json(seen_payload.first)
        message.channel_type.should eq("cli")
        message.account_id.should eq("internal")
        message.peer.should eq("local")
        message.content.should eq("  hi  ") # 原样保留，不 trim
        message_source = message.source.should_not be_nil
        message_source.sender_id.should eq("cli")

        outcome_stack << Admin::Service::MessagesService::AdmitOutcome::Rejected
        rejected = commands.call("messages.send", {"agent_id" => str("main"), "text" => str("hi")}).should_not be_nil
        rejected.status.should eq(409)
        rejected.code.should eq("conflict")
        outcome_stack << Admin::Service::MessagesService::AdmitOutcome::Archived
        archived = commands.call("messages.send", {"agent_id" => str("main"), "text" => str("hi")}).should_not be_nil
        archived.status.should eq(409)
        outcome_stack << Admin::Service::MessagesService::AdmitOutcome::NoSession
        explicit = commands.call("messages.send", {"agent_id" => str("main"), "text" => str("hi"),
                                                   "session_key" => str("agent:main:acc1:email:peer1")}).should_not be_nil
        explicit.status.should eq(404)
        explicit.code.should eq("not_found")
      ensure
        Platform::Config::CURRENT.set(previous)
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "幂等 Q4=A：同键同 payload 同 intent 不重复 admission；异 payload 409；缺键不补键；审计闭集无正文" do
      dir = msg_dir("idem")
      store = Platform::Store::Store.new(dir / "sebas.db")
      previous = Platform::Config::CURRENT.get
      begin
        Platform::Config::CURRENT.set(msg_config(["main"]))
        admits = 0
        service = Admin::Service::MessagesService.new(store, ->(_s : String, _a : String, _e : String, _p : String, _d : Bool) do
          admits += 1
          Admin::Service::MessagesService::AdmitOutcome::Accepted
        end)
        commands = Admin::Service::Commands.new(store, dir)
        commands.messages_service = service

        first = commands.call("messages.send", {"agent_id" => str("main"), "text" => str("hello"),
                                                "idempotency_key" => str("k1")}).should_not be_nil
        first.status.should eq(200)
        first_payload = first.payload.should_not be_nil
        first_id = first_payload["intent_id"].as_s
        admits.should eq(1)

        duplicate = commands.call("messages.send", {"agent_id" => str("main"), "text" => str("hello"),
                                                    "idempotency_key" => str("k1")}).should_not be_nil
        duplicate.status.should eq(200)
        duplicate_payload = duplicate.payload.should_not be_nil
        duplicate_payload["intent_id"].as_s.should eq(first_id)
        duplicate_payload["status"].as_s.should eq("duplicate")
        admits.should eq(1) # 命中不重复 admission/投递

        conflict = commands.call("messages.send", {"agent_id" => str("main"), "text" => str("changed"),
                                                   "idempotency_key" => str("k1")}).should_not be_nil
        conflict.status.should eq(409)
        conflict.code.should eq("conflict")
        admits.should eq(1)

        second = commands.call("messages.send", {"agent_id" => str("main"), "text" => str("hello"),
                                                 "idempotency_key" => str("k2")}).should_not be_nil
        second_payload = second.payload.should_not be_nil
        second_payload["intent_id"].as_s.should_not eq(first_id)
        admits.should eq(2)

        keyless = commands.call("messages.send", {"agent_id" => str("main"), "text" => str("hello")}).should_not be_nil
        keyless_payload = keyless.payload.should_not be_nil
        keyless_payload["intent_id"].as_s.should_not eq(first_id)
        admits.should eq(3)

        # 命令层账本闭集（run_id=message:<intent_id>），accepted 两条 + duplicate 一条；无正文
        rows = store.ledger_replay("message:#{first_id}")
        rows.size.should eq(2)
        rows.first.kind.should eq("messages.send")
        payload = JSON.parse(rows.first.payload)
        payload["agent_id"].as_s.should eq("main")
        payload["session_key"].as_s.should eq("agent:main:internal:cli:local")
        payload["source"].as_s.should eq("cli")
        payload["sender"].as_s.should eq("cli")
        payload["intent_id"].as_s.should eq(first_id)
        payload["status"].as_s.should eq("accepted")
        rows[1].payload.should contain("duplicate")
        rows[1].payload.should_not contain("hello")
        rows.first.payload.should_not contain("hello")
        # 幂等命中不再写 admission.inject（由 inject_cli 写 accepted 首条）
      ensure
        Platform::Config::CURRENT.set(previous)
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
