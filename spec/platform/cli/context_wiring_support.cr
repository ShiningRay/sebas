# ameba:disable Lint/SpecFilename
require "file_utils"
require "json"
require "../../../src/platform/cli/gateway"
require "../../../src/channels/email/adapter"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# WP3 Gateway 每轮接线测试夹具（M12.7-WP3 #1156）：
# dev plugin 声明 context.builder + 捕获型 ContextBuilder/Provider + 邮件 turn 发送。
def cwe_plugin_root(dir : Path) : Path
  root = dir / "plugins"
  plugin = root / "ctx-test"
  FileUtils.mkdir_p(plugin)
  File.write(plugin / "manifest.json", %({"schema_version":1,"id":"ctx-test","version":"1.0.0","api_version":"1","provides":["context.builder"],"capabilities":[]}))
  File.write(plugin / "plugin.rb", "puts 'ok'\n")
  root
end

def cwe_yaml(plugin_root : Path, on_error : String = "fail_closed", budget : Int32 = 0,
             steer : Bool = false, memory_window : Int32? = nil) : String
  lines = [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
    "plugins:",
    "  dir: #{plugin_root.to_s.to_json}",
    "context:",
    "  builder: plugin:ctx-test",
    "  on_error: #{on_error}",
  ]
  lines << "  budget_tokens: #{budget}" if budget > 0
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
  ])
  if steer
    lines << "    session:"
    lines << "      steer:"
    lines << "        enabled: true"
  end
  if window = memory_window
    lines << "    memory:"
    lines << "      window: #{window}"
  end
  lines.concat([
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ])
  lines.join('\n')
end

class CweCaptureBuilder < Sebas::Context::ContextBuilder
  getter calls = [] of NamedTuple(round: Int32, react: Array(String), mandatory: Array(String), budget: Int32, window: Int32)

  property fail_code : String? = nil
  property? drop_current : Bool = false
  property stamp : String? = nil

  def build(input : Sebas::Context::ContextBuilderInput) : Sebas::Context::ContextBuilderOutput
    @calls << {
      round:     input.round,
      react:     input.react_messages.map(&.content),
      mandatory: input.mandatory_segments.map(&.kind),
      budget:    input.budget.max_tokens,
      window:    input.history_window || 0,
    }
    if code = @fail_code
      raise Sebas::Context::ContractError.new(code, "simulated builder failure")
    end
    built = Sebas::Context::BuiltinContextBuilder.new(window: input.history_window || 50).build(input)
    messages = built.messages
    if @drop_current
      current = input.current_input
      messages = messages.reject do |message|
        message.role == "user" && (message.content == current || message.content.ends_with?("\n#{current}"))
      end
    end
    if marker = @stamp
      messages = messages + [Sebas::Context::ContextMessage.new("system", marker, mandatory: false)]
    end
    Sebas::Context::ContextBuilderOutput.new(messages, built.referenced_memory_ids, built.diagnostics)
  end
end

class CweProvider < Sebas::Providers::Provider
  getter seen = [] of Array(Sebas::Providers::Message)
  getter reached = Channel(Nil).new(1)
  getter release = Channel(Nil).new(1)
  property? block_first = false

  def initialize(@scripts : Array(String))
    super("fake/chat")
  end

  def complete(messages : Array(Sebas::Providers::Message)) : Sebas::Providers::Completion
    idx = @seen.size
    @seen << messages
    if idx == 0 && @block_first
      @reached.send(nil)
      @release.receive
    end
    Sebas::Providers::Completion.new(@scripts[idx]? || "final answer", nil)
  end
end

def cwe_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                provider : CweProvider, smtp : FakeSmtpServer,
                config_path : String = "") : ::Sebas::Platform::CLI::Gateway
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path) do |_agent, _key|
    provider.as(::Sebas::Providers::Provider)
  end
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
  gateway
end

def cwe_send(gateway : ::Sebas::Platform::CLI::Gateway, peer : String,
             event_id : String, content : String) : Nil
  session = ::Sebas::Agents.session_key("main", "test-acc", "email", peer)
  gateway.lifecycle_store.touch(session, "main", "user")
  gateway.process_message(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", peer, content))
end

def cwe_mail_text(smtp : FakeSmtpServer) : String
  mail = smtp.mails.last
  "#{mail[:subject]?}\n#{mail[:payload]}"
end

def cwe_write_memory(dir : Path) : Nil
  base = dir / "agents" / "main"
  FileUtils.mkdir_p(base)
  File.write(base / "SOUL.md", "soul memory marker")
  File.write(base / "MEMORY.md", "long memory marker")
  File.write(base / "USER.md", "user profile marker")
end
