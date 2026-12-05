# spec-external-ok: 断言只读镜像里的原文 URL 被脱敏，自建 127.0.0.1 桩服务承载，不发真实请求
require "spec"
require "file_utils"
require "json"
require "http/client"
require "../../../src/platform/store/store"
require "../../../src/orchestration/today"
require "../../../src/orchestration/calendar/privacy_view"
require "../../../src/admin/commitment_admin"
require "../../../src/admin/http/server"
require "../../../src/channels/registry"

def pf_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-privacy-failure-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def seed_pf_collection(store : ::Sebas::Platform::Store::Store,
                       provider : String, account_id : String, collection_id : String,
                       privacy_profile : String = "busy_only",
                       status : String? = "synced",
                       enabled : Bool = true,
                       default_tz : String? = "UTC") : Nil
  ts = "2026-12-02T08:00:00Z"
  store.upsert_external_collection(::Sebas::Platform::Store::ExternalCollectionRow.new(
    provider: provider, account_id: account_id, collection_id: collection_id,
    name: collection_id, collection_type: "calendar", access: "read_only",
    default_tz: default_tz, declared_components: %(["VEVENT"]), delta_mode: "delta",
    privacy_profile: privacy_profile, sync_direction: "inbound_read_only",
    cursor_kind: nil, cursor_value: nil, cursor_scope: nil,
    watch_id: nil, watch_resource_id: nil, watch_expiration: nil,
    last_reconcile_status: status, last_reconciled_at: status ? ts : nil,
    enabled: enabled, created_at: ts, updated_at: ts
  ))
end

def seed_pf_event(store : ::Sebas::Platform::Store::Store,
                  provider : String, account_id : String, collection_id : String,
                  resource_id : String, raw_json : String,
                  start_at : String? = "2026-12-10T09:00:00Z",
                  end_at : String? = "2026-12-10T10:00:00Z",
                  all_day : Bool = false,
                  wall_start : String? = nil,
                  wall_end : String? = nil,
                  busy : Bool? = true,
                  href : String? = "https://cal.secret/events/private-slug") : Nil
  ts = "2026-12-02T08:00:00Z"
  raw = ::Sebas::Orchestration::Calendar::RawSnapshot.build("application/json", raw_json)
  store.upsert_external_resource_with_instances(
    ::Sebas::Platform::Store::ExternalResourceRow.new(
      provider: provider, account_id: account_id, collection_id: collection_id,
      resource_id: resource_id, resource_href: href, etag: %("e1"), change_key: nil,
      sequence: nil, remote_updated_at: ts, raw_content_type: raw.content_type,
      raw_encoding: raw.encoding, raw_payload: raw.payload, raw_sha256: raw.sha256,
      raw_fetched_at: ts, deleted_at: nil, created_at: ts, updated_at: ts
    ),
    [::Sebas::Platform::Store::ExternalInstanceRow.new(
      provider: provider, account_id: account_id, collection_id: collection_id,
      resource_id: resource_id, original_recurrence_key: "", uid: "u-#{resource_id}",
      series_id: nil, kind: "event", busy: busy, all_day: all_day,
      start_at: start_at, end_at: end_at, wall_start: wall_start, wall_tz: nil,
      todo_state: nil, ambiguous_local_time: false, deleted_at: nil,
      created_at: ts, updated_at: ts, wall_end: wall_end
    )]
  )
end

def seed_pf_commitment(store : ::Sebas::Platform::Store::Store, id : String) : Nil
  store.insert_commitment(::Sebas::Platform::Store::CommitmentRow.new(
    id: id, outcome: "保留本地重要意图 #{id}", source: "用户原话", owner: "user", state: "ready",
    due_at: "2026-12-15T10:00:00Z", prepare_window: nil, due_wall: nil, due_tz: nil,
    completion_condition: nil, followup_policy: nil, remind_policy: nil,
    plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
    next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
    created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z"
  ))
end

module Sebas
  module Orchestration
    module Calendar
      describe "Sebas::Orchestration::Calendar::PrivacyView (M6.3-WP2 隐私与失败语义落地)" do
        it "blocks title/details on busy_only accounts, tightens cross-account views by default, exposes 6-tuple metadata, and isolates capacity busy windows (验收①)" do
          store = pf_store("privacy-profiles")
          seed_pf_collection(store, "google", "work-acc", "exec-cal", privacy_profile: "busy_only")
          seed_pf_collection(store, "google", "personal-acc", "home-cal", privacy_profile: "details")

          seed_pf_event(store, "google", "work-acc", "exec-cal", "ev-secret",
            %({"id":"ev-secret","summary":"Project Titan M&A","location":"Boardroom 9F","description":"Confidential valuation","attendees":[{"email":"ceo@secret.example"}]}))
          seed_pf_event(store, "google", "work-acc", "exec-cal", "ev-allday-busy",
            %({"id":"ev-allday-busy","summary":"Secret Offsite"}),
            start_at: nil, end_at: nil, all_day: true, wall_start: "2026-12-11", wall_end: "2026-12-12", busy: true)
          seed_pf_event(store, "google", "personal-acc", "home-cal", "ev-dentist",
            %({"id":"ev-dentist","summary":"Dentist Visit","location":"Downtown Clinic","description":"Annual checkup"}),
            href: "https://calendar.google.com/event?eid=dentist")

          # 1) busy_only 账户：无论同账户还是传 allow_cross_account_details=true，均查不到标题/地点/描述/链接
          work_views = PrivacyView.list_objects(
            store, account_id: "work-acc", viewer_account_id: "work-acc", allow_cross_account_details: true
          )
          work_views.size.should eq(2)
          work_json = work_views.to_json
          work_json.should_not contain("Project Titan M&A")
          work_json.should_not contain("Boardroom 9F")
          work_json.should_not contain("Confidential valuation")
          work_json.should_not contain("ceo@secret.example")
          work_json.should_not contain("Secret Offsite")
          work_json.should_not contain("cal.secret")

          ev = work_views.find { |item| item.resource_id == "ev-secret" } || raise "missing ev-secret"
          # 对象六元可观测字段齐全
          ev.source.should eq("google:work-acc:exec-cal")
          ev.writer.should eq("external")
          ev.access.should eq("read_only")
          ev.sync_direction.should eq("inbound_read_only")
          ev.privacy_profile.should eq("busy_only")
          ev.last_reconcile_status.should eq("synced")
          ev.label.should eq(GENERIC_BUSY_LABEL)
          ev.title.should be_nil
          ev.location.should be_nil
          ev.description_excerpt.should be_nil
          ev.resource_href.should be_nil

          # 2) details 集合：同账户可见详情；跨账户默认自动收紧为 busy_only；显式授权跨账户才放行
          personal_same = PrivacyView.list_objects(store, account_id: "personal-acc", viewer_account_id: "personal-acc")
          personal_same.first.privacy_profile.should eq("details")
          personal_same.first.title.should eq("Dentist Visit")
          personal_same.first.location.should eq("Downtown Clinic")
          personal_same.first.description_excerpt.should eq("Annual checkup")
          personal_same.first.resource_href.should eq("https://calendar.google.com/event?eid=dentist")

          personal_cross_default = PrivacyView.list_objects(store, account_id: "personal-acc", viewer_account_id: "work-acc")
          personal_cross_default.first.privacy_profile.should eq("busy_only")
          personal_cross_default.first.title.should be_nil
          personal_cross_default.to_json.should_not contain("Dentist Visit")

          personal_cross_allowed = PrivacyView.list_objects(
            store, account_id: "personal-acc", viewer_account_id: "work-acc", allow_cross_account_details: true
          )
          personal_cross_allowed.first.privacy_profile.should eq("details")
          personal_cross_allowed.first.title.should eq("Dentist Visit")

          # 3) 未知隐私档值 fail-closed 降级为 busy_only
          PrivacyView.effective_privacy_profile("unknown_mode", "a").should eq("busy_only")

          # 4) 容量计算专用 busy_windows：只输出忙碌时间段（含全天投影），零详情反推
          windows = PrivacyView.busy_windows(
            store, Time.utc(2026, 12, 10, 0, 0, 0), Time.utc(2026, 12, 12, 0, 0, 0), account_id: "work-acc"
          )
          windows.size.should eq(2)
          windows.all?(&.busy).should be_true
          windows.to_json.should_not contain("Project Titan")
          windows.to_json.should_not contain("Secret Offsite")
          store.close
        end

        it "surfaces all four failure states plus revoked in both TodayView and CommitmentAdmin without masking partial failure (验收②)" do
          store = pf_store("four-failure-states")
          seed_pf_collection(store, "google", "acc-1", "cal-ok", status: "synced", enabled: true)
          seed_pf_collection(store, "google", "acc-1", "cal-stale", status: "stale", enabled: true)
          seed_pf_collection(store, "caldav", "acc-2", "/cal/conflicted/", status: "conflicted", enabled: true)
          seed_pf_collection(store, "microsoft", "acc-3", "cal-partial", status: "partial_failure", enabled: true)
          seed_pf_collection(store, "microsoft", "acc-3", "cal-unknown", status: nil, enabled: true)
          seed_pf_collection(store, "google", "acc-4", "cal-revoked", status: "revoked", enabled: false)

          # 1) 领域汇总：四失败态 + revoked 各自独立可见，overall_healthy=false
          summary = PrivacyView.failure_summary(store)
          summary.overall_healthy?.should be_false
          summary.total_count.should eq(5)
          summary.stale.map(&.collection_id).should eq(["cal-stale"])
          summary.conflicted.map(&.collection_id).should eq(["/cal/conflicted/"])
          summary.partial_failure.map(&.collection_id).should eq(["cal-partial"])
          summary.unknown.map(&.collection_id).should eq(["cal-unknown"])
          summary.revoked.map(&.collection_id).should eq(["cal-revoked"])
          summary.all_entries.all?(&.fail_closed).should be_true

          # 2) TodayView 视图层可见位
          view = ::Sebas::Orchestration::TodayView.build([] of ::Sebas::Platform::Store::CommitmentRow, Time.utc, 1,
            external_failures: summary)
          %w[stale conflicted partial_failure unknown revoked].each do |tag|
            view.risks.any?(&.includes?("[#{tag}]")).should be_true
          end

          # 3) 管理面 external.failures.list 与 today.view 双入口可见
          admin = ::Sebas::Admin::CommitmentAdmin.new(store)
          code_f, body_f = admin.handle("external.failures.list", JSON::Any.new({} of String => JSON::Any))
          code_f.should eq(200)
          parsed_f = JSON.parse(body_f)["failures"]
          parsed_f["overall_healthy"].as_bool.should be_false
          parsed_f["stale"].as_a.size.should eq(1)
          parsed_f["conflicted"].as_a.size.should eq(1)
          parsed_f["partial_failure"].as_a.size.should eq(1)
          parsed_f["unknown"].as_a.size.should eq(1)
          parsed_f["revoked"].as_a.size.should eq(1)

          code_t, body_t = admin.handle("today.view", JSON::Any.new({} of String => JSON::Any))
          code_t.should eq(200)
          parsed_t = JSON.parse(body_t)
          parsed_t["external_failures"]["overall_healthy"].as_bool.should be_false
          parsed_t["risks"].as_a.map(&.as_s).any?(&.includes?("[partial_failure]")).should be_true
          store.close
        end

        it "preserves local Commitments and history on connector disable, requires explicit projection_policy, and enforces HTTP auth fail-closed (验收③)" do
          store = pf_store("deactivate-connector")
          seed_pf_collection(store, "google", "acc-work", "primary", privacy_profile: "busy_only", status: "synced")
          seed_pf_event(store, "google", "acc-work", "primary", "ev-1", %({"id":"ev-1","summary":"Board Meeting"}))
          seed_pf_commitment(store, "cmt-keep-1")

          # 留存一条历史迁移记录、一条历史已发 Delivery 与一条未投递 scheduled Delivery
          store.day_end_operation!("cmt-keep-1", "narrow", "ready", "缩小范围保留承诺")
          store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
            id: "rem-sent-1", commitment_id: "cmt-keep-1", why: "历史已发",
            escalate_budget: 0, due_at: "2026-12-10T10:00:00Z", state: "delivered",
            created_at: "2026-12-01T00:00:00Z"
          ))
          store.insert_delivery(::Sebas::Platform::Store::DeliveryRow.new(
            id: "dlv-sent-1", reminder_id: "rem-sent-1", commitment_id: "cmt-keep-1",
            trigger_reason: "manual", plan_version: 1_i64, channel: "internal",
            state: "sent", supersedes: nil, sent_at: "2026-12-01T09:00:00Z",
            created_at: "2026-12-01T09:00:00Z"
          ))
          store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
            id: "rem-pend-1", commitment_id: "cmt-keep-1", why: "待发提醒",
            escalate_budget: 0, due_at: "2026-12-15T10:00:00Z", state: "pending",
            created_at: "2026-12-02T00:00:00Z"
          ))
          store.insert_delivery(::Sebas::Platform::Store::DeliveryRow.new(
            id: "dlv-sched-1", reminder_id: "rem-pend-1", commitment_id: "cmt-keep-1",
            trigger_reason: "time_due", plan_version: 1_i64, channel: "internal",
            state: "scheduled", supersedes: "dlv-sent-1", sent_at: nil,
            created_at: "2026-12-02T00:00:00Z"
          ))
          store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
            id: "lnk-1", subject_type: "commitment", subject_id: "cmt-keep-1",
            provider: "google", account_id: "acc-work", collection_id: "primary",
            resource_id: "ev-1", original_recurrence_key: "",
            writer: "external", access: "read_only", sync_direction: "inbound_read_only",
            privacy_profile: "busy_only", sync_state: "synced", last_reconcile_status: "synced",
            last_reconciled_at: "2026-12-02T08:00:00Z", created_at: "2026-12-02T08:00:00Z",
            updated_at: "2026-12-02T08:00:00Z"
          ))

          admin = ::Sebas::Admin::CommitmentAdmin.new(store)

          # 1) 未显式传 projection_policy 或传非法值 → 400 fail-closed 拒绝，集合未停用
          bad_code, _ = admin.handle("external.connectors.disable", JSON::Any.new({
            "provider"      => JSON::Any.new("google"),
            "account_id"    => JSON::Any.new("acc-work"),
            "collection_id" => JSON::Any.new("primary"),
          }))
          bad_code.should eq(400)
          bad_code2, _ = admin.handle("external.connectors.disable", JSON::Any.new({
            "provider"          => JSON::Any.new("google"),
            "account_id"        => JSON::Any.new("acc-work"),
            "collection_id"     => JSON::Any.new("primary"),
            "projection_policy" => JSON::Any.new("auto"),
          }))
          bad_code2.should eq(400)
          store.external_collection("google", "acc-work", "primary").enabled.should be_true

          # 2) HTTP 入口鉴权红线（CWE-306）：无 token 401 fail-closed；带 token 执行停用并查对象/失败态
          tap = ::Sebas::Admin::IPC::EventTap.new
          server = ::Sebas::Admin::HTTP::Server.new(
            ::Sebas::Channels::Registry.new, tap, "127.0.0.1", 0, "token", "secret-admin-tok"
          ) { {} of String => JSON::Any }
          server.commitment_admin = admin
          server.listen
          bound_port = server.port

          begin
            # 未授权 401 fail-closed
            unauth = ::HTTP::Client.post(
              "http://127.0.0.1:#{bound_port}/api/v1/external.connectors.disable",
              body: %({"provider":"google","account_id":"acc-work","collection_id":"primary","projection_policy":"keep"})
            )
            unauth.status_code.should eq(401)
            store.external_collection("google", "acc-work", "primary").enabled.should be_true

            auth_headers = ::HTTP::Headers{"Authorization" => "Bearer secret-admin-tok", "Content-Type" => "application/json"}

            # 授权读 external.objects.list：busy_only 查不到 "Board Meeting"
            obj_resp = ::HTTP::Client.get(
              "http://127.0.0.1:#{bound_port}/api/v1/external.objects.list?account_id=acc-work",
              headers: auth_headers
            )
            obj_resp.status_code.should eq(200)
            obj_resp.body.should_not contain("Board Meeting")

            # 授权停用连接器（projection_policy: keep）
            dis_resp = ::HTTP::Client.post(
              "http://127.0.0.1:#{bound_port}/api/v1/external.connectors.disable",
              headers: auth_headers,
              body: %({"provider":"google","account_id":"acc-work","collection_id":"primary","projection_policy":"keep"})
            )
            dis_resp.status_code.should eq(200)
            deact = JSON.parse(dis_resp.body)["deactivated"]
            deact["projection_policy"].as_s.should eq("keep")
            deact["revoked_links"].as_i64.should eq(1_i64)
            deact["revoked_reminders"].as_i.should eq(1)
            deact["revoked_deliveries"].as_i.should eq(1)
            deact["preserved_commitments"].as_i.should eq(1)

            # 硬不变量验证：集合停用 + 关联 revoked + 未投递撤销 + 历史 sent 完好 + Commitment 与历史完整保留
            store.external_collection("google", "acc-work", "primary").enabled.should be_false
            store.external_link("lnk-1").sync_state.should eq("revoked")
            store.pending_delivery_for("cmt-keep-1").should be_nil
            store.delivery("dlv-sched-1").state.should eq("superseded")
            store.delivery("dlv-sent-1").state.should eq("sent")
            store.commitment("cmt-keep-1").outcome.should eq("保留本地重要意图 cmt-keep-1")
            store.commitment_history("cmt-keep-1").size.should eq(1)

            # 停用后 external.failures.list 立即在 revoked 桶可见
            fail_resp = ::HTTP::Client.get(
              "http://127.0.0.1:#{bound_port}/api/v1/external.failures.list?account_id=acc-work",
              headers: auth_headers
            )
            fail_resp.status_code.should eq(200)
            JSON.parse(fail_resp.body)["failures"]["revoked"].as_a.size.should eq(1)

            # 3) cleanup 策略同样保留本地意图并在账本记录 cleanup 选择
            seed_pf_collection(store, "caldav", "acc-clean", "/cal/c/", status: "synced")
            seed_pf_event(store, "caldav", "acc-clean", "/cal/c/", "ev-c", %({"id":"ev-c"}))
            seed_pf_commitment(store, "cmt-clean-1")
            store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
              id: "lnk-c", subject_type: "commitment", subject_id: "cmt-clean-1",
              provider: "caldav", account_id: "acc-clean", collection_id: "/cal/c/",
              resource_id: "ev-c", original_recurrence_key: "",
              writer: "external", access: "read_only", sync_direction: "inbound_read_only",
              privacy_profile: "busy_only", sync_state: "synced", last_reconcile_status: "synced",
              last_reconciled_at: "2026-12-02T08:00:00Z", created_at: "2026-12-02T08:00:00Z",
              updated_at: "2026-12-02T08:00:00Z"
            ))
            clean_code, clean_body = admin.handle("external.connectors.disable", JSON::Any.new({
              "provider"          => JSON::Any.new("caldav"),
              "account_id"        => JSON::Any.new("acc-clean"),
              "collection_id"     => JSON::Any.new("/cal/c/"),
              "projection_policy" => JSON::Any.new("cleanup"),
            }))
            clean_code.should eq(200)
            JSON.parse(clean_body)["deactivated"]["projection_policy"].as_s.should eq("cleanup")
            store.commitment("cmt-clean-1").state.should eq("ready")
            ledger = store.ledger_replay("connector:caldav:acc-clean:/cal/c/")
            ledger.any? { |row| row.kind == "connector.disabled" && row.payload.includes?(%("cleanup")) }.should be_true
          ensure
            server.close
            store.close
          end
        end

        it "extracts CalDAV ICS location/description in details mode, fails closed without viewer_account_id, preserves reminders on multi-link disable, and validates whitespace params" do
          store = pf_store("stage-one-regressions")
          seed_pf_collection(store, "caldav", "alice-cal", "/dav/alice/work/", privacy_profile: "details", status: "synced")
          seed_pf_collection(store, "google", "alice-cal", "backup-cal", privacy_profile: "busy_only", status: "synced")

          # 1) CalDAV .ics 含 SUMMARY / LOCATION / DESCRIPTION：details 同账户准确提取，未传 viewer_account_id 默认 fail-closed 收紧为 busy_only
          ics_body = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:ics-1\nSUMMARY:Quarterly Sync\nLOCATION:Room 402\nDESCRIPTION:Review Q4 milestones\nDTSTART:20261210T090000Z\nDTEND:20261210T100000Z\nEND:VEVENT\nEND:VCALENDAR\n"
          raw_ics = RawSnapshot.build("text/calendar", ics_body)
          ts = "2026-12-02T08:00:00Z"
          store.upsert_external_resource_with_instances(
            ::Sebas::Platform::Store::ExternalResourceRow.new(
              provider: "caldav", account_id: "alice-cal", collection_id: "/dav/alice/work/",
              resource_id: "q4.ics", resource_href: "/dav/alice/work/q4.ics", etag: %("e1"),
              change_key: nil, sequence: nil, remote_updated_at: ts,
              raw_content_type: raw_ics.content_type, raw_encoding: raw_ics.encoding,
              raw_payload: raw_ics.payload, raw_sha256: raw_ics.sha256, raw_fetched_at: ts,
              deleted_at: nil, created_at: ts, updated_at: ts
            ),
            [::Sebas::Platform::Store::ExternalInstanceRow.new(
              provider: "caldav", account_id: "alice-cal", collection_id: "/dav/alice/work/",
              resource_id: "q4.ics", original_recurrence_key: "", uid: "ics-1",
              series_id: nil, kind: "event", busy: true, all_day: false,
              start_at: "2026-12-10T09:00:00Z", end_at: "2026-12-10T10:00:00Z",
              wall_start: nil, wall_tz: nil, todo_state: nil, ambiguous_local_time: false,
              deleted_at: nil, created_at: ts, updated_at: ts
            )]
          )

          # 未传 viewer_account_id（匿名/多账户）→ fail-closed 降级 busy_only，查不到标题/地点/描述
          anon_views = PrivacyView.list_objects(store, provider: "caldav", account_id: "alice-cal")
          anon_views.first.privacy_profile.should eq("busy_only")
          anon_views.first.title.should be_nil
          anon_views.to_json.should_not contain("Quarterly Sync")
          anon_views.to_json.should_not contain("Room 402")

          # 明确同账户 viewer_account_id="alice-cal" → 准确提取 CalDAV ICS 的 title/location/description_excerpt
          same_views = PrivacyView.list_objects(store, provider: "caldav", account_id: "alice-cal", viewer_account_id: "alice-cal")
          same_views.first.privacy_profile.should eq("details")
          same_views.first.title.should eq("Quarterly Sync")
          same_views.first.location.should eq("Room 402")
          same_views.first.description_excerpt.should eq("Review Q4 milestones")

          # 2) 多集合共享同一 Commitment：停用集合 A 时因仍存在活跃集合 B 的链接，不误撤有效未投递提醒
          seed_pf_event(store, "google", "alice-cal", "backup-cal", "ev-b", %({"id":"ev-b"}))
          seed_pf_commitment(store, "cmt-shared")
          store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
            id: "rem-shared", commitment_id: "cmt-shared", why: "共享有效提醒",
            escalate_budget: 0, due_at: "2026-12-15T10:00:00Z", state: "pending", created_at: ts
          ))
          store.insert_delivery(::Sebas::Platform::Store::DeliveryRow.new(
            id: "dlv-shared", reminder_id: "rem-shared", commitment_id: "cmt-shared",
            trigger_reason: "time_due", plan_version: 1_i64, channel: "internal",
            state: "scheduled", supersedes: nil, sent_at: nil, created_at: ts
          ))
          store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
            id: "lnk-a", subject_type: "commitment", subject_id: "cmt-shared",
            provider: "caldav", account_id: "alice-cal", collection_id: "/dav/alice/work/",
            resource_id: "q4.ics", original_recurrence_key: "", writer: "external",
            access: "read_only", sync_direction: "inbound_read_only", privacy_profile: "details",
            sync_state: "synced", last_reconcile_status: "synced", last_reconciled_at: ts,
            created_at: ts, updated_at: ts
          ))
          store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
            id: "lnk-b", subject_type: "commitment", subject_id: "cmt-shared",
            provider: "google", account_id: "alice-cal", collection_id: "backup-cal",
            resource_id: "ev-b", original_recurrence_key: "", writer: "external",
            access: "read_only", sync_direction: "inbound_read_only", privacy_profile: "busy_only",
            sync_state: "synced", last_reconcile_status: "synced", last_reconciled_at: ts,
            created_at: ts, updated_at: ts
          ))

          deact_a = PrivacyView.deactivate_connector!(store, "caldav", "alice-cal", "/dav/alice/work/", ProjectionPolicy::Keep)
          deact_a.revoked_links.should eq(1_i64)
          deact_a.revoked_reminders.should eq(0)
          deact_a.revoked_deliveries.should eq(0)
          store.reminder?("rem-shared").try(&.state).should eq("pending")
          store.delivery("dlv-shared").state.should eq("scheduled")

          # 再停用最后一条活跃集合 B 后，此时无剩余活跃链接，准确撤销未投递提醒
          deact_b = PrivacyView.deactivate_connector!(store, "google", "alice-cal", "backup-cal", ProjectionPolicy::Keep)
          deact_b.revoked_reminders.should eq(1)
          deact_b.revoked_deliveries.should eq(1)
          store.pending_delivery_for("cmt-shared").should be_nil
          store.commitment("cmt-shared").state.should eq("ready")

          # 3) 管理面纯空白参数返回 400（不穿透为 409）
          admin = ::Sebas::Admin::CommitmentAdmin.new(store)
          ws_code, _ = admin.handle("external.connectors.disable", JSON::Any.new({
            "provider"          => JSON::Any.new("   "),
            "account_id"        => JSON::Any.new("alice-cal"),
            "collection_id"     => JSON::Any.new("backup-cal"),
            "projection_policy" => JSON::Any.new("keep"),
          }))
          ws_code.should eq(400)
          store.close
        end

        # M6.4 门禁口径：产品面必须能区分「已验证」与「实验/未验证」的 provider。
        it "labels provider verification status on the product surface (experimental vs L4)" do
          store = pf_store("provider-verification")
          seed_pf_collection(store, "google", "alice-cal", "primary")
          seed_pf_collection(store, "microsoft", "alice-cal", "primary")
          seed_pf_collection(store, "caldav", "alice-cal", "/dav/alice/work/")

          entries = ::Sebas::Orchestration::Calendar::PrivacyView.provider_verification(store)
          by_provider = entries.to_h { |entry| {entry.provider, entry} }
          by_provider["google"].status.should eq(::Sebas::Orchestration::Calendar::Verification::L4_PARTIAL)
          by_provider["microsoft"].status.should eq(::Sebas::Orchestration::Calendar::Verification::VERIFIED_L4)
          by_provider["caldav"].status.should eq(::Sebas::Orchestration::Calendar::Verification::EXPERIMENTAL_UNVERIFIED)
          by_provider["caldav"].label.should contain("实验")

          # 管理面出口带上该标注：external.failures.list 的响应必须可读到
          admin = ::Sebas::Admin::CommitmentAdmin.new(store)
          code, body = admin.handle("external.failures.list",
            ::JSON.parse(%({"account_id":"alice-cal"})))
          code.should eq(200)
          verification = ::JSON.parse(body)["provider_verification"].as_a
          verification.map(&.["provider"].as_s).should contain("caldav")
          caldav_node = verification.find! { |node| node["provider"].as_s == "caldav" }
          caldav_node["status"].as_s.should eq("experimental_unverified")
          store.close
        end
      end
    end
  end
end
