# spec-external-ok: 本机 FakeSmtpServer + Gateway/provider 捕获，无外部网络
require "spec"
require "file_utils"
require "digest/sha256"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

private def raw_gateway_yaml(inbound_raw_yaml : String = "enabled: false\nmax_message_bytes: 26214400\nretain_days: 30",
                             with_reception : Bool = false,
                             extra_account : Bool = false,
                             password : String = "p",
                             session_yaml : String = "") : String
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
      "        credentials: { user: extra@example.com, password: p }",
    ])
  end
  lines << "agents:"
  lines << "  main: { model: fake/chat }"
  lines << "  reception: { model: fake/reception }" if with_reception
  lines << "bindings:"
  lines << "  - { channel: email, account: test-acc, peer: \"known@example.com\", agent: main }"
  lines.join("\n") + "\n"
end

private def raw_gateway_provider(model : String) : ::Sebas::Providers::FakeProvider
  provider = ::Sebas::Providers::FakeProvider.new(model, ["ack"])
  provider.stream_script = [["ack"]]
  provider
end

private def raw_gateway_email_adapter(gateway : ::Sebas::Platform::CLI::Gateway,
                                      smtp : FakeSmtpServer) : ::Sebas::Channels::Email::EmailChannelAdapter
  ::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  )
end

module Sebas
  describe "Gateway inbound_raw 装配与索引（M12.3-WP2 #1039 E7/E8）" do
    it "启动快照、热更新替换已运行 adapter 快照、非法候选保旧，新建账号与凭据轮换同快照" do
      dir = gateway_tmp_dir("inbound-raw-reload")
      path = dir / "config.yaml"
      base = raw_gateway_yaml("enabled: false\nmax_message_bytes: 26214400\nretain_days: 30")
      File.write(path, base)
      config = Platform::Config::Loader.from_content(base, dir)
      gateway = Platform::CLI::Gateway.new(config, dir, path.to_s) do |agent, _key|
        raw_gateway_provider(agent.model)
      end
      begin
        adapter = gateway.channels.find("email", "test-acc").as(Channels::Email::EmailChannelAdapter)
        adapter.inbound_raw.enabled?.should be_false
        adapter.inbound_raw.retain_days.should eq(30)

        updated = raw_gateway_yaml("enabled: true\nmax_message_bytes: 26214400\nretain_days: 7",
          extra_account: true)
        manager = gateway.reload_manager || raise "missing reload manager"
        manager.reload_from_content(updated).accepted.should be_true
        adapter.inbound_raw.enabled?.should be_true
        adapter.inbound_raw.retain_days.should eq(7)
        new_adapter = gateway.channels.find("email", "extra-acc").as(Channels::Email::EmailChannelAdapter)
        new_adapter.inbound_raw.enabled?.should be_true
        new_adapter.inbound_raw.retain_days.should eq(7)

        invalid = raw_gateway_yaml("enabled: true\nmax_message_bytes: 0\nretain_days: 7",
          extra_account: true)
        rejected = manager.reload_from_content(invalid)
        rejected.accepted.should be_false
        rejected.errors.join("\n").should contain("inbound_raw.max_message_bytes")
        adapter.inbound_raw.retain_days.should eq(7)
        Platform::Config::CURRENT.get.inbound_raw.retain_days.should eq(7)

        rotated = raw_gateway_yaml("enabled: true\nmax_message_bytes: 26214400\nretain_days: 11",
          extra_account: true, password: "p2")
        manager.reload_from_content(rotated).accepted.should be_true
        replaced = gateway.channels.find("email", "test-acc").as(Channels::Email::EmailChannelAdapter)
        replaced.should_not be(adapter)
        replaced.inbound_raw.retain_days.should eq(11)
        replaced.inbound_raw.enabled?.should be_true
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end

    it "admission accepted（普通与前台）写索引且重复幂等；无文件与 rejected 不建行" do
      dir = gateway_tmp_dir("inbound-raw-index")
      base = raw_gateway_yaml("enabled: true\nmax_message_bytes: 26214400\nretain_days: 30",
        with_reception: true)
      config = Platform::Config::Loader.from_content(base, dir)
      gateway = Platform::CLI::Gateway.new(config, dir) do |agent, _key|
        raw_gateway_provider(agent.model)
      end
      smtp = FakeSmtpServer.new
      smtp.serve
      begin
        gateway.channels.register(raw_gateway_email_adapter(gateway, smtp))
        raw_accepted = "From: alice@example.com\r\nSubject: accepted\r\n\r\nbody accepted\r\n"
        gateway.store.write_inbound_raw_file("evt-accepted", raw_accepted)
        gateway.store.write_inbound_raw_file("evt-nofile", "will not exist")
        File.delete(gateway.store.inbound_raw_file_path("evt-nofile"))
        gateway.store.write_inbound_raw_file("evt-front", "From: stranger@example.com\r\nSubject: front\r\n\r\nfront body\r\n")

        accepted = Platform::Bus::InboundMessage.new(
          "evt-accepted", "email", "test-acc", "known@example.com", "hello accepted"
        )
        gateway.bus.publish(accepted)
        gateway.bus.publish(accepted) # duplicate admission：不得新增行
        gateway.bus.publish(Platform::Bus::InboundMessage.new(
          "evt-nofile", "email", "test-acc", "known@example.com", "no raw file"
        ))
        front = Platform::Bus::InboundMessage.new(
          "evt-front", "email", "test-acc", "stranger@example.com", "front hello"
        )
        gateway.bus.publish(front)
        gateway.run
        wait_for(10.seconds) do
          gateway.store.intent_status("evt-accepted") == "done" &&
            gateway.store.intent_status("evt-nofile") == "done" &&
            gateway.store.intent_status("evt-front") == "done"
        end.should be_true

        row = gateway.store.inbound_raw?("evt-accepted") || raise "missing accepted row"
        row.session_key.should eq("agent:main:test-acc:email:known@example.com")
        row.channel_type.should eq("email")
        row.account_id.should eq("test-acc")
        row.peer.should eq("known@example.com")
        row.bytes.should eq(raw_accepted.bytesize)
        row.sha256.should eq(Digest::SHA256.hexdigest(raw_accepted))
        row.path.should eq("inbound_raw/#{Digest::SHA256.hexdigest("evt-accepted")}.eml")
        gateway.store.inbound_raw?("evt-nofile").should be_nil
        gateway.store.inbound_raw_count.should eq(2)
        front_row = gateway.store.inbound_raw?("evt-front") || raise "missing front row"
        front_row.session_key.should eq(
          ::Sebas::Agents::Reception.session_key_for("email", "test-acc", "stranger@example.com"))
        front_row.peer.should eq("stranger@example.com")
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
      end
    end

    it "admission rejected 不写索引（容量拒绝，即使原件文件存在）" do
      dir = gateway_tmp_dir("inbound-raw-reject")
      session_yaml = "batch_mode: queue\nqueue: { max_pending_batches: 1, max_pending_bytes: 1 }"
      base = raw_gateway_yaml("enabled: true\nmax_message_bytes: 26214400\nretain_days: 30",
        session_yaml: session_yaml)
      config = Platform::Config::Loader.from_content(base, dir)
      gateway = Platform::CLI::Gateway.new(config, dir) do |agent, _key|
        raw_gateway_provider(agent.model)
      end
      smtp = FakeSmtpServer.new
      smtp.serve
      begin
        gateway.channels.register(raw_gateway_email_adapter(gateway, smtp))
        gateway.store.write_inbound_raw_file("evt-rejected", "From: a@example.com\r\nSubject: rej\r\n\r\nbody\r\n")
        event = Platform::Bus::InboundMessage.new(
          "evt-rejected", "email", "test-acc", "known@example.com", "payload larger than one byte"
        )
        session_key = Agents.session_key("main", "test-acc", "email", "known@example.com")
        gateway.bus.publish(event)
        gateway.run
        wait_for(10.seconds) do
          gateway.scheduling.session_metrics(session_key).fetch("rejected_capacity", 0_i64) > 0
        end.should be_true
        gateway.store.inbound_raw?("evt-rejected").should be_nil
        gateway.store.inbound_raw_count.should eq(0)
        gateway.store.session_input?("evt-rejected").should be_false
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
