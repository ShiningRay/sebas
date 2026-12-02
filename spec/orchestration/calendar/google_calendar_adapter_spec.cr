require "spec"
require "file_utils"
require "json"
require "../../../src/platform/store/store"
require "../../../src/orchestration/calendar/sync_engine"
require "../../../src/orchestration/calendar/google_calendar_adapter"

# 录制回放 HTTP 桩（记录请求方法/URL/请求头/请求体并按路由回放）
class RecordedGoogleTransport < ::Sebas::Orchestration::Calendar::HttpTransport
  record Call, method : String, url : String, headers : Hash(String, String), body : String?

  getter calls = [] of Call

  @handler : Proc(Call, ::Sebas::Orchestration::Calendar::HttpResponse)

  def initialize(&@handler : Call -> ::Sebas::Orchestration::Calendar::HttpResponse)
  end

  def request(method : String, url : String,
              headers : Hash(String, String), body : String? = nil) : ::Sebas::Orchestration::Calendar::HttpResponse
    call = Call.new(method, url, headers.dup, body)
    @calls << call
    @handler.call(call)
  end
end

def google_spec_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-google-cal-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def google_json_ok(body : String, headers : Hash(String, String) = {} of String => String) : ::Sebas::Orchestration::Calendar::HttpResponse
  ::Sebas::Orchestration::Calendar::HttpResponse.new(200, headers, body)
end

def google_primary_collection(account_id : String = "g-acc-1", access : String = "read_only") : ::Sebas::Orchestration::Calendar::CollectionDescriptor
  ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
    provider: "google",
    account_id: account_id,
    collection_id: "primary@group.calendar.google.com",
    name: "Work",
    collection_type: "calendar",
    access: access,
    default_tz: "America/New_York",
    declared_components: ["VEVENT"]
  )
end

def google_calendar_list_ok(id : String, role : String) : ::Sebas::Orchestration::Calendar::HttpResponse
  google_json_ok(<<-JSON)
    {"id": "#{id}", "accessRole": "#{role}"}
    JSON
end

module Sebas
  module Orchestration
    module Calendar
      describe "Sebas::Orchestration::Calendar::GoogleCalendarAdapter (M6.2-WP2 Google Calendar 只读适配器)" do
        it "exposes complete 11-cell CapabilityMatrix, experimental status, zero write methods, and paginated calendarList" do
          transport = RecordedGoogleTransport.new do |call|
            if call.url.includes?("/users/me/calendarList?") && call.url.includes?("pageToken=p2")
              google_json_ok(<<-JSON)
                {"items": [
                  {"id": "team@group.calendar.google.com", "summary": "Team", "accessRole": "reader", "timeZone": "UTC"}
                ]}
                JSON
            elsif call.url.ends_with?("/users/me/calendarList")
              google_json_ok(<<-JSON)
                {"nextPageToken": "p2",
                 "items": [
                  {"id": "primary@group.calendar.google.com", "summary": "Primary", "summaryOverride": "My Work", "accessRole": "owner", "timeZone": "Asia/Shanghai"}
                 ]}
                JSON
            elsif call.url.includes?("/users/me/calendarList/primary%40group.calendar.google.com")
              google_calendar_list_ok("primary@group.calendar.google.com", "writer")
            elsif call.url.includes?("/users/me/calendarList/team%40group.calendar.google.com")
              google_calendar_list_ok("team@group.calendar.google.com", "freeBusyReader")
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = GoogleCalendarAdapter.new(
            base_url: "https://calendar.example.test/calendar/v3",
            bearer_token: "ya29.test-readonly-token",
            transport: transport
          )

          adapter.provider.should eq("google")
          adapter.verification_status.should eq("experimental_unverified")

          # 反蔓延硬护栏（§2.1）：编译期静态断言绝不暴露五类写回/双向同步方法
          forbidden = %w[create_resource update_resource put_full_resource delete_resource sync_bidirectional]
          defined_methods = {% begin %}[{{ GoogleCalendarAdapter.methods.map(&.name.stringify).splat }}]{% end %}
          forbidden.each { |method_name| defined_methods.should_not contain(method_name) }

          cols = adapter.list_collections("g-acc-1")
          cols.size.should eq(2)
          cols[0].collection_id.should eq("primary@group.calendar.google.com")
          cols[0].name.should eq("My Work")
          cols[0].access.should eq("read_write")
          cols[0].default_tz.should eq("Asia/Shanghai")
          cols[0].declared_components.should eq(["VEVENT"])
          cols[1].collection_id.should eq("team@group.calendar.google.com")
          cols[1].access.should eq("read_only")

          # Bearer 头透传验证
          transport.calls.first.headers["Authorization"]?.should eq("Bearer ya29.test-readonly-token")

          # 11 格能力矩阵严格对齐 calendar-adapter-contract.md §4 Google Calendar 列
          writer_matrix = adapter.probe_capabilities(cols[0])
          writer_matrix.vevent_read_mirror.should eq(CapabilitySupport::Supported)
          writer_matrix.vtodo_read_mirror.should eq(CapabilitySupport::Unsupported)
          writer_matrix.valarm_preserve.should eq(CapabilitySupport::Supported)
          writer_matrix.recurrence_master_and_exception.should eq(CapabilitySupport::Supported)
          writer_matrix.recurrence_lossless_cross_platform.should eq(CapabilitySupport::Unclaimed)
          writer_matrix.incremental_cursor.should eq(CapabilitySupport::Supported)
          writer_matrix.conditional_write_probe.should eq(CapabilitySupport::Supported)
          writer_matrix.server_rewrite_zero_diff.should eq(CapabilitySupport::Unclaimed)
          writer_matrix.bidirectional_full_sync.should eq(CapabilitySupport::Unsupported)
          writer_matrix.change_push_hint.should eq(CapabilitySupport::Supported)
          writer_matrix.push_as_complete_changelog.should eq(CapabilitySupport::Unsupported)
          writer_matrix.delta_mode.should eq("delta")

          reader_matrix = adapter.probe_capabilities(cols[1])
          reader_matrix.conditional_write_probe.should eq(CapabilitySupport::Unsupported)
        end

        it "advances syncToken only after full pagination completes and holds cursor on mid-page interruption (验收①)" do
          store = google_spec_store("pagination-token")
          col = google_primary_collection
          scope = SyncScope.new("google:full:primary")

          fail_page2 = true
          transport = RecordedGoogleTransport.new do |call|
            if call.url.includes?("/users/me/calendarList/")
              google_calendar_list_ok("primary@group.calendar.google.com", "reader")
            elsif call.url.includes?("pageToken=page-2")
              if fail_page2
                raise IO::Error.new("connection reset mid-pagination")
              end
              google_json_ok(<<-JSON)
                {"nextSyncToken": "sync-tok-final-1",
                 "items": [
                  {"id": "evt-2", "iCalUID": "evt-2@google.com", "etag": "\\"e-2\\"", "sequence": 0,
                   "updated": "2026-12-02T01:00:00Z", "status": "confirmed",
                   "start": {"dateTime": "2026-12-05T10:00:00Z"}, "end": {"dateTime": "2026-12-05T11:00:00Z"}}
                 ]}
                JSON
            elsif call.url.includes?("/events")
              # 刻意在中间页同时注入干扰 nextSyncToken，验证适配器仅在无 nextPageToken 的末页才交出游标
              google_json_ok(<<-JSON)
                {"nextPageToken": "page-2",
                 "nextSyncToken": "premature-must-not-commit",
                 "items": [
                  {"id": "evt-1", "iCalUID": "evt-1@google.com", "etag": "\\"e-1\\"", "sequence": 1,
                   "updated": "2026-12-02T00:30:00Z", "status": "confirmed",
                   "start": {"dateTime": "2026-12-04T09:00:00Z"}, "end": {"dateTime": "2026-12-04T10:00:00Z"}}
                 ]}
                JSON
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/calendar/v3", transport: transport)
          engine = SyncEngine.new(store)

          # 第 1 轮：分页中途中断 → fail-closed unknown，游标绝对不前推
          interrupted = engine.sync_collection(adapter, col, scope)
          interrupted.status.should eq("unknown")
          interrupted.cursor_advanced.should be_false
          interrupted.upserted_resources.should eq(1)
          channel_after_fail = store.external_collection("google", col.account_id, col.collection_id)
          channel_after_fail.cursor_value.should be_nil

          # 第 2 轮：恢复并完成全部 2 页 → 重复第 1 页幂等不增行，末页前推 syncToken
          fail_page2 = false
          completed = engine.sync_collection(adapter, col, scope)
          completed.status.should eq("synced")
          completed.cursor_advanced.should be_true
          completed.upserted_resources.should eq(2)
          channel_after_ok = store.external_collection("google", col.account_id, col.collection_id)
          channel_after_ok.cursor_kind.should eq("google_sync_token")
          channel_after_ok.cursor_value.should eq("sync-tok-final-1")
          channel_after_ok.cursor_scope.should eq("google:full:primary")

          instances = store.live_instances("google", col.account_id, col.collection_id)
          instances.map(&.resource_id).sort!.should eq(["evt-1", "evt-2"])
          store.close
        end

        it "rebuilds full collection on HTTP 410 Gone and reconciles deletions via diff" do
          store = google_spec_store("410-rebuild")
          col = google_primary_collection
          scope = SyncScope.new("google:full:primary")

          phase = "initial"
          transport = RecordedGoogleTransport.new do |call|
            if call.url.includes?("/users/me/calendarList/")
              google_calendar_list_ok("primary@group.calendar.google.com", "reader")
            elsif call.url.includes?("syncToken=tok-v1")
              HttpResponse.new(410, {} of String => String, %({"error":{"code":410,"message":"Sync token is no longer valid"}}))
            elsif call.url.includes?("/events")
              if phase == "initial"
                google_json_ok(<<-JSON)
                  {"nextSyncToken": "tok-v1",
                   "items": [
                    {"id": "keep-1", "iCalUID": "k1@g", "etag": "\\"k1\\"", "status": "confirmed",
                     "start": {"dateTime": "2026-12-06T08:00:00Z"}, "end": {"dateTime": "2026-12-06T09:00:00Z"}},
                    {"id": "gone-2", "iCalUID": "g2@g", "etag": "\\"g2\\"", "status": "confirmed",
                     "start": {"dateTime": "2026-12-06T10:00:00Z"}, "end": {"dateTime": "2026-12-06T11:00:00Z"}}
                   ]}
                  JSON
              else
                google_json_ok(<<-JSON)
                  {"nextSyncToken": "tok-v2",
                   "items": [
                    {"id": "keep-1", "iCalUID": "k1@g", "etag": "\\"k1-new\\"", "status": "confirmed",
                     "start": {"dateTime": "2026-12-06T08:30:00Z"}, "end": {"dateTime": "2026-12-06T09:30:00Z"}}
                   ]}
                  JSON
              end
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/calendar/v3", transport: transport)
          engine = SyncEngine.new(store)

          first = engine.sync_collection(adapter, col, scope)
          first.status.should eq("synced")
          store.external_collection("google", col.account_id, col.collection_id).cursor_value.should eq("tok-v1")

          # 410 Gone 触发先清旧游标再全量重建 + 差集墓碑删除 gone-2
          phase = "rebuild"
          rebuilt = engine.sync_collection(adapter, col, scope)
          rebuilt.mode.should eq("rebuild_after_expired")
          rebuilt.status.should eq("synced")
          rebuilt.cursor_cleared.should be_true
          rebuilt.cursor_advanced.should be_true
          rebuilt.deleted_resources.should eq(1)

          channel = store.external_collection("google", col.account_id, col.collection_id)
          channel.cursor_value.should eq("tok-v2")
          live_ids = store.live_instances("google", col.account_id, col.collection_id).map(&.resource_id)
          live_ids.should eq(["keep-1"])
          gone_res = store.external_resource?("google", col.account_id, col.collection_id, "gone-2")
          gone_res.try(&.deleted_at).should_not be_nil
          store.close
        end

        it "converges via incremental delta after watch channel expires and renews channel without touching syncToken (验收②)" do
          store = google_spec_store("watch-expiry")
          col = google_primary_collection
          scope = SyncScope.new("google:full:primary")

          # 推送头解析：sync 握手 vs exists 变化提示
          sync_notif = GoogleCalendarAdapter.parse_watch_headers({
            "X-Goog-Channel-ID"     => "ch-old",
            "X-Goog-Resource-ID"    => "res-old",
            "X-Goog-Resource-State" => "sync",
            "X-Goog-Message-Number" => "1",
          })
          sync_notif.change_hint?.should be_false

          exists_notif = GoogleCalendarAdapter.parse_watch_headers({
            "x-goog-channel-id"     => "ch-old",
            "x-goog-resource-id"    => "res-old",
            "x-goog-resource-state" => "exists",
            "x-goog-message-number" => "7",
            "x-goog-channel-token"  => "opaque-hint-token",
          })
          exists_notif.change_hint?.should be_true
          exists_notif.message_number.should eq(7_i64)
          exists_notif.channel_token.should eq("opaque-hint-token")

          t0 = Time.utc(2026, 12, 2, 10, 0, 0)
          exp_old_ms = (t0 + 1.hour).to_unix_ms
          exp_new_ms = (t0 + 24.hours).to_unix_ms
          stopped_channels = [] of String
          watch_calls = 0

          transport = RecordedGoogleTransport.new do |call|
            if call.url.includes?("/users/me/calendarList/")
              google_calendar_list_ok("primary@group.calendar.google.com", "reader")
            elsif call.method == "POST" && call.url.ends_with?("/events/watch")
              watch_calls += 1
              if watch_calls == 1
                google_json_ok(%({"id": "ch-old", "resourceId": "res-old", "expiration": "#{exp_old_ms}"}))
              else
                google_json_ok(%({"id": "ch-new", "resourceId": "res-new", "expiration": "#{exp_new_ms}"}))
              end
            elsif call.method == "POST" && call.url.ends_with?("/channels/stop")
              body_json = JSON.parse(call.body || "{}")
              stopped_channels << (body_json["id"]?.try(&.as_s?) || "")
              HttpResponse.new(404, {} of String => String, "{}") # 模拟旧通道已过期，不阻断重建
            elsif call.url.includes?("syncToken=tok-init")
              # 模拟 watch 过期期间漏掉了 1 条更新和 1 条删除，靠增量同步收敛
              google_json_ok(<<-JSON)
                {"nextSyncToken": "tok-after-missed-watch",
                 "items": [
                  {"id": "evt-a", "iCalUID": "a@g", "etag": "\\"a-2\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-12-08T10:00:00Z"}, "end": {"dateTime": "2026-12-08T11:00:00Z"}},
                  {"id": "evt-b", "status": "cancelled"}
                 ]}
                JSON
            elsif call.url.includes?("/events")
              google_json_ok(<<-JSON)
                {"nextSyncToken": "tok-init",
                 "items": [
                  {"id": "evt-a", "iCalUID": "a@g", "etag": "\\"a-1\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-12-08T09:00:00Z"}, "end": {"dateTime": "2026-12-08T10:00:00Z"}},
                  {"id": "evt-b", "iCalUID": "b@g", "etag": "\\"b-1\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-12-08T12:00:00Z"}, "end": {"dateTime": "2026-12-08T13:00:00Z"}}
                 ]}
                JSON
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/calendar/v3", transport: transport)
          engine = SyncEngine.new(store)

          engine.sync_collection(adapter, col, scope, now: t0).status.should eq("synced")
          ch1 = adapter.renew_watch_if_needed(store, col, "https://hooks.sebas.example/google",
            now: t0, channel_id: "ch-old", token: "tok-sec", ttl_seconds: 3600_i64)
          ch1.try(&.channel_id).should eq("ch-old")

          # 过期后（t0 + 2h）漏通知：经 handle_watch_hint 走 syncToken 增量对账完全收敛
          t_expired = t0 + 2.hours
          delta_report = engine.handle_watch_hint(adapter, col, scope, now: t_expired)
          delta_report.status.should eq("synced")
          delta_report.mode.should eq("delta")
          delta_report.watch_renewal_needed.should be_true
          delta_report.upserted_resources.should eq(1)
          delta_report.deleted_resources.should eq(1)
          delta_report.cursor_advanced.should be_true

          # 重建 watch 通道：仅更新第 6 类 watch 元数据，不触碰第 5 类 syncToken
          ch2 = adapter.renew_watch_if_needed(store, col, "https://hooks.sebas.example/google",
            now: t_expired, channel_id: "ch-new")
          ch2.try(&.channel_id).should eq("ch-new")
          stopped_channels.should eq(["ch-old"])

          row = store.external_collection("google", col.account_id, col.collection_id)
          row.watch_id.should eq("ch-new")
          row.watch_resource_id.should eq("res-new")
          row.cursor_value.should eq("tok-after-missed-watch")

          # 未过期再调用返回 nil，不重复注册
          adapter.renew_watch_if_needed(store, col, "https://hooks.sebas.example/google",
            now: t_expired + 1.hour).should be_nil

          live_ids = store.live_instances("google", col.account_id, col.collection_id).map(&.resource_id)
          live_ids.should eq(["evt-a"])
          store.close
        end

        it "preserves recurrence 3-layer identity, raw extensions, all-day and DST semantics losslessly (验收③)" do
          store = google_spec_store("recurrence-and-time")
          col = google_primary_collection
          scope = SyncScope.new("google:full:primary")

          transport = RecordedGoogleTransport.new do |call|
            if call.url.includes?("/users/me/calendarList/")
              google_calendar_list_ok("primary@group.calendar.google.com", "reader")
            elsif call.url.includes?("/events")
              google_json_ok(<<-JSON)
                {"nextSyncToken": "tok-rec-1",
                 "items": [
                  {"id": "master-weekly", "iCalUID": "weekly-standup@google.com", "etag": "\\"m-1\\"",
                   "htmlLink": "https://calendar.google.com/event?eid=master",
                   "sequence": 3, "updated": "2026-12-02T02:00:00Z", "status": "confirmed",
                   "transparency": "opaque", "summary": "Weekly Standup",
                   "recurrence": ["RRULE:FREQ=WEEKLY;BYDAY=MO"],
                   "reminders": {"useDefault": false, "overrides": [{"method": "popup", "minutes": 15}]},
                   "extendedProperties": {"private": {"sebasLink": "cmt-42"}, "shared": {"team": "core"}},
                   "xCustomVendorField": "keep-lossless",
                   "start": {"dateTime": "2026-12-07T09:00:00-05:00", "timeZone": "America/New_York"},
                   "end": {"dateTime": "2026-12-07T09:30:00-05:00", "timeZone": "America/New_York"}},
                  {"id": "master-weekly_20261214T140000Z", "iCalUID": "weekly-standup@google.com",
                   "recurringEventId": "master-weekly",
                   "originalStartTime": {"dateTime": "2026-12-14T09:00:00-05:00", "timeZone": "America/New_York"},
                   "etag": "\\"ex-1\\"", "sequence": 4, "updated": "2026-12-02T03:00:00Z",
                   "status": "confirmed", "transparency": "transparent",
                   "start": {"dateTime": "2026-12-14T10:30:00-05:00", "timeZone": "America/New_York"},
                   "end": {"dateTime": "2026-12-14T11:00:00-05:00", "timeZone": "America/New_York"}},
                  {"id": "allday-offsite", "iCalUID": "offsite@google.com", "etag": "\\"ad-1\\"",
                   "status": "confirmed",
                   "start": {"date": "2026-12-18"}, "end": {"date": "2026-12-19"}},
                  {"id": "dst-fall-ambiguous", "iCalUID": "fall@google.com", "etag": "\\"dst-f\\"",
                   "status": "confirmed",
                   "start": {"dateTime": "2026-11-01T01:30:00-04:00", "timeZone": "America/New_York"},
                   "end": {"dateTime": "2026-11-01T02:30:00-05:00", "timeZone": "America/New_York"}},
                  {"id": "dst-spring-gap", "iCalUID": "spring@google.com", "etag": "\\"dst-s\\"",
                   "status": "confirmed",
                   "start": {"dateTime": "2026-03-08T02:30:00", "timeZone": "America/New_York"},
                   "end": {"dateTime": "2026-03-08T03:30:00", "timeZone": "America/New_York"}}
                 ]}
                JSON
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/calendar/v3", transport: transport)
          engine = SyncEngine.new(store)

          report = engine.sync_collection(adapter, col, scope)
          report.status.should eq("synced")
          report.upserted_resources.should eq(5)

          instances = store.live_instances("google", col.account_id, col.collection_id)
          by_id = instances.each_with_object({} of String => ::Sebas::Platform::Store::ExternalInstanceRow) do |row, map|
            map[row.resource_id] = row
          end

          # 主系列与例外：同 iCalUID 各自独立成行，三层身份完整
          master = by_id["master-weekly"]
          master.uid.should eq("weekly-standup@google.com")
          master.series_id.should eq("master-weekly")
          master.original_recurrence_key.should eq("")
          master.busy.should be_true

          exception_inst = by_id["master-weekly_20261214T140000Z"]
          exception_inst.uid.should eq("weekly-standup@google.com")
          exception_inst.series_id.should eq("master-weekly")
          exception_inst.original_recurrence_key.should eq("2026-12-14T09:00:00-05:00")
          exception_inst.busy.should be_false

          # 原文重放：SHA-256 校验通过，reminders / extendedProperties / recurrence / 未知字段完整无损
          raw_master_row = store.replay_external_raw("google", col.account_id, col.collection_id, "master-weekly")
          raw_master = raw_master_row.raw_payload
          raw_master.should contain("xCustomVendorField")
          ext = GoogleCalendarAdapter.extract_raw_extensions(raw_master)
          ext.recurrence.should eq(["RRULE:FREQ=WEEKLY;BYDAY=MO"])
          ext.transparency.should eq("opaque")
          ext.reminders.try(&.dig?("overrides", 0, "minutes")).try(&.as_i?).should eq(15)
          ext.extended_properties.try(&.dig?("private", "sebasLink")).try(&.as_s?).should eq("cmt-42")

          # 全天事件不绑时区，起止墙日期完整
          allday = by_id["allday-offsite"]
          allday.all_day.should be_true
          allday.start_at.should be_nil
          allday.end_at.should be_nil
          allday.wall_start.should eq("2026-12-18")
          allday.wall_end.should eq("2026-12-19")
          allday.wall_tz.should be_nil

          # 秋季重复保留精确 UTC 偏移时刻并标 ambiguous_local_time
          fall = by_id["dst-fall-ambiguous"]
          fall.start_at.should eq("2026-11-01T05:30:00Z")
          fall.wall_tz.should eq("America/New_York")
          fall.ambiguous_local_time.should be_true

          # 春季缺口不平移伪造 UTC，标 ambiguous_local_time
          spring = by_id["dst-spring-gap"]
          spring.start_at.should be_nil
          spring.wall_start.should eq("2026-03-08T02:30:00")
          spring.ambiguous_local_time.should be_true
          store.close
        end

        it "probes conditional write preconditions read-only via ETag, distinguishes 403 rate limit vs auth revoke, and enforces CWE-319" do
          # 1) CWE-319：拒绝明文非回环 base_url 且异常不泄露内嵌凭据；watch 拒绝非 https
          expect_raises(ArgumentError) do
            GoogleCalendarAdapter.new(base_url: "http://secret:pw@calendar.example.com/v3")
          end
          begin
            GoogleCalendarAdapter.new(base_url: "http://user:supersecret@calendar.example.com/v3")
          rescue ex : ArgumentError
            ex.message.to_s.should_not contain("supersecret")
          end

          # 2) 条件写只读前提探测（只发 GET，拒绝 ETag 失配/弱 ETag/只读集合）
          rw_col = google_primary_collection(access: "read_write")
          ro_col = google_primary_collection(access: "read_only")
          mode = "match"

          transport = RecordedGoogleTransport.new do |_call|
            case mode
            when "match"
              google_json_ok(%({"id": "ev-1", "etag": "\\"v-10\\"", "sequence": 2, "updated": "2026-12-02T05:00:00Z", "summary": "Latest"}))
            when "mismatch"
              google_json_ok(%({"id": "ev-1", "etag": "\\"v-11\\"", "sequence": 3, "updated": "2026-12-02T05:05:00Z"}))
            when "rate_limit"
              HttpResponse.new(403, {} of String => String, %({"error":{"code":403,"errors":[{"reason":"rateLimitExceeded","message":"Rate Limit Exceeded"}]}}))
            else
              HttpResponse.new(403, {} of String => String, %({"error":{"code":403,"errors":[{"reason":"forbidden","message":"Insufficient Permission"}]}}))
            end
          end

          adapter = GoogleCalendarAdapter.new(base_url: "http://127.0.0.1:8080/calendar/v3", transport: transport)

          # webhook_url 即使本地适配器也要强制 https
          expect_raises(ArgumentError) do
            adapter.register_watch(rw_col, "ch-1", "http://hooks.example.com/cb")
          end

          # 只读集合直接拒绝
          expect_raises(AuthRevokedError) do
            adapter.check_conditional_write_precondition(ro_col, "ev-1", %("v-10"))
          end
          # 弱 ETag 拒绝
          expect_raises(ConflictError) do
            adapter.check_conditional_write_precondition(rw_col, "ev-1", %(W/"v-10"))
          end

          # 强 ETag 匹配 → 仅发 GET 返回最新资源快照
          snap = adapter.check_conditional_write_precondition(rw_col, "ev-1", %("v-10"))
          snap.etag.should eq(%("v-10"))
          snap.sequence.should eq(2_i64)
          snap.raw_event["summary"].as_s.should eq("Latest")
          transport.calls.all? { |call| call.method == "GET" }.should be_true

          # ETag 变更 → ConflictError 拒绝覆盖
          mode = "mismatch"
          expect_raises(ConflictError) do
            adapter.check_conditional_write_precondition(rw_col, "ev-1", %("v-10"))
          end

          # 403 限流 → UnknownSyncError（不误撤凭据）
          mode = "rate_limit"
          expect_raises(UnknownSyncError) do
            adapter.fetch_page(ro_col, SyncScope.new("google:full"))
          end

          # 403 真实权限拒绝 → AuthRevokedError
          mode = "forbidden"
          expect_raises(AuthRevokedError) do
            adapter.fetch_page(ro_col, SyncScope.new("google:full"))
          end

          # 3) 重复例外缺少 originalStartTime → partial_failure 且不前推游标
          bad_transport = RecordedGoogleTransport.new do |call|
            if call.url.includes?("/users/me/calendarList/")
              google_calendar_list_ok("primary@group.calendar.google.com", "reader")
            else
              google_json_ok(<<-JSON)
                {"nextSyncToken": "tok-should-not-commit",
                 "items": [
                  {"id": "ok-1", "iCalUID": "ok@g", "etag": "\\"ok\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-12-09T10:00:00Z"}, "end": {"dateTime": "2026-12-09T11:00:00Z"}},
                  {"id": "bad-ex", "iCalUID": "bad@g", "recurringEventId": "master-x", "status": "confirmed",
                   "start": {"dateTime": "2026-12-09T12:00:00Z"}, "end": {"dateTime": "2026-12-09T13:00:00Z"}}
                 ]}
                JSON
            end
          end
          store = google_spec_store("partial-failure")
          bad_adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/calendar/v3", transport: bad_transport)
          engine = SyncEngine.new(store)
          partial = engine.sync_collection(bad_adapter, ro_col, SyncScope.new("google:full:primary"))
          partial.status.should eq("partial_failure")
          partial.cursor_advanced.should be_false
          partial.upserted_resources.should eq(1)
          partial.errors.any? { |err| err.code == "missing_original_start_time" }.should be_true
          store.external_collection("google", ro_col.account_id, ro_col.collection_id).cursor_value.should be_nil
          store.close
        end

        it "preserves recurring cancelled exceptions across full and delta sync, handles end:null, all-day exceptions, and second DST pass" do
          store = google_spec_store("recurring-cancelled-and-edge-times")
          col = google_primary_collection
          scope = SyncScope.new("google:full:primary")

          transport = RecordedGoogleTransport.new do |call|
            if call.url.includes?("/users/me/calendarList/")
              google_calendar_list_ok("primary@group.calendar.google.com", "reader")
            elsif call.url.includes?("syncToken=tok-r1")
              google_json_ok(<<-JSON)
                {"nextSyncToken": "tok-r2",
                 "items": [
                  {"id": "series-1_20261221T090000Z", "iCalUID": "series-1@g",
                   "recurringEventId": "series-1",
                   "originalStartTime": {"dateTime": "2026-12-21T09:00:00Z"},
                   "etag": "\\"rc-2\\"", "status": "cancelled"},
                  {"id": "standalone-gone", "status": "cancelled"}
                 ]}
                JSON
            elsif call.url.includes?("/events")
              google_json_ok(<<-JSON)
                {"nextSyncToken": "tok-r1",
                 "items": [
                  {"id": "series-1", "iCalUID": "series-1@g", "etag": "\\"s-1\\"", "status": "confirmed",
                   "recurrence": ["RRULE:FREQ=WEEKLY;BYDAY=MO"],
                   "start": {"dateTime": "2026-12-07T09:00:00Z"}, "end": null},
                  {"id": "series-1_20261214T090000Z", "iCalUID": "series-1@g",
                   "recurringEventId": "series-1",
                   "originalStartTime": {"dateTime": "2026-12-14T09:00:00Z"},
                   "etag": "\\"rc-1\\"", "status": "cancelled"},
                  {"id": "series-allday_20261225", "iCalUID": "ad-series@g",
                   "recurringEventId": "series-allday",
                   "originalStartTime": {"date": "2026-12-25"},
                   "etag": "\\"ad-ex\\"", "status": "confirmed",
                   "start": {"date": "2026-12-26"}, "end": {"date": "2026-12-27"}},
                  {"id": "dst-fall-second-pass", "iCalUID": "fall2@g", "etag": "\\"f2\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-11-01T01:30:00-05:00", "timeZone": "America/New_York"},
                   "end": {"dateTime": "2026-11-01T02:00:00-05:00", "timeZone": "America/New_York"}},
                  {"id": "naive-frac", "iCalUID": "nf@g", "etag": "\\"nf\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-12-10T08:00:00.250"}, "end": null},
                  {"id": "standalone-gone", "iCalUID": "sg@g", "etag": "\\"sg\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-12-10T10:00:00Z"}, "end": {"dateTime": "2026-12-10T11:00:00Z"}},
                  {"id": "already-cancelled-standalone", "status": "cancelled"}
                 ]}
                JSON
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/calendar/v3", transport: transport)
          engine = SyncEngine.new(store)

          # 全量同步：普通 cancelled 跳过，但带 recurringEventId 的单次取消例外必须落库（busy=false + 保留完整原文）
          full_report = engine.sync_collection(adapter, col, scope)
          full_report.status.should eq("synced")
          full_report.upserted_resources.should eq(6)

          by_id = store.live_instances("google", col.account_id, col.collection_id)
            .each_with_object({} of String => ::Sebas::Platform::Store::ExternalInstanceRow) { |row, map| map[row.resource_id] = row }

          # end: null 不触发异常
          by_id["series-1"].start_at.should eq("2026-12-07T09:00:00Z")
          by_id["series-1"].end_at.should be_nil

          # 全量单次取消例外三层身份与原文完整、busy=false
          rc1 = by_id["series-1_20261214T090000Z"]
          rc1.series_id.should eq("series-1")
          rc1.original_recurrence_key.should eq("2026-12-14T09:00:00Z")
          rc1.busy.should be_false
          GoogleCalendarAdapter.extract_raw_extensions(
            store.replay_external_raw("google", col.account_id, col.collection_id, "series-1_20261214T090000Z").raw_payload
          ).status.should eq("cancelled")

          # 全天重复例外 originalStartTime.date 保留
          ad_ex = by_id["series-allday_20261225"]
          ad_ex.series_id.should eq("series-allday")
          ad_ex.original_recurrence_key.should eq("2026-12-25")
          ad_ex.all_day.should be_true
          ad_ex.wall_tz.should be_nil

          # 秋季重复第二遍（-05:00）精确落 06:30:00Z 不漂移 1 小时且标 ambiguous_local_time
          fall2 = by_id["dst-fall-second-pass"]
          fall2.start_at.should eq("2026-11-01T06:30:00Z")
          fall2.ambiguous_local_time.should be_true

          # 无偏移带小数秒的本地时间按默认时区正常解析
          by_id["naive-frac"].wall_start.should eq("2026-12-10T08:00:00")

          # 增量同步：新的单次取消例外以 upsert 落库防展开复活，同时普通独立事件 cancelled 走墓碑删除
          delta_report = engine.sync_collection(adapter, col, scope)
          delta_report.status.should eq("synced")
          delta_report.upserted_resources.should eq(1)
          delta_report.deleted_resources.should eq(1)
          rc2 = store.external_instance("google", col.account_id, col.collection_id,
            "series-1_20261221T090000Z", "2026-12-21T09:00:00Z")
          rc2.busy.should be_false
          rc2.series_id.should eq("series-1")
          store.external_resource?("google", col.account_id, col.collection_id, "standalone-gone").try(&.deleted_at).should_not be_nil
          store.close
        end

        it "enforces URL/header safety, malformed JSON/timestamp resilience, 403 limit variants, 404 conflict, windowed & delta pagination guards" do
          # 1) URL 校验：拒绝 userinfo / query / fragment / CRLF，且不泄露凭据
          expect_raises(ArgumentError) { GoogleCalendarAdapter.new(base_url: "https://u:topsecret@calendar.example.test/v3") }
          begin
            GoogleCalendarAdapter.new(base_url: "https://u:topsecret@calendar.example.test/v3")
          rescue ex : ArgumentError
            ex.message.to_s.should_not contain("topsecret")
          end
          expect_raises(ArgumentError) { GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/v3?a=1") }
          expect_raises(ArgumentError) { GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/v3#frag") }
          expect_raises(ArgumentError) { GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/v3\r\nX-Evil: 1") }

          rw_col = google_primary_collection(access: "read_write")
          ro_col = google_primary_collection(access: "read_only")

          # 2) webhook_url 拒绝 userinfo 与 CRLF
          dummy_adapter = GoogleCalendarAdapter.new(
            base_url: "https://calendar.example.test/v3",
            transport: RecordedGoogleTransport.new { |_call| google_json_ok("{}") }
          )
          expect_raises(ArgumentError) { dummy_adapter.register_watch(rw_col, "ch-u", "https://user:pw@hooks.example.test/cb") }
          expect_raises(ArgumentError) { dummy_adapter.register_watch(rw_col, "ch-crlf", "https://hooks.example.test/cb\r\nX-Bad: 1") }
          expect_raises(ConflictError) { dummy_adapter.check_conditional_write_precondition(rw_col, "ev-1", "\"v1\"\r\nX-Bad: 1") }

          # 3) bearer_token CRLF 与 token_provider 抛异常均转为 UnknownSyncError（不穿透 SyncEngine）
          crlf_adapter = GoogleCalendarAdapter.new(
            base_url: "https://calendar.example.test/v3",
            bearer_token: "tok\r\nX-Injected: 1",
            transport: RecordedGoogleTransport.new { |_call| google_json_ok("{}") }
          )
          expect_raises(UnknownSyncError) { crlf_adapter.list_collections("acc") }

          failing_provider_adapter = GoogleCalendarAdapter.new(
            base_url: "https://calendar.example.test/v3",
            token_provider: -> : String { raise "keyring locked" },
            transport: RecordedGoogleTransport.new { |_call| google_json_ok("{}") }
          )
          expect_raises(UnknownSyncError) { failing_provider_adapter.list_collections("acc") }

          # 4) 403 非对象 JSON / usageLimits / RESOURCE_EXHAUSTED、404 冲突、超界 watch expiration
          case_mode = "non_obj_403"
          edge_transport = RecordedGoogleTransport.new do |_call|
            case case_mode
            when "non_obj_403"
              HttpResponse.new(403, {} of String => String, %(["Forbidden"]))
            when "null_err_entry_403"
              HttpResponse.new(403, {} of String => String, %({"error":{"errors":[null]}}))
            when "usage_limits_403"
              HttpResponse.new(403, {} of String => String, %({"error":{"errors":[{"domain":"usageLimits","reason":"calendarUsageLimitsExceeded"}]}}))
            when "resource_exhausted_403"
              HttpResponse.new(403, {} of String => String, %({"error":{"status":"RESOURCE_EXHAUSTED"}}))
            when "not_found_404"
              HttpResponse.new(404, {} of String => String, %({"error":{"code":404}}))
            when "overflow_watch"
              google_json_ok(%({"id":"ch-ov","resourceId":"res-ov","expiration":"9999999999999999"}))
            when "windowed"
              google_json_ok(%({"nextSyncToken":"must-ignore-in-window","items":[]}))
            else
              google_json_ok("{}")
            end
          end
          edge_adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/v3", transport: edge_transport)

          expect_raises(AuthRevokedError) { edge_adapter.fetch_page(ro_col, SyncScope.new("s")) }
          case_mode = "null_err_entry_403"
          expect_raises(AuthRevokedError) { edge_adapter.fetch_page(ro_col, SyncScope.new("s")) }
          case_mode = "usage_limits_403"
          expect_raises(UnknownSyncError) { edge_adapter.fetch_page(ro_col, SyncScope.new("s")) }
          case_mode = "resource_exhausted_403"
          expect_raises(UnknownSyncError) { edge_adapter.fetch_page(ro_col, SyncScope.new("s")) }
          case_mode = "not_found_404"
          expect_raises(ConflictError) { edge_adapter.check_conditional_write_precondition(rw_col, "ev-gone", %("v1")) }
          case_mode = "overflow_watch"
          expect_raises(UnknownSyncError) { edge_adapter.register_watch(rw_col, "ch-ov", "https://hooks.example.test/cb") }

          # 5) windowed 拉取带 timeMin/timeMax 且绝不返回 final_cursor
          case_mode = "windowed"
          win_scope = SyncScope.new("google:win", "2026-12-01T00:00:00Z", "2026-12-31T23:59:59Z")
          win_page = edge_adapter.fetch_page(ro_col, win_scope)
          win_page.final_cursor.should be_nil
          edge_transport.calls.last.url.should contain("timeMin=")
          edge_transport.calls.last.url.should contain("timeMax=")

          # 6) 多页 fetch_delta 中途中断：不前推 next_cursor
          store = google_spec_store("delta-mid-interrupt")
          fail_delta_p2 = true
          delta_transport = RecordedGoogleTransport.new do |call|
            if call.url.includes?("/users/me/calendarList/")
              google_calendar_list_ok("primary@group.calendar.google.com", "reader")
            elsif call.url.includes?("syncToken=tok-d0") && call.url.includes?("pageToken=dp2")
              raise IO::Error.new("delta p2 interrupted") if fail_delta_p2
              google_json_ok(<<-JSON)
                {"nextSyncToken": "tok-d1",
                 "items": [
                  {"id": "d-2", "iCalUID": "d2@g", "etag": "\\"d2\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-12-12T10:00:00Z"}, "end": {"dateTime": "2026-12-12T11:00:00Z"}}
                 ]}
                JSON
            elsif call.url.includes?("syncToken=tok-d0")
              google_json_ok(<<-JSON)
                {"nextPageToken": "dp2", "nextSyncToken": "premature-delta-tok",
                 "items": [
                  {"id": "d-1", "iCalUID": "d1@g", "etag": "\\"d1\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-12-11T10:00:00Z"}, "end": {"dateTime": "2026-12-11T11:00:00Z"}}
                 ]}
                JSON
            else
              google_json_ok(%({"nextSyncToken": "tok-d0", "items": []}))
            end
          end
          delta_adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/v3", transport: delta_transport)
          engine = SyncEngine.new(store)
          engine.sync_collection(delta_adapter, ro_col, SyncScope.new("google:full:primary")).status.should eq("synced")

          interrupted_delta = engine.sync_collection(delta_adapter, ro_col, SyncScope.new("google:full:primary"))
          interrupted_delta.status.should eq("unknown")
          interrupted_delta.cursor_advanced.should be_false
          store.external_collection("google", ro_col.account_id, ro_col.collection_id).cursor_value.should eq("tok-d0")

          fail_delta_p2 = false
          ok_delta = engine.sync_collection(delta_adapter, ro_col, SyncScope.new("google:full:primary"))
          ok_delta.status.should eq("synced")
          ok_delta.cursor_advanced.should be_true
          store.external_collection("google", ro_col.account_id, ro_col.collection_id).cursor_value.should eq("tok-d1")
          store.close
        end
      end
    end
  end
end
