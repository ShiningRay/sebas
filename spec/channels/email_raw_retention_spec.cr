# spec-external-ok: 仅连接本机 FakeImapServer，不访问外部网络
require "spec"
require "file_utils"
require "digest/sha256"
require "../../src/channels/email/adapter"
require "../../src/platform/store/store"
require "../support/fake_imap_server"

private def raw_wait(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

private def raw_adapter(server : FakeImapServer, bus : ::Sebas::Platform::Bus::Bus,
                        store : ::Sebas::Platform::Store::Store,
                        inbound_raw : ::Sebas::Platform::Config::InboundRawConfig) : ::Sebas::Channels::Email::EmailChannelAdapter
  account = ::Sebas::Platform::Config::EmailAccount.from_yaml(
    "id: test-mailbox\nplatform: 127.0.0.1\nreceive: imap-idle\n" \
    "credentials: { user: me@example.com, password: p }"
  )
  ::Sebas::Channels::Email::EmailChannelAdapter.new(
    account, bus, idle_poll: 2.seconds,
    imap_host: "127.0.0.1", imap_port: server.port, imap_tls: false,
    smtp_host: "127.0.0.1", smtp_port: 1, smtp_tls: "none",
    inbound_raw: inbound_raw, store: store, data_dir: store.path.parent
  )
end

private def raw_receive(bus : ::Sebas::Platform::Bus::Bus, seconds : Time::Span = 5.seconds) : ::Sebas::Platform::Bus::InboundMessage
  event = bus.receive?(seconds)
  event.should be_a(::Sebas::Platform::Bus::InboundMessage)
  event.as(::Sebas::Platform::Bus::InboundMessage)
end

module Sebas
  describe "email 原件留存适配器接线（M12.3-WP2 #1039 E7/E8）" do
    it "默认关闭：不建 inbound_raw 目录、不落文件、正文无留存提示" do
      server = FakeImapServer.new
      server.serve
      dir = Path[Dir.tempdir, "sebas-raw-off", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      store = Platform::Store::Store.new(dir / "sebas.db")
      bus = Platform::Bus::Bus.new(8)
      adapter = raw_adapter(server, bus, store, Platform::Config::InboundRawConfig.new)
      adapter.start
      begin
        raw_wait(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        server.add_mail("1", "Alice <alice@example.com>", "off", "plain body off")
        msg = raw_receive(bus)
        msg.content.should eq("plain body off")
        msg.content.should_not contain("message.raw")
        Dir.exists?(dir / "inbound_raw").should be_false
        store.inbound_raw_count.should eq(0)
      ensure
        adapter.stop
        bus.close
        server.close
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "启用：event_id 派生后原子写 raw、sha256 文件名/权限/内容可回读，正文附 event_id 提示" do
      server = FakeImapServer.new
      server.serve
      dir = Path[Dir.tempdir, "sebas-raw-on", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      store = Platform::Store::Store.new(dir / "sebas.db")
      bus = Platform::Bus::Bus.new(8)
      cfg = Platform::Config::InboundRawConfig.new(true, 26_214_400, 30)
      adapter = raw_adapter(server, bus, store, cfg)
      adapter.start
      begin
        raw_wait(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        server.add_mail("1", "Alice <alice@example.com>", "raw on", "retained body")
        msg = raw_receive(bus)
        event_id = msg.event_id
        event_id.should eq("email:test-mailbox:1:1")
        msg.content.should contain("retained body")
        msg.content.should contain("message.raw")
        msg.content.should contain(event_id)
        hash = Digest::SHA256.hexdigest(event_id)
        path = dir / "inbound_raw" / "#{hash}.eml"
        File.exists?(path).should be_true
        raw = File.read(path)
        raw.should contain("From: Alice <alice@example.com>")
        raw.should contain("retained body")
        raw.should_not contain("message.raw")
        {% if flag?(:unix) %}
          File.info(dir / "inbound_raw").permissions.value.to_i.should eq(0o700)
          File.info(path).permissions.value.to_i.should eq(0o600)
        {% end %}
        # 适配器只写文件，不写索引（索引由 Gateway admission 落库）。
        store.inbound_raw_count.should eq(0)
        (store.read_inbound_raw_file("inbound_raw/#{hash}.eml") || raise "missing raw").to_slice.should eq(raw.to_slice)
      ensure
        adapter.stop
        bus.close
        server.close
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "写盘失败只告警：已解码正文仍投递、无提示、游标继续推进到下一封" do
      server = FakeImapServer.new
      server.serve
      dir = Path[Dir.tempdir, "sebas-raw-fail", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      File.write(dir / "inbound_raw", "blocked by regular file") # 使 mkdir/写入失败
      store = Platform::Store::Store.new(dir / "sebas.db")
      bus = Platform::Bus::Bus.new(8)
      cfg = Platform::Config::InboundRawConfig.new(true, 26_214_400, 30)
      adapter = raw_adapter(server, bus, store, cfg)
      adapter.start
      begin
        raw_wait(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        server.add_mail("1", "Alice <alice@example.com>", "fail one", "decoded one")
        first = raw_receive(bus)
        first.content.should eq("decoded one")
        first.content.should_not contain("message.raw")
        server.add_mail("2", "Bob <bob@example.com>", "fail two", "decoded two")
        second = raw_receive(bus)
        second.content.should eq("decoded two")
        second.content.should_not contain("message.raw")
        second.event_id.should eq("email:test-mailbox:1:2")
        store.inbound_raw_count.should eq(0)
      ensure
        adapter.stop
        bus.close
        server.close
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "超过 max_message_bytes 不落盘且无提示；热替换快照后下一封生效" do
      server = FakeImapServer.new
      server.serve
      dir = Path[Dir.tempdir, "sebas-raw-limit", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      store = Platform::Store::Store.new(dir / "sebas.db")
      bus = Platform::Bus::Bus.new(8)
      small = Platform::Config::InboundRawConfig.new(true, 20, 30)
      adapter = raw_adapter(server, bus, store, small)
      adapter.start
      begin
        raw_wait(3.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        server.add_mail("1", "Alice <alice@example.com>", "oversize", "body too large for limit")
        first = raw_receive(bus)
        first.content.should eq("body too large for limit")
        first.content.should_not contain("message.raw")
        Dir.exists?(dir / "inbound_raw").should be_false

        # 热替换快照（模拟配置热更新成功后下一次收信按新快照执行）。
        adapter.inbound_raw = Platform::Config::InboundRawConfig.new(true, 26_214_400, 30)
        server.add_mail("2", "Alice <alice@example.com>", "now retained", "second body")
        second = raw_receive(bus)
        second.content.should contain("second body")
        second.content.should contain("message.raw")
        File.exists?(dir / "inbound_raw" / "#{Digest::SHA256.hexdigest(second.event_id)}.eml").should be_true
      ensure
        adapter.stop
        bus.close
        server.close
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
