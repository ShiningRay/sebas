require "http/server"
require "socket"

# 进程内最小 CalDAV 服务（M6.8-WP2 #529）：只实现 L3 层 spec 需要的最小面，
# 不追求 RFC 全面合规，也不替代真机（L4）。
#
# 覆盖：PROPFIND Depth 0/1、REPORT calendar-query / calendar-multiget /
# sync-collection（403 `valid-sync-token` 与 410 分支）、HEAD 强 ETag + If-Match 412。
# 真传输（LiveHttpTransport）直连本服务，用录到的请求行/方法/头做断言。
class FakeCalDavServer
  DAV_NS       = "DAV:"
  CALDAV_NS    = "urn:ietf:params:xml:ns:caldav"
  TOKEN_PREFIX = "http://fake.caldav.test/token/"

  # 只记方法/路径/深度/是否带凭据/正文长度：**不落 Authorization 的值**。
  record RecordedRequest,
    method : String,
    path : String,
    depth : String?,
    authorized : Bool,
    content_type : String?,
    body_size : Int32

  class Calendar
    getter href : String
    getter name : String
    getter components : Array(String)
    property access : String
    getter resources = {} of String => String
    getter etags = {} of String => String

    def initialize(@href : String, @name : String, @components : Array(String), @access : String)
    end
  end

  record Change, version : Int32, calendar_href : String, resource_href : String, deleted : Bool
  record PendingChange, href : String, deleted : Bool, ics : String, etag : String?

  getter port : Int32

  @server : ::HTTP::Server
  @mutex = Mutex.new
  @calendars = {} of String => Calendar
  @changes = [] of Change
  @version = 0
  @invalidated = Set(String).new
  @expired = Set(String).new
  @recorded = [] of RecordedRequest
  @delay : Time::Span?
  @suppress_query_data = false
  @force_head_ok = false

  def initialize(home_path : String = "/dav/alice/")
    @home_path = home_path
    listener = TCPServer.new("127.0.0.1", 0)
    @port = listener.local_address.port
    listener.close
    @server = ::HTTP::Server.new { |context| handle(context) }
  end

  # ---- 生命周期 ----

  def serve : Nil
    spawn { @server.listen("127.0.0.1", @port) }
    wait_until_listening(Time.instant + 5.seconds)
  end

  def close : Nil
    @server.close
  rescue
    nil
  end

  def base_url : String
    "http://127.0.0.1:#{@port}"
  end

  def home_path : String
    @home_path
  end

  # ---- 可控状态 API ----

  def add_calendar(href : String, name : String,
                   components : Array(String) = ["VEVENT"],
                   access : String = "read_only") : String
    @mutex.synchronize { @calendars[href] = Calendar.new(href, name, components, access) }
    href
  end

  def remove_calendar(href : String) : Nil
    @mutex.synchronize { @calendars.delete(href) }
  end

  def put_resource(calendar_href : String, resource_href : String, ics : String,
                   etag : String = %("v1")) : Nil
    @mutex.synchronize do
      calendar = @calendars[calendar_href]
      raise ArgumentError.new("未注册的日历 #{calendar_href}") if calendar.nil?
      calendar.resources[resource_href] = ics
      calendar.etags[resource_href] = etag
      @version += 1
      @changes << Change.new(@version, calendar_href, resource_href, false)
    end
  end

  def delete_resource(calendar_href : String, resource_href : String) : Nil
    @mutex.synchronize do
      calendar = @calendars[calendar_href]
      raise ArgumentError.new("未注册的日历 #{calendar_href}") if calendar.nil?
      calendar.resources.delete(resource_href)
      calendar.etags.delete(resource_href)
      @version += 1
      @changes << Change.new(@version, calendar_href, resource_href, true)
    end
  end

  def set_etag(calendar_href : String, resource_href : String, etag : String) : Nil
    @mutex.synchronize do
      calendar = @calendars[calendar_href]
      raise ArgumentError.new("未注册的日历 #{calendar_href}") if calendar.nil?
      calendar.etags[resource_href] = etag
    end
  end

  # 推进集合同步令牌（模拟服务端自身的变更计数器前移，不产生新变更）
  def advance_sync_token : String
    @mutex.synchronize do
      @version += 1
      token_for(@version)
    end
  end

  def current_token : String
    @mutex.synchronize { token_for(@version) }
  end

  def invalidate_token(token : String) : Nil
    @mutex.synchronize { @invalidated << token }
  end

  def expire_token(token : String) : Nil
    @mutex.synchronize { @expired << token }
  end

  def delay_response(span : Time::Span) : Nil
    @mutex.synchronize { @delay = span }
  end

  # calendar-query 只回 href + etag（模拟不内联正文的合规服务端），迫使客户端走 multiget
  def suppress_query_calendar_data(flag : Bool = true) : Nil
    @mutex.synchronize { @suppress_query_data = flag }
  end

  # HEAD 永远回 200 + 当前 ETag（模拟中间层抹掉 If-Match 语义），用于覆盖客户端自查分支
  def force_head_ok(flag : Bool = true) : Nil
    @mutex.synchronize { @force_head_ok = flag }
  end

  def recorded_requests : Array(RecordedRequest)
    @mutex.synchronize { @recorded.dup }
  end

  def reset_recorded_requests : Nil
    @mutex.synchronize { @recorded.clear }
  end

  private def token_for(version : Int32) : String
    "#{TOKEN_PREFIX}#{version}"
  end

  private def version_of(token : String) : Int32?
    token.strip.sub(TOKEN_PREFIX, "").to_i?
  end

  # ---- 监听就绪 ----

  private def wait_until_listening(deadline : Time::Instant) : Nil
    TCPSocket.new("127.0.0.1", @port).close
  rescue
    raise "fake caldav server not listening" if Time.instant > deadline
    sleep 5.milliseconds
    wait_until_listening(deadline)
  end

  # ---- 请求分发 ----

  private def handle(context : ::HTTP::Server::Context) : Nil
    context.response.headers["Connection"] = "close"
    request = context.request
    body = request.body.try(&.gets_to_end)
    record(request, body)

    delay = @mutex.synchronize { @delay }
    sleep delay if delay

    case request.method
    when "PROPFIND" then propfind(context)
    when "REPORT"   then report(context, body || "")
    when "HEAD"     then head(context)
    else
      context.response.status_code = 405
    end
  end

  private def record(request : ::HTTP::Request, body : String?) : Nil
    entry = RecordedRequest.new(
      method: request.method,
      path: request.path,
      depth: request.headers["Depth"]?,
      authorized: request.headers["Authorization"]? != nil,
      content_type: request.headers["Content-Type"]?,
      body_size: body.try(&.bytesize) || 0
    )
    @mutex.synchronize { @recorded << entry }
  end

  # ---- PROPFIND ----

  private def propfind(context : ::HTTP::Server::Context) : Nil
    path = context.request.path
    depth = context.request.headers["Depth"]? || "0"
    if depth == "1" && path.rstrip('/') == @home_path.rstrip('/')
      write_xml(context, 207, home_listing)
    elsif calendar = calendar_at(path)
      write_xml(context, 207, calendar_props(calendar))
    else
      not_found(context)
    end
  end

  private def home_listing : String
    calendars = @mutex.synchronize { @calendars.values.dup }
    String.build do |io|
      io << XML_BUILDER_OPEN
      io << response_node(@home_path, %(<D:resourcetype><D:collection/></D:resourcetype>))
      calendars.each { |calendar| io << collection_node(calendar) }
      io << "</D:multistatus>"
    end
  end

  private def collection_node(calendar : Calendar) : String
    props = String.build do |io|
      io << "<D:resourcetype><D:collection/><C:calendar/></D:resourcetype>"
      io << "<D:displayname>#{escape(calendar.name)}</D:displayname>"
      io << "<C:supported-calendar-component-set>"
      calendar.components.each { |comp| io << %(<C:comp name="#{escape(comp)}"/>) }
      io << "</C:supported-calendar-component-set>"
      io << privilege_xml(calendar.access)
    end
    response_node(calendar.href, props)
  end

  private def calendar_props(calendar : Calendar) : String
    props = String.build do |io|
      io << "<D:resourcetype><D:collection/><C:calendar/></D:resourcetype>"
      io << "<D:displayname>#{escape(calendar.name)}</D:displayname>"
      io << "<C:supported-calendar-component-set>"
      calendar.components.each { |comp| io << %(<C:comp name="#{escape(comp)}"/>) }
      io << "</C:supported-calendar-component-set>"
      io << "<D:supported-report-set>"
      io << "<D:supported-report><D:report><D:sync-collection/></D:report></D:supported-report>"
      io << "<D:supported-report><D:report><C:calendar-query/></D:report></D:supported-report>"
      io << "<D:supported-report><D:report><C:calendar-multiget/></D:report></D:supported-report>"
      io << "</D:supported-report-set>"
      io << privilege_xml(calendar.access)
    end
    "#{XML_BUILDER_OPEN}#{response_node(calendar.href, props)}</D:multistatus>"
  end

  private def privilege_xml(access : String) : String
    write = access == "read_write"
    String.build do |io|
      io << "<D:current-user-privilege-set><D:privilege><D:read/></D:privilege>"
      io << "<D:privilege><D:write/></D:privilege>" if write
      io << "</D:current-user-privilege-set>"
    end
  end

  private def response_node(href : String, props : String) : String
    String.build do |io|
      io << "<D:response><D:href>#{escape(href)}</D:href>"
      io << "<D:propstat><D:prop>#{props}</D:prop>"
      io << "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    end
  end

  # ---- REPORT ----

  private def report(context : ::HTTP::Server::Context, body : String) : Nil
    calendar = calendar_at(context.request.path)
    if calendar.nil?
      not_found(context)
      return
    end
    if body.includes?("sync-collection")
      sync_collection(context, calendar, body)
    elsif body.includes?("calendar-multiget")
      multiget(context, calendar, body)
    elsif body.includes?("calendar-query")
      calendar_query(context, calendar, body)
    else
      context.response.status_code = 400
    end
  end

  private def sync_collection(context : ::HTTP::Server::Context, calendar : Calendar,
                              body : String) : Nil
    raw_token = extract_sync_token(body)
    if raw_token.empty?
      initial = String.build do |io|
        io << XML_BUILDER_OPEN
        @mutex.synchronize do
          calendar.resources.each do |href, ics|
            io << resource_node(href, ics, calendar.etags[href]?)
          end
          io << "<D:sync-token>#{escape(token_for(@version))}</D:sync-token>"
        end
        io << "</D:multistatus>"
      end
      write_xml(context, 207, initial)
      return
    end

    invalid, expired, changes, token = @mutex.synchronize do
      version = version_of(raw_token)
      {
        @invalidated.includes?(raw_token),
        @expired.includes?(raw_token) || version.nil?,
        collect_changes(calendar.href, version || -1),
        token_for(@version),
      }
    end

    if invalid
      context.response.status_code = 403
      write_xml(context, 403, %(<?xml version="1.0" encoding="utf-8"?>) +
                              %(<D:error xmlns:D="#{DAV_NS}"><D:valid-sync-token/></D:error>))
      return
    end
    if expired
      context.response.status_code = 410
      return
    end

    payload = String.build do |io|
      io << XML_BUILDER_OPEN
      changes.each do |change|
        if change.deleted
          io << "<D:response><D:href>#{escape(change.href)}</D:href>"
          io << "<D:status>HTTP/1.1 404 Not Found</D:status></D:response>"
        else
          io << resource_node(change.href, change.ics, change.etag)
        end
      end
      io << "<D:sync-token>#{escape(token)}</D:sync-token></D:multistatus>"
    end
    write_xml(context, 207, payload)
  end

  # 自指定版本之后发生的变更去重（同一 href 取最后一次），删除保留为墓碑
  private def collect_changes(calendar_href : String, since_version : Int32) : Array(PendingChange)
    latest = {} of String => Change
    order = [] of String
    @changes.each do |change|
      next unless change.calendar_href == calendar_href
      next unless change.version > since_version
      order << change.resource_href unless latest.has_key?(change.resource_href)
      latest[change.resource_href] = change
    end
    calendar = @calendars[calendar_href]
    order.compact_map do |href|
      change = latest[href]?
      next if change.nil?
      if change.deleted
        PendingChange.new(href, true, "", nil)
      else
        ics = calendar.try(&.resources[href]?)
        ics.nil? ? nil : PendingChange.new(href, false, ics, calendar.try(&.etags[href]?))
      end
    end
  end

  private def multiget(context : ::HTTP::Server::Context, calendar : Calendar, body : String) : Nil
    hrefs = extract_hrefs(body)
    payload = String.build do |io|
      io << XML_BUILDER_OPEN
      @mutex.synchronize do
        hrefs.each do |href|
          ics = calendar.resources[href]?
          next if ics.nil?
          io << resource_node(href, ics, calendar.etags[href]?)
        end
      end
      io << "</D:multistatus>"
    end
    write_xml(context, 207, payload)
  end

  private def calendar_query(context : ::HTTP::Server::Context, calendar : Calendar,
                             body : String) : Nil
    component = body.includes?(%(name="VTODO")) ? "VTODO" : "VEVENT"
    suppress = @mutex.synchronize { @suppress_query_data }
    wants_data = body.includes?("calendar-data") && !suppress
    payload = String.build do |io|
      io << XML_BUILDER_OPEN
      @mutex.synchronize do
        calendar.resources.each do |href, ics|
          next unless ics.includes?("BEGIN:#{component}")
          if wants_data
            io << resource_node(href, ics, calendar.etags[href]?)
          else
            io << response_node(href, %(<D:getetag>#{escape(calendar.etags[href]? || "")}</D:getetag>))
          end
        end
      end
      io << "</D:multistatus>"
    end
    write_xml(context, 207, payload)
  end

  private def resource_node(href : String, ics : String, etag : String?) : String
    props = String.build do |io|
      io << "<D:getetag>#{escape(etag || "")}</D:getetag>"
      io << "<C:calendar-data>#{escape_crlf(ics)}</C:calendar-data>"
    end
    response_node(href, props)
  end

  # ---- HEAD：强 ETag 与 If-Match ----

  private def head(context : ::HTTP::Server::Context) : Nil
    path = context.request.path
    expected = context.request.headers["If-Match"]?
    etag = @mutex.synchronize do
      @calendars.values.compact_map { |calendar| calendar.etags[path]? }.first?
    end
    if etag.nil?
      context.response.status_code = 404
      return
    end
    force_ok = @mutex.synchronize { @force_head_ok }
    if expected && expected != etag && !force_ok
      context.response.status_code = 412
      return
    end
    context.response.status_code = 200
    context.response.headers["ETag"] = etag
  end

  private def not_found(context : ::HTTP::Server::Context) : Nil
    context.response.status_code = 404
  end

  private def write_xml(context : ::HTTP::Server::Context, status : Int32, body : String) : Nil
    context.response.status_code = status
    context.response.content_type = "application/xml; charset=utf-8"
    context.response.print(body)
  end

  private def calendar_at(path : String) : Calendar?
    @mutex.synchronize { @calendars[path]? || @calendars[path + "/"]? }
  end

  # ---- XML 辅助 ----

  private def extract_sync_token(body : String) : String
    match = body.match(%r{<D:sync-token>([^<]*)</D:sync-token>})
    match ? match[1] : ""
  end

  private def extract_hrefs(body : String) : Array(String)
    body.scan(%r{<D:href>([^<]*)</D:href>}).map { |match| match[1] }
  end

  private def escape(text : String) : String
    text.gsub('&', "&amp;").gsub('<', "&lt;").gsub('>', "&gt;")
      .gsub('"', "&quot;").gsub('\'', "&apos;")
  end

  # XML 1.0 §2.11 会把裸 CRLF 归一成 LF，RFC 4791 用 &#13; 保住原始 \r\n
  private def escape_crlf(text : String) : String
    escape(text).gsub('\r', "&#13;")
  end

  XML_BUILDER_OPEN = %(<?xml version="1.0" encoding="utf-8"?>) +
                     %(<D:multistatus xmlns:D="#{DAV_NS}" xmlns:C="#{CALDAV_NS}">)
end
