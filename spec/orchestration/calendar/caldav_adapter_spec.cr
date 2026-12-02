require "spec"
require "file_utils"
require "../../../src/orchestration/calendar/caldav_adapter"
require "../../../src/orchestration/calendar/sync_engine"
require "../../../src/platform/store/store"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def caldav_replay_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-caldav-replay-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

# 录制回放 HTTP 传输桩：按 (method, url, body) 回放固定 RFC 4791/6578 XML 响应并记录全部发出的请求
class RecordedCalDavTransport < ::Sebas::Orchestration::Calendar::HttpTransport
  record RecordedRequest, method : String, url : String, headers : Hash(String, String), body : String?

  getter requests : Array(RecordedRequest) = [] of RecordedRequest

  @handler : (String, String, Hash(String, String), String? -> ::Sebas::Orchestration::Calendar::HttpResponse)?

  def on_request(&block : String, String, Hash(String, String), String? -> ::Sebas::Orchestration::Calendar::HttpResponse) : Nil
    @handler = block
  end

  def request(method : String, url : String, headers : Hash(String, String),
              body : String? = nil) : ::Sebas::Orchestration::Calendar::HttpResponse
    @requests << RecordedRequest.new(method, url, headers.dup, body)
    handler = @handler
    raise "recorded handler not configured" if handler.nil?
    handler.call(method, url, headers, body)
  end
end

# 含主重复组件 + 2 条 RECURRENCE-ID 例外 + 嵌套 VALARM + 未知 X-/IANA 属性 + CRLF 折行的固定录制 ICS
RECORDED_SERIES_ICS = [
  "BEGIN:VCALENDAR",
  "VERSION:2.0",
  "PRODID:-//Sebas CalDAV Replay//CN",
  "BEGIN:VEVENT",
  "UID:weekly-sync-42@example.com",
  "SEQUENCE:3",
  "LAST-MODIFIED:20261202T010000Z",
  "DTSTART;TZID=Asia/Shanghai:20261203T090000",
  "DTEND;TZID=Asia/Shanghai:20261203T100000",
  "RRULE:FREQ=WEEKLY;BYDAY=TH;COUNT=6",
  "RDATE;TZID=Asia/Shanghai:20261208T090000",
  "EXDATE;TZID=Asia/Shanghai:20261217T090000",
  "SUMMARY:研发周会",
  " - 折行延续",
  "X-APPLE-STRUCTURED-LOCATION;VALUE=URI:geo:31.23,121.47",
  "CONFERENCE;VALUE=URI:https://meet.example.test/room-42",
  "BEGIN:VALARM",
  "ACTION:DISPLAY",
  "TRIGGER:-PT15M",
  "SUMMARY:闹钟标题不得污染外层VEVENT",
  "DURATION:PT5M",
  "END:VALARM",
  "END:VEVENT",
  "BEGIN:VEVENT",
  "UID:weekly-sync-42@example.com",
  "SEQUENCE:4",
  "LAST-MODIFIED:20261202T020000Z",
  "RECURRENCE-ID;TZID=Asia/Shanghai:20261210T090000",
  "DTSTART;TZID=Asia/Shanghai:20261211T140000",
  "DTEND;TZID=Asia/Shanghai:20261211T153000",
  "SUMMARY:周会改期至周五下午",
  "END:VEVENT",
  "BEGIN:VEVENT",
  "UID:weekly-sync-42@example.com",
  "SEQUENCE:4",
  "RECURRENCE-ID;TZID=Asia/Shanghai:20261224T090000",
  "DTSTART;TZID=Asia/Shanghai:20261224T110000",
  "DURATION:PT45M",
  "TRANSP:TRANSPARENT",
  "END:VEVENT",
  "END:VCALENDAR",
  "",
].join("\r\n")

RECORDED_TODO_ICS = [
  "BEGIN:VCALENDAR",
  "VERSION:2.0",
  "BEGIN:VTODO",
  "UID:todo-99@example.com",
  "DTSTART:20261205T020000Z",
  "DUE:20261206T100000Z",
  "STATUS:NEEDS-ACTION",
  "X-TASK-ORIGIN:caldav-server",
  "END:VTODO",
  "END:VCALENDAR",
  "",
].join("\r\n")

RECORDED_PROPFIND_COLLECTIONS_XML = <<-XML
  <?xml version="1.0" encoding="utf-8"?>
  <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
    <D:response>
      <D:href>/dav/alice/</D:href>
      <D:propstat>
        <D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
    <D:response>
      <D:href>/dav/alice/work/</D:href>
      <D:propstat>
        <D:prop>
          <D:displayname>工作日历</D:displayname>
          <D:resourcetype><D:collection/><C:calendar/></D:resourcetype>
          <C:supported-calendar-component-set>
            <C:comp name="VEVENT"/>
          </C:supported-calendar-component-set>
          <C:calendar-timezone>BEGIN:VCALENDAR&#13;&#10;BEGIN:VTIMEZONE&#13;&#10;TZID:Asia/Shanghai&#13;&#10;END:VTIMEZONE&#13;&#10;END:VCALENDAR</C:calendar-timezone>
          <D:current-user-privilege-set>
            <D:privilege><D:read/></D:privilege>
          </D:current-user-privilege-set>
        </D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
    <D:response>
      <D:href>/dav/alice/tasks/</D:href>
      <D:propstat>
        <D:prop>
          <D:displayname>待办清单</D:displayname>
          <D:resourcetype><D:collection/><C:calendar/></D:resourcetype>
          <C:supported-calendar-component-set>
            <C:comp name="VTODO"/>
          </C:supported-calendar-component-set>
          <D:current-user-privilege-set>
            <D:privilege><D:read/></D:privilege>
            <D:privilege><D:write/></D:privilege>
          </D:current-user-privilege-set>
        </D:prop>
        <D:status>HTTP/1.1 200 OK</D:status>
      </D:propstat>
    </D:response>
  </D:multistatus>
  XML

def xml_escape_spec(text : String) : String
  # XML 1.0 §2.11 会将未转义的裸 CRLF 归一为 LF；RFC 4791 用 &#13; 保留原始 \r\n
  text.gsub('&', "&amp;").gsub('<', "&lt;").gsub('>', "&gt;").gsub('\r', "&#13;")
end

module Sebas
  module Orchestration
    module Calendar
      describe "Sebas::Orchestration::Calendar::IcsParser" do
        it "unfolds lines, isolates VALARM, preserves unknown X-/IANA props, and resolves TZID/DST/all-day times" do
          # 引号感知参数与折行
          prop = IcsParser.parse_line(%(ATTENDEE;CN="Zhang; San";ROLE=REQ-PARTICIPANT:mailto:z@example.com))
          prop.should_not be_nil
          if parsed_prop = prop
            parsed_prop.name.should eq("ATTENDEE")
            parsed_prop.params["CN"].should eq("Zhang; San")
            parsed_prop.params["ROLE"].should eq("REQ-PARTICIPANT")
            parsed_prop.value.should eq("mailto:z@example.com")
          end

          components = IcsParser.parse_components(RECORDED_SERIES_ICS)
          components.size.should eq(3)
          master = components[0]
          master.summary.should eq("研发周会- 折行延续")
          master.rrule.should eq("FREQ=WEEKLY;BYDAY=TH;COUNT=6")
          master.rdates.should eq(["20261208T090000"])
          master.exdates.should eq(["20261217T090000"])
          master.duration.should be_nil # VALARM 内的 DURATION:PT5M 绝不得污染外层 VEVENT
          master.alarms.size.should eq(1)
          master.unknown_properties.map(&.name).should eq(["X-APPLE-STRUCTURED-LOCATION", "CONFERENCE"])
          master.unknown_properties[0].value.should eq("geo:31.23,121.47")

          # Asia/Shanghai (+08:00) 精确转 UTC；DURATION 推导 end_at；TRANSP:TRANSPARENT → busy=false
          instances = IcsParser.expand_instances(RECORDED_SERIES_ICS, "weekly-sync-42.ics")
          instances.size.should eq(3)
          instances[0].original_recurrence_key.should eq("")
          instances[0].series_id.should be_nil
          instances[0].start_at.should eq("2026-12-03T01:00:00Z")
          instances[0].end_at.should eq("2026-12-03T02:00:00Z")
          instances[0].busy.should be_true

          instances[1].original_recurrence_key.should eq("Asia/Shanghai:20261210T090000")
          instances[1].series_id.should eq("weekly-sync-42.ics")
          instances[1].start_at.should eq("2026-12-11T06:00:00Z")
          instances[1].end_at.should eq("2026-12-11T07:30:00Z")

          instances[2].original_recurrence_key.should eq("Asia/Shanghai:20261224T090000")
          instances[2].start_at.should eq("2026-12-24T03:00:00Z")
          instances[2].end_at.should eq("2026-12-24T03:45:00Z")
          instances[2].busy.should be_false

          # 全天 DATE 禁绑时区 + 秋季重复（America/New_York 2026-11-01 01:30）取较早 UTC 并标 ambiguous
          dst_and_allday_ics = [
            "BEGIN:VCALENDAR",
            "BEGIN:VEVENT",
            "UID:allday-1@example.com",
            "DTSTART;VALUE=DATE;TZID=Asia/Shanghai:20261205",
            "END:VEVENT",
            "BEGIN:VEVENT",
            "UID:fall-back@example.com",
            "DTSTART;TZID=America/New_York:20261101T013000",
            "DURATION:PT30M",
            "END:VEVENT",
            "BEGIN:VEVENT",
            "UID:spring-gap@example.com",
            "DTSTART;TZID=America/New_York:20260308T023000",
            "END:VEVENT",
            "END:VCALENDAR",
          ].join("\r\n")
          edge_insts = IcsParser.expand_instances(dst_and_allday_ics, "edges.ics")
          edge_insts[0].all_day.should be_true
          edge_insts[0].wall_start.should eq("2026-12-05")
          edge_insts[0].wall_tz.should be_nil

          edge_insts[1].start_at.should eq("2026-11-01T05:30:00Z") # EDT -04:00（较早者）
          edge_insts[1].ambiguous_local_time.should be_true

          edge_insts[2].start_at.should be_nil # 春季缺口绝不静默平移
          edge_insts[2].ambiguous_local_time.should be_true
        end
      end

      describe "Sebas::Orchestration::Calendar::CalDAVAdapter" do
        it "lists collections and probes three-valued capability matrix from recorded PROPFIND XML" do
          transport = RecordedCalDavTransport.new
          transport.on_request do |method, url, headers, _body|
            if method == "PROPFIND" && headers["Depth"]? == "1"
              HttpResponse.new(207, body: RECORDED_PROPFIND_COLLECTIONS_XML)
            elsif method == "PROPFIND" && url.ends_with?("/dav/alice/work/")
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/work/</D:href>
                    <D:propstat>
                      <D:prop>
                        <C:supported-calendar-component-set><C:comp name="VEVENT"/></C:supported-calendar-component-set>
                        <D:supported-report-set>
                          <D:supported-report><D:report><D:sync-collection/></D:report></D:supported-report>
                        </D:supported-report-set>
                        <D:current-user-privilege-set><D:privilege><D:read/></D:privilege></D:current-user-privilege-set>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                XML
            else
              # 不含 sync-collection 的集合：自动降级 window_full_scan；支持 VTODO 与写权限前提
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/tasks/</D:href>
                    <D:propstat>
                      <D:prop>
                        <C:supported-calendar-component-set>
                          <C:comp name="VEVENT"/>
                          <C:comp name="VTODO"/>
                        </C:supported-calendar-component-set>
                        <D:supported-report-set/>
                        <D:current-user-privilege-set><D:privilege><D:write/></D:privilege></D:current-user-privilege-set>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                XML
            end
          end

          adapter = CalDAVAdapter.new("https://cal.example.test", "/dav/alice/",
            username: "alice", password: "secret-password", transport: transport)
          cols = adapter.list_collections("acct-alice")
          cols.size.should eq(2)
          cols[0].collection_id.should eq("/dav/alice/work/")
          cols[0].name.should eq("工作日历")
          cols[0].default_tz.should eq("Asia/Shanghai")
          cols[0].access.should eq("read_only")
          cols[0].collection_type.should eq("calendar")

          cols[1].collection_id.should eq("/dav/alice/tasks/")
          cols[1].collection_type.should eq("todo_list")
          cols[1].access.should eq("read_write")

          work_matrix = adapter.probe_capabilities(cols[0])
          work_matrix.vevent_read_mirror.supported?.should be_true
          work_matrix.vtodo_read_mirror.unsupported?.should be_true
          work_matrix.valarm_preserve.unclaimed?.should be_true
          work_matrix.incremental_cursor.supported?.should be_true
          work_matrix.delta_mode.should eq("delta")
          work_matrix.conditional_write_probe.unsupported?.should be_true
          work_matrix.bidirectional_full_sync.unsupported?.should be_true
          work_matrix.change_push_hint.unclaimed?.should be_true

          tasks_matrix = adapter.probe_capabilities(cols[1])
          tasks_matrix.vtodo_read_mirror.supported?.should be_true
          tasks_matrix.incremental_cursor.unclaimed?.should be_true
          tasks_matrix.delta_mode.should eq("window_full_scan")
          tasks_matrix.conditional_write_probe.supported?.should be_true

          # 安全守卫（CWE-319）：非回环明文 http 拒绝；localhost 允许
          expect_raises(ArgumentError, "https") do
            CalDAVAdapter.new("http://remote-caldav.example.com", transport: transport)
          end
          CalDAVAdapter.new("http://127.0.0.1:5232", transport: transport).provider.should eq("caldav")
        end

        it "reconstructs master+exceptions and preserves unknown attributes losslessly through SyncEngine round-trip (验收①②)" do
          store = caldav_replay_store("roundtrip")
          transport = RecordedCalDavTransport.new
          col = CollectionDescriptor.new(
            provider: "caldav", account_id: "acct-1", collection_id: "/dav/alice/work/",
            name: "工作日历", collection_type: "calendar", access: "read_only",
            declared_components: ["VEVENT", "VTODO"]
          )
          scope = SyncScope.new("caldav:/dav/alice/work/")

          transport.on_request do |method, _url, _headers, body|
            if method == "PROPFIND"
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/work/</D:href>
                    <D:propstat>
                      <D:prop>
                        <C:supported-calendar-component-set>
                          <C:comp name="VEVENT"/><C:comp name="VTODO"/>
                        </C:supported-calendar-component-set>
                        <D:supported-report-set>
                          <D:supported-report><D:report><D:sync-collection/></D:report></D:supported-report>
                        </D:supported-report-set>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                XML
            elsif method == "REPORT" && body && body.includes?("calendar-query")
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/work/weekly-sync-42.ics</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:getetag>"etag-series-v1"</D:getetag>
                        <C:calendar-data>#{xml_escape_spec(RECORDED_SERIES_ICS)}</C:calendar-data>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                  <D:response>
                    <D:href>/dav/alice/work/todo-99.ics</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:getetag>"etag-todo-v1"</D:getetag>
                        <C:calendar-data>#{xml_escape_spec(RECORDED_TODO_ICS)}</C:calendar-data>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                  <D:sync-token>https://cal.example.test/sync/tok-1</D:sync-token>
                </D:multistatus>
                XML
            else
              HttpResponse.new(500)
            end
          end

          adapter = CalDAVAdapter.new("https://cal.example.test", "/dav/alice/", transport: transport)
          engine = SyncEngine.new(store, clock: -> { Time.utc(2026, 12, 2, 14, 0, 0) })
          report = engine.sync_collection(adapter, col, scope)

          report.status.should eq("synced")
          report.upserted_resources.should eq(2)
          report.cursor_advanced.should be_true
          store.external_collection("caldav", "acct-1", "/dav/alice/work/").cursor_value.should eq(
            "https://cal.example.test/sync/tok-1"
          )

          # 验收①：同资源内主重复组件 + 2 条 RECURRENCE-ID 例外完整还原为 3 条逻辑实例
          series_insts = store.instances_by_uid("caldav", "acct-1", "/dav/alice/work/", "weekly-sync-42@example.com")
          series_insts.map(&.original_recurrence_key).should eq([
            "", "Asia/Shanghai:20261210T090000", "Asia/Shanghai:20261224T090000",
          ])
          series_insts[1].series_id.should eq("weekly-sync-42.ics")

          # 验收②：从本地 Store#replay_external_raw 回读并重解析，未知 X-/IANA 属性、RRULE/RDATE/EXDATE/VALARM 无损
          replayed = store.replay_external_raw("caldav", "acct-1", "/dav/alice/work/", "weekly-sync-42.ics")
          replayed.raw_payload.should eq(RECORDED_SERIES_ICS)
          replayed.etag.should eq(%("etag-series-v1"))
          replayed.sequence.should eq(4_i64)
          reparsed = IcsParser.parse_components(replayed.raw_payload)
          reparsed[0].unknown_properties.map { |prop| {prop.name, prop.value} }.should eq([
            {"X-APPLE-STRUCTURED-LOCATION", "geo:31.23,121.47"},
            {"CONFERENCE", "https://meet.example.test/room-42"},
          ])
          reparsed[0].alarms.size.should eq(1)
          reparsed[0].rrule.should eq("FREQ=WEEKLY;BYDAY=TH;COUNT=6")
          store.close
        end

        it "returns ConflictError (conflicted) on ETag mismatch, HTTP 412, or expanded-instance write without issuing PUT (验收③)" do
          transport = RecordedCalDavTransport.new
          col = CollectionDescriptor.new(
            provider: "caldav", account_id: "acct-1", collection_id: "/dav/alice/work/", access: "read_write"
          )
          adapter = CalDAVAdapter.new("https://cal.example.test", "/dav/alice/", transport: transport)

          # 1) 禁止按展开例外实例独立条件写（§5.1）
          expect_raises(ConflictError, "展开例外实例") do
            adapter.check_conditional_write_precondition(
              col, "/dav/alice/work/weekly-sync-42.ics", %("etag-v1"), "Asia/Shanghai:20261210T090000"
            )
          end
          transport.requests.should be_empty

          # 2) 服务端返回 HTTP 412 Precondition Failed → ConflictError (conflicted)
          transport.on_request { |_m, _u, _h, _b| HttpResponse.new(412, body: "Precondition Failed") }
          expect_raises(ConflictError, "412") do
            adapter.check_conditional_write_precondition(col, "/dav/alice/work/weekly-sync-42.ics", %("etag-stale"))
          end

          # 3) 服务端返回更新后的 ETag → ConflictError (conflicted) 不覆盖
          transport.on_request do |_m, _u, _h, _b|
            HttpResponse.new(200, headers: {"ETag" => %("etag-server-newer")})
          end
          expect_raises(ConflictError, "ETag 冲突") do
            adapter.check_conditional_write_precondition(col, "/dav/alice/work/weekly-sync-42.ics", %("etag-old"))
          end

          # 4) ETag 匹配 → 前提核验通过，且全过程仅发只读 HEAD，零 PUT/DELETE
          transport.on_request do |_m, _u, _h, _b|
            HttpResponse.new(200, headers: {"ETag" => %("etag-match")})
          end
          adapter.check_conditional_write_precondition(col, "/dav/alice/work/weekly-sync-42.ics", %("etag-match")).should be_true
          transport.requests.map(&.method).uniq!.should eq(["HEAD"])
        end

        it "handles sync-collection multiget fallback, 404 deletes, 403 valid-sync-token 410 rebuild, and 401/bad-XML errors" do
          store = caldav_replay_store("delta-and-multiget")
          transport = RecordedCalDavTransport.new
          col = CollectionDescriptor.new(
            provider: "caldav", account_id: "acct-1", collection_id: "/dav/alice/work/",
            declared_components: ["VEVENT", "VTODO"]
          )
          scope = SyncScope.new("caldav:/dav/alice/work/")
          sync_phase = "initial"

          transport.on_request do |method, _url, _headers, body|
            if method == "PROPFIND"
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/work/</D:href>
                    <D:propstat>
                      <D:prop>
                        <C:supported-calendar-component-set><C:comp name="VEVENT"/><C:comp name="VTODO"/></C:supported-calendar-component-set>
                        <D:supported-report-set><D:supported-report><D:report><D:sync-collection/></D:report></D:supported-report></D:supported-report-set>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                XML
            elsif method == "REPORT" && body && body.includes?("calendar-query")
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/work/todo-99.ics</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:getetag>"t1"</D:getetag>
                        <C:calendar-data>#{xml_escape_spec(RECORDED_TODO_ICS)}</C:calendar-data>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                  <D:sync-token>tok-#{sync_phase}</D:sync-token>
                </D:multistatus>
                XML
            elsif method == "REPORT" && body && body.includes?("sync-collection")
              if sync_phase == "delta_multiget"
                # sync-collection 仅返 href + etag（无 calendar-data）与 1 条 404 删除 → 触发 calendar-multiget 重拉原文
                HttpResponse.new(207, body: <<-XML)
                  <?xml version="1.0" encoding="utf-8"?>
                  <D:multistatus xmlns:D="DAV:">
                    <D:response>
                      <D:href>/dav/alice/work/weekly-sync-42.ics</D:href>
                      <D:propstat>
                        <D:prop><D:getetag>"s2"</D:getetag></D:prop>
                        <D:status>HTTP/1.1 200 OK</D:status>
                      </D:propstat>
                    </D:response>
                    <D:response>
                      <D:href>/dav/alice/work/todo-99.ics</D:href>
                      <D:status>HTTP/1.1 404 Not Found</D:status>
                    </D:response>
                    <D:sync-token>tok-delta-2</D:sync-token>
                  </D:multistatus>
                  XML
              elsif sync_phase == "expired"
                HttpResponse.new(403, body: %(<D:error xmlns:D="DAV:"><D:valid-sync-token/></D:error>))
              elsif sync_phase == "revoked"
                HttpResponse.new(401, body: "Unauthorized")
              else
                HttpResponse.new(207, body: "<D:multistatus xmlns:D=\"DAV:\"><broken")
              end
            elsif method == "REPORT" && body && body.includes?("calendar-multiget")
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/work/weekly-sync-42.ics</D:href>
                    <D:propstat>
                      <D:prop>
                        <D:getetag>"s2"</D:getetag>
                        <C:calendar-data>#{xml_escape_spec(RECORDED_SERIES_ICS)}</C:calendar-data>
                      </D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                XML
            else
              HttpResponse.new(500)
            end
          end

          adapter = CalDAVAdapter.new("https://cal.example.test", "/dav/alice/", transport: transport)
          engine = SyncEngine.new(store, clock: -> { Time.utc(2026, 12, 2, 15, 0, 0) })

          # 1) 初始全量
          engine.sync_collection(adapter, col, scope).status.should eq("synced")

          # 2) sync-collection + multiget 重拉完整原文 + 404 删除
          sync_phase = "delta_multiget"
          delta_rep = engine.sync_collection(adapter, col, scope)
          delta_rep.mode.should eq("delta")
          delta_rep.status.should eq("synced")
          delta_rep.upserted_resources.should eq(1)
          delta_rep.deleted_resources.should eq(1)
          store.live_resources("caldav", "acct-1", "/dav/alice/work/").map(&.resource_id).should eq(
            ["weekly-sync-42.ics"]
          )
          transport.requests.any? { |req| req.body.try(&.includes?("calendar-multiget")) }.should be_true

          # 3) RFC 6578 403 valid-sync-token → CursorExpiredError → 引擎清游标并全量重建
          sync_phase = "expired"
          rebuilt = engine.sync_collection(adapter, col, scope)
          rebuilt.mode.should eq("rebuild_after_expired")
          rebuilt.cursor_cleared.should be_true
          rebuilt.status.should eq("synced")
          store.external_collection("caldav", "acct-1", "/dav/alice/work/").cursor_value.should eq("tok-expired")

          # 4) 截断坏 XML → fail-closed unknown（不前推游标）
          sync_phase = "broken_xml"
          engine.sync_collection(adapter, col, scope).status.should eq("unknown")

          # 5) HTTP 401 → AuthRevokedError → 集合停用 revoked
          sync_phase = "revoked"
          engine.sync_collection(adapter, col, scope).status.should eq("revoked")
          store.external_collection("caldav", "acct-1", "/dav/alice/work/").enabled.should be_false
          store.close
        end
      end
    end
  end
end
