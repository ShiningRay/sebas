# spec-external-ok: SSRF 拒绝用例：attacker.com 是「必须被拒」的样本，永远不会被请求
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
      <D:propstat>
        <D:prop><D:getctag/></D:prop>
        <D:status>HTTP/1.1 404 Not Found</D:status>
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
        it "unfolds lines, isolates VALARM, preserves unknown X-/IANA props, handles overflowing DURATION, and resolves TZID/DST/all-day/floating times" do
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
          master.duration.should be_nil
          master.alarms.size.should eq(1)
          master.unknown_properties.map(&.name).should eq(["X-APPLE-STRUCTURED-LOCATION", "CONFERENCE"])
          master.unknown_properties[0].value.should eq("geo:31.23,121.47")

          instances = IcsParser.expand_instances(components, "weekly-sync-42.ics")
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

          # 全天（3 天排他 DTEND + 1 天缺省 DTEND）、浮动时间、DST 秋季重复/春季缺口、以及溢出 DURATION 防崩溃
          edges_ics = [
            "BEGIN:VCALENDAR",
            "BEGIN:VEVENT",
            "UID:allday-3d@example.com",
            "DTSTART;VALUE=DATE;TZID=Asia/Shanghai:20261205",
            "DTEND;VALUE=DATE:20261208",
            "END:VEVENT",
            "BEGIN:VEVENT",
            "UID:allday-1d@example.com",
            "DTSTART;VALUE=DATE:20261210",
            "END:VEVENT",
            "BEGIN:VEVENT",
            "UID:floating-1@example.com",
            "DTSTART:20261212T090000",
            "DURATION:PT2H",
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
            "BEGIN:VEVENT",
            "UID:huge-dur@example.com",
            "DTSTART:20261205T000000Z",
            "DURATION:P99999999999999999999999999D",
            "END:VEVENT",
            "END:VCALENDAR",
          ].join("\r\n")
          edge_insts = IcsParser.expand_instances(edges_ics, "edges.ics")
          edge_insts[0].all_day.should be_true
          edge_insts[0].wall_start.should eq("2026-12-05")
          edge_insts[0].wall_end.should eq("2026-12-08")
          edge_insts[0].wall_tz.should be_nil

          edge_insts[1].all_day.should be_true
          edge_insts[1].wall_start.should eq("2026-12-10")
          edge_insts[1].wall_end.should eq("2026-12-11")

          edge_insts[2].all_day.should be_false
          edge_insts[2].start_at.should be_nil
          edge_insts[2].wall_start.should eq("2026-12-12T09:00:00")
          edge_insts[2].wall_end.should eq("2026-12-12T11:00:00")
          edge_insts[2].wall_tz.should be_nil

          edge_insts[3].start_at.should eq("2026-11-01T05:30:00Z")
          edge_insts[3].ambiguous_local_time.should be_true

          edge_insts[4].start_at.should be_nil
          edge_insts[4].ambiguous_local_time.should be_true

          # 溢出 DURATION 不抛异常，end_at 安全返回 nil
          edge_insts[5].start_at.should eq("2026-12-05T00:00:00Z")
          edge_insts[5].end_at.should be_nil
        end
      end

      describe "Sebas::Orchestration::Calendar::CalDAVAdapter" do
        it "lists collections, probes three-valued capability matrix, and enforces strict HTTPS/same-origin/credential-redaction guards" do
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

          # 带路径前缀的 base_url（如 Nextcloud /remote.php/dav）不得重复拼接绝对路径前缀
          adapter = CalDAVAdapter.new("https://cal.example.test/remote.php/dav", "/dav/alice/",
            username: "alice", password: "secret-password", transport: transport)
          cols = adapter.list_collections("acct-alice")
          transport.requests[0].url.should eq("https://cal.example.test/dav/alice/")
          cols.size.should eq(2)
          cols[0].collection_id.should eq("/dav/alice/work/")
          cols[0].name.should eq("工作日历")
          cols[0].default_tz.should eq("Asia/Shanghai")
          cols[0].access.should eq("read_only")
          cols[1].collection_id.should eq("/dav/alice/tasks/")
          cols[1].collection_type.should eq("todo_list")
          cols[1].access.should eq("read_write")

          work_matrix = adapter.probe_capabilities(cols[0])
          work_matrix.incremental_cursor.supported?.should be_true
          work_matrix.delta_mode.should eq("delta")
          work_matrix.vtodo_read_mirror.unsupported?.should be_true
          work_matrix.valarm_preserve.unclaimed?.should be_true
          work_matrix.bidirectional_full_sync.unsupported?.should be_true

          tasks_matrix = adapter.probe_capabilities(cols[1])
          tasks_matrix.vtodo_read_mirror.supported?.should be_true
          tasks_matrix.incremental_cursor.unclaimed?.should be_true
          tasks_matrix.delta_mode.should eq("window_full_scan")

          # 安全守卫（阻断 #2）：拒绝非 http(s) scheme、非回环 http，且异常消息不暴露内嵌凭据
          expect_raises(ArgumentError) { CalDAVAdapter.new("file:///etc/passwd", transport: transport) }
          expect_raises(ArgumentError) { CalDAVAdapter.new("ftp://cal.example.test/dav", transport: transport) }
          leaked_err = expect_raises(ArgumentError) do
            CalDAVAdapter.new("http://alice:super-secret-pass@remote.example.com/dav", transport: transport)
          end
          leaked_err.message.to_s.includes?("super-secret-pass").should be_false
          # IPv6 [::1] 与大小写不敏感 LOCALHOST 回环放行
          CalDAVAdapter.new("http://[::1]:5232", transport: transport).provider.should eq("caldav")
          CalDAVAdapter.new("http://LOCALHOST:5232", transport: transport).provider.should eq("caldav")

          # 跨源 SSRF 防护（阻断 #1）：大写 HTTPS / 协议相对 // / 降级 http / 跨端口均拦截，零请求发出
          req_before = transport.requests.size
          ["https://attacker.com/x.ics", "HTTPS://attacker.com/x.ics", "//attacker.com/x.ics",
           "http://cal.example.test/dav/alice/work/", "https://cal.example.test:8443/dav/alice/work/"].each do |evil|
            evil_col = CollectionDescriptor.new(provider: "caldav", account_id: "acct-1", collection_id: evil)
            expect_raises(UnknownSyncError, "跨源") { adapter.probe_capabilities(evil_col) }
          end
          transport.requests.size.should eq(req_before)
        end

        it "splits multi-component calendar-query per RFC 4791 §9.7.1, omits fake sync-token, and uses initial sync-collection for incremental collections (阻断 #3 + CR #1)" do
          store = caldav_replay_store("rfc4791-and-6578")
          transport = RecordedCalDavTransport.new
          mixed_col = CollectionDescriptor.new(
            provider: "caldav", account_id: "acct-1", collection_id: "/dav/alice/mixed/",
            name: "混合集合", collection_type: "calendar", access: "read_only",
            declared_components: ["VEVENT", "VTODO"]
          )
          todo_col = CollectionDescriptor.new(
            provider: "caldav", account_id: "acct-1", collection_id: "/dav/alice/todo/",
            name: "纯待办", collection_type: "todo_list", access: "read_only",
            declared_components: ["VTODO"]
          )

          transport.on_request do |method, _url, _headers, body|
            if method == "REPORT" && body && body.includes?("calendar-query")
              if body.includes?(%(name="VEVENT")) && body.includes?(%(name="VTODO"))
                # 合规服务器：同级 AND 过滤器绝不匹配任何资源
                HttpResponse.new(207, body: %(<D:multistatus xmlns:D="DAV:"/>))
              elsif body.includes?(%(name="VEVENT"))
                HttpResponse.new(207, body: <<-XML)
                  <?xml version="1.0" encoding="utf-8"?>
                  <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                    <D:response>
                      <D:href>/dav/alice/mixed</D:href>
                      <D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
                    </D:response>
                    <D:response>
                      <D:href>/dav/alice/mixed/weekly-sync-42.ics</D:href>
                      <D:propstat>
                        <D:prop>
                          <D:getetag>"etag-series-v1"</D:getetag>
                          <C:calendar-data>#{xml_escape_spec(RECORDED_SERIES_ICS)}</C:calendar-data>
                        </D:prop>
                        <D:status>HTTP/1.1 200 OK</D:status>
                      </D:propstat>
                    </D:response>
                  </D:multistatus>
                  XML
              else
                HttpResponse.new(207, body: <<-XML)
                  <?xml version="1.0" encoding="utf-8"?>
                  <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                    <D:response>
                      <D:href>/dav/alice/mixed/todo-99.ics</D:href>
                      <D:propstat>
                        <D:prop>
                          <D:getetag>"etag-todo-v1"</D:getetag>
                          <C:calendar-data>#{xml_escape_spec(RECORDED_TODO_ICS)}</C:calendar-data>
                        </D:prop>
                        <D:status>HTTP/1.1 200 OK</D:status>
                      </D:propstat>
                    </D:response>
                  </D:multistatus>
                  XML
              end
            else
              HttpResponse.new(500)
            end
          end

          adapter = CalDAVAdapter.new("https://cal.example.test", "/dav/alice/", transport: transport)
          # 1) 混合集合发 2 次单组件 calendar-query，合并返回 2 条资源，合规返回 final_cursor = nil
          win_scope = SyncScope.new("win:dec", window_start: "2026-12-01T00:00:00Z", window_end: "2026-12-31T23:59:59Z")
          mixed_page = adapter.fetch_page(mixed_col, win_scope)
          mixed_page.items.map(&.resource_id).sort!.should eq(["todo-99.ics", "weekly-sync-42.ics"])
          mixed_page.final_cursor.should be_nil
          mixed_page.item_errors.should be_empty
          transport.requests.size.should eq(2)
          transport.requests[0].body.to_s.includes?(%(name="VEVENT")).should be_true
          transport.requests[0].body.to_s.includes?(%(name="VTODO")).should be_false
          transport.requests[0].body.to_s.includes?("time-range").should be_true
          transport.requests[1].body.to_s.includes?(%(name="VTODO")).should be_true
          transport.requests[1].body.to_s.includes?(%(name="VEVENT")).should be_false

          # 2) 纯 VTODO 集合只发 1 次 VTODO 查询，绝不混入 VEVENT
          before_todo = transport.requests.size
          todo_page = adapter.fetch_page(todo_col, SyncScope.new("caldav:/dav/alice/todo/"))
          (transport.requests.size - before_todo).should eq(1)
          transport.requests.last.body.to_s.includes?(%(name="VTODO")).should be_true
          transport.requests.last.body.to_s.includes?(%(name="VEVENT")).should be_false
          todo_page.items.size.should eq(1)
          store.close
        end

        it "reconstructs master+exceptions via initial sync-collection, replays unknown attrs losslessly, and handles all-day/floating observation windows (验收①② + CR #1/#4)" do
          store = caldav_replay_store("roundtrip-and-allday")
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
            elsif method == "REPORT" && body && body.includes?("<D:sync-token/>")
              # RFC 6578 初始空 sync-token 同步：一次返回全部资源与权威 sync-token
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
                  <D:sync-token>https://cal.example.test/sync/tok-initial-1</D:sync-token>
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
            "https://cal.example.test/sync/tok-initial-1"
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
          reparsed = IcsParser.parse_components(replayed.raw_payload)
          reparsed[0].unknown_properties.map { |prop| {prop.name, prop.value} }.should eq([
            {"X-APPLE-STRUCTURED-LOCATION", "geo:31.23,121.47"},
            {"CONFERENCE", "https://meet.example.test/room-42"},
          ])
          reparsed[0].alarms.size.should eq(1)

          # CR #4：全天 3 天事件（12-05~12-08）与浮动时间事件保留 wall_end 并精准命中观测窗差集删除
          win_col = CollectionDescriptor.new(
            provider: "caldav", account_id: "acct-1", collection_id: "/dav/alice/win/",
            declared_components: ["VEVENT"]
          )
          allday_in = [
            "BEGIN:VCALENDAR", "BEGIN:VEVENT", "UID:ad-in@ex", "DTSTART;VALUE=DATE:20261205",
            "DTEND;VALUE=DATE:20261208", "END:VEVENT", "END:VCALENDAR", "",
          ].join("\r\n")
          allday_out = [
            "BEGIN:VCALENDAR", "BEGIN:VEVENT", "UID:ad-out@ex", "DTSTART;VALUE=DATE:20261208",
            "DTEND;VALUE=DATE:20261209", "END:VEVENT", "END:VCALENDAR", "",
          ].join("\r\n")
          float_in = [
            "BEGIN:VCALENDAR", "BEGIN:VEVENT", "UID:fl-in@ex", "DTSTART:20261206T090000",
            "DURATION:PT2H", "END:VEVENT", "END:VCALENDAR", "",
          ].join("\r\n")

          win_transport = RecordedCalDavTransport.new
          phase = "seed"
          win_transport.on_request do |method, _u, _h, _b|
            if method == "PROPFIND"
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/win/</D:href>
                    <D:propstat>
                      <D:prop><C:supported-calendar-component-set><C:comp name="VEVENT"/></C:supported-calendar-component-set></D:prop>
                      <D:status>HTTP/1.1 200 OK</D:status>
                    </D:propstat>
                  </D:response>
                </D:multistatus>
                XML
            elsif phase == "seed"
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/win/ad-in.ics</D:href>
                    <D:propstat><D:prop><D:getetag>"1"</D:getetag><C:calendar-data>#{xml_escape_spec(allday_in)}</C:calendar-data></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
                  </D:response>
                  <D:response>
                    <D:href>/dav/alice/win/ad-out.ics</D:href>
                    <D:propstat><D:prop><D:getetag>"2"</D:getetag><C:calendar-data>#{xml_escape_spec(allday_out)}</C:calendar-data></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
                  </D:response>
                  <D:response>
                    <D:href>/dav/alice/win/fl-in.ics</D:href>
                    <D:propstat><D:prop><D:getetag>"3"</D:getetag><C:calendar-data>#{xml_escape_spec(float_in)}</C:calendar-data></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
                  </D:response>
                </D:multistatus>
                XML
            else
              HttpResponse.new(207, body: %(<D:multistatus xmlns:D="DAV:"/>))
            end
          end

          win_adapter = CalDAVAdapter.new("https://cal.example.test", "/dav/alice/", transport: win_transport)
          engine.sync_collection(win_adapter, win_col, SyncScope.new("caldav:/dav/alice/win/")).status.should eq("synced")
          store.external_instance("caldav", "acct-1", "/dav/alice/win/", "ad-in.ics", "").wall_end.should eq("2026-12-08")
          store.external_instance("caldav", "acct-1", "/dav/alice/win/", "fl-in.ics", "").wall_end.should eq("2026-12-06T11:00:00")

          # 窗口 [12-06, 12-07 23:59:59] 返回空集：ad-in（跨 12-05..12-08）与 fl-in 命中删除，窗外 ad-out（12-08..12-09）不误删
          phase = "empty"
          win_rep = engine.sync_collection(win_adapter, win_col,
            SyncScope.new("win:1206-1207", window_start: "2026-12-06T00:00:00Z", window_end: "2026-12-07T23:59:59Z"))
          win_rep.deleted_resources.should eq(2)
          store.live_resources("caldav", "acct-1", "/dav/alice/win/").map(&.resource_id).should eq(["ad-out.ics"])
          store.close
        end

        it "returns ConflictError on ETag mismatch, weak ETag W/, HTTP 412, empty href, or expanded-instance write without issuing PUT (验收③ + 应修 #2)" do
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
          # 2) 空 resource_href 或集合自身 href 直接拒绝，不回退请求集合
          expect_raises(ConflictError, "resource_href") do
            adapter.check_conditional_write_precondition(col, "", %("etag-v1"))
          end
          expect_raises(ConflictError, "resource_href") do
            adapter.check_conditional_write_precondition(col, "/dav/alice/work", %("etag-v1"))
          end
          # 3) RFC 7232 强比较拒绝弱 ETag（即使两端同为 W/"v1"）
          expect_raises(ConflictError, "弱 ETag") do
            adapter.check_conditional_write_precondition(col, "/dav/alice/work/a.ics", %(W/"v1"))
          end
          transport.requests.should be_empty

          transport.on_request { |_m, _u, _h, _b| HttpResponse.new(200, headers: {"ETag" => %(W/"v1")}) }
          expect_raises(ConflictError, "ETag 冲突") do
            adapter.check_conditional_write_precondition(col, "/dav/alice/work/a.ics", %("v1"))
          end

          # 4) HTTP 412 与 ETag 变更均返回 ConflictError
          transport.on_request { |_m, _u, _h, _b| HttpResponse.new(412, body: "Precondition Failed") }
          expect_raises(ConflictError, "412") do
            adapter.check_conditional_write_precondition(col, "/dav/alice/work/a.ics", %("etag-stale"))
          end
          transport.on_request { |_m, _u, _h, _b| HttpResponse.new(200, headers: {"ETag" => %("etag-newer")}) }
          expect_raises(ConflictError, "ETag 冲突") do
            adapter.check_conditional_write_precondition(col, "/dav/alice/work/a.ics", %("etag-old"))
          end

          # 5) 强 ETag 匹配通过，且全过程仅发只读 HEAD，零 PUT/DELETE
          transport.on_request { |_m, _u, _h, _b| HttpResponse.new(200, headers: {"ETag" => %("etag-match")}) }
          adapter.check_conditional_write_precondition(col, "/dav/alice/work/a.ics", %("etag-match")).should be_true
          transport.requests.map(&.method).uniq!.should eq(["HEAD"])
        end

        it "handles sync-collection multiget, missing calendar-data isolation, bad ICS partial_failure, 404 delete, 403 valid-sync-token 410 rebuild, and 401/bad-XML" do
          store = caldav_replay_store("delta-multiget-errors")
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
            elsif method == "REPORT" && body && body.includes?("<D:sync-token/>")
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
              case sync_phase
              when "delta_multiget"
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
              when "bad_ics_partial"
                HttpResponse.new(207, body: <<-XML)
                  <?xml version="1.0" encoding="utf-8"?>
                  <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                    <D:response>
                      <D:href>/dav/alice/work/bad.ics</D:href>
                      <D:propstat>
                        <D:prop><D:getetag>"b1"</D:getetag><C:calendar-data>BEGIN:VCALENDAR\nEND:VCALENDAR</C:calendar-data></D:prop>
                        <D:status>HTTP/1.1 200 OK</D:status>
                      </D:propstat>
                    </D:response>
                    <D:sync-token>tok-must-not-advance</D:sync-token>
                  </D:multistatus>
                  XML
              when "expired"
                HttpResponse.new(403, body: %(<D:error xmlns:D="DAV:"><D:valid-sync-token/></D:error>))
              when "revoked"
                HttpResponse.new(401, body: "Unauthorized")
              else
                HttpResponse.new(207, body: %(<D:multistatus xmlns:D="DAV:"><broken))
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

          # 1) 初始空 token sync-collection
          engine.sync_collection(adapter, col, scope).status.should eq("synced")
          store.external_collection("caldav", "acct-1", "/dav/alice/work/").cursor_value.should eq("tok-initial")

          # 2) sync-collection + multiget 重拉完整原文 + 404 删除
          sync_phase = "delta_multiget"
          delta_rep = engine.sync_collection(adapter, col, scope)
          delta_rep.mode.should eq("delta")
          delta_rep.status.should eq("synced")
          delta_rep.upserted_resources.should eq(1)
          delta_rep.deleted_resources.should eq(1)
          transport.requests.any? { |req| req.body.try(&.includes?("calendar-multiget")) }.should be_true

          # 3) 单资源坏 ICS 隔离为 partial_failure，不前推游标
          sync_phase = "bad_ics_partial"
          partial_rep = engine.sync_collection(adapter, col, scope)
          partial_rep.status.should eq("partial_failure")
          partial_rep.cursor_advanced.should be_false
          store.external_collection("caldav", "acct-1", "/dav/alice/work/").cursor_value.should eq("tok-delta-2")

          # 4) RFC 6578 403 valid-sync-token → CursorExpiredError → 清游标 + 空 token sync-collection 重建
          sync_phase = "expired"
          rebuilt = engine.sync_collection(adapter, col, scope)
          rebuilt.mode.should eq("rebuild_after_expired")
          rebuilt.cursor_cleared.should be_true
          rebuilt.status.should eq("synced")
          store.external_collection("caldav", "acct-1", "/dav/alice/work/").cursor_value.should eq("tok-expired")

          # 5) 截断坏 XML → fail-closed unknown；HTTP 401 → AuthRevokedError → revoked
          sync_phase = "broken_xml"
          engine.sync_collection(adapter, col, scope).status.should eq("unknown")
          sync_phase = "revoked"
          engine.sync_collection(adapter, col, scope).status.should eq("revoked")
          # #524：凭据失效不再置 enabled=0（那是运维停用位）——集合保持启用，
          # 只记 auth_blocked，退避到期后可自行恢复。
          revoked_channel = store.external_collection("caldav", "acct-1", "/dav/alice/work/")
          revoked_channel.enabled.should be_true
          revoked_channel.auth_blocked.should be_true
          revoked_channel.auth_failed_count.should eq(1)

          # 6) 应修 #3：fetch_page 遇到缺 calendar-data 且 multiget 仍缺失的资源必须落 item_errors，阻断差集误删
          miss_transport = RecordedCalDavTransport.new
          miss_col = CollectionDescriptor.new(provider: "caldav", account_id: "acct-1",
            collection_id: "/dav/alice/miss/", declared_components: ["VEVENT"])
          miss_transport.on_request do |method, _u, _h, body|
            if method == "PROPFIND"
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
                  <D:response>
                    <D:href>/dav/alice/miss/</D:href>
                    <D:propstat><D:prop><C:supported-calendar-component-set><C:comp name="VEVENT"/></C:supported-calendar-component-set></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
                  </D:response>
                </D:multistatus>
                XML
            elsif body && body.includes?("calendar-query")
              HttpResponse.new(207, body: <<-XML)
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response>
                    <D:href>/dav/alice/miss/no-body.ics</D:href>
                    <D:propstat><D:prop><D:getetag>"e1"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
                  </D:response>
                </D:multistatus>
                XML
            else
              # multiget 仍未返回正文
              HttpResponse.new(207, body: %(<D:multistatus xmlns:D="DAV:"/>))
            end
          end
          miss_adapter = CalDAVAdapter.new("https://cal.example.test", "/dav/alice/", transport: miss_transport)
          miss_rep = engine.sync_collection(miss_adapter, miss_col, SyncScope.new("caldav:/dav/alice/miss/"))
          miss_rep.status.should eq("partial_failure")
          miss_rep.errors.any? { |err| err.code == "missing_calendar_data" }.should be_true
          store.close
        end

        # M6.4 门禁口径：没有 L4 真机证据的 provider 必须在产品面标「实验/未验证」。
        it "exposes the product-facing verification status from the single source of truth" do
          adapter = CalDAVAdapter.new("https://cal.example.test/remote.php/dav", "/dav/alice/",
            username: "alice", password: "secret-password")
          adapter.verification_status.should eq(Verification::EXPERIMENTAL_UNVERIFIED)

          Verification.for_provider("caldav").should eq(Verification::EXPERIMENTAL_UNVERIFIED)
          Verification.for_provider("google").should eq(Verification::L4_PARTIAL)
          Verification.for_provider("microsoft").should eq(Verification::VERIFIED_L4)
          Verification.for_provider("todoist").should eq(Verification::EXPERIMENTAL_UNVERIFIED)
          Verification.experimental?("caldav").should be_true
          Verification.experimental?("microsoft").should be_false
          Verification.label("caldav").should contain("实验")
          Verification.label("microsoft").should contain("已验证")
          Verification::STATUSES.should contain(adapter.verification_status)
        end
      end
    end
  end
end
