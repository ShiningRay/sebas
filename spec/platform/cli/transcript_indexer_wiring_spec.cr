require "spec"
require "file_utils"
require "json"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"

def ix_gateway_config : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\nagents:\n  main: { model: fake/chat }\n"
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

module Sebas
  describe "TranscriptIndexer gateway 装配（M11.5-WP2 #972，契约 §4.3/§4.6 / E3/E14）" do
    it "E3 存量回填：run 启动后异步分批追平，启动与回填期间 append 正常且无 checkout_timeout" do
      dir = gateway_tmp_dir("transcript-indexer-backfill")
      key = "agent:main:acc:email:alice@example.com"
      seed = Platform::Store::Store.new(dir / "sebas.db")
      insert = ->(role : String, content : String) do
        seed.db.exec(
          "INSERT INTO transcripts (session_key, role, content, created_at) VALUES (?, ?, ?, ?)",
          key, role, content, "2026-12-24T10:00:00Z")
      end
      insert.call("user", "firstbatch alpha")
      399.times { |i| insert.call("user", "user backfill #{i}") }
      100.times { |i| insert.call("tool", "toolbackfill #{i}") }
      200.times { |i| insert.call("agent", "agent backfill #{i}") }
      300.times { |i| insert.call("user", "user more #{i}") }
      100.times { |i| insert.call("compaction", "compactionbackfill #{i}") }
      100.times { |i| insert.call("system", "systembackfill #{i}") }
      10.times { |i| insert.call("assistant", "assistantbackfill #{i}") }
      insert.call("user", "lastbatch omega")
      max_seed = seed.max_transcript_id.as(Int64)
      seed.close
      expected_seed_index = 901_i64 # user/agent 行数；tool/compaction/system/assistant 不入索引

      gateway = Platform::CLI::Gateway.new(ix_gateway_config, dir) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ok"])
      end
      indexer = gateway.transcript_indexer
      indexer.should be_a(::Sebas::Sessions::Search::TranscriptIndexer)
      idx = indexer.as(::Sebas::Sessions::Search::TranscriptIndexer)
      begin
        started = Time.instant
        gateway.run
        (Time.instant - started).should be < 3.seconds
        idx.running?.should be_true
        # 启动完成先于回填完成：此时仍有多批待追平（1211 行 / 每批 500 + 批间 20ms）。
        gateway.store.transcript_search_cursor.id.should be < max_seed

        # 回填期间 append 照常（不受批事务阻塞，无 checkout_timeout）。
        append_started = Time.instant
        live = gateway.store.append_transcript(key, "user", "live during backfill zeta")
        (Time.instant - append_started).should be < 3.seconds

        wait_for(15.seconds) { gateway.store.transcript_search_cursor.id == gateway.store.max_transcript_id }.should be_true
        gateway.store.db.query_one("SELECT COUNT(*) FROM search WHERE kind = 'session'", as: Int64)
          .should eq(expected_seed_index + 1)
        gateway.store.search_transcripts(Platform::Store::SearchText.to_match("firstbatch"), session_key: key).map(&.id).should eq([1_i64])
        gateway.store.search_transcripts(Platform::Store::SearchText.to_match("lastbatch"), session_key: key).size.should eq(1)
        gateway.store.search_transcripts(Platform::Store::SearchText.to_match("zeta"), session_key: key).map(&.id).should eq([live.id])
        gateway.store.search_transcripts(Platform::Store::SearchText.to_match("toolbackfill")).should be_empty
        gateway.store.search_transcripts(Platform::Store::SearchText.to_match("compactionbackfill")).should be_empty
        gateway.store.search_transcripts(Platform::Store::SearchText.to_match("systembackfill")).should be_empty
        gateway.store.search_transcripts(Platform::Store::SearchText.to_match("assistantbackfill")).should be_empty
      ensure
        gateway.shutdown
      end
      idx.running?.should be_false
    end

    it "E14 生命周期：run 启动、config.reload 复用运行中实例且单 fiber、shutdown 停止" do
      dir = gateway_tmp_dir("transcript-indexer-reload")
      yaml = gw_random_port_yaml + "\nagents:\n  main: { model: fake/chat }\n"
      config_path = dir / "config.yaml"
      File.write(config_path, yaml)
      config = Platform::Config::Loader.from_content(yaml)
      gateway = Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ok"])
      end
      indexer = gateway.transcript_indexer
      indexer.should be_a(::Sebas::Sessions::Search::TranscriptIndexer)
      idx = indexer.as(::Sebas::Sessions::Search::TranscriptIndexer)
      begin
        # 构造只装配不启动；run 才启动后台扫描。
        idx.running?.should be_false
        gateway.run
        idx.running?.should be_true
        idx.generation.should eq(1)

        key = "agent:main:acc:internal:tui:local"
        gateway.store.append_transcript(key, "user", "reload alpha 北京")
        wait_for(5.seconds) { !gateway.store.search_transcripts(Platform::Store::SearchText.to_match("北京"), session_key: key).empty? }.should be_true

        # 热更新经 wire_compaction 再装配：复用同一运行实例，不重建、不重复 start。
        reload = gateway.trigger_reload
        reload["accepted"].as_bool.should be_true
        gateway.transcript_indexer.should be(idx)
        idx.running?.should be_true
        idx.generation.should eq(1)

        row = gateway.store.append_transcript(key, "agent", "reload beta")
        wait_for(5.seconds) { !gateway.store.search_transcripts(Platform::Store::SearchText.to_match("beta"), session_key: key).empty? }.should be_true
        gateway.store.search_transcripts(Platform::Store::SearchText.to_match("beta"), session_key: key).map(&.id).should eq([row.id])
      ensure
        gateway.shutdown
      end
      idx.running?.should be_false
    end
  end
end
