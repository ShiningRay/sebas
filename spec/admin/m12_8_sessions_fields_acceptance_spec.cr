# frozen_string_literal: true

# spec-external-ok: M12.8-WP3 独立验收，仅临时目录、临时 SQLite 与本地回环 IPC/HTTP；不访问外部网络。
require "spec"
require "http/client"
require "file_utils"
require "../../src/sebas"

def m128_admin_ts(base : ::Time, offset_seconds : Int64) : String
  (base + offset_seconds.seconds).to_rfc3339(fraction_digits: 9)
end

def m128_admin_insert_session(store : ::Sebas::Platform::Store::Store, key : String,
                              kind : String, status : String, fork_id : String?,
                              last_active_at : String) : Nil
  store.db.exec(
    "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
    "VALUES (?, 'main', ?, ?, ?, ?, ?)", key, kind, fork_id, status, last_active_at, last_active_at)
end

def m128_admin_insert_segment(store : ::Sebas::Platform::Store::Store, segment_id : String,
                              key : String, seq : Int64, status : String, first_id : Int64,
                              last_id : Int64, sealed_at : String?) : Nil
  store.db.exec(
    "INSERT INTO session_topic_segments " \
    "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, created_at, sealed_at) " \
    "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
    segment_id, key, seq, status, first_id, last_id, m128_admin_ts(::Time.utc, -86_400_i64), sealed_at)
end

def m128_admin_dual(&block : ::Sebas::Admin::IPC::Server, ::Sebas::Admin::HTTP::Server, ::Sebas::Platform::Store::Store, Path -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-m128-admin-spec", Random::Secure.hex(4)]
  Dir.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: "tok-m128") { {} of String => JSON::Any }
  channels = ::Sebas::Channels::Registry.new
  http = ::Sebas::Admin::HTTP::Server.new(channels, ::Sebas::Admin::IPC::EventTap.new,
    "127.0.0.1", 0, "token", "tok-m128") { {} of String => JSON::Any }
  http.commands = ipc.commands
  ipc.listen
  http.listen
  begin
    block.call(ipc, http, store, dir)
  ensure
    http.close
    ipc.close
    store.close
    FileUtils.rm_rf(dir)
  end
end

def m128_admin_http_get(server : ::Sebas::Admin::HTTP::Server, path : String) : ::HTTP::Client::Response
  headers = HTTP::Headers{"Authorization" => "Bearer tok-m128"}
  HTTP::Client.get("http://127.0.0.1:#{server.port}#{path}", headers: headers)
end

module Sebas
  describe "M12.8-WP3 sessions.list 字段验收（#1162 E5/E6/E7）" do
    it "IPC 与 HTTP 同形：无 sealed 段 0/null、有 sealed 段 COUNT/MAX、隐式 active 行、fork_id 等既有字段不变" do
      m128_admin_dual do |ipc, http, store, _dir|
        base = ::Time.utc
        multi_key = "agent:main:internal:email:m128-multi"
        none_key = "agent:main:internal:email:m128-none"
        dormant_key = "agent:main:internal:email:m128-dormant"
        fork_key = "agent:main:internal:fork:fork:m128f1:1"
        implicit_none = "agent:main:internal:tui:m128implicit1"
        implicit_sealed = "agent:main:internal:tui:m128implicit2"

        multi_first = m128_admin_ts(base, -7200_i64)
        multi_second = m128_admin_ts(base, -3600_i64)
        multi_future_open = m128_admin_ts(base, 3600_i64)
        dormant_sealed = m128_admin_ts(base, -10_800_i64)
        fork_sealed = m128_admin_ts(base, -1800_i64)
        implicit_sealed_at = m128_admin_ts(base, -900_i64)

        m128_admin_insert_session(store, multi_key, "user", "active", nil, m128_admin_ts(base, -300_i64))
        m128_admin_insert_session(store, none_key, "user", "active", nil, m128_admin_ts(base, -400_i64))
        m128_admin_insert_session(store, dormant_key, "user", "dormant", nil, m128_admin_ts(base, -500_i64))
        m128_admin_insert_session(store, fork_key, "fork_child", "active", "fork:m128f1",
          m128_admin_ts(base, -700_i64))
        m128_admin_insert_segment(store, "seg:m128adm:1", multi_key, 1_i64, "sealed", 1_i64, 1_i64, multi_first)
        m128_admin_insert_segment(store, "seg:m128adm:2", multi_key, 2_i64, "sealed", 2_i64, 2_i64, multi_second)
        m128_admin_insert_segment(store, "seg:m128adm:3", multi_key, 3_i64, "open", 3_i64, 0_i64,
          multi_future_open)
        m128_admin_insert_segment(store, "seg:m128adm:4", dormant_key, 1_i64, "sealed", 1_i64, 1_i64,
          dormant_sealed)
        m128_admin_insert_segment(store, "seg:m128adm:5", fork_key, 1_i64, "sealed", 1_i64, 1_i64, fork_sealed)
        store.append_transcript(implicit_none, "user", "implicit only")
        store.append_transcript(implicit_sealed, "user", "implicit sealed")
        m128_admin_insert_segment(store, "seg:m128adm:6", implicit_sealed, 1_i64, "sealed", 1_i64, 1_i64,
          implicit_sealed_at)

        client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil
        ipc_reply = client.request("sessions.list") || raise "no sessions.list IPC reply"
        ipc_payload = ipc_reply["payload"]
        http_response = m128_admin_http_get(http, "/api/v1/sessions.list")
        http_response.status_code.should eq(200)
        JSON.parse(http_response.body).should eq(ipc_payload)

        entries = ipc_payload["entries"].as_a
        multi = entries.find! { |entry| entry["session_key"].as_s == multi_key }
        multi["sealed_segment_count"].as_i.should eq(2)
        multi["last_sealed_at"].as_s.should eq(multi_second)
        multi["fork_id"].raw.should be_nil
        multi["source"].raw.should be_nil
        multi["last_message"].raw.should be_nil
        multi.as_h.has_key?("archived_path").should be_true
        %w[session_key agent_id kind status last_active_at archived_path fork_id
          sealed_segment_count last_sealed_at source last_message].each do |field|
          multi.as_h.has_key?(field).should be_true
        end

        plain = entries.find! { |entry| entry["session_key"].as_s == none_key }
        plain["sealed_segment_count"].as_i.should eq(0)
        plain["last_sealed_at"].raw.should be_nil
        plain.as_h.has_key?("last_sealed_at").should be_true
        plain["fork_id"].raw.should be_nil

        dormant = entries.find! { |entry| entry["session_key"].as_s == dormant_key }
        dormant["status"].as_s.should eq("dormant")
        dormant["sealed_segment_count"].as_i.should eq(1)
        dormant["last_sealed_at"].as_s.should eq(dormant_sealed)

        fork = entries.find! { |entry| entry["session_key"].as_s == fork_key }
        fork["kind"].as_s.should eq("fork_child")
        fork["fork_id"].as_s.should eq("fork:m128f1")
        fork["sealed_segment_count"].as_i.should eq(1)
        fork["last_sealed_at"].as_s.should eq(fork_sealed)

        implicit = entries.find! { |entry| entry["session_key"].as_s == implicit_none }
        implicit["kind"].as_s.should eq("user")
        implicit["status"].as_s.should eq("active")
        implicit["fork_id"].raw.should be_nil
        implicit["sealed_segment_count"].as_i.should eq(0)
        implicit["last_sealed_at"].raw.should be_nil
        implicit["last_message"]["preview"].as_s.should eq("implicit only")
        implicit.as_h.has_key?("sealed_segment_count").should be_true
        implicit.as_h.has_key?("last_sealed_at").should be_true

        implicit2 = entries.find! { |entry| entry["session_key"].as_s == implicit_sealed }
        implicit2["sealed_segment_count"].as_i.should eq(1)
        implicit2["last_sealed_at"].as_s.should eq(implicit_sealed_at)
        implicit2["fork_id"].raw.should be_nil

        # filter 传输同形：status=dormant 只回休眠行，字段口径不漂移。
        ipc_filtered = (client.request("sessions.list", {"status" => JSON::Any.new("dormant")}) ||
                        raise "no filtered sessions.list IPC reply")["payload"]
        http_filtered = m128_admin_http_get(http, "/api/v1/sessions.list?status=dormant")
        http_filtered.status_code.should eq(200)
        JSON.parse(http_filtered.body).should eq(ipc_filtered)
        filtered_entries = ipc_filtered["entries"].as_a
        filtered_entries.map(&.["session_key"].as_s).should eq([dormant_key])
        filtered_entries.first["sealed_segment_count"].as_i.should eq(1)
        filtered_entries.first["last_sealed_at"].as_s.should eq(dormant_sealed)
        client.close
      end
    end
  end
end
