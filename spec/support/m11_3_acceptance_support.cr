# frozen_string_literal: true

# M11.3 独立验收（#962）公共夹具：隔离临时目录、脚本化 provider、gateway 与
# 巩固 harness。仅在临时目录与本地回环服务运行，不访问外部网络。

require "file_utils"
require "http/client"
require "json"
require "random/secure"
require "digest/sha256"
require "../../src/sebas"
require "../../src/platform/cli/gateway"
require "../../src/channels/email/adapter"
require "./gateway_spec_helper"
require "./fake_smtp_server"

# Linux spec 二进制链接属性：Crystal 默认传 `-rdynamic` 导出全部符号；新增验收
# 用例后 `.dynsym`/`.gnu.version` 规模越界，ld.so 会以乱序版本号报
# `undefined symbol: xmlFree, version GLIBC_2.34`（Crystal 1.22.3 已知限制）。
# 该注解只作用于包含本夹具的 spec 二进制，不影响产品构建与运行。
# 仅 Linux 生效：Apple ld64 不认 `--no-export-dynamic`，注解无平台宏时
# macOS 全量 spec 链接必败（M11 首轮独立终验应修①，2026-12 实证）。
{% if flag?(:linux) %}
  @[Link(ldflags: "-Wl,--no-export-dynamic")]
{% end %}
lib M113NoExportDynamic
  fun getenv(name : UInt8*) : UInt8*
end

# 记录每次 provider 请求并按脚本返回（未写脚本时回 "ok"）。
class M113Provider < ::Sebas::Providers::Provider
  getter calls : Array(Array(::Sebas::Providers::Message))
  property responder : Proc(Array(::Sebas::Providers::Message), ::Sebas::Providers::Completion)

  def initialize(model : String, @scripts : Array(String) = ["ok"] of String)
    super(model)
    @calls = [] of Array(::Sebas::Providers::Message)
    @index = 0
    @responder = ->(_messages : Array(::Sebas::Providers::Message)) {
      script = @scripts[@index]? || "ok"
      @index += 1
      ::Sebas::Providers::Completion.new(script, nil)
    }
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls << messages
    @responder.call(messages)
  end
end

class M113ConsolidatorProvider < ::Sebas::Providers::Provider
  getter calls : Array(Array(::Sebas::Providers::Message))
  property responder : Proc(Array(::Sebas::Providers::Message), ::Sebas::Providers::Completion)

  def initialize(model : String)
    super(model)
    @calls = [] of Array(::Sebas::Providers::Message)
    @responder = ->(_messages : Array(::Sebas::Providers::Message)) {
      ::Sebas::Providers::Completion.new(%({"memory":"new memory","user":"new user"}), nil)
    }
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls << messages
    @responder.call(messages)
  end
end

# E11–E16 巩固验收夹具：独立 SQLite、可拨时钟与按 Agent 绑定的脚本化 provider。
class M113ConsolidatorHarness
  getter root : Path
  getter store : ::Sebas::Platform::Store::Store
  getter lifecycle : ::Sebas::Sessions::Lifecycle::Store
  getter agents_root : Path
  getter consolidator : ::Sebas::Agents::Memory::MemoryConsolidator
  getter providers : Hash(String, M113ConsolidatorProvider)
  property now : Time
  @previous_config : ::Sebas::Platform::Config::Config

  def initialize(window : Int32 = 2, idle_after : String = "30m",
                 agent_ids : Array(String) = ["main"])
    @root = M113Acc.tmp_dir("consolidate")
    @store = ::Sebas::Platform::Store::Store.new(@root / "sebas.db")
    @lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(@store, @root)
    @agents_root = @root / "agents"
    @now = Time.utc
    @previous_config = ::Sebas::Platform::Config::CURRENT.get
    yaml = String.build do |io|
      io << "gateway:\n  memory:\n    consolidate: { window: " << window
      io << ", idle_after: " << idle_after << " }\nagents:\n"
      agent_ids.each { |id| io << "  " << id << ":\n    model: fake/" << id << "\n" }
    end
    config = ::Sebas::Platform::Config::Loader.from_content(yaml)
    ::Sebas::Platform::Config::CURRENT.set(config)
    @providers = {} of String => M113ConsolidatorProvider
    agent_ids.each { |id| @providers[id] = M113ConsolidatorProvider.new("fake/#{id}") }
    @consolidator = ::Sebas::Agents::Memory::MemoryConsolidator.new(
      @store, @lifecycle, @agents_root,
      ->(agent_id : String) : ::Sebas::Providers::Provider {
        @providers[agent_id].as(::Sebas::Providers::Provider)
      },
      clock: -> { @now },
      config_provider: -> { ::Sebas::Platform::Config::CURRENT.get })
  end

  def close : Nil
    ::Sebas::Platform::Config::CURRENT.set(@previous_config)
    @store.close
    FileUtils.rm_rf(@root)
  end

  def memory_file(agent_id : String = "main", name : String = "MEMORY.md") : Path
    @agents_root / agent_id / name
  end

  def write_memory(memory : String = "old memory", user : String = "old user",
                   agent_id : String = "main") : Nil
    mem = ::Sebas::Agents::Memory::Store.new(@agents_root / agent_id)
    mem.write_memory(memory)
    mem.write_user(user)
  end

  def touch(session_key : String, agent_id : String = "main") : Nil
    @lifecycle.touch(session_key, agent_id, "user")
  end

  def append(session_key : String, role : String, content : String) : Int64
    @store.append_transcript(session_key, role, content).id
  end

  def ledger(agent_id : String = "main") : Array(::Sebas::Platform::Store::Store::LedgerRow)
    @store.ledger_replay("memory:#{agent_id}")
  end
end

module M113Acc
  extend self

  def tmp_dir(name : String) : Path
    # 引用该 lib 使 Link 注解进入链接参数（lib 未被引用时 Crystal 不会输出其注解）。
    raise "PATH unavailable" if M113NoExportDynamic.getenv("PATH".to_unsafe).null?
    dir = Path[Dir.tempdir, "sebas-m113-acceptance", "#{name}-#{Random::Secure.hex(5)}"]
    FileUtils.mkdir_p(dir)
    dir
  end

  def write_memory(dir : Path, agent : String, soul : String? = nil, memory : String? = nil,
                   user : String? = nil, history : String? = nil) : Nil
    base = dir / "agents" / agent
    Dir.mkdir_p(base)
    File.write(base / "SOUL.md", soul) if soul
    File.write(base / "MEMORY.md", memory) if memory
    File.write(base / "USER.md", user) if user
    File.write(base / "HISTORY.md", history) if history
  end

  def write_skill(home : Path, name : String, description : String) : Nil
    dir = home / "skills" / name
    Dir.mkdir_p(dir)
    File.write(dir / "SKILL.md",
      "---\nname: #{name}\ndescription: #{description}\n---\n\nBODY NOT INJECTED\n")
  end

  def email_config(gateway_memory : Array(String) = [] of String,
                   main_memory : Array(String) = [] of String,
                   writer_memory : Array(String) = [] of String,
                   include_writer : Bool = true) : ::Sebas::Platform::Config::Config
    lines = ["gateway:", "  http: { port: 0 }", "  ipc: { port: 0 }"]
    unless gateway_memory.empty?
      lines << "  memory:"
      lines.concat(gateway_memory)
    end
    lines += [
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
      "    model: fake/main",
    ]
    unless main_memory.empty?
      lines << "    memory:"
      lines.concat(main_memory)
    end
    if include_writer
      lines += ["  writer:", "    model: fake/writer"]
      unless writer_memory.empty?
        lines << "    memory:"
        lines.concat(writer_memory)
      end
    end
    lines << "bindings:"
    lines << "  - { channel: email, account: test-acc, peer: \"alice@example.com\", agent: main }"
    if include_writer
      lines << "  - { channel: email, account: test-acc, peer: \"bob@example.com\", agent: writer }"
    end
    ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
  end

  def with_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                   providers : Hash(String, M113Provider), home : Path? = nil,
                   &block : ::Sebas::Platform::CLI::Gateway, FakeSmtpServer -> Nil) : Nil
    previous_home = ENV["SEBAS_HOME"]?
    ENV["SEBAS_HOME"] = home.to_s if home
    gateway = begin
      ::Sebas::Platform::CLI::Gateway.new(config, dir) do |agent, _key|
        provider = providers[agent.model]? ||
                   raise "M11.3 acceptance: missing provider for model #{agent.model}"
        provider.as(::Sebas::Providers::Provider)
      end
    ensure
      if previous_home
        ENV["SEBAS_HOME"] = previous_home
      else
        ENV.delete("SEBAS_HOME")
      end
    end
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
      gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
    gateway.run
    begin
      block.call(gateway, smtp)
    ensure
      gateway.shutdown
      smtp.close
    end
  end

  def turn(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String,
           peer : String = "alice@example.com", text : String = "hello") : Nil
    gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
      event_id, "email", "test-acc", peer, text))
    wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }.should be_true
  end

  def admin_config : ::Sebas::Platform::Config::Config
    ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
      gateway:
        memory:
          inject: { soul: 1234, memory: 567, user: 89 }
          consolidate: { window: 3, idle_after: 10m }
      agents:
        main:
          model: fake/main
        writer:
          model: fake/writer
          memory:
            inject: { enabled: false, soul: 0 }
      YAML
  end

  def agent_params(agent_id : String) : Hash(String, JSON::Any)
    {"agent_id" => JSON::Any.new(agent_id)}
  end

  def write_params(agent_id : String, layer : String, content : String,
                   date : String? = nil, expected_sha256 : String? = nil) : Hash(String, JSON::Any)
    params = {
      "agent_id" => JSON::Any.new(agent_id),
      "layer"    => JSON::Any.new(layer),
      "content"  => JSON::Any.new(content),
    } of String => JSON::Any
    params["date"] = JSON::Any.new(date) if date
    params["expected_sha256"] = JSON::Any.new(expected_sha256) if expected_sha256
    params
  end

  def ipc_request(port : Int32, token : String?, type : String,
                  params : Hash(String, JSON::Any) = {} of String => JSON::Any) : JSON::Any
    socket = TCPSocket.new("127.0.0.1", port)
    socket.sync = true
    socket.read_timeout = 5.seconds
    begin
      hello = {
        "type"     => JSON::Any.new("hello"),
        "protocol" => JSON::Any.new(::Sebas::Admin::IPC::PROTOCOL),
        "version"  => JSON::Any.new(::Sebas::Admin::IPC::VERSION.to_i64),
        "caps"     => JSON::Any.new([] of JSON::Any),
      } of String => JSON::Any
      hello["token"] = JSON::Any.new(token) if token
      socket.puts(JSON::Any.new(hello).to_json)
      socket.gets || raise "no handshake ack"
      frame = params.dup
      frame["type"] = JSON::Any.new(type)
      frame["id"] = JSON::Any.new("req-#{type}")
      socket.puts(JSON::Any.new(frame).to_json)
      line = socket.gets || raise "no response line for #{type}"
      JSON.parse(line)
    ensure
      socket.close
    end
  end

  def http_request(server : ::Sebas::Admin::HTTP::Server, method : String, path : String,
                   body : String? = nil, token : String? = "tok-m113") : ::HTTP::Client::Response
    headers = HTTP::Headers{"Content-Type" => "application/json"}
    headers["Authorization"] = "Bearer #{token}" if token
    url = "http://127.0.0.1:#{server.port}#{path}"
    case method
    when "GET"  then HTTP::Client.get(url, headers: headers)
    when "POST" then HTTP::Client.post(url, headers: headers, body: body)
    else             raise "unsupported method #{method}"
    end
  end

  def with_dual(&block : ::Sebas::Admin::IPC::Server, ::Sebas::Admin::HTTP::Server, ::Sebas::Platform::Store::Store, Path -> Nil) : Nil
    dir = tmp_dir("admin")
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    previous = ::Sebas::Platform::Config::CURRENT.get
    ::Sebas::Platform::Config::CURRENT.set(admin_config)
    ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: "tok-m113") do
      {} of String => JSON::Any
    end
    channels = ::Sebas::Channels::Registry.new
    http = ::Sebas::Admin::HTTP::Server.new(
      channels, ::Sebas::Admin::IPC::EventTap.new, "127.0.0.1", 0, "token", "tok-m113") do
      {} of String => JSON::Any
    end
    http.commands = ipc.commands
    ipc.listen
    http.listen
    begin
      block.call(ipc, http, store, dir)
    ensure
      http.close
      ipc.close
      ::Sebas::Platform::Config::CURRENT.set(previous)
      store.close
      FileUtils.rm_rf(dir)
    end
  end
end
