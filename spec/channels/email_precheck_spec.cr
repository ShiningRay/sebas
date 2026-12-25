# spec-external-ok: 仅连接本机 PrecheckFakeImap，无外部网络
require "spec"
require "socket"
require "file_utils"
require "../../src/channels/email/imap_client"
require "../../src/channels/email/adapter"
require "../../src/platform/config/schema"
require "../../src/platform/bus/bus"

# 可配置 RFC822.SIZE / HEADER.FIELDS / BODY.PEEK[] 应答的本机 IMAP fixture。
private class PrecheckFakeImap
  getter port : Int32
  getter seen_commands = [] of String

  private class MailEntry
    property raw : String
    property reported_size : Int64?
    property? hide_size : Bool

    def initialize(@raw : String, @reported_size : Int64?, @hide_size : Bool)
    end

    def headers : String
      marker = "\r\n\r\n"
      if idx = @raw.index(marker)
        @raw[0, idx + marker.bytesize]
      else
        @raw
      end
    end
  end

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    @mutex = Mutex.new
    @mails = {} of String => MailEntry
    @sessions = [] of TCPSocket
  end

  def add_mail(uid : String, raw : String, reported_size : Int64? = nil, hide_size : Bool = false) : Nil
    @mutex.synchronize { @mails[uid] = MailEntry.new(raw, reported_size, hide_size) }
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
    io.puts "* OK precheck fixture ready"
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

  # ameba:disable Metrics/CyclomaticComplexity — 本机 IMAP fixture 命令脚本分派
  private def dispatch(io : TCPSocket, line : String) : Bool
    words = line.split(" ")
    tag = words[0]
    case words[1]?.try(&.upcase)
    when "LOGIN"  then io.puts "#{tag} OK logged in"
    when "SELECT" then answer_select(io, tag)
    when "LOGOUT" then io.puts "#{tag} OK bye"; return true
    when "UID"    then handle_uid(io, tag, words[2]?.try(&.upcase) || "", words[3..]? || [] of String, line)
    when "IDLE"
      io.puts "+ idling"
      io.read_timeout = 50.milliseconds
      loop do
        reply : String | Symbol? = begin
          io.gets
        rescue IO::TimeoutError
          :timeout
        end
        if reply.is_a?(String)
          @mutex.synchronize { @seen_commands << reply }
          if reply.empty?
            io.read_timeout = nil
            return true
          end
          if reply.strip.upcase == "DONE"
            io.read_timeout = nil
            io.puts "#{tag} OK idle done"
            break
          end
        elsif reply.nil?
          io.read_timeout = nil
          return true
        end
      end
    else
      io.puts "#{tag} OK"
    end
    false
  end

  private def answer_select(io : TCPSocket, tag : String) : Nil
    io.puts "* 0 EXISTS"
    io.puts "* OK [UIDNEXT 1] next"
    io.puts "* OK [UIDVALIDITY 7] valid"
    io.puts "#{tag} OK [READ-WRITE] selected"
  end

  private def handle_uid(io : TCPSocket, tag : String, sub : String, rest : Array(String), line : String) : Nil
    case sub
    when "SEARCH"
      spec = rest[1]? || "0"
      since = spec.split(":")[0]?.try(&.to_i64?) || 0_i64
      hits = @mutex.synchronize do
        @mails.keys.map(&.to_i64).select { |uid| uid >= since }.sort!
      end
      io.puts "* SEARCH #{hits.join(' ')}"
      io.puts "#{tag} OK search done"
    when "FETCH"
      answer_fetch(io, tag, rest, line)
    else
      io.puts "#{tag} OK"
    end
  end

  private def answer_fetch(io : TCPSocket, tag : String, rest : Array(String), line : String) : Nil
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

private def precheck_wait(seconds : Time::Span = 3.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

module Sebas
  describe "email 取信预检（M12.3-WP3 #1040，E11）" do
    it "RFC822.SIZE 超限只取 HEADER.FIELDS，不发 BODY.PEEK[]，头部占位合法 UTF-8 且含大小/上限/未下载" do
      server = PrecheckFakeImap.new
      server.serve
      begin
        raw = "From: =?UTF-8?Q?Alice_=E5=BC=A0?= <alice@example.com>\r\n" \
              "Subject: =?UTF-8?B?5Lya6K6u6YCa55+l?=\r\n" \
              "Content-Type: text/plain; charset=utf-8\r\n\r\n" \
              "BODY-SECRET-MARKER\r\n"
        server.add_mail("1", raw, hide_size: false)
        limit = 64
        client = Channels::Email::ImapClient.new("127.0.0.1", server.port, "me@example.com", "p",
          tls: false, max_message_bytes: limit)
        client.login
        client.select
        mails = client.fetch_since("0")
        client.logout
        client.close

        mails.size.should eq(1)
        mail = mails[0]
        mail.uid.should eq("1")
        mail.raw.should be_nil
        parsed = mail.parsed || raise "missing parsed placeholder"
        parsed.from.should eq("alice@example.com")
        parsed.from_display.should eq("Alice 张")
        parsed.subject.should eq("会议通知")
        text = parsed.text
        text.valid_encoding?.should be_true
        text.should contain(raw.bytesize.to_s)
        text.should contain(limit.to_s)
        text.should contain("not downloaded")
        text.should contain("正文与附件未下载")
        text.should contain("alice@example.com")
        text.should contain("会议通知")
        text.should_not contain("BODY-SECRET-MARKER")
        server.seen_commands.any?(&.includes?("RFC822.SIZE")).should be_true
        server.seen_commands.any?(&.includes?("HEADER.FIELDS")).should be_true
        server.seen_commands.any?(&.includes?("BODY.PEEK[]")).should be_false
      ensure
        server.close
      end
    end

    it "上限内（含恰好等于上限）走原完整 BODY.PEEK[] 路径，不取 HEADER.FIELDS" do
      server = PrecheckFakeImap.new
      server.serve
      begin
        raw = "From: bob@example.com\r\nSubject: normal\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nhello within limit\r\n"
        server.add_mail("2", raw, reported_size: raw.bytesize.to_i64, hide_size: false)
        server.add_mail("3", raw, reported_size: raw.bytesize.to_i64, hide_size: false)
        client = Channels::Email::ImapClient.new("127.0.0.1", server.port, "me@example.com", "p",
          tls: false, max_message_bytes: raw.bytesize)
        client.login
        client.select
        mails = client.fetch_since("1")
        client.logout
        client.close

        mails.map(&.uid).should eq(["2", "3"])
        mails.each do |mail|
          mail.raw.should eq(raw)
          mail.parsed.try(&.text).to_s.should contain("hello within limit")
        end
        server.seen_commands.any?(&.includes?("BODY.PEEK[]")).should be_true
        server.seen_commands.any?(&.includes?("HEADER.FIELDS")).should be_false
      ensure
        server.close
      end
    end

    it "RFC822.SIZE 缺失时保守不整封读入：只取头部并产出头部占位，不发送 BODY.PEEK[]" do
      server = PrecheckFakeImap.new
      server.serve
      begin
        raw = "From: missing@example.com\r\nSubject: no size\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nbody not fetched\r\n"
        server.add_mail("4", raw, hide_size: true)
        client = Channels::Email::ImapClient.new("127.0.0.1", server.port, "me@example.com", "p",
          tls: false, max_message_bytes: 1024)
        client.login
        client.select
        mails = client.fetch_since("0")
        client.logout
        client.close

        mails.size.should eq(1)
        mail = mails[0]
        mail.raw.should be_nil
        placeholder = mail.parsed || raise "missing conservative placeholder"
        placeholder.from.should eq("missing@example.com")
        placeholder.subject.should eq("no size")
        placeholder.text.should contain("unknown")
        placeholder.text.should contain("RFC822.SIZE missing")
        placeholder.text.should contain("not downloaded")
        placeholder.text.should_not contain("body not fetched")
        server.seen_commands.any?(&.includes?("BODY.PEEK[]")).should be_false
        server.seen_commands.any?(&.includes?("HEADER.FIELDS")).should be_true
      ensure
        server.close
      end
    end

    it "adapter 预检超限：照常投递头部占位、推进游标，不写原件与索引（enabled=true 也不落盘）" do
      server = PrecheckFakeImap.new
      server.serve
      dir = Path[Dir.tempdir, "sebas-email-precheck-adapter", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      bus = Platform::Bus::Bus.new(8)
      account = Platform::Config::EmailAccount.from_yaml(
        "id: precheck-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\n" \
        "credentials: { user: me@example.com, password: p }"
      )
      raw = "From: Big <big@example.com>\r\nSubject: too big\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nBIG-BODY-MARKER\r\n"
      server.add_mail("1", raw, hide_size: false)
      store = Platform::Store::Store.new(dir / "store.db")
      adapter = Channels::Email::EmailChannelAdapter.new(
        account, bus, idle_poll: 2.seconds,
        imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
        smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none",
        inbound_raw: Platform::Config::InboundRawConfig.new(enabled: true, max_message_bytes: 64, retain_days: 30),
        store: store, data_dir: dir
      )
      begin
        adapter.start
        event = bus.receive?(5.seconds).should be_a(Platform::Bus::InboundMessage)
        event.content.should contain("not downloaded")
        event.content.should contain("正文与附件未下载")
        event.content.should_not contain("BIG-BODY-MARKER")
        event.source.try(&.subject).should eq("too big")
        event.source.try(&.sender_name).should eq("Big")
        event.event_id.should eq("email:precheck-mailbox:7:1")
        precheck_wait(2.seconds) { server.seen_commands.any?(&.includes?("RFC822.SIZE")) }.should be_true
        server.seen_commands.any?(&.includes?("BODY.PEEK[]")).should be_false
        Dir.exists?(dir / "inbound_raw").should be_false
        store.inbound_raw_count.should eq(0)
      ensure
        adapter.stop
        store.close
        bus.close
        server.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
