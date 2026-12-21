require "spec"
require "file_utils"
require "json"
require "../../src/admin/commitment_admin"
require "../../src/platform/store/store"

# 外部镜像连接器可观测面（契约 §9.13）：external.collections.list 读集合通道 +
# 驱动状态 + provider 验证标注；external.sync.trigger 手动唤醒。IPC 与 HTTP 共用
# 这一份语义实现，路由层另由 gateway 装配 spec 经真实 HTTP 端口覆盖。

def ema_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-external-mirror-admin-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def ema_params(hash : Hash(String, JSON::Any) = {} of String => JSON::Any) : JSON::Any
  JSON::Any.new(hash)
end

def ema_row(provider : String, account : String, collection : String,
            enabled : Bool = true, status : String? = "synced") : ::Sebas::Platform::Store::ExternalCollectionRow
  now = Time.utc(2026, 12, 18).to_rfc3339
  ::Sebas::Platform::Store::ExternalCollectionRow.new(
    provider: provider, account_id: account, collection_id: collection, name: "工作日历",
    collection_type: "calendar", access: "read_only", default_tz: nil, declared_components: "[\"VEVENT\"]",
    delta_mode: "delta", privacy_profile: "details", sync_direction: "inbound_read_only",
    cursor_kind: "graph_delta_link", cursor_value: "https://graph.example.test/deltaLink-secret",
    cursor_scope: "scope", watch_id: nil, watch_resource_id: nil, watch_expiration: nil,
    last_reconcile_status: status, last_reconciled_at: now, enabled: enabled,
    created_at: now, updated_at: now, auth_blocked: true, auth_failed_count: 2,
    last_auth_error: "401 from provider", next_auth_probe_at: "2026-12-18T09:00:00Z"
  )
end

module Sebas
  describe "外部镜像管理命令 external.collections.list / external.sync.trigger" do
    it "列出集合通道：状态、隐私档、凭据退避与验证标注齐全，游标值与订阅 id 不出管理面" do
      store = ema_store("list")
      store.upsert_external_collection(ema_row("microsoft", "office", "cal-1", enabled: false, status: "revoked"))
      # 凭据失效退避只能经引擎同款入口登记（upsert 不覆盖 auth 四列）
      2.times { store.record_collection_auth_failure!("microsoft", "office", "cal-1", "2026-12-18T08:00:00Z", "auth_revoked") }
      store.upsert_external_collection(ema_row("caldav", "icloud", "/cal/work/"))
      admin = ::Sebas::Admin::CommitmentAdmin.new(store)
      admin.mirror_status_provider = -> do
        [JSON.parse(%({"provider": "caldav", "account": "icloud", "status": "synced", "errors": []}))]
      end

      code, body = admin.handle("external.collections.list", ema_params)
      code.should eq(200)
      payload = JSON.parse(body)
      rows = payload["collections"].as_a
      rows.size.should eq(2)
      disabled = rows.find!(&.["collection_id"].as_s.==("cal-1"))
      disabled["enabled"].as_bool.should be_false
      disabled["last_reconcile_status"].as_s.should eq("revoked")
      disabled["has_cursor"].should be_true
      disabled["cursor_kind"].as_s.should eq("graph_delta_link")
      disabled["auth_blocked"].as_bool.should be_true
      disabled["auth_failed_count"].as_i.should eq(2)
      disabled["last_auth_error"].as_s.should eq("auth_revoked")
      Time.parse_rfc3339(disabled["next_auth_probe_at"].as_s).should be > Time.utc(2026, 12, 18, 8)
      live = rows.find!(&.["collection_id"].as_s.==("/cal/work/"))
      live["privacy_profile"].as_s.should eq("details")
      live["enabled"].as_bool.should be_true

      body.should_not contain("deltaLink-secret")
      rows.each do |row|
        row.as_h.has_key?("cursor_value").should be_false
        row.as_h.has_key?("watch_id").should be_false
      end

      connectors = payload["connectors"].as_a
      connectors.size.should eq(1)
      connectors.first["account"].as_s.should eq("icloud")
      labels = payload["provider_verification"].as_a.map { |v| {v["provider"].as_s, v["status"].as_s} }
      labels.should contain({"microsoft", "verified_l4"})
      labels.should contain({"caldav", "experimental_unverified"})
      store.close
    end

    it "驱动未注入：读命令仍可用（connectors 为空），唤醒 503 fail-closed" do
      store = ema_store("unwired")
      admin = ::Sebas::Admin::CommitmentAdmin.new(store)

      code, body = admin.handle("external.collections.list", ema_params)
      code.should eq(200)
      JSON.parse(body)["connectors"].as_a.should be_empty
      JSON.parse(body)["provider_verification"].as_a.should be_empty

      code, _ = admin.handle("external.sync.trigger", ema_params)
      code.should eq(503)
      store.close
    end

    it "手动唤醒：驱动未运行回 409，已受理回 202" do
      store = ema_store("trigger")
      admin = ::Sebas::Admin::CommitmentAdmin.new(store)
      admin.mirror_sync_trigger = -> { false }
      code, body = admin.handle("external.sync.trigger", ema_params)
      code.should eq(409)
      JSON.parse(body)["error"].as_s.should contain("未运行")

      admin.mirror_sync_trigger = -> { true }
      code, body = admin.handle("external.sync.trigger", ema_params)
      code.should eq(202)
      JSON.parse(body)["triggered"].as_bool.should be_true
      store.close
    end
  end
end
