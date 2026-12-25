require "spec"
require "file_utils"
require "log/spec"
require "../../../src/platform/store/store"
require "../../../src/platform/config/inbound_raw_config"
require "../../../src/tools/message_raw_tool"
require "../../../src/tools/executor"

private def sweep_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-inbound-sweep", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

private def seed_raw_row(store : Sebas::Platform::Store::Store, event_id : String,
                         received_at : String, raw : String = "From: a@example.com\r\n\r\nbody\r\n",
                         session : String = "agent:main:acc:email:a@example.com") : Nil
  store.write_inbound_raw_file(event_id, raw)
  store.record_inbound_raw(event_id, session, "email", "acc", "a@example.com", received_at).should be_true
end

module Sebas
  describe "inbound_raw 清理 sweep（M12.3-WP3 #1040）" do
    it "到期行删除 .eml/附件目录/索引行；文件缺失告警并清行；fresh 保留；幂等" do
      dir = sweep_dir("expired")
      store = Platform::Store::Store.new(dir / "store.db")
      begin
        now = Time.utc
        old = (now - 31.days).to_rfc3339
        fresh = now.to_rfc3339
        seed_raw_row(store, "evt-old", old)
        old_path = store.inbound_raw_file_path("evt-old")
        old_att = store.write_inbound_raw_attachment("evt-old", 1, "old.txt", "old".to_slice)
        File.exists?(old_att[0]).should be_true
        seed_raw_row(store, "evt-fresh", fresh)
        fresh_path = store.inbound_raw_file_path("evt-fresh")
        fresh_att = store.write_inbound_raw_attachment("evt-fresh", 1, "fresh.txt", "fresh".to_slice)
        store.insert_inbound_raw(Platform::Store::InboundRawRow.new(
          "evt-missing", "agent:main:acc:email:a@example.com", "email", "acc", "a@example.com",
          10, "0" * 64, "inbound_raw/#{Platform::Store::InboundRawFiles.event_hash("evt-missing")}.eml", old
        )).should be_true

        report = nil
        ::Log.capture("sebas.platform.store.inbound_raw", :warn) do |logs|
          report = store.sweep(now, 30)
          logs.check(:warn, /inbound_raw file missing during sweep \(event=evt-missing/)
        end
        r = report || raise "missing sweep report"
        r.rows_deleted.should eq(2)
        r.files_deleted.should eq(1)
        r.dirs_deleted.should eq(2)
        r.missing_files.should eq(1)
        r.failures.should eq(0)
        File.exists?(old_path).should be_false
        File.exists?(old_att[0]).should be_false
        Dir.exists?(old_att[0].parent).should be_false
        store.inbound_raw?("evt-old").should be_nil
        store.inbound_raw?("evt-missing").should be_nil
        store.inbound_raw?("evt-fresh").should_not be_nil
        File.exists?(fresh_path).should be_true
        File.exists?(fresh_att[0]).should be_true

        second = store.sweep(now, 30)
        second.empty?.should be_true
        second.failures.should eq(0)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "清理无索引孤儿 .eml/附件目录（mtime>24h）、残留 .part/.tmp；fresh 孤儿与已索引文件不动" do
      dir = sweep_dir("orphans")
      store = Platform::Store::Store.new(dir / "store.db")
      begin
        now = Time.utc
        seed_raw_row(store, "evt-indexed", now.to_rfc3339)
        files = store.inbound_raw_files
        root = files.root
        old_point = now - 25.hours
        orphan_old = root / "orphan-old.eml"
        File.write(orphan_old, "old orphan")
        File.utime(old_point, old_point, orphan_old)
        orphan_fresh = root / "orphan-fresh.eml"
        File.write(orphan_fresh, "fresh orphan")
        dead_dir = root / "deadbeef"
        dead_att = dead_dir / "attachments"
        Dir.mkdir_p(dead_att)
        File.write(dead_att / "x.txt", "x")
        part_nested = root / "deadbeef" / "nested.tmp.123"
        File.write(part_nested, "tmp")
        File.utime(old_point, old_point, dead_att)
        File.utime(old_point, old_point, dead_dir)
        part_root = root / "leftover.eml.part"
        File.write(part_root, "partial")

        report = store.sweep(now, 30)
        report.orphan_files_deleted.should eq(1)
        report.orphan_dirs_deleted.should eq(1)
        report.temp_files_deleted.should eq(2)
        report.failures.should eq(0)
        File.exists?(orphan_old).should be_false
        File.exists?(orphan_fresh).should be_true
        Dir.exists?(dead_dir).should be_false
        File.exists?(part_root).should be_false
        File.exists?(part_nested).should be_false
        File.exists?(store.inbound_raw_file_path("evt-indexed")).should be_true

        store.sweep(now, 30).empty?.should be_true
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "单行失败隔离：非法索引 path 计失败且不越界删除，其它到期项正常清理" do
      dir = sweep_dir("failure")
      store = Platform::Store::Store.new(dir / "store.db")
      begin
        now = Time.utc
        old = (now - 31.days).to_rfc3339
        seed_raw_row(store, "evt-good", old)
        bad = store.insert_inbound_raw(Platform::Store::InboundRawRow.new(
          "evt-bad-path", "agent:main:acc:email:a@example.com", "email", "acc", "a@example.com",
          3, "abc", "../outside.eml", old
        ))
        bad.should be_true
        outside = dir / "outside.eml"
        File.write(outside, "keep")
        report = store.sweep(now, 30)
        report.failures.should eq(1)
        report.rows_deleted.should eq(1)
        store.inbound_raw?("evt-good").should be_nil
        store.inbound_raw?("evt-bad-path").should_not be_nil
        File.exists?(store.inbound_raw_file_path("evt-good")).should be_false
        File.exists?(outside).should be_true
        File.read(outside).should eq("keep")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "清理后 message.raw 明确 raw_unavailable（不留可读内容）" do
      dir = sweep_dir("tool")
      store = Platform::Store::Store.new(dir / "store.db")
      begin
        now = Time.utc
        old = (now - 31.days).to_rfc3339
        seed_raw_row(store, "evt-sweep", old, "From: a@example.com\r\nSubject: secret-ish\r\n\r\nBODY-SWEPT\r\n")
        store.sweep(now, 30).rows_deleted.should eq(1)
        store.inbound_raw?("evt-sweep").should be_nil
        File.exists?(store.inbound_raw_file_path("evt-sweep")).should be_false

        config = Platform::Config::InboundRawConfig.new(enabled: true, max_message_bytes: 26_214_400, retain_days: 30)
        tool = Tools::MessageRawTool.new(config)
        ctx = Tools::ToolContext.new("agent:main:acc:email:a@example.com", "acc", "ctx-event", store)
        result = tool.run(JSON.parse(%({"event_id":"evt-sweep"})), ctx)
        result.ok?.should be_false
        result.code.should eq("raw_unavailable")
        result.to_s.should_not contain("BODY-SWEPT")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
