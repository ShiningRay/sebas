require "http/client"
require "http/headers"
require "uri"
require "xml"
require "base64"
require "./adapter"
require "./ics_parser"

# CalDAV 只读适配器（M6.2-WP1，#81；RFC 5545 / RFC 4791 / RFC 6578）。
#
# 契约来源：calendar-adapter-contract.md §2、§2.1、§3、§4、§4.1、§5.1、§6；
# commitments-calendar-integration.md §7.1。
#
# 反蔓延硬护栏（§2.1）：
# - 本类严格只实现 ReadOnlyCalendarAdapter 五操作 + 只读条件写前提/ETag 冲突探测
#   （check_conditional_write_precondition 仅发 HEAD/PROPFIND 只读核对 ETag）；
# - 绝不暴露 create_resource / update_resource / put_full_resource / delete_resource /
#   sync_bidirectional，绝不向服务端发送 PUT / POST / DELETE 写请求。
#
# 安全边界（CWE-319）：
# - 非回环 base_url 强制要求 https，防止 Basic/Bearer 凭据明文传输；
# - 凭据仅在请求头构造阶段读取，绝不写入日志或异常消息。
module Sebas
  module Orchestration
    module Calendar
      # HTTP 响应轻量值对象（供录制回放与真实 HTTP 传输共用）
      record HttpResponse,
        status_code : Int32,
        headers : Hash(String, String) = {} of String => String,
        body : String = "" do
        def header(name : String) : String?
          target = name.downcase
          headers.each do |key, val|
            return val if key.downcase == target
          end
          nil
        end
      end

      # 可注入 HTTP 传输抽象：生产走 LiveHttpTransport，spec 注入录制回放桩
      abstract class HttpTransport
        abstract def request(method : String, url : String,
                             headers : Hash(String, String), body : String? = nil) : HttpResponse
      end

      # 生产 HTTP 传输（Crystal stdlib HTTP::Client，支持自定义 WebDAV 方法 PROPFIND/REPORT）
      class LiveHttpTransport < HttpTransport
        def initialize(@connect_timeout : Time::Span = 10.seconds,
                       @read_timeout : Time::Span = 30.seconds)
        end

        def request(method : String, url : String,
                    headers : Hash(String, String), body : String? = nil) : HttpResponse
          uri = ::URI.parse(url)
          ::HTTP::Client.new(uri) do |client|
            client.connect_timeout = @connect_timeout
            client.read_timeout = @read_timeout
            req_headers = ::HTTP::Headers.new
            headers.each { |key, val| req_headers[key] = val }
            path = uri.request_target
            response = client.exec(method, path, headers: req_headers, body: body)
            resp_headers = Hash(String, String).new
            response.headers.each { |key, values| resp_headers[key.downcase] = values.join(", ") }
            HttpResponse.new(response.status_code, resp_headers, response.body)
          end
        end
      end

      # CalDAV 只读适配器（RFC 4791 / RFC 6578）
      class CalDAVAdapter < ReadOnlyCalendarAdapter
        DAV_NS    = "DAV:"
        CALDAV_NS = "urn:ietf:params:xml:ns:caldav"

        PROPFIND_COLLECTIONS_BODY = <<-XML
          <?xml version="1.0" encoding="utf-8"?>
          <D:propfind xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
            <D:prop>
              <D:displayname/>
              <D:resourcetype/>
              <C:supported-calendar-component-set/>
              <C:calendar-timezone/>
              <D:current-user-privilege-set/>
            </D:prop>
          </D:propfind>
          XML

        PROPFIND_CAPABILITIES_BODY = <<-XML
          <?xml version="1.0" encoding="utf-8"?>
          <D:propfind xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
            <D:prop>
              <C:supported-calendar-component-set/>
              <D:supported-report-set/>
              <D:current-user-privilege-set/>
              <D:sync-token/>
            </D:prop>
          </D:propfind>
          XML

        getter base_url : String
        getter calendar_home_path : String

        @transport : HttpTransport
        @auth_header : String?

        def initialize(base_url : String,
                       @calendar_home_path : String = "/",
                       username : String? = nil,
                       password : String? = nil,
                       bearer_token : String? = nil,
                       transport : HttpTransport? = nil)
          @base_url = base_url.rstrip('/')
          enforce_https_unless_loopback!(@base_url)
          @transport = transport || LiveHttpTransport.new
          @auth_header = build_auth_header(username, password, bearer_token)
        end

        def provider : String
          "caldav"
        end

        # 枚举集合（PROPFIND Depth: 1，过滤带 C:calendar 的 resourcetype）
        def list_collections(account_id : String) : Array(CollectionDescriptor)
          url = resolve_url(@calendar_home_path)
          resp = send_dav("PROPFIND", url, {"Depth" => "1"}, PROPFIND_COLLECTIONS_BODY)
          ensure_multistatus!(resp, "list_collections")

          doc = parse_xml!(resp.body)
          collections = [] of CollectionDescriptor
          each_dav_response(doc) do |node|
            next unless calendar_resource?(node)
            href = normalize_href(first_text(node, "href", DAV_NS))
            next if href.empty?
            components = extract_supported_components(node)
            display_name = first_text(node, "displayname", DAV_NS)
            default_tz = extract_tzid_from_vtimezone(first_text(node, "calendar-timezone", CALDAV_NS))
            access = has_write_privilege?(node) ? "read_write" : "read_only"
            col_type = components == ["VTODO"] ? "todo_list" : "calendar"
            collections << CollectionDescriptor.new(
              provider: provider,
              account_id: account_id,
              collection_id: href,
              name: display_name.empty? ? nil : display_name,
              collection_type: col_type,
              access: access,
              default_tz: default_tz,
              declared_components: components.empty? ? ["VEVENT"] : components
            )
          end
          collections
        end

        # 能力探测（PROPFIND Depth: 0，严格落三值 CapabilityMatrix，零「假设支持」）
        def probe_capabilities(collection : CollectionDescriptor) : CapabilityMatrix
          url = resolve_url(collection.collection_id)
          resp = send_dav("PROPFIND", url, {"Depth" => "0"}, PROPFIND_CAPABILITIES_BODY)
          ensure_multistatus!(resp, "probe_capabilities")

          doc = parse_xml!(resp.body)
          first_resp = first_dav_response(doc)
          raise UnknownSyncError.new("probe_capabilities 响应缺少 DAV:response", "invalid_xml") if first_resp.nil?

          components = extract_supported_components(first_resp)
          has_comp_set = !components.empty?
          vtodo_support = if !has_comp_set
                            CapabilitySupport::Unclaimed
                          elsif components.includes?("VTODO")
                            CapabilitySupport::Supported
                          else
                            CapabilitySupport::Unsupported
                          end

          reports = extract_supported_reports(first_resp)
          sync_support = reports.includes?("sync-collection") ? CapabilitySupport::Supported : CapabilitySupport::Unclaimed
          write_probe = has_write_privilege?(first_resp) ? CapabilitySupport::Supported : CapabilitySupport::Unsupported

          CapabilityMatrix.new(
            vevent_read_mirror: CapabilitySupport::Supported,
            vtodo_read_mirror: vtodo_support,
            valarm_preserve: CapabilitySupport::Unclaimed,
            recurrence_master_and_exception: CapabilitySupport::Supported,
            recurrence_lossless_cross_platform: CapabilitySupport::Unclaimed,
            incremental_cursor: sync_support,
            conditional_write_probe: write_probe,
            server_rewrite_zero_diff: CapabilitySupport::Unclaimed,
            bidirectional_full_sync: CapabilitySupport::Unsupported,
            change_push_hint: CapabilitySupport::Unclaimed,
            push_as_complete_changelog: CapabilitySupport::Unsupported
          )
        end

        # 全量或时间窗拉取（REPORT calendar-query；单资源 .ics 完整保留进 RawSnapshot）
        def fetch_page(collection : CollectionDescriptor, scope : SyncScope,
                       page_token : String? = nil) : PageResult
          unless page_token.nil? || page_token.empty?
            raise UnknownSyncError.new("CalDAV calendar-query 不支持不透明 page_token=#{page_token}",
              "unsupported_page_token")
          end
          url = resolve_url(collection.collection_id)
          query_body = build_calendar_query_body(collection, scope)
          resp = send_dav("REPORT", url, {"Depth" => "1"}, query_body)
          ensure_multistatus!(resp, "fetch_page")

          doc = parse_xml!(resp.body)
          allow_todo = collection.declared_components.includes?("VTODO")
          items = [] of MirrorResourceDraft
          errors = [] of ItemSyncError

          each_dav_response(doc) do |node|
            href = normalize_href(first_text(node, "href", DAV_NS))
            next if href.empty? || href == normalize_href(collection.collection_id)
            cal_data = first_text(node, "calendar-data", CALDAV_NS)
            next if cal_data.empty?
            etag = normalize_etag(first_text(node, "getetag", DAV_NS))
            resource_id = resource_id_from_href(href)
            build_draft_or_record_error(resource_id, href, etag, cal_data, allow_todo, items, errors)
          end

          sync_token = extract_root_sync_token(doc)
          final_cursor = if sync_token && !sync_token.empty?
                           SyncCursor.new("caldav_sync_token", sync_token, scope.cursor_scope)
                         end
          PageResult.new(items: items, next_page_token: nil, final_cursor: final_cursor, item_errors: errors)
        end

        # 增量拉取（RFC 6578 REPORT sync-collection；403 valid-sync-token / 410 → CursorExpiredError；
        # 响应未内联 calendar-data 时自动发 REPORT calendar-multiget 重拉整份原文，对齐卡面风险条款）
        def fetch_delta(collection : CollectionDescriptor, cursor : SyncCursor,
                        page_token : String? = nil) : DeltaResult
          unless page_token.nil? || page_token.empty?
            raise UnknownSyncError.new("CalDAV sync-collection 不支持额外 page_token=#{page_token}",
              "unsupported_page_token")
          end
          url = resolve_url(collection.collection_id)
          sync_body = build_sync_collection_body(cursor.value)
          resp = send_dav("REPORT", url, {"Depth" => "1"}, sync_body)
          ensure_multistatus!(resp, "fetch_delta", check_sync_token_error: true)

          doc = parse_xml!(resp.body)
          allow_todo = collection.declared_components.includes?("VTODO")
          changes = [] of DeltaChange
          errors = [] of ItemSyncError
          missing_data_hrefs = [] of String

          each_dav_response(doc) do |node|
            href = normalize_href(first_text(node, "href", DAV_NS))
            next if href.empty? || href == normalize_href(collection.collection_id)
            resource_id = resource_id_from_href(href)

            if response_deleted?(node)
              changes << DeltaChange.delete(resource_id)
              next
            end

            cal_data = first_text(node, "calendar-data", CALDAV_NS)
            etag = normalize_etag(first_text(node, "getetag", DAV_NS))
            if cal_data.empty?
              missing_data_hrefs << href
            else
              drafts = [] of MirrorResourceDraft
              build_draft_or_record_error(resource_id, href, etag, cal_data, allow_todo, drafts, errors)
              drafts.each { |draft| changes << DeltaChange.upsert(draft) }
            end
          end

          unless missing_data_hrefs.empty?
            fetch_multiget_resources(collection, missing_data_hrefs, allow_todo, changes, errors)
          end

          new_token = extract_root_sync_token(doc)
          next_cursor = if new_token && !new_token.empty?
                          SyncCursor.new("caldav_sync_token", new_token, cursor.scope)
                        end
          DeltaResult.new(changes: changes, next_page_token: nil, next_cursor: next_cursor, item_errors: errors)
        end

        # 条件写前提与 ETag 冲突只读核验（§2.1 + §5.1 + #81 验收③）：
        # - 绝不发送 PUT/POST/DELETE 覆盖远端资源；
        # - 拒绝按展开后的单次例外实例独立条件写（original_recurrence_key 非空 → ConflictError）；
        # - 发送只读 HEAD（带 If-Match）核对服务端最新 ETag：遇 HTTP 412 或 ETag 不匹配
        #   均抛出 ConflictError（conflicted），绝不覆盖。
        def check_conditional_write_precondition(collection : CollectionDescriptor,
                                                 resource_href : String,
                                                 expected_etag : String,
                                                 original_recurrence_key : String = "") : Bool
          unless original_recurrence_key.empty?
            raise ConflictError.new(
              "CalDAV 禁止按展开例外实例（#{original_recurrence_key}）独立条件写，须按整资源处理（§5.1）",
              "expanded_instance_write_forbidden"
            )
          end
          if expected_etag.strip.empty?
            raise ConflictError.new("条件写前提校验缺少 expected_etag", "missing_etag")
          end
          url = resolve_url(resource_href.empty? ? collection.collection_id : resource_href)
          resp = send_dav("HEAD", url, {"If-Match" => expected_etag}, nil)
          map_error_status!(resp, "check_conditional_write_precondition", check_sync_token_error: false)
          actual_etag = normalize_etag(resp.header("ETag") || "")
          if actual_etag.nil? || actual_etag != expected_etag
            raise ConflictError.new(
              "ETag 冲突（期望 #{expected_etag}，服务端最新 #{actual_etag || "nil"}），拒绝覆盖",
              "etag_mismatch"
            )
          end
          true
        end

        # ---- WebDAV/CalDAV XML 请求构造与响应解析 ----

        private def fetch_multiget_resources(collection : CollectionDescriptor,
                                             hrefs : Array(String),
                                             allow_todo : Bool,
                                             changes : Array(DeltaChange),
                                             errors : Array(ItemSyncError)) : Nil
          url = resolve_url(collection.collection_id)
          body = build_multiget_body(hrefs)
          resp = send_dav("REPORT", url, {"Depth" => "1"}, body)
          ensure_multistatus!(resp, "calendar_multiget")

          doc = parse_xml!(resp.body)
          each_dav_response(doc) do |node|
            href = normalize_href(first_text(node, "href", DAV_NS))
            next if href.empty?
            resource_id = resource_id_from_href(href)
            if response_deleted?(node)
              changes << DeltaChange.delete(resource_id)
              next
            end
            cal_data = first_text(node, "calendar-data", CALDAV_NS)
            etag = normalize_etag(first_text(node, "getetag", DAV_NS))
            if cal_data.empty?
              errors << ItemSyncError.new(resource_id, "missing_calendar_data", "calendar-multiget 未返回正文")
              next
            end
            drafts = [] of MirrorResourceDraft
            build_draft_or_record_error(resource_id, href, etag, cal_data, allow_todo, drafts, errors)
            drafts.each { |draft| changes << DeltaChange.upsert(draft) }
          end
        end

        private def build_draft_or_record_error(resource_id : String, href : String, etag : String?,
                                                ics : String, allow_todo : Bool,
                                                items : Array(MirrorResourceDraft),
                                                errors : Array(ItemSyncError)) : Nil
          components = IcsParser.parse_components(ics)
          instances = IcsParser.expand_instances(ics, resource_id, allow_todo: allow_todo)
          if components.empty?
            errors << ItemSyncError.new(resource_id, "invalid_ics", "ICS 资源不含任何 VEVENT/VTODO 组件")
            return
          end
          return if instances.empty? # 仅含 VTODO 且集合未启用 VTODO，按 §4.1 静默跳过
          sequence, remote_updated = IcsParser.extract_resource_version(components)
          raw = preserve_raw("text/calendar; charset=utf-8", ics)
          items << MirrorResourceDraft.new(
            resource_id: resource_id,
            raw: raw,
            instances: instances,
            resource_href: href,
            etag: etag,
            change_key: nil,
            sequence: sequence,
            remote_updated_at: remote_updated
          )
        end

        private def build_calendar_query_body(collection : CollectionDescriptor, scope : SyncScope) : String
          time_filter = build_time_range_xml(scope)
          comp_filters = String.build do |io|
            io << %(<C:comp-filter name="VEVENT">) << time_filter << %(</C:comp-filter>)
            if collection.declared_components.includes?("VTODO")
              io << %(<C:comp-filter name="VTODO"/>)
            end
          end
          <<-XML
            <?xml version="1.0" encoding="utf-8"?>
            <C:calendar-query xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
              <D:prop>
                <D:getetag/>
                <C:calendar-data/>
              </D:prop>
              <C:filter>
                <C:comp-filter name="VCALENDAR">
                  #{comp_filters}
                </C:comp-filter>
              </C:filter>
            </C:calendar-query>
            XML
        end

        private def build_time_range_xml(scope : SyncScope) : String
          start_str = scope.window_start
          end_str = scope.window_end
          return "" if start_str.nil? || end_str.nil?
          start_cal = rfc3339_to_ical_utc(start_str)
          end_cal = rfc3339_to_ical_utc(end_str)
          return "" if start_cal.nil? || end_cal.nil?
          %(<C:time-range start="#{start_cal}" end="#{end_cal}"/>)
        end

        private def rfc3339_to_ical_utc(value : String) : String?
          time = Time.parse_rfc3339(value).to_utc
          time.to_s("%Y%m%dT%H%M%SZ")
        rescue Time::Format::Error
          nil
        end

        private def build_sync_collection_body(sync_token : String) : String
          escaped = xml_escape(sync_token)
          <<-XML
            <?xml version="1.0" encoding="utf-8"?>
            <D:sync-collection xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
              <D:sync-token>#{escaped}</D:sync-token>
              <D:sync-level>1</D:sync-level>
              <D:prop>
                <D:getetag/>
                <C:calendar-data/>
              </D:prop>
            </D:sync-collection>
            XML
        end

        private def build_multiget_body(hrefs : Array(String)) : String
          href_nodes = hrefs.map { |href| "<D:href>#{xml_escape(href)}</D:href>" }.join("\n")
          <<-XML
            <?xml version="1.0" encoding="utf-8"?>
            <C:calendar-multiget xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
              <D:prop>
                <D:getetag/>
                <C:calendar-data/>
              </D:prop>
              #{href_nodes}
            </C:calendar-multiget>
            XML
        end

        # ---- HTTP 传输与错误语义映射 ----

        private def send_dav(method : String, url : String, extra_headers : Hash(String, String),
                             body : String?) : HttpResponse
          headers = {
            "Accept" => "application/xml, text/xml",
          }
          headers["Content-Type"] = "application/xml; charset=utf-8" unless body.nil?
          if auth = @auth_header
            headers["Authorization"] = auth
          end
          extra_headers.each { |key, val| headers[key] = val }
          @transport.request(method, url, headers, body)
        rescue ex : IO::Error | Socket::Error
          raise UnknownSyncError.new("CalDAV 网络请求失败（#{method}）：#{ex.message}", "network_error")
        end

        private def ensure_multistatus!(resp : HttpResponse, op : String,
                                        check_sync_token_error : Bool = false) : Nil
          map_error_status!(resp, op, check_sync_token_error: check_sync_token_error)
          return if resp.status_code == 207 || (200..299).includes?(resp.status_code)
          raise UnknownSyncError.new("CalDAV #{op} 返回非预期状态 #{resp.status_code}", "http_#{resp.status_code}")
        end

        private def map_error_status!(resp : HttpResponse, op : String,
                                      check_sync_token_error : Bool) : Nil
          code = resp.status_code
          return if code == 207 || (200..299).includes?(code)
          if code == 410 || (check_sync_token_error && (code == 403 || code == 409) &&
             resp.body.includes?("valid-sync-token"))
            raise CursorExpiredError.new("CalDAV #{op} 同步游标失效（HTTP #{code}）", "valid_sync_token")
          end
          if code == 412
            raise ConflictError.new("CalDAV #{op} 条件前提冲突（HTTP 412 Precondition Failed）", "precondition_failed")
          end
          if code == 401 || code == 403
            raise AuthRevokedError.new("CalDAV #{op} 凭据或权限拒绝（HTTP #{code}）", "http_#{code}")
          end
          raise UnknownSyncError.new("CalDAV #{op} 失败（HTTP #{code}）", "http_#{code}")
        end

        # ---- XML DOM 解析辅助 ----

        private def parse_xml!(body : String) : ::XML::Node
          trimmed = body.lchop('\uFEFF').lstrip
          if trimmed.empty?
            raise UnknownSyncError.new("CalDAV XML 响应体为空", "empty_xml")
          end
          doc = ::XML.parse(trimmed, ::XML::ParserOptions::NONET)
          root = doc.first_element_child
          raise UnknownSyncError.new("CalDAV XML 响应缺少根元素", "invalid_xml") if root.nil?
          root
        rescue ex : ::XML::Error
          raise UnknownSyncError.new("CalDAV XML 解析失败：#{ex.message}", "invalid_xml")
        end

        private def each_dav_response(root : ::XML::Node, & : ::XML::Node -> Nil) : Nil
          root.children.each do |child|
            next unless element_matches?(child, "response", DAV_NS)
            yield child
          end
        end

        private def first_dav_response(root : ::XML::Node) : ::XML::Node?
          root.children.each do |child|
            return child if element_matches?(child, "response", DAV_NS)
          end
          nil
        end

        private def extract_root_sync_token(root : ::XML::Node) : String?
          root.children.each do |child|
            return child.content.strip if element_matches?(child, "sync-token", DAV_NS)
          end
          nil
        end

        private def calendar_resource?(response_node : ::XML::Node) : Bool
          found = false
          walk_elements(response_node) do |elem|
            if element_matches?(elem, "resourcetype", DAV_NS)
              elem.children.each do |child|
                found = true if element_matches?(child, "calendar", CALDAV_NS)
              end
            end
          end
          found
        end

        private def extract_supported_components(response_node : ::XML::Node) : Array(String)
          comps = [] of String
          walk_elements(response_node) do |elem|
            if element_matches?(elem, "supported-calendar-component-set", CALDAV_NS)
              elem.children.each do |child|
                next unless element_matches?(child, "comp", CALDAV_NS)
                if name = child["name"]?
                  up = name.strip.upcase
                  comps << up unless up.empty? || comps.includes?(up)
                end
              end
            end
          end
          comps
        end

        private def extract_supported_reports(response_node : ::XML::Node) : Array(String)
          reports = [] of String
          walk_elements(response_node) do |elem|
            next unless element_matches?(elem, "report", DAV_NS)
            elem.children.each do |child|
              next unless child.element?
              name = child.name.downcase
              reports << name unless reports.includes?(name)
            end
          end
          reports
        end

        private def has_write_privilege?(response_node : ::XML::Node) : Bool
          writable = false
          walk_elements(response_node) do |elem|
            next unless element_matches?(elem, "privilege", DAV_NS)
            elem.children.each do |child|
              next unless child.element?
              if {"write", "write-content", "all"}.includes?(child.name.downcase)
                writable = true
              end
            end
          end
          writable
        end

        private def response_deleted?(response_node : ::XML::Node) : Bool
          response_node.children.each do |child|
            if element_matches?(child, "status", DAV_NS)
              return true if child.content.includes?(" 404 ") || child.content.includes?(" 410 ")
            end
          end
          false
        end

        private def first_text(node : ::XML::Node, local_name : String, namespace_href : String) : String
          result = ""
          walk_elements(node) do |elem|
            if result.empty? && element_matches?(elem, local_name, namespace_href)
              result = elem.content
            end
          end
          result
        end

        private def walk_elements(node : ::XML::Node, &block : ::XML::Node -> Nil) : Nil
          node.children.each do |child|
            next unless child.element?
            block.call(child)
            walk_elements(child, &block)
          end
        end

        private def element_matches?(node : ::XML::Node, local_name : String, namespace_href : String) : Bool
          return false unless node.element? && node.name.downcase == local_name.downcase
          ns = node.namespace
          return true if ns.nil?
          ns.href == namespace_href
        end

        private def extract_tzid_from_vtimezone(raw : String) : String?
          return if raw.strip.empty?
          IcsParser.unfold(raw).each do |line|
            prop = IcsParser.parse_line(line)
            next if prop.nil?
            return prop.value.strip if prop.name == "TZID" && !prop.value.strip.empty?
          end
          nil
        end

        # ---- URL / 凭据 / 规范化辅助 ----

        private def enforce_https_unless_loopback!(url : String) : Nil
          uri = ::URI.parse(url)
          return unless uri.scheme == "http"
          host = uri.hostname || ""
          unless {"localhost", "127.0.0.1", "::1"}.includes?(host)
            raise ArgumentError.new(
              "CalDAV base_url 非回环地址必须使用 https（收到 #{url}），禁止明文传输凭据（CWE-319）"
            )
          end
        end

        private def build_auth_header(username : String?, password : String?,
                                      bearer_token : String?) : String?
          if token = bearer_token
            return "Bearer #{token}" unless token.empty?
          end
          if user = username
            pass = password || ""
            return "Basic #{::Base64.strict_encode("#{user}:#{pass}")}" unless user.empty?
          end
          nil
        end

        private def resolve_url(path_or_url : String) : String
          return path_or_url if path_or_url.starts_with?("http://") || path_or_url.starts_with?("https://")
          normalized = path_or_url.starts_with?('/') ? path_or_url : "/#{path_or_url}"
          "#{@base_url}#{normalized}"
        end

        private def normalize_href(href : String) : String
          trimmed = href.strip
          return "" if trimmed.empty?
          if trimmed.starts_with?("http://") || trimmed.starts_with?("https://")
            ::URI.parse(trimmed).path
          else
            trimmed
          end
        end

        private def resource_id_from_href(href : String) : String
          cleaned = href.rstrip('/')
          idx = cleaned.rindex('/')
          idx ? cleaned[(idx + 1)..] : cleaned
        end

        private def normalize_etag(raw : String) : String?
          trimmed = raw.strip
          trimmed.empty? ? nil : trimmed
        end

        private def xml_escape(text : String) : String
          text.gsub('&', "&amp;").gsub('<', "&lt;").gsub('>', "&gt;")
            .gsub('"', "&quot;").gsub('\'', "&apos;")
        end
      end
    end
  end
end
