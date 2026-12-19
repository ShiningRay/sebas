require "spec"
require "file_utils"
require "http/client"
require "../../src/admin/ipc/server"
require "../../src/admin/tui/client"
require "../../src/admin/http/server"
require "../../src/channels/base"
require "../../src/channels/registry"
require "../../src/platform/bus/bus"
require "../../src/platform/store/store"
require "../../src/sessions/compaction/compactor"
require "../../src/admin/service/onboarding"  # commands.cr 类型注解只引用不 require（全量 spec 由别处载入）
require "../../src/sessions/scheduling/steer" # http/ipc server 类型注解同口径
require "../../src/agents/agents"
require "../../src/orchestration/recoveries_view"

# recoveries.list/get 双入口 spec（M10-WP2 #830）：IPC 与 HTTP 挂同一
# RecoveriesView，语义同源（runs_view 同款装配）。传输层只验编解码与
# 认证口径，投影语义已在 recoveries_view_spec 收口。
module RecoveriesQuerySpec
  def self.tmp_store : ::Sebas::Platform::Store::Store
    dir = Path[Dir.tempdir, "sebas-recoveries-query-spec", Random::Secure.hex(4)]
    ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  end

  def self.seed_recovery(store : ::Sebas::Platform::Store::Store) : String
    payload = ::Sebas::Platform::Store::RunRecoveryPayload.new(
      original_run_id: "run:wf9:evt9", action_id: "a1", tool: "rr.effect",
      replay: "safe", idempotent: true, checkpoint: nil,
      error_code: "tool_timeout", error_category: "transient",
      attempts: 1, deadline_at: nil, failed_at: "2026-12-19T12:00:00Z")
    store.create_run_recovery(payload, "2026-12-19T12:00:30Z")
    store.run_recovery_identity("run:wf9:evt9", "a1")[0]
  end

  def self.tap : ::Sebas::Admin::IPC::EventTap
    ::Sebas::Admin::IPC::EventTap.new
  end
end

describe "recoveries.list/get 双入口（M10-WP2）" do
  it "IPC：list 与 get 走同一视图；非法 state 报错文案与 HTTP 同源" do
    store = RecoveriesQuerySpec.tmp_store
    id = RecoveriesQuerySpec.seed_recovery(store)
    data_dir = Path[Dir.tempdir, "sebas-recoveries-query-spec", Random::Secure.hex(4)]
    server = ::Sebas::Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
    server.recoveries_view = ::Sebas::Orchestration::RecoveriesView.new(store)
    server.listen
    begin
      client = ::Sebas::Admin::TUI::Client.new(server.discovery_path)
      client.handshake.should_not be_nil

      list = client.request("recoveries.list").should_not be_nil
      entries = list["payload"]["recoveries"].as_a
      entries.size.should eq(1)
      entries[0]["id"].as_s.should eq(id)

      got = client.request("recoveries.get", {"recovery_id" => JSON::Any.new(id)}).should_not be_nil
      got["payload"]["original_run_id"].as_s.should eq("run:wf9:evt9")

      missing = client.request("recoveries.get", {"recovery_id" => JSON::Any.new("rec-none")}).should_not be_nil
      missing["error"].as_s.should contain("recovery not found")

      bad = client.request("recoveries.list", {"state" => JSON::Any.new("bogus")}).should_not be_nil
      bad["error"].as_s.should contain("invalid state")
      client.close
    ensure
      server.close
      store.close
    end
  end

  it "HTTP：token 闸后 list/get 可用；未带 token 401；未知 id 404" do
    store = RecoveriesQuerySpec.tmp_store
    id = RecoveriesQuerySpec.seed_recovery(store)
    channels = ::Sebas::Channels::Registry.new
    server = ::Sebas::Admin::HTTP::Server.new(channels, RecoveriesQuerySpec.tap,
      "127.0.0.1", 0, "token", "tok-9",
      recoveries_view: ::Sebas::Orchestration::RecoveriesView.new(store)) do
      {} of String => JSON::Any
    end
    server.listen
    headers = HTTP::Headers{"Authorization" => "Bearer tok-9"}
    begin
      base = "http://127.0.0.1:#{server.port}"
      list = HTTP::Client.get("#{base}/api/v1/recoveries.list", headers: headers)
      list.status_code.should eq(200)
      parsed = JSON.parse(list.body)
      parsed["recoveries"].as_a.size.should eq(1)
      parsed["recoveries"].as_a[0]["id"].as_s.should eq(id)

      got = HTTP::Client.get("#{base}/api/v1/recoveries.get?recovery_id=#{id}", headers: headers)
      got.status_code.should eq(200)
      JSON.parse(got.body)["original_run_id"].as_s.should eq("run:wf9:evt9")

      missing = HTTP::Client.get("#{base}/api/v1/recoveries.get?recovery_id=rec-none", headers: headers)
      missing.status_code.should eq(404)

      bad = HTTP::Client.get("#{base}/api/v1/recoveries.list?state=bogus", headers: headers)
      bad.status_code.should eq(400)

      anon = HTTP::Client.get("#{base}/api/v1/recoveries.list")
      anon.status_code.should eq(401)
    ensure
      server.close
      store.close
    end
  end
end
