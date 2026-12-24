# spec-external-ok: 仅在临时目录与临时 SQLite 中用脚本化 provider 验证记忆巩固，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../src/agents/memory/consolidator"
require "../../src/platform/config/loader"
require "../../src/platform/config/reload"
require "../../src/platform/store/store"
require "../../src/sessions/lifecycle/lifecycle"

class MemoryConsolidatorProvider < ::Sebas::Providers::Provider
  getter calls : Array(Array(::Sebas::Providers::Message)) = [] of Array(::Sebas::Providers::Message)
  property responder : Proc(Array(::Sebas::Providers::Message), ::Sebas::Providers::Completion)

  def initialize(&responder : Array(::Sebas::Providers::Message) -> ::Sebas::Providers::Completion)
    super("fake/memory-consolidator")
    @responder = responder
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls << messages
    @responder.call(messages)
  end
end

module Sebas
  module MemoryConsolidatorSpecSupport
    class Fixture
      getter root : Path
      getter store : Platform::Store::Store
      getter lifecycle : Sessions::Lifecycle::Store
      getter agents_root : Path
      getter config : Platform::Config::Config
      getter consolidator : Agents::Memory::MemoryConsolidator
      getter providers : Hash(String, MemoryConsolidatorProvider)
      property now : Time

      def initialize(window : Int32 = 2, idle_after : String = "30m",
                     agent_ids : Array(String) = ["main"],
                     input_char_limit : Int32 = Agents::Memory::MemoryConsolidator::INPUT_CHAR_LIMIT)
        @root = Path[Dir.tempdir, "sebas-memory-consolidator-spec", Random::Secure.hex(5)]
        FileUtils.mkdir_p(@root)
        @store = Platform::Store::Store.new(@root / "sebas.db")
        @lifecycle = Sessions::Lifecycle::Store.new(@store, @root)
        @agents_root = @root / "agents"
        @now = Time.utc
        yaml = String.build do |io|
          io << "gateway:\n  memory:\n    consolidate: { window: " << window
          io << ", idle_after: " << idle_after << " }\nagents:\n"
          agent_ids.each { |id| io << "  " << id << ":\n    model: fake/chat\n" }
        end
        @config = Platform::Config::Loader.from_content(yaml)
        Platform::Config::CURRENT.set(@config)
        @providers = {} of String => MemoryConsolidatorProvider
        agent_ids.each do |id|
          @providers[id] = MemoryConsolidatorProvider.new do |_messages|
            Providers::Completion.new(%({"memory":"new memory","user":"new user"}), nil)
          end
        end
        @consolidator = Agents::Memory::MemoryConsolidator.new(
          @store, @lifecycle, @agents_root, ->(agent_id : String) : ::Sebas::Providers::Provider {
          provider = @providers[agent_id]? || raise "missing provider for #{agent_id}"
          provider.as(::Sebas::Providers::Provider)
        },
          clock: -> { @now }, config_provider: -> { Platform::Config::CURRENT.get },
          input_char_limit: input_char_limit)
      end

      def close : Nil
        @store.close
        FileUtils.rm_rf(@root)
      end

      def touch(session_key : String, agent_id : String = "main") : Nil
        @lifecycle.touch(session_key, agent_id, "user")
      end

      def append(session_key : String, role : String, content : String) : Int64
        @store.append_transcript(session_key, role, content).id
      end

      def memory_file(name : String = "MEMORY.md", agent_id : String = "main") : Path
        path = @agents_root / agent_id / name
        FileUtils.mkdir_p(path.parent)
        path
      end

      def write_memory(agent_id : String = "main", memory : String = "old memory",
                       user : String = "old user") : Nil
        memory_store = Agents::Memory::Store.new(@agents_root / agent_id)
        memory_store.write_memory(memory)
        memory_store.write_user(user)
      end

      def ledger(agent_id : String = "main") : Array(Platform::Store::Store::LedgerRow)
        @store.ledger_replay("memory:#{agent_id}")
      end
    end
  end

  describe "记忆巩固 MemoryConsolidator（M11.3-WP4 #959，E11-E16）" do
    it "E11 阈值触发：首次启用不回填；未巩固消息达 window 后调用绑定 provider、写回并推进游标" do
      fixture = MemoryConsolidatorSpecSupport::Fixture.new(window: 2)
      begin
        fixture.write_memory(memory: "old memory", user: "old user")
        session = "agent:main:acc:email:peer"
        fixture.touch(session)
        fixture.consolidator.scan_once.should eq(0)
        fixture.providers["main"].calls.size.should eq(0)
        fixture.store.memo_get(fixture.consolidator.cursor_key("main")).should eq("0")

        fixture.append(session, "user", "u1")
        a1 = fixture.append(session, "agent", "a1")
        fixture.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
          Providers::Completion.new(%({"memory":"new memory","user":"new user"}), nil)
        }
        fixture.consolidator.scan_once.should eq(1)
        fixture.providers["main"].calls.size.should eq(1)
        prompt = fixture.providers["main"].calls.first.last.content
        prompt.should contain("u1")
        prompt.should contain("a1")
        prompt.should contain("old memory")
        prompt.should contain("old user")
        File.read(fixture.memory_file("MEMORY.md")).should eq("new memory")
        File.read(fixture.memory_file("USER.md")).should eq("new user")
        fixture.store.memo_get(fixture.consolidator.cursor_key("main")).should eq(a1.to_s)

        rows = fixture.ledger
        rows.size.should eq(1)
        rows[0].kind.should eq("memory.consolidated")
        payload = JSON.parse(rows[0].payload).as_h
        payload["messages"].as_i.should eq(2)
        payload["from_id"].as_i64.should eq(0)
        payload["to_id"].as_i64.should eq(a1)
        payload["truncated"].as_bool.should be_false
        payload["output_bytes"].as_i.should eq("new memory".bytesize + "new user".bytesize)
        payload["duration_ms"].as_i64.should be >= 0
        rows[0].payload.should_not contain("u1")
        rows[0].payload.should_not contain("new memory")

        fixture.consolidator.scan_once.should eq(0)
        fixture.providers["main"].calls.size.should eq(1)
      ensure
        fixture.close
      end
    end

    it "E12 闲置触发：未达 window 但全部会话闲置达 idle_after 且存在未巩固消息时触发" do
      fixture = MemoryConsolidatorSpecSupport::Fixture.new(window: 50, idle_after: "30m")
      begin
        session = "agent:main:acc:email:peer"
        fixture.touch(session)
        fixture.consolidator.scan_once.should eq(0)
        fixture.append(session, "user", "only one message")
        fixture.consolidator.scan_once.should eq(0)

        fixture.now = fixture.now + 31.minutes
        fixture.consolidator.scan_once.should eq(1)
        fixture.providers["main"].calls.size.should eq(1)
        File.read(fixture.memory_file("MEMORY.md")).should eq("new memory")
        fixture.ledger.last.kind.should eq("memory.consolidated")
      ensure
        fixture.close
      end
    end

    it "E13 provider 归属：双 Agent 各自绑定 provider 收到自己的消息" do
      fixture = MemoryConsolidatorSpecSupport::Fixture.new(window: 1, agent_ids: ["main", "writer"])
      begin
        main_session = "agent:main:acc:email:peer-main"
        writer_session = "agent:writer:acc:email:peer-writer"
        fixture.touch(main_session, "main")
        fixture.touch(writer_session, "writer")
        fixture.consolidator.scan_once.should eq(0)
        fixture.append(main_session, "user", "main-only transcript")
        fixture.append(writer_session, "user", "writer-only transcript")

        fixture.consolidator.scan_once.should eq(2)
        fixture.providers["main"].calls.size.should eq(1)
        fixture.providers["writer"].calls.size.should eq(1)
        main_prompt = fixture.providers["main"].calls.first.last.content
        writer_prompt = fixture.providers["writer"].calls.first.last.content
        main_prompt.should contain("main-only transcript")
        main_prompt.should_not contain("writer-only transcript")
        writer_prompt.should contain("writer-only transcript")
        writer_prompt.should_not contain("main-only transcript")
      ensure
        fixture.close
      end
    end

    it "E14 失败语义：provider 失败保留旧文件/游标，记失败账本不含正文；同批不重试，新消息后可再触发" do
      fixture = MemoryConsolidatorSpecSupport::Fixture.new(window: 1)
      begin
        fixture.write_memory(memory: "old memory", user: "old user")
        session = "agent:main:acc:email:peer"
        fixture.touch(session)
        fixture.consolidator.scan_once.should eq(0)
        first = fixture.append(session, "user", "secret batch content")
        fixture.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
          Providers::Completion.error("provider boom")
        }
        fixture.consolidator.scan_once.should eq(0)
        fixture.providers["main"].calls.size.should eq(1)
        File.read(fixture.memory_file("MEMORY.md")).should eq("old memory")
        File.read(fixture.memory_file("USER.md")).should eq("old user")
        fixture.store.memo_get(fixture.consolidator.cursor_key("main")).should eq("0")
        failed = fixture.ledger
        failed.size.should eq(1)
        failed[0].kind.should eq("memory.consolidation_failed")
        failed_payload = JSON.parse(failed[0].payload).as_h
        failed_payload["reason"].as_s.should eq("provider_failed")
        failed[0].payload.should_not contain("secret batch content")
        failed[0].payload.should_not contain("provider boom")

        fixture.consolidator.scan_once.should eq(0)
        fixture.providers["main"].calls.size.should eq(1)

        fixture.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
          Providers::Completion.new(%({"memory":"new memory","user":"new user"}), nil)
        }
        second = fixture.append(session, "user", "new message")
        fixture.consolidator.scan_once.should eq(1)
        fixture.providers["main"].calls.size.should eq(2)
        File.read(fixture.memory_file("MEMORY.md")).should eq("new memory")
        fixture.store.memo_get(fixture.consolidator.cursor_key("main")).should eq(second.to_s)
        fixture.ledger.last.kind.should eq("memory.consolidated")
        second.should be > first
      ensure
        fixture.close
      end
    end

    it "E14 空输出与超限输出均失败且不改旧文件" do
      ["empty_output", "output_too_large", "invalid_output"].each do |kind|
        fixture = MemoryConsolidatorSpecSupport::Fixture.new(window: 1)
        begin
          fixture.write_memory(memory: "old memory", user: "old user")
          session = "agent:main:acc:email:peer"
          fixture.touch(session)
          fixture.consolidator.scan_once.should eq(0)
          fixture.append(session, "user", "trigger")
          fixture.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
            case kind
            when "empty_output"
              Providers::Completion.new("", nil)
            when "output_too_large"
              Providers::Completion.new(
                %({"memory":"#{"x" * 33_000}","user":"u"}), nil)
            else
              Providers::Completion.new("not a structured output", nil)
            end
          }
          fixture.consolidator.scan_once.should eq(0)
          File.read(fixture.memory_file("MEMORY.md")).should eq("old memory")
          File.read(fixture.memory_file("USER.md")).should eq("old user")
          payload = JSON.parse(fixture.ledger.first.payload).as_h
          payload["reason"].as_s.should eq(kind)
          fixture.store.memo_get(fixture.consolidator.cursor_key("main")).should eq("0")
        ensure
          fixture.close
        end
      end
    end

    it "E15 手改保护：模型调用期间文件被改，放弃写回并记失败账本，游标不推进" do
      fixture = MemoryConsolidatorSpecSupport::Fixture.new(window: 1)
      begin
        fixture.write_memory(memory: "old memory", user: "old user")
        session = "agent:main:acc:email:peer"
        fixture.touch(session)
        fixture.consolidator.scan_once.should eq(0)
        fixture.append(session, "user", "trigger")
        memory_path = fixture.memory_file("MEMORY.md")
        fixture.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
          File.write(memory_path, "human edit during consolidation")
          Providers::Completion.new(%({"memory":"model memory","user":"model user"}), nil)
        }
        fixture.consolidator.scan_once.should eq(0)
        File.read(memory_path).should eq("human edit during consolidation")
        File.read(fixture.memory_file("USER.md")).should eq("old user")
        payload = JSON.parse(fixture.ledger.first.payload).as_h
        payload["reason"].as_s.should eq("fingerprint_changed")
        fixture.store.memo_get(fixture.consolidator.cursor_key("main")).should eq("0")
      ensure
        fixture.close
      end
    end

    it "E16 USER 过滤：敏感行不写入 USER.md，账本只报条数与类别、不含内容" do
      fixture = MemoryConsolidatorSpecSupport::Fixture.new(window: 1)
      begin
        fixture.write_memory(memory: "old memory", user: "old user")
        session = "agent:main:acc:email:peer"
        fixture.touch(session)
        fixture.consolidator.scan_once.should eq(0)
        fixture.append(session, "user", "trigger")
        sensitive_user = "safe line\napi_key=secret-value\ncontact 13800138000\nsafe two"
        fixture.providers["main"].responder = ->(_messages : Array(::Sebas::Providers::Message)) {
          Providers::Completion.new(
            {"memory" => "new memory", "user" => sensitive_user}.to_json, nil)
        }
        fixture.consolidator.scan_once.should eq(1)
        content = File.read(fixture.memory_file("USER.md"))
        content.should contain("safe line")
        content.should contain("safe two")
        content.should_not contain("api_key")
        content.should_not contain("secret-value")
        content.should_not contain("13800138000")
        row = fixture.ledger.last
        row.kind.should eq("memory.consolidated")
        payload = JSON.parse(row.payload).as_h
        payload["user_filtered"].as_i.should eq(2)
        categories = payload["user_filtered_categories"].as_a.map(&.as_s)
        categories.should contain("credential")
        categories.should contain("contact")
        row.payload.should_not contain("secret-value")
        row.payload.should_not contain("13800138000")
      ensure
        fixture.close
      end
    end

    it "输入超字符上限时截尾保最近并标记 truncated，仍推进到最新游标" do
      fixture = MemoryConsolidatorSpecSupport::Fixture.new(window: 2, input_char_limit: 12)
      begin
        session = "agent:main:acc:email:peer"
        fixture.touch(session)
        fixture.consolidator.scan_once.should eq(0)
        fixture.append(session, "user", "oldest dropped text")
        latest = fixture.append(session, "agent", "newest kept text")
        fixture.consolidator.scan_once.should eq(1)
        prompt = fixture.providers["main"].calls.first.last.content
        prompt.should_not contain("oldest dropped text")
        prompt.should contain("kept text")
        payload = JSON.parse(fixture.ledger.last.payload).as_h
        payload["truncated"].as_bool.should be_true
        payload["messages"].as_i.should eq(2)
        payload["messages_included"].as_i.should eq(1)
        fixture.store.memo_get(fixture.consolidator.cursor_key("main")).should eq(latest.to_s)
      ensure
        fixture.close
      end
    end
  end
end
