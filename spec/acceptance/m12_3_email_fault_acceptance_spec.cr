# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅临时目录、真实本地 Gateway/store/调度、本机 Fake IMAP/SMTP 与脚本 Provider；不访问外部网络/真实邮箱
require "spec"
require "../support/m12_3_acceptance_support"

module Sebas
  describe "M12.3-WP5 故障注入与安全边界独立验收（E8/E11/E13/E14/E15）" do
    it "E8/E14 raw 写盘失败、半写临时文件、缺失/过期/清理墓碑、无效附件名与路径穿越、失败隔离" do
      dir = M123Acc.tmp_dir("raw-faults")
      provider = M123CaptureProvider.new("fake/chat", "ack")
      gateway = M123Acc.capture_gateway(dir, provider,
        inbound_raw_yaml: "enabled: true\nmax_message_bytes: 26214400\nretain_days: 30",
        binding_peer: "*")
      previous = Platform::Config::CURRENT.get
      server = FakeImapServer.new
      server.serve
      smtp = FakeSmtpServer.new
      smtp.serve
      adapter = M123Acc.imap_adapter(server, gateway, gateway.config.inbound_raw, smtp)
      begin
        File.write(dir / "inbound_raw", "blocked by regular file")
        adapter.start
        M123Acc.wait_until(5.seconds) { server.seen_commands.any?(&.includes?("IDLE")) }.should be_true
        server.add_mail("1", "Alice <alice@example.com>", "fail one", "DECODED-ONE-MARK")
        first = gateway.bus.receive?(5.seconds).should be_a(Platform::Bus::InboundMessage)
        first.content.should eq("DECODED-ONE-MARK")
        first.content.should_not contain("message.raw")
        server.add_mail("2", "Bob <bob@example.com>", "fail two", "DECODED-TWO-MARK")
        second = gateway.bus.receive?(5.seconds).should be_a(Platform::Bus::InboundMessage)
        second.event_id.should eq("email:test-acc:1:2")
        second.content.should eq("DECODED-TWO-MARK")
        second.content.should_not contain("message.raw")
        gateway.store.inbound_raw_count.should eq(0)
        File.read(dir / "inbound_raw").should eq("blocked by regular file")
        adapter.stop
        File.delete(dir / "inbound_raw")

        now = Time.utc
        old = (now - 31.days).to_rfc3339
        session = "agent:main:test-acc:email:a@example.com"
        gateway.store.write_inbound_raw_file("evt-expired-old", "From: a@example.com\r\n\r\nOLD-BODY-MARK\r\n")
        gateway.store.record_inbound_raw("evt-expired-old", session, "email", "test-acc",
          "a@example.com", old).should be_true
        old_att = gateway.store.write_inbound_raw_attachment("evt-expired-old", 1, "old.txt", "old".to_slice)
        gateway.store.write_inbound_raw_file("evt-fresh", "From: f@example.com\r\n\r\nFRESH-BODY-MARK\r\n")
        gateway.store.record_inbound_raw("evt-fresh", session, "email", "test-acc",
          "f@example.com", now.to_rfc3339).should be_true
        gateway.store.insert_inbound_raw(Platform::Store::InboundRawRow.new(
          "evt-missing-old", session, "email", "test-acc", "m@example.com",
          10, "0" * 64, "inbound_raw/#{Platform::Store::InboundRawFiles.event_hash("evt-missing-old")}.eml",
          old)).should be_true

        files = gateway.store.inbound_raw_files
        root = files.root
        old_point = now - 25.hours
        orphan_old = root / "orphan-old.eml"
        File.write(orphan_old, "old orphan")
        File.utime(old_point, old_point, orphan_old)
        orphan_fresh = root / "orphan-fresh.eml"
        File.write(orphan_fresh, "fresh orphan")
        dead_hash = root / "deadcafe"
        dead_att = dead_hash / "attachments"
        Dir.mkdir_p(dead_att)
        dead_tmp = dead_att / "half.part"
        File.write(dead_tmp, "partial")
        File.utime(old_point, old_point, dead_att)
        File.utime(old_point, old_point, dead_hash)
        leftover = root / ".leftover.eml.tmp"
        File.write(leftover, "partial write")

        outside = dir / "outside.eml"
        File.write(outside, "OUTSIDE-KEEP")
        gateway.store.insert_inbound_raw(Platform::Store::InboundRawRow.new(
          "evt-bad-path", session, "email", "test-acc", "b@example.com",
          3, "abc", "../outside.eml", old)).should be_true

        report = gateway.store.sweep(now, 30)
        report.rows_deleted.should be >= 2
        report.files_deleted.should be >= 1
        report.missing_files.should be >= 1
        report.orphan_files_deleted.should be >= 1
        report.orphan_dirs_deleted.should be >= 1
        report.temp_files_deleted.should be >= 1
        report.failures.should eq(1)
        File.exists?(gateway.store.inbound_raw_file_path("evt-expired-old")).should be_false
        File.exists?(old_att[0]).should be_false
        Dir.exists?(old_att[0].parent).should be_false
        gateway.store.inbound_raw?("evt-expired-old").should be_nil
        gateway.store.inbound_raw_swept?("evt-expired-old").should be_true
        gateway.store.inbound_raw?("evt-missing-old").should be_nil
        gateway.store.inbound_raw?("evt-bad-path").should_not be_nil
        File.exists?(outside).should be_true
        File.read(outside).should eq("OUTSIDE-KEEP")
        File.exists?(gateway.store.inbound_raw_file_path("evt-fresh")).should be_true
        gateway.store.inbound_raw?("evt-fresh").should_not be_nil
        File.exists?(orphan_old).should be_false
        File.exists?(orphan_fresh).should be_true
        Dir.exists?(dead_hash).should be_false
        File.exists?(leftover).should be_false

        gateway.store.delete_inbound_raw("evt-bad-path")
        second = gateway.store.sweep(now, 30)
        second.failures.should eq(0)
        second.rows_deleted.should eq(0)
        second.files_deleted.should eq(0)
        second.orphan_files_deleted.should eq(0)

        unswept_raw = M123Acc.mime_raw(
          "From: unswept@example.com\r\nSubject: UNSWEPT-SUBJECT\r\nContent-Type: text/plain; charset=utf-8",
          "UNSWEPT-BODY-MARK")
        gateway.store.write_inbound_raw_file("evt-expired-unswept", unswept_raw)
        gateway.store.insert_inbound_raw(Platform::Store::InboundRawRow.new(
          "evt-expired-unswept", session, "email", "test-acc", "unswept@example.com",
          unswept_raw.bytesize, Digest::SHA256.hexdigest(unswept_raw),
          "inbound_raw/#{Platform::Store::InboundRawFiles.event_hash("evt-expired-unswept")}.eml",
          old)).should be_true

        tool = Tools::MessageRawTool.new(Platform::Config::InboundRawConfig.new(
          enabled: true, max_message_bytes: 26_214_400, retain_days: 30))
        ctx = M123Acc.real_context(gateway, session)
        swept = tool.run(JSON.parse(%({"event_id":"evt-expired-old"})), ctx)
        swept.ok?.should be_false
        swept.code.should eq("raw_unavailable")
        swept.output.to_s.should_not contain("OLD-BODY-MARK")
        swept_att = tool.run(JSON.parse(%({"event_id":"evt-expired-old","attachment":1})), ctx)
        swept_att.code.should eq("raw_unavailable")
        unswept = tool.run(JSON.parse(%({"event_id":"evt-expired-unswept"})), ctx)
        unswept.ok?.should be_false
        unswept.code.should eq("raw_unavailable")
        unswept.output.to_s.should_not contain("UNSWEPT-BODY-MARK")
        unswept_att = tool.run(JSON.parse(%({"event_id":"evt-expired-unswept","attachment":1})), ctx)
        unswept_att.code.should eq("raw_unavailable")

        %w[../outside.eml inbound_raw/../outside.eml /absolute/x.eml C:/drive/x.eml inbound_raw/a/../../x.eml other/x.eml].each do |bad|
          expect_raises(Platform::Store::StoreError) do
            files.validate_relative_path!(bad)
          end
        end
        files.validate_relative_path!("inbound_raw/ok.eml").should eq(dir / "inbound_raw" / "ok.eml")
        Platform::Store::InboundRawFiles.sanitize_attachment_filename("../../evil.txt", 1).should eq("evil.txt")
        Platform::Store::InboundRawFiles.sanitize_attachment_filename("..", 2).should eq("_")
        Platform::Store::InboundRawFiles.sanitize_attachment_filename("a/b\\c\x01.txt", 3).should eq("c.txt")
        att = gateway.store.write_inbound_raw_attachment("evt-fresh", 1, "../../escape.txt", "safe".to_slice)
        attachments_root = dir / "inbound_raw" / Digest::SHA256.hexdigest("evt-fresh") / "attachments"
        att[0].expand.to_s.tr("\\", "/").should start_with(attachments_root.expand.to_s.tr("\\", "/") + "/")
        att[0].basename.should eq("1-escape.txt")
        File.exists?(dir / "escape.txt").should be_false
        File.exists?(dir / "inbound_raw" / "escape.txt").should be_false

        # 默认关闭不落任何原件；启用时 vault 不该混入 raw 正文（vault 仅承载凭据）。
        vault_path = dir / "secrets.vault"
        if File.exists?(vault_path)
          vault_bytes = File.open(vault_path, "rb", &.getb_to_end)
          String.new(vault_bytes).scrub.should_not contain("FRESH-BODY-MARK")
        end
        gateway.store.write_inbound_raw_file("evt-marker", "VAULT-UNRELATED-RAW-MARK")
        gateway.store.record_inbound_raw("evt-marker", session, "email", "test-acc", "x@example.com").should be_true
        if File.exists?(vault_path)
          vault_bytes = File.open(vault_path, "rb", &.getb_to_end)
          String.new(vault_bytes).scrub.should_not contain("VAULT-UNRELATED-RAW-MARK")
        end
      ensure
        adapter.stop
        server.close rescue nil
        smtp.close rescue nil
        gateway.shutdown rescue nil
        Platform::Config::CURRENT.set(previous)
        M123Acc.cleanup(dir)
      end
    end

    it "E13 admission rejected 容量场景（普通与前台）只记元数据不写 raw 索引；不支持渠道与秘密隔离" do
      dir = M123Acc.tmp_dir("capacity-drop")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = M123CaptureProvider.new("fake/chat", "never")
      session_yaml = "batch_mode: queue\nqueue: { max_pending_bytes: 1 }"
      gateway = M123Acc.capture_gateway(dir, provider,
        inbound_raw_yaml: "enabled: true\nmax_message_bytes: 26214400\nretain_days: 30",
        session_yaml: session_yaml)
      previous = Platform::Config::CURRENT.get
      begin
        gateway.channels.register(M123Acc.smtp_adapter(gateway, smtp))
        gateway.store.write_inbound_raw_file("evt-cap", "From: a@example.com\r\n\r\nCAP-RAW-SECRET\r\n")
        gateway.store.insert_inbound_raw(Platform::Store::InboundRawRow.new(
          "evt-cap", "agent:main:test-acc:email:known@example.com", "email", "test-acc", "known@example.com",
          29, Digest::SHA256.hexdigest("From: a@example.com\r\n\r\nCAP-RAW-SECRET\r\n"),
          "inbound_raw/#{Platform::Store::InboundRawFiles.event_hash("evt-cap")}.eml",
          Time.utc.to_rfc3339)).should be_true
        gateway.store.delete_inbound_raw("evt-cap")
        event = M123Acc.event("evt-cap", "payload larger than one byte")
        gateway.bus.publish(event)
        gateway.run
        M123Acc.wait_until(10.seconds) do
          gateway.store.inbound_drops(10).any? { |drop| drop.event_id == "evt-cap" }
        end.should be_true
        row = gateway.store.inbound_drops(10).find! { |drop| drop.event_id == "evt-cap" }
        row.reason.should eq("admission_rejected")
        row.session_key.should eq("agent:main:test-acc:email:known@example.com")
        row.channel_type.should eq("email")
        row.account_id.should eq("test-acc")
        row.peer.should eq("known@example.com")
        row.bytes.should eq("payload larger than one byte".bytesize)
        gateway.store.inbound_raw?("evt-cap").should be_nil
        gateway.store.inbound_raw_count.should eq(0)
        gateway.store.inbound_drops(10).any? { |drop| drop.reason == "no_binding" }.should be_false

        front_dir = M123Acc.tmp_dir("capacity-front")
        front_gateway = M123Acc.capture_gateway(front_dir, provider,
          reception: true, session_yaml: session_yaml)
        previous_front = Platform::Config::CURRENT.get
        begin
          front_gateway.bus.publish(M123Acc.event("evt-front-cap", "front payload too large", peer: "stranger@example.com"))
          front_gateway.run
          M123Acc.wait_until(10.seconds) do
            front_gateway.store.inbound_drops(10).any? { |drop| drop.event_id == "evt-front-cap" }
          end.should be_true
          front = front_gateway.store.inbound_drops(10).find! { |drop| drop.event_id == "evt-front-cap" }
          front.reason.should eq("admission_rejected")
          front.session_key.should eq(Agents::Reception.session_key_for("email", "test-acc", "stranger@example.com"))
          front.peer.should eq("stranger@example.com")
          front.bytes.should eq("front payload too large".bytesize)
          front_gateway.store.inbound_drops(10).any? { |drop| drop.reason == "no_binding" }.should be_false
          front_gateway.store.inbound_raw_count.should eq(0)

          raw = gateway.store.inbound_drops(10).first
          raw.inspect.should_not contain("payload larger")
          raw.inspect.should_not contain("SECRET")
          vault_path = dir / "secrets.vault"
          if File.exists?(vault_path)
            vault_text = String.new(File.open(vault_path, "rb", &.getb_to_end)).scrub
            vault_text.should_not contain("CAP-RAW-SECRET")
            vault_text.should_not contain("payload larger")
          end
        ensure
          front_gateway.shutdown rescue nil
          Platform::Config::CURRENT.set(previous_front)
          M123Acc.cleanup(front_dir)
        end
      ensure
        gateway.shutdown rescue nil
        smtp.close rescue nil
        Platform::Config::CURRENT.set(previous)
        M123Acc.cleanup(dir)
      end
    end

    it "E15 对照组：纯文本邮件、非 email SourceContext、session.read、tools.allow 与既有命令/MCP 入口不回归" do
      dir = M123Acc.tmp_dir("controls")
      smtp = FakeSmtpServer.new
      smtp.serve
      provider = M123CaptureProvider.new("fake/chat", "ack")
      gateway = M123Acc.capture_gateway(dir, provider)
      previous = Platform::Config::CURRENT.get
      begin
        gateway.channels.register(M123Acc.smtp_adapter(gateway, smtp))
        plain = M123Acc.event("evt-plain-control", "PLAIN-CONTROL-BODY")
        gateway.bus.publish(plain)
        gateway.run
        M123Acc.wait_until(10.seconds) { gateway.store.intent_status("evt-plain-control") == "done" }.should be_true
        plain_users = provider.seen.flatten.select { |message| message.role == "user" }.map(&.content)
        plain_users.any?(&.includes?("PLAIN-CONTROL-BODY")).should be_true
        plain_users.any?(&.includes?("message.raw")).should be_false

        lark_source = Platform::Bus::SourceContext.new("p2p", "ou_1")
        lark_event = M123Acc.event("evt-lark-control", "lark body", channel: "lark",
          account: "lark-acc", peer: "ou_1", source: lark_source)
        lark_tag = Platform::Bus::MessageSource.of(lark_event).tag
        lark_tag.should contain("channel=lark")
        lark_tag.should_not contain("sender_name=")
        lark_tag.should_not contain("subject=")
        Platform::Bus::MessageSource.from_session_key("agent:main:internal:collaboration:other").should be_nil
        Platform::Bus::MessageSource.from_session_key("agent:main:test-acc:email:known@example.com").try(&.channel).should eq("email")

        restricted_agent = Platform::Config::AgentConfig.from_yaml(
          "model: test\ntools:\n  allow:\n    - session.read\n")
        restricted = Tools::Face.build(gateway.channels, nil, restricted_agent, false, config: gateway.config)
        restricted.names.should eq(["session.read"])
        restricted.excluded.map { |e| {e.name, e.source, e.reason} }.should contain({"message.raw", "base", "tools.allow"})
        front = Tools::Face.build_with_allow(gateway.channels, nil, ["*"], true, config: gateway.config)
        front.names.should eq(["session.read", "config.view_self"])
        front.excluded.map { |e| {e.name, e.source, e.reason} }.should contain({"message.raw", "base", "front_desk_narrowed"})
        Agents::Reception::READ_ONLY_TOOLS.should eq(["session.read", "config.view_self"])
        Orchestration::Fork::Capability::DEFAULT_READ_ONLY.should eq(["memory.search", "session.read"])

        session = Agents.session_key("main", "test-acc", "email", "known@example.com")
        gateway.store.append_transcript(session, "user", "SESSION-READ-CONTROL")
        registry = Tools.default_registry(gateway.channels, gateway.config.inbound_raw)
        executor = Tools::Executor.new(registry, gateway.channels)
        ctx = M123Acc.real_context(gateway, session)
        read = executor.run("session.read", JSON.parse("{}"), ctx)
        read.ok?.should be_true
        read.output.to_s.should contain("SESSION-READ-CONTROL")
        foreign_ctx = M123Acc.real_context(gateway, "agent:main:test-acc:email:other@example.com")
        executor.run("session.read", JSON.parse(%({"session_key":"#{session}"})), foreign_ctx).code.should eq("scope_denied")

        Admin::Service::Commands.known?("inbound.drops.list").should be_true
        Admin::Service::Commands.known?("mcp.bridge.tools.list").should be_true
        Admin::Service::Commands.known?("tools.list").should be_true
        Admin::Service::Commands.known?("sessions.list").should be_true
        Admin::IPC::CAPABILITIES.should contain("inbound.drops.list")
        ::Sebas::Admin::Service::Commands::REGISTRY.names.size.should eq(85)
      ensure
        gateway.shutdown rescue nil
        smtp.close rescue nil
        Platform::Config::CURRENT.set(previous)
        M123Acc.cleanup(dir)
      end
    end
  end
end
