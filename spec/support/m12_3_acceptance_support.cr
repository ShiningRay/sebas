# frozen_string_literal: true

# M12.3-WP5 独立验收公共夹具（#1042）：隔离临时目录、真实 Gateway/store/调度、
# 捕获型 Provider、本地 Fake IMAP/SMTP 与合成 MIME 样本；不连真实邮箱/外部服务。
require "spec"
require "base64"
require "digest/sha256"
require "file_utils"
require "http/client"
require "json"
require "random/secure"
require "socket"
require "log/spec"
require "../../src/sebas"
require "../../src/platform/cli/gateway"
require "../../src/platform/config/loader"
require "./gateway_spec_helper"
require "./fake_imap_server"
require "./fake_smtp_server"

# Linux spec 二进制链接属性（同既有验收夹具）：避免大 spec 默认 -rdynamic 导出触发链接问题。
# 仅 Linux 生效（Apple ld64 不认 --no-export-dynamic，见 M11.3 夹具说明）。
{% if flag?(:linux) %}
  @[Link(ldflags: "-Wl,--no-export-dynamic")]
{% end %}
lib M123NoExportDynamic
  fun getenv(name : UInt8*) : UInt8*
end

module M123Acc
  extend self

  DEFAULT_RAW_YAML = "enabled: false\nmax_message_bytes: 26214400\nretain_days: 30"
  TOKEN            = "tok-m123"

  def tmp_dir(name : String) : Path
    raise "PATH unavailable" if M123NoExportDynamic.getenv("PATH".to_unsafe).null?
    dir = Path[Dir.tempdir, "sebas-m123-acceptance", "#{name}-#{Random::Secure.hex(5)}"]
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir)
    dir
  end

  def cleanup(dir : Path) : Nil
    FileUtils.rm_rf(dir)
    Fiber.yield
    GC.collect
    sleep 30.milliseconds
  end

  def wait_until(seconds : Time::Span = 10.seconds, &condition : -> Bool) : Bool
    deadline = Time.instant + seconds
    until Time.instant > deadline
      return true if condition.call
      sleep 10.milliseconds
    end
    condition.call
  end

  def mime_raw(headers : String, body : String | Bytes) : String
    io = IO::Memory.new
    io << headers << "\r\n\r\n"
    case body
    when String then io << body
    when Bytes  then io.write(body)
    end
    String.new(io.to_slice)
  end

  def invalid_string(prefix : String, suffix : String = "") : String
    bytes = Bytes.new(prefix.bytesize + 2 + suffix.bytesize)
    prefix.to_slice.copy_to(bytes)
    bytes[prefix.bytesize] = 0xFF_u8
    bytes[prefix.bytesize + 1] = 0xFE_u8
    suffix.to_slice.copy_to(bytes[prefix.bytesize + 2, suffix.bytesize])
    String.new(bytes)
  end

  def raw_config(inbound_raw_yaml : String = DEFAULT_RAW_YAML,
                 reception : Bool = false,
                 session_yaml : String = "",
                 binding_peer : String = "known@example.com",
                 password : String = "p",
                 extra_account : Bool = false) : String
    lines = [
      "gateway:",
      "  http: { port: 0 }",
      "  ipc: { port: 0 }",
    ]
    unless session_yaml.empty?
      lines << "  session:"
      session_yaml.each_line(chomp: true) { |line| lines << "    #{line}" }
    end
    lines << "inbound_raw:"
    inbound_raw_yaml.each_line(chomp: true) { |line| lines << "  #{line}" }
    lines.concat([
      "channels:",
      "  email:",
      "    accounts:",
      "      - id: test-acc",
      "        platform: 127.0.0.1",
      "        receive: imap-idle",
      "        smtp: { port: 2525, tls: none }",
      "        credentials: { user: me@example.com, password: #{password} }",
    ])
    if extra_account
      lines.concat([
        "      - id: extra-acc",
        "        platform: 127.0.0.1",
        "        receive: imap-idle",
        "        credentials: { user: extra@example.com, password: #{password} }",
      ])
    end
    lines.concat([
      "agents:",
      "  main: { model: fake/chat }",
    ])
    lines << "  reception: { model: fake/reception }" if reception
    lines.concat([
      "bindings:",
      "  - { channel: email, account: test-acc, peer: #{binding_peer.inspect}, agent: main }",
    ])
    lines.join("\n") + "\n"
  end

  def config(yaml : String, dir : Path? = nil) : ::Sebas::Platform::Config::Config
    dir ? ::Sebas::Platform::Config::Loader.from_content(yaml, dir) : ::Sebas::Platform::Config::Loader.from_content(yaml)
  end

  def event(event_id : String, content : String, channel : String = "email",
            account : String = "test-acc", peer : String = "known@example.com",
            source : ::Sebas::Platform::Bus::SourceContext? = nil) : ::Sebas::Platform::Bus::InboundMessage
    ::Sebas::Platform::Bus::InboundMessage.new(event_id, channel, account, peer, content, source: source)
  end

  def event_from_raw(event_id : String, raw : String, account : String = "test-acc") : ::Sebas::Platform::Bus::InboundMessage
    parsed = ::Sebas::Channels::Email::Mime.parse(raw)
    ::Sebas::Platform::Bus::InboundMessage.new(
      event_id, "email", account, parsed.from, ::Sebas::Channels::Email::Mime.render_body(parsed),
      source: ::Sebas::Platform::Bus::SourceContext.new(
        conversation_type: "p2p", sender_id: parsed.from,
        subject: parsed.subject, sender_name: parsed.from_display,
      ),
    )
  end

  def smtp_adapter(gateway : ::Sebas::Platform::CLI::Gateway,
                   smtp : FakeSmtpServer) : ::Sebas::Channels::Email::EmailChannelAdapter
    ::Sebas::Channels::Email::EmailChannelAdapter.new(
      gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
    )
  end

  def imap_adapter(server : FakeImapServer,
                   gateway : ::Sebas::Platform::CLI::Gateway,
                   cfg : ::Sebas::Platform::Config::InboundRawConfig,
                   smtp : FakeSmtpServer) : ::Sebas::Channels::Email::EmailChannelAdapter
    account = ::Sebas::Platform::Config::EmailAccount.from_yaml(
      "id: test-acc\nplatform: 127.0.0.1\nreceive: imap-idle\n" \
      "credentials: { user: me@example.com, password: p }"
    )
    ::Sebas::Channels::Email::EmailChannelAdapter.new(
      account, gateway.bus, idle_poll: 2.seconds,
      imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
      smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none",
      inbound_raw: cfg, store: gateway.store, data_dir: gateway.store.path.parent
    )
  end

  def capture_gateway(dir : Path,
                      provider : ::Sebas::Providers::Provider,
                      inbound_raw_yaml : String = DEFAULT_RAW_YAML,
                      reception : Bool = false,
                      binding_peer : String = "known@example.com",
                      session_yaml : String = "",
                      config_path : Path? = nil,
                      password : String = "p",
                      extra_account : Bool = false) : ::Sebas::Platform::CLI::Gateway
    yaml = raw_config(inbound_raw_yaml, reception, session_yaml, binding_peer, password, extra_account)
    path = config_path || (dir / "config.yaml")
    File.write(path, yaml)
    config = ::Sebas::Platform::Config::Loader.from_content(yaml, dir)
    ::Sebas::Platform::CLI::Gateway.new(config, dir, path.to_s) { |_agent, _key| provider }
  end

  def real_context(gateway : ::Sebas::Platform::CLI::Gateway,
                   session_key : String,
                   ledger : ::Sebas::Tools::EffectsLedger? = nil) : ::Sebas::Tools::ToolContext
    ::Sebas::Tools::ToolContext.new(session_key, "test-acc", "evt-m123", gateway.store, ledger)
  end

  def json_body(response : HTTP::Client::Response) : JSON::Any
    JSON.parse(response.body)
  end

  # 可配置 RFC822.SIZE / HEADER.FIELDS / BODY.PEEK[] 应答的本地 IMAP fixture（E11）。
  class PrecheckImap
    getter port : Int32
    getter seen_commands = [] of String

    private class Entry
      property raw : String
      property reported_size : Int64?
      property? hide_size : Bool

      def initialize(@raw : String, @reported_size : Int64?, @hide_size : Bool)
      end

      def headers : String
        marker = "\r\n\r\n"
        index = @raw.index(marker)
        index ? @raw[0, index + marker.bytesize] : @raw
      end
    end

    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.local_address.port
      @mutex = Mutex.new
      @mails = {} of String => Entry
      @sessions = [] of TCPSocket
    end

    def add_mail(uid : String, raw : String, reported_size : Int64? = nil, hide_size : Bool = false) : Nil
      @mutex.synchronize { @mails[uid] = Entry.new(raw, reported_size, hide_size) }
    end

    def serve : Nil
      spawn do
        loop do
          begin
            io = @server.accept
          rescue ::Exception
            break
          end
          spawn handle(io)
        end
      end
    end

    def close : Nil
      @server.close
      @mutex.synchronize do
        @sessions.each { |io| io.close rescue nil }
        @sessions.clear
      end
    end

    private def handle(io : TCPSocket) : Nil
      @mutex.synchronize { @sessions << io }
      io.sync = true
      io.puts "* OK m123 precheck fixture ready"
      loop do
        line = io.gets(chomp: false)
        break if line.nil?
        line = line.chomp
        @mutex.synchronize { @seen_commands << line }
        break if dispatch(io, line)
      end
      io.close
    rescue ::Exception
      io.close rescue nil
    ensure
      @mutex.synchronize { @sessions.delete(io) }
    end

    # ameba:disable Metrics/CyclomaticComplexity — 本地测试 IMAP 命令分派
    private def dispatch(io : TCPSocket, line : String) : Bool
      words = line.split(" ")
      tag = words[0]
      sub = words[1]?.try(&.upcase)
      case sub
      when "LOGIN" then io.puts "#{tag} OK logged in"
      when "SELECT"
        io.puts "* 0 EXISTS"
        io.puts "* OK [UIDNEXT 1] next"
        io.puts "* OK [UIDVALIDITY 7] valid"
        io.puts "#{tag} OK [READ-WRITE] selected"
      when "LOGOUT" then io.puts "#{tag} OK bye"; return true
      when "UID"
        uid_sub = words[2]?.try(&.upcase) || ""
        rest = words[3..]? || [] of String
        if uid_sub == "SEARCH"
          spec = rest[1]? || "0"
          since = spec.split(":")[0]?.try(&.to_i64?) || 0_i64
          hits = @mutex.synchronize { @mails.keys.map(&.to_i64).select { |uid| uid >= since }.sort! }
          io.puts "* SEARCH #{hits.join(' ')}"
          io.puts "#{tag} OK search done"
        elsif uid_sub == "FETCH"
          fetch(io, tag, rest, line)
        else
          io.puts "#{tag} OK"
        end
      when "IDLE"
        io.puts "+ idling"
        io.read_timeout = 50.milliseconds
        loop do
          reply = begin
            io.gets
          rescue IO::TimeoutError
            nil
          end
          if reply.is_a?(String)
            @mutex.synchronize { @seen_commands << reply }
            if reply.strip.upcase == "DONE"
              io.read_timeout = nil
              io.puts "#{tag} OK idle done"
              break
            end
          end
        end
        io.read_timeout = nil
      else
        io.puts "#{tag} OK"
      end
      false
    end

    private def fetch(io : TCPSocket, tag : String, rest : Array(String), line : String) : Nil
      uid = rest[0]? || ""
      entry = @mutex.synchronize { @mails[uid]? }
      io.puts "#{tag} OK fetch done" unless entry
      return unless entry
      if line.includes?("RFC822.SIZE") && !line.includes?("BODY.PEEK")
        if entry.hide_size?
          io.puts "* 1 FETCH (UID #{uid})"
        else
          size = entry.reported_size || entry.raw.bytesize.to_i64
          io.puts "* 1 FETCH (UID #{uid} RFC822.SIZE #{size})"
        end
        io.puts "#{tag} OK fetch size"
      elsif line.includes?("HEADER.FIELDS")
        header = entry.headers
        io.puts "* 1 FETCH (UID #{uid} BODY[HEADER.FIELDS (FROM SUBJECT DATE MESSAGE-ID IN-REPLY-TO)] {#{header.bytesize}}"
        io.print header
        io.puts ")"
        io.puts "#{tag} OK fetch headers"
      elsif line.includes?("BODY.PEEK[]")
        io.puts "* 1 FETCH (UID #{uid} BODY[] {#{entry.raw.bytesize}}"
        io.print entry.raw
        io.puts ")"
        io.puts "#{tag} OK fetch full"
      else
        io.puts "#{tag} OK fetch ignored"
      end
    end
  end
end

class M123CaptureProvider < ::Sebas::Providers::Provider
  getter seen = [] of Array(::Sebas::Providers::Message)

  def initialize(model : String, @reply : String = "ack")
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    ::Sebas::Providers::Completion.new(@reply, nil)
  end

  def seen_text : String
    @seen.flatten.map(&.content).join("\n")
  end
end
