# spec-external-ok: 镜像 raw_payload 里保存的远端 URL 字符串，只读写 SQLite
require "spec"
require "file_utils"
require "json"
require "digest/sha256"
require "../../../src/platform/store/store"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def external_mirror_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-external-mirror-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def collection_row(provider : String = "google", account_id : String = "acct-1",
                   collection_id : String = "primary", **overrides) : ::Sebas::Platform::Store::ExternalCollectionRow
  defaults = {
    provider:              provider,
    account_id:            account_id,
    collection_id:         collection_id,
    name:                  "主日历",
    collection_type:       "calendar",
    access:                "read_only",
    default_tz:            "Asia/Shanghai",
    declared_components:   %(["VEVENT"]),
    delta_mode:            "delta",
    privacy_profile:       "busy_only",
    sync_direction:        "inbound_read_only",
    cursor_kind:           nil,
    cursor_value:          nil,
    cursor_scope:          nil,
    watch_id:              nil,
    watch_resource_id:     nil,
    watch_expiration:      nil,
    last_reconcile_status: nil,
    last_reconciled_at:    nil,
    enabled:               true,
    created_at:            "2026-12-02T00:00:00Z",
    updated_at:            "2026-12-02T00:00:00Z",
  }
  ::Sebas::Platform::Store::ExternalCollectionRow.new(**defaults.merge(overrides))
end

def resource_row(provider : String = "google", account_id : String = "acct-1",
                 collection_id : String = "primary", resource_id : String = "ev-1",
                 raw_payload : String = %({"id":"ev-1","summary":"周会"}),
                 **overrides) : ::Sebas::Platform::Store::ExternalResourceRow
  defaults = {
    provider:          provider,
    account_id:        account_id,
    collection_id:     collection_id,
    resource_id:       resource_id,
    resource_href:     "https://calendar.example/events/#{resource_id}",
    etag:              %("etag-v1"),
    change_key:        nil,
    sequence:          1_i64,
    remote_updated_at: "2026-12-02T01:00:00Z",
    raw_content_type:  "application/json",
    raw_encoding:      "utf-8",
    raw_payload:       raw_payload,
    raw_sha256:        ::Digest::SHA256.hexdigest(raw_payload),
    raw_fetched_at:    "2026-12-02T01:05:00Z",
    deleted_at:        nil,
    created_at:        "2026-12-02T01:05:00Z",
    updated_at:        "2026-12-02T01:05:00Z",
  }
  ::Sebas::Platform::Store::ExternalResourceRow.new(**defaults.merge(overrides))
end

def instance_row(provider : String = "google", account_id : String = "acct-1",
                 collection_id : String = "primary", resource_id : String = "ev-1",
                 original_recurrence_key : String = "", uid : String? = "uid-1@example.com",
                 **overrides) : ::Sebas::Platform::Store::ExternalInstanceRow
  defaults = {
    provider:                provider,
    account_id:              account_id,
    collection_id:           collection_id,
    resource_id:             resource_id,
    original_recurrence_key: original_recurrence_key,
    uid:                     uid,
    series_id:               nil,
    kind:                    "event",
    busy:                    true,
    all_day:                 false,
    start_at:                "2026-12-03T02:00:00Z",
    end_at:                  "2026-12-03T03:00:00Z",
    wall_start:              "2026-12-03T10:00:00",
    wall_tz:                 "Asia/Shanghai",
    todo_state:              nil,
    ambiguous_local_time:    false,
    deleted_at:              nil,
    created_at:              "2026-12-02T01:05:00Z",
    updated_at:              "2026-12-02T01:05:00Z",
  }
  ::Sebas::Platform::Store::ExternalInstanceRow.new(**defaults.merge(overrides))
end

def link_row(id : String = "link-1", subject_type : String = "commitment", subject_id : String = "c-1",
             provider : String = "google", account_id : String = "acct-1",
             collection_id : String = "primary", resource_id : String = "ev-1",
             original_recurrence_key : String = "", **overrides) : ::Sebas::Platform::Store::ExternalLinkRow
  defaults = {
    id:                      id,
    subject_type:            subject_type,
    subject_id:              subject_id,
    provider:                provider,
    account_id:              account_id,
    collection_id:           collection_id,
    resource_id:             resource_id,
    original_recurrence_key: original_recurrence_key,
    writer:                  "external",
    access:                  "read_only",
    sync_direction:          "inbound_read_only",
    privacy_profile:         "busy_only",
    sync_state:              "synced",
    last_reconcile_status:   "synced",
    last_reconciled_at:      "2026-12-02T01:05:00Z",
    created_at:              "2026-12-02T01:05:00Z",
    updated_at:              "2026-12-02T01:05:00Z",
  }
  ::Sebas::Platform::Store::ExternalLinkRow.new(**defaults.merge(overrides))
end

module Sebas
  module Platform
    module Store
      describe "Sebas::Platform::Store::ExternalMirrorStoreMethods" do
        it "applies migration v6 cleanly and satisfies foreign keys when enabled (迁移 v6 与外键闭合)" do
          store = external_mirror_store("v6-fk")
          SchemaMigrator.current_version(store.db).should eq(MIGRATIONS.last.version)
          SchemaMigrator.current_version(store.db).should be >= 6

          # 开启 SQLite 外键校验：确认四表间复合外键完全闭合、无悬空外键
          store.db.exec("PRAGMA foreign_keys = ON")
          store.upsert_external_collection(collection_row)
          store.upsert_external_resource(resource_row)
          store.upsert_external_instance(instance_row)
          store.upsert_external_link(link_row(subject_id: "c-auth-1"))

          # 裸 SQL 插入无对应父资源的实例在开启外键时被 DB 级外键拒绝
          expect_raises(::SQLite3::Exception, "FOREIGN KEY") do
            store.db.exec(
              "INSERT INTO external_mirror_instances (provider, account_id, collection_id, resource_id, " \
              "original_recurrence_key, uid, kind, all_day, ambiguous_local_time, created_at, updated_at) " \
              "VALUES ('google', 'acct-1', 'primary', 'missing-res', '', 'uid-x', 'event', 0, 0, " \
              "'2026-12-02T00:00:00Z', '2026-12-02T00:00:00Z')"
            )
          end
          store.close
        end

        it "prevents duplicate rows on repeated upsert and forbids cross-platform UID merging (验收① + 禁 UID 主键)" do
          store = external_mirror_store("composite-pk")
          store.upsert_external_collection(collection_row(provider: "google", account_id: "g-1", collection_id: "primary"))
          store.upsert_external_collection(collection_row(provider: "caldav", account_id: "c-1", collection_id: "/cal/work/"))
          store.upsert_external_collection(collection_row(provider: "microsoft", account_id: "m-1", collection_id: "cal-1"))

          # 同一外部对象重复 upsert 三次：原地更新，绝不产生第二行，保留原 created_at
          store.upsert_external_resource(resource_row(provider: "google", account_id: "g-1",
            collection_id: "primary", resource_id: "ev-1", etag: %("v1"), sequence: 1_i64))
          store.upsert_external_resource(resource_row(provider: "google", account_id: "g-1",
            collection_id: "primary", resource_id: "ev-1", etag: %("v2"), sequence: 2_i64,
            created_at: "2026-12-02T09:00:00Z", updated_at: "2026-12-02T09:00:00Z"))
          store.db.scalar("SELECT COUNT(*) FROM external_mirror_resources").should eq(1)
          res = store.external_resource("google", "g-1", "primary", "ev-1")
          res.etag.should eq(%("v2"))
          res.sequence.should eq(2_i64)
          res.created_at.should eq("2026-12-02T01:05:00Z")

          shared_uid = "shared-meeting-uid@example.com"
          store.upsert_external_instance(instance_row(provider: "google", account_id: "g-1",
            collection_id: "primary", resource_id: "ev-1", original_recurrence_key: "", uid: shared_uid,
            start_at: "2026-12-03T02:00:00Z"))
          store.upsert_external_instance(instance_row(provider: "google", account_id: "g-1",
            collection_id: "primary", resource_id: "ev-1", original_recurrence_key: "", uid: shared_uid,
            start_at: "2026-12-03T03:00:00Z", created_at: "2026-12-02T10:00:00Z",
            updated_at: "2026-12-02T10:00:00Z"))
          store.db.scalar("SELECT COUNT(*) FROM external_mirror_instances").should eq(1)
          inst = store.external_instance("google", "g-1", "primary", "ev-1", "")
          inst.start_at.should eq("2026-12-03T03:00:00Z")
          inst.created_at.should eq("2026-12-02T01:05:00Z")

          # 风险条款（§7.1 / §3.1.1）：跨平台完全相同的 UID 不归并，各凭五元组独立落行
          store.upsert_external_resource(resource_row(provider: "caldav", account_id: "c-1",
            collection_id: "/cal/work/", resource_id: "ev-1.ics", raw_content_type: "text/calendar",
            raw_payload: "BEGIN:VCALENDAR\r\nUID:#{shared_uid}\r\nEND:VCALENDAR\r\n"))
          store.upsert_external_resource(resource_row(provider: "microsoft", account_id: "m-1",
            collection_id: "cal-1", resource_id: "AAMkImmutable1", change_key: "ck-1"))

          store.upsert_external_instance(instance_row(provider: "caldav", account_id: "c-1",
            collection_id: "/cal/work/", resource_id: "ev-1.ics", original_recurrence_key: "", uid: shared_uid))
          store.upsert_external_instance(instance_row(provider: "caldav", account_id: "c-1",
            collection_id: "/cal/work/", resource_id: "ev-1.ics",
            original_recurrence_key: "20261210T100000", uid: shared_uid, series_id: "ev-1.ics"))
          store.upsert_external_instance(instance_row(provider: "microsoft", account_id: "m-1",
            collection_id: "cal-1", resource_id: "AAMkImmutable1", original_recurrence_key: "", uid: shared_uid))

          store.db.scalar("SELECT COUNT(*) FROM external_mirror_instances WHERE uid = ?", shared_uid).should eq(4)
          store.instances_by_uid("caldav", "c-1", "/cal/work/", shared_uid).map(&.original_recurrence_key).should eq(
            ["", "20261210T100000"]
          )
          store.close
        end

        it "stores cursors, watches, and resource versions separately without cross-overwriting (验收②)" do
          store = external_mirror_store("separate-cursor-version")
          store.upsert_external_collection(collection_row(provider: "microsoft", account_id: "m-1",
            collection_id: "cal-main"))
          store.set_collection_cursor!("microsoft", "m-1", "cal-main",
            "graph_delta_link", "https://graph.microsoft.com/delta?token=t1",
            "2026-12-01T00:00:00Z..2026-12-31T23:59:59Z")
          store.set_collection_watch!("microsoft", "m-1", "cal-main",
            "sub-1", "/me/calendars/cal-main/events", "2026-12-05T00:00:00Z")

          # 1) 写入/更新资源版本列：集合游标与订阅不受影响
          store.upsert_external_resource(resource_row(provider: "microsoft", account_id: "m-1",
            collection_id: "cal-main", resource_id: "imm-1", etag: %("e1"), change_key: "ck-1",
            sequence: nil, remote_updated_at: "2026-12-02T01:00:00Z"))
          store.upsert_external_resource(resource_row(provider: "microsoft", account_id: "m-1",
            collection_id: "cal-main", resource_id: "imm-1", etag: %("e2"), change_key: "ck-2",
            sequence: nil, remote_updated_at: "2026-12-02T02:00:00Z"))

          ch = store.external_collection("microsoft", "m-1", "cal-main")
          ch.cursor_kind.should eq("graph_delta_link")
          ch.cursor_value.should eq("https://graph.microsoft.com/delta?token=t1")
          ch.cursor_scope.should eq("2026-12-01T00:00:00Z..2026-12-31T23:59:59Z")
          ch.watch_id.should eq("sub-1")
          ch.watch_expiration.should eq("2026-12-05T00:00:00Z")

          # 2) 重新登记集合元数据：不覆盖既有游标、订阅或停用态
          store.upsert_external_collection(collection_row(provider: "microsoft", account_id: "m-1",
            collection_id: "cal-main", name: "改名日历", privacy_profile: "details",
            cursor_kind: nil, cursor_value: nil, cursor_scope: nil, watch_id: nil))
          ch2 = store.external_collection("microsoft", "m-1", "cal-main")
          ch2.name.should eq("改名日历")
          ch2.privacy_profile.should eq("details")
          ch2.cursor_value.should eq("https://graph.microsoft.com/delta?token=t1")
          ch2.watch_id.should eq("sub-1")

          # 3) 前推与清除游标（410 重建）：不触碰资源版本列与订阅列
          store.set_collection_cursor!("microsoft", "m-1", "cal-main",
            "graph_delta_link", "https://graph.microsoft.com/delta?token=t2",
            "2026-12-01T00:00:00Z..2026-12-31T23:59:59Z")
          store.external_collection("microsoft", "m-1", "cal-main").watch_id.should eq("sub-1")
          store.clear_collection_cursor!("microsoft", "m-1", "cal-main")
          ch3 = store.external_collection("microsoft", "m-1", "cal-main")
          ch3.cursor_kind.should be_nil
          ch3.cursor_value.should be_nil
          ch3.cursor_scope.should be_nil
          ch3.watch_id.should eq("sub-1")

          res = store.external_resource("microsoft", "m-1", "cal-main", "imm-1")
          res.etag.should eq(%("e2"))
          res.change_key.should eq("ck-2")
          res.remote_updated_at.should eq("2026-12-02T02:00:00Z")

          # 4) 更新订阅：不触碰游标与资源版本
          store.set_collection_cursor!("microsoft", "m-1", "cal-main",
            "graph_delta_link", "https://graph.microsoft.com/delta?token=t3",
            "2026-12-01T00:00:00Z..2027-01-31T23:59:59Z")
          store.set_collection_watch!("microsoft", "m-1", "cal-main",
            "sub-2", "/me/calendars/cal-main/events", "2026-12-08T00:00:00Z")
          ch4 = store.external_collection("microsoft", "m-1", "cal-main")
          ch4.cursor_value.should eq("https://graph.microsoft.com/delta?token=t3")
          ch4.watch_id.should eq("sub-2")

          # 5) 游标一致性约束：缺作用域/空游标在仓储层与 DB CHECK 双重拒绝
          expect_raises(StoreError) do
            store.set_collection_cursor!("microsoft", "m-1", "cal-main", "graph_delta_link", "tok", "")
          end
          expect_raises(::SQLite3::Exception) do
            store.db.exec(
              "UPDATE external_collections SET cursor_kind = 'graph_delta_link', cursor_value = 'tok', " \
              "cursor_scope = NULL WHERE provider = 'microsoft' AND account_id = 'm-1' AND collection_id = 'cal-main'"
            )
          end
          store.close
        end

        it "preserves lossless raw snapshots for offline replay and catches checksum corruption (验收③)" do
          store = external_mirror_store("raw-replay")
          store.upsert_external_collection(collection_row(provider: "caldav", account_id: "c-1",
            collection_id: "/cal/personal/"))
          store.upsert_external_collection(collection_row(provider: "google", account_id: "g-1",
            collection_id: "primary"))

          # CalDAV 完整 .ics：含 CRLF、未知 X-/IANA 属性、RRULE/RDATE/EXDATE 与 VALARM
          ics_raw = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "PRODID:-//Sebas Test//CN",
            "BEGIN:VEVENT",
            "UID:series-99@example.com",
            "DTSTART;TZID=Asia/Shanghai:20261203T090000",
            "RRULE:FREQ=WEEKLY;BYDAY=TH;COUNT=5",
            "RDATE;TZID=Asia/Shanghai:20261215T090000",
            "EXDATE;TZID=Asia/Shanghai:20261217T090000",
            "X-SEBAS-UNKNOWN-VENDOR:keep-me-verbatim-中文",
            "BEGIN:VALARM",
            "ACTION:DISPLAY",
            "TRIGGER:-PT15M",
            "DESCRIPTION:会前提醒",
            "END:VALARM",
            "END:VEVENT",
            "END:VCALENDAR",
            "",
          ].join("\r\n")

          # raw_sha256 传空串自动计算并落库
          saved_ics = store.upsert_external_resource(resource_row(provider: "caldav", account_id: "c-1",
            collection_id: "/cal/personal/", resource_id: "series-99.ics",
            raw_content_type: "text/calendar; charset=utf-8", raw_payload: ics_raw, raw_sha256: ""))
          saved_ics.raw_sha256.should eq(::Digest::SHA256.hexdigest(ics_raw))

          replayed_ics = store.replay_external_raw("caldav", "c-1", "/cal/personal/", "series-99.ics")
          replayed_ics.raw_payload.should eq(ics_raw)
          replayed_ics.raw_payload.includes?("\r\nX-SEBAS-UNKNOWN-VENDOR:keep-me-verbatim-中文\r\n").should be_true
          replayed_ics.raw_payload.includes?("BEGIN:VALARM\r\n").should be_true
          replayed_ics.valid_raw_checksum?.should be_true

          # Google Event 完整 JSON：含 extendedProperties 与 reminders，本地重放无损解析
          google_json = %({"id":"g-ev-1","iCalUID":"g-ev-1@google.com","reminders":{"useDefault":false,"overrides":[{"method":"popup","minutes":10}]},"extendedProperties":{"private":{"vendorKey":"v-123"}}})
          store.upsert_external_resource(resource_row(provider: "google", account_id: "g-1",
            collection_id: "primary", resource_id: "g-ev-1", raw_payload: google_json))
          replayed_json = store.replay_external_raw("google", "g-1", "primary", "g-ev-1")
          parsed = JSON.parse(replayed_json.raw_payload)
          parsed["extendedProperties"]["private"]["vendorKey"].as_s.should eq("v-123")
          parsed["reminders"]["overrides"][0]["minutes"].as_i.should eq(10)

          # 校验防御：空载荷或错误摘要写入拒绝
          expect_raises(StoreError, "raw_payload") do
            store.upsert_external_resource(resource_row(provider: "google", account_id: "g-1",
              collection_id: "primary", resource_id: "g-empty", raw_payload: "", raw_sha256: ""))
          end
          expect_raises(StoreError, "raw_sha256") do
            store.upsert_external_resource(resource_row(provider: "google", account_id: "g-1",
              collection_id: "primary", resource_id: "g-bad-sha", raw_payload: google_json,
              raw_sha256: "0" * 64))
          end

          # 库内原文被篡改后重放校验 fail-closed 报错
          store.db.exec(
            "UPDATE external_mirror_resources SET raw_payload = 'corrupted' " \
            "WHERE provider = 'google' AND account_id = 'g-1' AND collection_id = 'primary' AND resource_id = 'g-ev-1'"
          )
          expect_raises(StoreError, "SHA-256") do
            store.replay_external_raw("google", "g-1", "primary", "g-ev-1")
          end
          store.close
        end

        it "atomically reconciles CalDAV multi-instance resource updates, removals, and tombstones (§3.1.2)" do
          store = external_mirror_store("resource-atomic")
          store.upsert_external_collection(collection_row(provider: "caldav", account_id: "c-1",
            collection_id: "/cal/work/"))

          ics_v1 = "BEGIN:VCALENDAR\r\nSUMMARY:v1\r\nEND:VCALENDAR\r\n"
          res_v1 = resource_row(provider: "caldav", account_id: "c-1", collection_id: "/cal/work/",
            resource_id: "standup.ics", etag: %("e1"), raw_content_type: "text/calendar", raw_payload: ics_v1)
          master = instance_row(provider: "caldav", account_id: "c-1", collection_id: "/cal/work/",
            resource_id: "standup.ics", original_recurrence_key: "", uid: "standup@example.com")
          ex1 = instance_row(provider: "caldav", account_id: "c-1", collection_id: "/cal/work/",
            resource_id: "standup.ics", original_recurrence_key: "20261204T090000",
            uid: "standup@example.com", series_id: "standup.ics")
          ex2 = instance_row(provider: "caldav", account_id: "c-1", collection_id: "/cal/work/",
            resource_id: "standup.ics", original_recurrence_key: "20261205T090000",
            uid: "standup@example.com", series_id: "standup.ics")

          store.upsert_external_resource_with_instances(res_v1, [master, ex1, ex2])
          store.live_instances("caldav", "c-1", "/cal/work/").size.should eq(3)

          # 重拉 .ics：ex2 被远端移除，差集收口只给 ex2 落墓碑，master 与 ex1 保持存活
          ics_v2 = "BEGIN:VCALENDAR\r\nSUMMARY:v2\r\nEND:VCALENDAR\r\n"
          res_v2 = resource_row(provider: "caldav", account_id: "c-1", collection_id: "/cal/work/",
            resource_id: "standup.ics", etag: %("e2"), raw_content_type: "text/calendar", raw_payload: ics_v2,
            updated_at: "2026-12-02T03:00:00Z")
          store.upsert_external_resource_with_instances(res_v2, [master, ex1],
            reconcile_removed_instances: true, deleted_at: "2026-12-02T03:00:00Z")

          store.live_instances("caldav", "c-1", "/cal/work/").map(&.original_recurrence_key).should eq(
            ["", "20261204T090000"]
          )
          removed = store.external_instance("caldav", "c-1", "/cal/work/", "standup.ics", "20261205T090000")
          removed.deleted_at.should eq("2026-12-02T03:00:00Z")

          # 归属不一致的实例拒绝整批写入
          foreign_inst = instance_row(provider: "caldav", account_id: "c-1", collection_id: "/cal/work/",
            resource_id: "other.ics", original_recurrence_key: "", uid: "other@example.com")
          expect_raises(StoreError, "不一致") do
            store.upsert_external_resource_with_instances(res_v2, [foreign_inst])
          end

          # 整资源墓碑：名下存活实例同步落墓碑，但原文保留可重放；再次 upsert 可复活
          store.mark_resource_deleted!("caldav", "c-1", "/cal/work/", "standup.ics", "2026-12-02T04:00:00Z")
          store.live_resources("caldav", "c-1", "/cal/work/").should be_empty
          store.live_instances("caldav", "c-1", "/cal/work/").should be_empty
          store.replay_external_raw("caldav", "c-1", "/cal/work/", "standup.ics").raw_payload.should eq(ics_v2)

          store.upsert_external_resource_with_instances(res_v2, [master])
          store.live_resources("caldav", "c-1", "/cal/work/").size.should eq(1)
          store.live_instances("caldav", "c-1", "/cal/work/").map(&.original_recurrence_key).should eq([""])
          store.close
        end

        it "enforces ExternalLink deduplication, §6.1 sync_state mapping, read-only guard, and connector revocation" do
          store = external_mirror_store("links-and-revoke")
          # 先落一条本地 Commitment，用于验证连接器停用不删本地意图（§7）
          store.insert_commitment(CommitmentRow.new(
            id: "c-local-1", outcome: "准备评审材料", source: "用户原话", owner: "user-a", state: "ready",
            due_at: "2026-12-05T10:00:00Z", prepare_window: nil, due_wall: nil, due_tz: nil,
            completion_condition: nil, followup_policy: nil, remind_policy: nil,
            plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
            next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
            created_at: "2026-12-02T00:00:00Z", updated_at: "2026-12-02T00:00:00Z"
          ))
          store.upsert_external_collection(collection_row)
          store.upsert_external_resource(resource_row)
          store.upsert_external_instance(instance_row)

          # 重复关联同一外部逻辑实例（即使新调用传不同 id）：不产生第二行，保留原 id
          first = store.upsert_external_link(link_row(id: "link-orig", subject_id: "c-local-1"))
          first.id.should eq("link-orig")
          first.external_id.should eq("ev-1")

          second = store.upsert_external_link(link_row(id: "link-new-ignored", subject_id: "c-local-1",
            privacy_profile: "details", updated_at: "2026-12-02T02:00:00Z"))
          second.id.should eq("link-orig")
          second.privacy_profile.should eq("details")
          store.db.scalar("SELECT COUNT(*) FROM external_links").should eq(1)

          store.external_links_for_subject("commitment", "c-local-1").map(&.id).should eq(["link-orig"])
          store.external_links_for_instance("google", "acct-1", "primary", "ev-1", "").map(&.subject_id).should eq(
            ["c-local-1"]
          )

          # §6.1 六态→四态映射全覆盖
          {
            "synced"          => "synced",
            "stale"           => "stale",
            "conflicted"      => "stale",
            "partial_failure" => "failed",
            "unknown"         => "failed",
            "revoked"         => "revoked",
          }.each do |reconcile_status, expected_sync_state|
            updated = store.record_link_reconcile!("link-orig", reconcile_status, "2026-12-02T03:00:00Z")
            updated.last_reconcile_status.should eq(reconcile_status)
            updated.sync_state.should eq(expected_sync_state)
          end

          # 矛盾的 sync_state 与 last_reconcile_status 在仓储层与 DB CHECK 双重拒绝
          expect_raises(StoreError, "矛盾") do
            store.upsert_external_link(link_row(id: "link-bad", subject_id: "c-local-1",
              sync_state: "synced", last_reconcile_status: "conflicted"))
          end
          expect_raises(::SQLite3::Exception) do
            store.db.exec(
              "UPDATE external_links SET sync_state = 'synced', last_reconcile_status = 'unknown' " \
              "WHERE id = 'link-orig'"
            )
          end

          # M6 反蔓延硬护栏：DB CHECK 禁止任何非 inbound_read_only 的 sync_direction
          expect_raises(::SQLite3::Exception) do
            store.db.exec(
              "UPDATE external_collections SET sync_direction = 'bidirectional' " \
              "WHERE provider = 'google' AND account_id = 'acct-1' AND collection_id = 'primary'"
            )
          end
          expect_raises(::SQLite3::Exception) do
            store.db.exec("UPDATE external_links SET sync_direction = 'outbound_write' WHERE id = 'link-orig'")
          end

          # 全天事件不绑定时区（§5.2）：all_day=true 且带 wall_tz 撞 DB CHECK 拒绝
          expect_raises(::SQLite3::Exception) do
            store.upsert_external_instance(instance_row(resource_id: "ev-1", original_recurrence_key: "allday-bad",
              all_day: true, wall_start: "2026-12-05", wall_tz: "Asia/Shanghai"))
          end
          store.upsert_external_instance(instance_row(resource_id: "ev-1", original_recurrence_key: "allday-ok",
            all_day: true, wall_start: "2026-12-05", wall_tz: nil))

          # 连接器停用边界（§7）：集合停用 + 名下关联置 revoked，本地 Commitment 完整保留且未改状态
          store.record_link_reconcile!("link-orig", "synced", "2026-12-02T04:00:00Z")
          revoked_count = store.revoke_collection!("google", "acct-1", "primary", "2026-12-02T05:00:00Z")
          revoked_count.should eq(1_i64)
          ch = store.external_collection("google", "acct-1", "primary")
          ch.enabled.should be_false
          ch.last_reconcile_status.should eq("revoked")
          store.external_link("link-orig").sync_state.should eq("revoked")
          # 重新登记集合不会静默复活已停用的集合
          store.upsert_external_collection(collection_row(name: "刷新名", enabled: true))
          store.external_collection("google", "acct-1", "primary").enabled.should be_false
          # 本地 Commitment 完好无损
          store.commitment("c-local-1").state.should eq("ready")
          store.close
        end

        # #524 回归：凭据失效与运维停用必须是两条通道——前者可自愈、可显式恢复，
        # 不会把集合永久钉死在 enabled=0。
        it "separates credential failure from operator disable and allows recovery (#524)" do
          store = external_mirror_store("auth-block-vs-disable")
          store.insert_commitment(CommitmentRow.new(
            id: "c-auth-1", outcome: "准备评审材料", source: "用户原话", owner: "user-a", state: "ready",
            due_at: "2026-12-05T10:00:00Z", prepare_window: nil, due_wall: nil, due_tz: nil,
            completion_condition: nil, followup_policy: nil, remind_policy: nil,
            plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
            next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
            created_at: "2026-12-02T00:00:00Z", updated_at: "2026-12-02T00:00:00Z"
          ))
          store.upsert_external_collection(collection_row)
          store.upsert_external_resource(resource_row)
          store.upsert_external_instance(instance_row)
          store.upsert_external_link(link_row(subject_id: "c-auth-1"))
          store.set_collection_cursor!("google", "acct-1", "primary",
            "google_sync_token", "tok-valid", "google:primary")

          # ① 凭据失效：enabled 保持 1（不是运维停用），auth_* 记下来，链路置 revoked
          failed_at = "2026-12-02T05:00:00Z"
          count, next_probe = store.record_collection_auth_failure!(
            "google", "acct-1", "primary", failed_at, "oauth_revoked")
          count.should eq(1)
          next_probe.should eq("2026-12-02T05:01:00Z") # 首次退避 60s
          ch = store.external_collection("google", "acct-1", "primary")
          ch.enabled.should be_true
          ch.auth_blocked.should be_true
          ch.auth_failed_count.should eq(1)
          ch.last_auth_error.should eq("oauth_revoked")
          ch.last_reconcile_status.should eq("revoked")
          ch.cursor_value.should eq("tok-valid") # 游标保留，恢复后走 delta
          store.external_link("link-1").sync_state.should eq("revoked")

          # ② 连续失败按指数退避（60s → 120s → …封顶 1800s）
          _, second = store.record_collection_auth_failure!(
            "google", "acct-1", "primary", failed_at, "oauth_revoked")
          second.should eq("2026-12-02T05:02:00Z")
          store.external_collection("google", "acct-1", "primary").auth_failed_count.should eq(2)
          ExternalMirrorStoreMethods.auth_backoff_seconds(1).should eq(60)
          ExternalMirrorStoreMethods.auth_backoff_seconds(2).should eq(120)
          ExternalMirrorStoreMethods.auth_backoff_seconds(5).should eq(960)
          ExternalMirrorStoreMethods.auth_backoff_seconds(20).should eq(1_800)
          ExternalMirrorStoreMethods.auth_backoff_seconds(0).should eq(0)

          # ③ 自动恢复（凭据换好后的正常同步路径）：清 auth 状态并把关联退回 stale
          restored = store.clear_collection_auth_block!("google", "acct-1", "primary", "2026-12-02T06:00:00Z")
          restored.should eq(1_i64)
          ch = store.external_collection("google", "acct-1", "primary")
          ch.auth_blocked.should be_false
          ch.auth_failed_count.should eq(0)
          ch.last_auth_error.should be_nil
          ch.next_auth_probe_at.should be_nil
          ch.enabled.should be_true
          store.external_link("link-1").sync_state.should eq("stale")
          # 幂等：已解除时再调是真 no-op
          store.clear_collection_auth_block!("google", "acct-1", "primary", "2026-12-02T06:05:00Z").should eq(0_i64)

          # ④ 运维停用仍是不可逆语义（enabled=0），且清掉 auth_* 避免矛盾展示
          store.record_collection_auth_failure!("google", "acct-1", "primary", failed_at, "oauth_revoked")
          store.revoke_collection!("google", "acct-1", "primary", "2026-12-02T07:00:00Z")
          ch = store.external_collection("google", "acct-1", "primary")
          ch.enabled.should be_false
          ch.auth_blocked.should be_false
          ch.auth_failed_count.should eq(0)
          store.commitment("c-auth-1").state.should eq("ready")

          # ⑤ 显式恢复入口（#524 落地要点 2）：停用后也能拉回，游标保留、关联回 stale
          restored = store.restore_collection!("google", "acct-1", "primary", "2026-12-02T08:00:00Z")
          restored.should eq(1_i64)
          ch = store.external_collection("google", "acct-1", "primary")
          ch.enabled.should be_true
          ch.auth_blocked.should be_false
          ch.last_reconcile_status.should eq("stale")
          ch.cursor_value.should eq("tok-valid")
          store.external_link("link-1").sync_state.should eq("stale")
          store.external_link("link-1").last_reconcile_status.should eq("stale")
          store.close
        end

        it "fails closed when parent collection, resource, or instance is missing (应用层引用完整性)" do
          store = external_mirror_store("fail-closed-refs")
          expect_raises(StoreError, "未登记") { store.upsert_external_resource(resource_row) }
          expect_raises(StoreError, "不存在") do
            store.set_collection_cursor!("google", "acct-1", "missing", "google_sync_token", "t1", "scope-1")
          end
          expect_raises(StoreError, "不存在") { store.clear_collection_cursor!("google", "acct-1", "missing") }
          expect_raises(StoreError, "不存在") do
            store.set_collection_watch!("google", "acct-1", "missing", "w1", "r1", "2026-12-10T00:00:00Z")
          end
          expect_raises(StoreError, "不存在") do
            store.record_collection_reconcile!("google", "acct-1", "missing", "partial_failure", "2026-12-02T00:00:00Z")
          end
          expect_raises(StoreError, "不存在") do
            store.revoke_collection!("google", "acct-1", "missing", "2026-12-02T00:00:00Z")
          end
          expect_raises(StoreError, "不存在") do
            store.record_collection_auth_failure!("google", "acct-1", "missing", "2026-12-02T00:00:00Z", "oauth_revoked")
          end
          expect_raises(StoreError, "不存在") do
            store.restore_collection!("google", "acct-1", "missing", "2026-12-02T00:00:00Z")
          end
          expect_raises(StoreError, "不存在") do
            store.mark_resource_deleted!("google", "acct-1", "missing", "ev-1", "2026-12-02T00:00:00Z")
          end
          expect_raises(StoreError, "不存在") do
            store.record_link_reconcile!("link-missing", "stale", "2026-12-02T00:00:00Z")
          end

          store.upsert_external_collection(collection_row)
          expect_raises(StoreError, "不存在") { store.upsert_external_instance(instance_row) }
          store.upsert_external_resource(resource_row)
          expect_raises(StoreError, "不存在") { store.upsert_external_link(link_row(subject_id: "c-auth-1")) }
          store.close
        end

        it "upgrades an existing v5 database to v6 without data loss and supports nil-uid Graph To Do items" do
          dir = Path[Dir.tempdir, "sebas-external-mirror-spec", "upgrade-v5-to-v6"]
          FileUtils.rm_rf(dir)
          Dir.mkdir_p(dir)
          db_path = dir / "sebas.db"
          uri = "sqlite3:#{db_path.to_s.gsub('\\', "/")}?initial_pool_size=1&max_pool_size=1"
          db = ::DB.open(uri)
          SchemaMigrator.migrate(db, MIGRATIONS.select { |migration| migration.version <= 5 }).should eq([1, 2, 3, 4, 5])
          SchemaMigrator.current_version(db).should eq(5)
          db.exec(
            "INSERT INTO commitments (id, outcome, source, owner, state, plan_version, paused, " \
            "wake_anchor_stale, ambiguous_local_time, created_at, updated_at) " \
            "VALUES ('c-v5', '既有承诺', '用户原话', 'user-a', 'ready', 1, 0, 0, 0, " \
            "'2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z')"
          )
          db.close

          # Store.new 打开 v5 库：自动增量应用 v6，既有数据保留，新表即刻可用
          store = Store.new(db_path)
          SchemaMigrator.current_version(store.db).should eq(MIGRATIONS.last.version)
          store.commitment("c-v5").outcome.should eq("既有承诺")

          # Microsoft To Do 任务允许无 iCalUId（uid = nil），且集合过滤与对账记录不触碰游标
          store.upsert_external_collection(collection_row(provider: "microsoft", account_id: "m-acct",
            collection_id: "todo-list-1", collection_type: "todo_list", declared_components: %(["VTODO"])))
          store.set_collection_cursor!("microsoft", "m-acct", "todo-list-1",
            "graph_delta_link", "delta-tok-1", "list:todo-list-1")
          store.record_collection_reconcile!("microsoft", "m-acct", "todo-list-1",
            "partial_failure", "2026-12-02T06:00:00Z")
          ch = store.external_collection("microsoft", "m-acct", "todo-list-1")
          ch.last_reconcile_status.should eq("partial_failure")
          ch.cursor_value.should eq("delta-tok-1")

          todo_json = %({"id":"task-1","title":"报销发票","status":"notStarted"})
          todo_res = resource_row(provider: "microsoft", account_id: "m-acct", collection_id: "todo-list-1",
            resource_id: "task-1", raw_payload: todo_json, change_key: "ck-t1")
          todo_inst = instance_row(provider: "microsoft", account_id: "m-acct", collection_id: "todo-list-1",
            resource_id: "task-1", original_recurrence_key: "", uid: nil, kind: "todo",
            busy: nil, todo_state: "notStarted", start_at: nil, end_at: nil, wall_start: nil, wall_tz: nil)
          store.upsert_external_resource_with_instances(todo_res, [todo_inst])

          got = store.external_instance("microsoft", "m-acct", "todo-list-1", "task-1", "")
          got.uid.should be_nil
          got.kind.should eq("todo")
          got.busy.should be_nil
          got.todo_state.should eq("notStarted")
          store.external_collections(account_id: "m-acct", enabled_only: true).size.should eq(1)

          # 原子回滚验证：同批第二条实例触发 CHECK 失败时，资源与首条实例均回滚不留半状态
          bad_res = resource_row(provider: "microsoft", account_id: "m-acct", collection_id: "todo-list-1",
            resource_id: "task-rollback", raw_payload: %({"id":"task-rollback"}))
          ok_inst = instance_row(provider: "microsoft", account_id: "m-acct", collection_id: "todo-list-1",
            resource_id: "task-rollback", original_recurrence_key: "", uid: nil, kind: "todo")
          bad_inst = instance_row(provider: "microsoft", account_id: "m-acct", collection_id: "todo-list-1",
            resource_id: "task-rollback", original_recurrence_key: "ex-bad", uid: nil, kind: "event",
            all_day: true, wall_tz: "Asia/Shanghai")
          expect_raises(::SQLite3::Exception) do
            store.upsert_external_resource_with_instances(bad_res, [ok_inst, bad_inst])
          end
          store.external_resource?("microsoft", "m-acct", "todo-list-1", "task-rollback").should be_nil
          store.instances_for_resource("microsoft", "m-acct", "todo-list-1", "task-rollback", include_deleted: true).should be_empty
          store.close
        end

        it "enforces symmetric cursor_scope CHECK, non-empty link id, tombstone parent guard, and revoked guard (独立核验整改)" do
          store = external_mirror_store("verifier-fixes")
          # 1) 孤立 cursor_scope（cursor_kind/cursor_value 为 NULL 而 cursor_scope 非 NULL）被 DB CHECK 拒绝
          expect_raises(::SQLite3::Exception) do
            store.upsert_external_collection(collection_row(collection_id: "bad-scope",
              cursor_kind: nil, cursor_value: nil, cursor_scope: "stale-scope"))
          end
          expect_raises(::SQLite3::Exception) do
            store.upsert_external_collection(collection_row(collection_id: "bad-empty-scope",
              cursor_kind: nil, cursor_value: nil, cursor_scope: ""))
          end

          store.upsert_external_collection(collection_row)
          store.upsert_external_resource(resource_row)
          store.upsert_external_instance(instance_row)

          # 2) external_links.id 空串被 DB CHECK 拒绝
          expect_raises(::SQLite3::Exception) do
            store.upsert_external_link(link_row(id: ""))
          end

          # 3) record_collection_reconcile! 拒绝直写 revoked（须走 revoke_collection! 同事务联动关联）
          expect_raises(StoreError, "revoke_collection!") do
            store.record_collection_reconcile!("google", "acct-1", "primary", "revoked", "2026-12-02T07:00:00Z")
          end

          # 4) 父资源落墓碑后：upsert_external_instance 拒绝写入/复活（防止读写视图分裂），
          #    且 instances_by_uid 默认排除已墓碑实例、include_deleted: true 可查历史
          store.mark_resource_deleted!("google", "acct-1", "primary", "ev-1", "2026-12-02T08:00:00Z")
          store.instances_by_uid("google", "acct-1", "primary", "uid-1@example.com").should be_empty
          store.instances_by_uid("google", "acct-1", "primary", "uid-1@example.com", include_deleted: true).size.should eq(1)
          expect_raises(StoreError, "已墓碑") do
            store.upsert_external_instance(instance_row(updated_at: "2026-12-02T09:00:00Z"))
          end
          store.instances_for_resource("google", "acct-1", "primary", "ev-1").should be_empty

          # 先经资源 upsert 复活父资源，再写实例恢复正常
          store.upsert_external_resource(resource_row(updated_at: "2026-12-02T09:05:00Z"))
          revived = store.upsert_external_instance(instance_row(updated_at: "2026-12-02T09:05:00Z"))
          revived.deleted_at.should be_nil
          store.live_instances("google", "acct-1", "primary").size.should eq(1)
          store.close
        end
      end
    end
  end
end
