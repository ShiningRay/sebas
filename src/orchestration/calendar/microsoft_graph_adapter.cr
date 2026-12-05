require "crypto/subtle"
require "json"
require "openssl"
require "uri"
require "uuid"
require "../../platform/store/store"
require "../../platform/time_semantics"
require "./adapter"
require "./verification"
require "./http_transport"

# Microsoft Graph REST API v1.0 只读适配器（M6.2-WP3，#83；Calendar Event + To Do 独立建模）。
#
# 契约来源：calendar-adapter-contract.md §2、§2.1、§3、§4、§4.1、§5.1、§5.2、§6；
# commitments-calendar-integration.md §7.3、§9。
#
# 验证状态声明（提案 §9 第 6 条 / M6.4 门禁口径）：
# - 本卡尚未连接真实 Microsoft 租户/账户做真机 round-trip，产品面须标「实验/未验证」
#   （VERIFICATION_STATUS = "experimental_unverified"），真机验证归 M6.4-WP1（#86）。
#
# 反蔓延硬护栏（§2.1）：
# - 本类严格实现 ReadOnlyCalendarAdapter 五操作 + Graph Change Notifications 订阅生命周期
#   （通知可能只带资源 ID，漏通知靠 delta 对账收敛）+ 只读条件写前提探测
#   （check_conditional_write_precondition 仅发 GET 核对 @odata.etag/changeKey）；
# - 绝不暴露 create_resource / update_resource / put_full_resource / delete_resource /
#   sync_bidirectional，绝不向服务端发送任何创建、修改或删除 Event/Task 的写请求。
#
# 核心语义（§5.1 / §7.3）：
# - `calendarView/delta` 绑定具体日历与时间窗：cursor_scope 由 mailbox + calendarId +
#   [window_start, window_end] 唯一确定；时间窗变化即新作用域，旧 deltaLink 自动失效重建；
# - 强制携带 `Prefer: IdType="ImmutableId"` 请求并保存不可变 ID 与 account/mailbox 作用域；
# - 系列（seriesMaster）/ 展开场次（occurrence）/ 单次例外（exception）按复合键独立成行，
#   绝不按 iCalUId 归并；例外以 originalStart 锚定原开始键；
# - To Do（todoTaskList / todoTask）与日历 Event 独立建模（kind="todo", busy=nil, uid=nil），
#   任务时间块须另建 Event/WorkSession 显式关联，To Do 完成绝不自动关闭关联 Commitment；
# - 完整保留结构化 recurrence、@odata.etag/changeKey、原始 reminder 与 extensions 于 RawSnapshot。
#
# 安全边界：
# - CWE-319：base_url 仅允许非空主机 https 或回环 http（localhost/127.0.0.1/::1），禁止
#   userinfo、query/fragment 与全集 C0/DEL 控制字节；notification_url 强制非空主机 https 且禁 userinfo；
# - 跨源 SSRF 与路径越界防护：所有 @odata.nextLink / @odata.deltaLink / cursor.value 强制校验
#   与 base_url 严格同源、无控制/空白字符、路径归属 base_url 前缀与当前集合；路径段禁 "."/".."；
# - OpenSSL::SSL::Error / URI::Error 与 token_provider 异常统一转为 UnknownSyncError，不逃逸 SyncEngine。
module Sebas
  module Orchestration
    module Calendar
      # Microsoft Graph 适配器验证状态（真机 round-trip 前恒标实验/未验证）
      # Microsoft Graph 适配器验证状态（单一事实源见 verification.cr）：
      # L4 真机 round-trip 已成立且无已登记缺口（m6-gate §3 脚注 (2)）。
      MICROSOFT_GRAPH_VERIFICATION_STATUS = Verification::VERIFIED_L4

      # Graph 变更订阅（subscription）描述符（第 6 类变更订阅元数据，§3）
      record GraphSubscription,
        subscription_id : String,
        resource : String,
        expiration : String,
        client_state : String? = nil

      # Graph Change Notification 解析结果（§7.3：通知可能仅带资源 ID，不代完整变更日志）
      record GraphChangeNotification,
        subscription_id : String,
        change_type : String,
        resource : String,
        resource_id : String? = nil,
        client_state : String? = nil,
        expiration : String? = nil

      # 只读条件写前提快照（§7.3：未来 M7 写回须以最新资源为基础做字段级 diff，
      # 仅以 @odata.etag / changeKey 作条件写版本，绝不把 deltaLink 当写版本）
      record GraphWritePreconditionSnapshot,
        resource_id : String,
        etag : String?,
        change_key : String?,
        remote_updated_at : String?,
        raw_resource : ::JSON::Any

      # 从已落库 RawSnapshot JSON 还原的结构化扩展（验证 recurrence / reminder / extensions 无损）
      record GraphRawExtensions,
        recurrence : ::JSON::Any?,
        is_reminder_on : Bool?,
        reminder_minutes : Int64?,
        reminder_date_time : ::JSON::Any?,
        extensions : ::JSON::Any?,
        show_as : String?,
        status : String?

      # Microsoft Graph REST API v1.0 只读适配器
      class MicrosoftGraphAdapter < ReadOnlyCalendarAdapter
        DEFAULT_BASE_URL      = "https://graph.microsoft.com/v1.0"
        MAX_PAGES             = 200
        DEFAULT_PAGE_SIZE     =  50
        MAX_INNER_ERROR_DEPTH =   8

        # 统一小写匹配，兼容 Graph REST v1.0 PascalCase / camelCase 错误码
        RATE_LIMIT_CODES = {
          "activitylimitreached",
          "applicationthrottled",
          "toomanyrequests",
          "throttledrequest",
          "quotaexceeded",
          "resourceexhausted",
        }

        DELTA_EXPIRED_CODES = {
          "syncstatenotfound",
          "errorinvalidsyncstatedata",
          "resyncrequired",
          "syncstateinvalid",
          "errorsyncstateinvalid",
        }

        # 常用 Microsoft Graph Windows 时区名 → IANA 时区映射（配合 TimeSemantics 处理 DST）
        WINDOWS_TO_IANA_TZ = {
          "UTC"                            => "UTC",
          "Coordinated Universal Time"     => "UTC",
          "GMT Standard Time"              => "Europe/London",
          "Greenwich Standard Time"        => "Atlantic/Reykjavik",
          "W. Europe Standard Time"        => "Europe/Berlin",
          "Romance Standard Time"          => "Europe/Paris",
          "Central Europe Standard Time"   => "Europe/Budapest",
          "Central European Standard Time" => "Europe/Warsaw",
          "E. Europe Standard Time"        => "Europe/Chisinau",
          "FLE Standard Time"              => "Europe/Kyiv",
          "GTB Standard Time"              => "Europe/Bucharest",
          "Russian Standard Time"          => "Europe/Moscow",
          "Turkey Standard Time"           => "Europe/Istanbul",
          "Eastern Standard Time"          => "America/New_York",
          "Central Standard Time"          => "America/Chicago",
          "Mountain Standard Time"         => "America/Denver",
          "US Mountain Standard Time"      => "America/Phoenix",
          "Pacific Standard Time"          => "America/Los_Angeles",
          "Alaskan Standard Time"          => "America/Anchorage",
          "Hawaiian Standard Time"         => "Pacific/Honolulu",
          "Atlantic Standard Time"         => "America/Halifax",
          "E. South America Standard Time" => "America/Sao_Paulo",
          "Argentina Standard Time"        => "America/Buenos_Aires",
          "SA Pacific Standard Time"       => "America/Bogota",
          "China Standard Time"            => "Asia/Shanghai",
          "Taipei Standard Time"           => "Asia/Taipei",
          "Tokyo Standard Time"            => "Asia/Tokyo",
          "Korea Standard Time"            => "Asia/Seoul",
          "Singapore Standard Time"        => "Asia/Singapore",
          "SE Asia Standard Time"          => "Asia/Bangkok",
          "India Standard Time"            => "Asia/Kolkata",
          "Arabian Standard Time"          => "Asia/Dubai",
          "Israel Standard Time"           => "Asia/Jerusalem",
          "AUS Eastern Standard Time"      => "Australia/Sydney",
          "New Zealand Standard Time"      => "Pacific/Auckland",
        }

        getter base_url : String
        getter mailbox : String

        @base_scheme : String
        @base_host : String
        @base_port : Int32
        @base_path_prefix : String
        @transport : HttpTransport
        @bearer_token : String?
        @token_provider : (-> String)?
        @include_todo : Bool

        def initialize(base_url : String = DEFAULT_BASE_URL,
                       mailbox : String = "me",
                       bearer_token : String? = nil,
                       token_provider : (-> String)? = nil,
                       include_todo : Bool = true,
                       transport : HttpTransport? = nil)
          @base_url = base_url.rstrip('/')
          @mailbox = validate_path_segment!(mailbox, "Microsoft Graph mailbox")
          scheme, host, port, path_prefix = validate_base_url!(@base_url)
          @base_scheme = scheme
          @base_host = host
          @base_port = port
          @base_path_prefix = path_prefix
          @bearer_token = bearer_token
          @token_provider = token_provider
          @include_todo = include_todo
          @transport = transport || LiveHttpTransport.new
        end

        def provider : String
          "microsoft"
        end

        def verification_status : String
          MICROSOFT_GRAPH_VERIFICATION_STATUS
        end

        # 权威 calendarView/delta 时间窗作用域构造（§5.1 / #83 验收①）：
        # 绑定 mailbox + calendar_id + [window_start, window_end]；任一端变化即生成新
        # cursor_scope，驱动 SyncEngine 清除旧 deltaLink 并对新窗口全量重建。
        def calendar_view_scope(calendar_id : String, window_start : String, window_end : String) : SyncScope
          cid = validate_path_segment!(calendar_id, "calendar_id")
          start_utc, end_utc = parse_validated_window!(window_start, window_end)
          s_iso = start_utc.to_rfc3339
          e_iso = end_utc.to_rfc3339
          SyncScope.new(
            cursor_scope: "graph:#{@mailbox}:calendar:#{cid}:#{s_iso}..#{e_iso}",
            window_start: s_iso,
            window_end: e_iso
          )
        end

        # To Do 清单同步作用域构造（与日历时间窗分离）
        def todo_list_scope(list_id : String) : SyncScope
          lid = validate_path_segment!(list_id, "todo list_id")
          SyncScope.new(cursor_scope: "graph:#{@mailbox}:todo:#{lid}")
        end

        # 枚举账户/邮箱下的日历（calendars）与 To Do 清单（todo/lists），独立建模
        def list_collections(account_id : String) : Array(CollectionDescriptor)
          collections = [] of CollectionDescriptor
          cal_prefix = "#{mailbox_path_prefix}/calendars"
          list_all_pages("#{mailbox_prefix}/calendars", cal_prefix, "list_collections(calendars)") do |entry|
            if desc = parse_calendar_collection(account_id, entry)
              collections << desc
            end
          end
          if @include_todo
            todo_prefix = "#{mailbox_path_prefix}/todo/lists"
            list_all_pages("#{mailbox_prefix}/todo/lists", todo_prefix, "list_collections(todoLists)") do |entry|
              if desc = parse_todo_list_collection(account_id, entry)
                collections << desc
              end
            end
          end
          collections
        end

        # 集合能力探测（严格对齐 calendar-adapter-contract.md §4 Microsoft Graph 列，零空格三值）
        def probe_capabilities(collection : CollectionDescriptor) : CapabilityMatrix
          cid = validate_path_segment!(collection.collection_id, "collection_id")
          if collection.collection_type == "todo_list"
            url = "#{mailbox_prefix}/todo/lists/#{::URI.encode_path_segment(cid)}"
            resp = send_json("GET", url, nil, graph_prefer_headers)
            ensure_ok!(resp, "probe_capabilities(todo_list)", allow_cursor_expired: false)
            payload = parse_json_object!(resp.body, "probe_capabilities(todo_list)")
            is_owner = payload["isOwner"]?.try(&.as_bool?)
            is_shared = payload["isShared"]?.try(&.as_bool?)
            writable = (is_owner == true) || (is_owner.nil? && is_shared != true)
            return build_todo_capability_matrix(writable)
          end

          url = "#{mailbox_prefix}/calendars/#{::URI.encode_path_segment(cid)}"
          resp = send_json("GET", url, nil, graph_prefer_headers)
          ensure_ok!(resp, "probe_capabilities(calendar)", allow_cursor_expired: false)
          payload = parse_json_object!(resp.body, "probe_capabilities(calendar)")
          can_edit = payload["canEdit"]?.try(&.as_bool?) == true
          build_calendar_capability_matrix(can_edit)
        end

        # 全量/时间窗分页拉取：
        # - 日历集合：强制绑定时间窗（GET /calendars/{id}/calendarView/delta?startDateTime=...&endDateTime=...）；
        # - To Do 清单：拉取独立任务资源（GET /todo/lists/{id}/tasks/delta）；
        # - 仅在无 @odata.nextLink 末页才返回同源+同集合路径校验后的 final_cursor（graph_delta_link），
        #   中间页强制 final_cursor = nil，保证分页中断绝不前推 deltaLink。
        def fetch_page(collection : CollectionDescriptor, scope : SyncScope,
                       page_token : String? = nil) : PageResult
          if collection.collection_type == "todo_list"
            return fetch_todo_page(collection, scope, page_token)
          end
          fetch_calendar_view_page(collection, scope, page_token)
        end

        # 增量拉取（遵循已保存的同源同集合 @odata.deltaLink 或翻页 @odata.nextLink）：
        # - 410 Gone 或 SyncStateNotFound/ErrorInvalidSyncStateData/ResyncRequired（大小写不敏感、
        #   含多层 innerError）抛 CursorExpiredError；
        # - `@removed` 项映射为 DeltaChange.delete(id)；
        # - 中间页强制 next_cursor = nil，末页才返回新 graph_delta_link。
        def fetch_delta(collection : CollectionDescriptor, cursor : SyncCursor,
                        page_token : String? = nil) : DeltaResult
          expected_prefix = collection_delta_path_prefix(collection)
          raw_cursor = cursor.value.strip
          if raw_cursor.empty?
            raise CursorExpiredError.new("Microsoft Graph deltaLink 不能为空", "empty_delta_link")
          end
          trimmed_token = page_token.try(&.strip)
          target_url = (trimmed_token && !trimmed_token.empty?) ? trimmed_token : raw_cursor
          validate_same_origin_link!(target_url, "deltaLink/nextLink", expected_prefix)

          resp = send_json("GET", target_url, nil, graph_prefer_headers)
          ensure_ok!(resp, "fetch_delta", allow_cursor_expired: true)
          payload = parse_json_object!(resp.body, "fetch_delta")

          changes = [] of DeltaChange
          errors = [] of ItemSyncError
          if raw_items = payload["value"]?.try(&.as_a?)
            raw_items.each do |entry|
              if entry.as_h?.nil?
                errors << ItemSyncError.new(nil, "invalid_resource_entry", "Graph delta value 包含非对象元素")
                next
              end
              if removed_entry?(entry)
                if rid = extract_non_empty_string(entry["id"]?)
                  changes << DeltaChange.delete(rid)
                else
                  errors << ItemSyncError.new(nil, "missing_resource_id", "Graph @removed 项缺少 id")
                end
              else
                drafts = [] of MirrorResourceDraft
                parse_collection_item(entry, collection, drafts, errors)
                drafts.each { |draft| changes << DeltaChange.upsert(draft) }
              end
            end
          end

          next_link = extract_validated_odata_link(payload, "@odata.nextLink", expected_prefix)
          next_cursor = if next_link.nil?
                          if delta_link = extract_validated_odata_link(payload, "@odata.deltaLink", expected_prefix)
                            SyncCursor.new("graph_delta_link", delta_link, cursor.scope)
                          end
                        end

          DeltaResult.new(
            changes: changes,
            next_page_token: next_link,
            next_cursor: next_cursor,
            item_errors: errors
          )
        end

        # ---- Change Notifications 变更通知与订阅过期重建（§3 第 6 类 / §7.3）----

        # 解析 Graph Webhook 变更通知（value[] 可能只含 resource ID；前置 clientState 常量时间校验防伪造）
        def self.parse_change_notifications(body : String,
                                            expected_client_state : String? = nil) : Array(GraphChangeNotification)
          trimmed = body.strip
          raise UnknownSyncError.new("Graph 变更通知体为空", "invalid_notification") if trimmed.empty?
          parsed_hash = ::JSON.parse(trimmed).as_h?
          raise UnknownSyncError.new("Graph 变更通知体非 JSON 对象", "invalid_notification") if parsed_hash.nil?
          arr = parsed_hash["value"]?.try(&.as_a?)
          raise UnknownSyncError.new("Graph 变更通知体缺少 value 数组", "invalid_notification") if arr.nil?

          notifications = [] of GraphChangeNotification
          arr.each do |entry|
            if notif = parse_notification_entry(entry, expected_client_state)
              notifications << notif
            end
          end
          notifications
        rescue ex : ::JSON::ParseException
          raise UnknownSyncError.new("Graph 变更通知 JSON 解析失败：#{ex.message}", "invalid_notification")
        end

        private def self.parse_notification_entry(entry : ::JSON::Any,
                                                  expected_client_state : String?) : GraphChangeNotification?
          hash = entry.as_h?
          return if hash.nil?
          raw_client_state = hash["clientState"]?.try(&.as_s?)
          if expected = expected_client_state
            if raw_client_state.nil? || !::Crypto::Subtle.constant_time_compare(raw_client_state, expected)
              raise UnknownSyncError.new("Graph 变更通知 clientState 不匹配，拒绝伪造通知", "client_state_mismatch")
            end
          end
          sub_id = extract_str(hash["subscriptionId"]?)
          resource = extract_str(hash["resource"]?)
          change_type = (extract_str(hash["changeType"]?) || "").downcase
          return if sub_id.nil? || resource.nil? || change_type.empty?

          res_id = hash["resourceData"]?.try(&.as_h?).try { |res_data| extract_str(res_data["id"]?) }
          GraphChangeNotification.new(
            subscription_id: sub_id,
            change_type: change_type,
            resource: resource,
            resource_id: res_id,
            client_state: raw_client_state,
            expiration: extract_str(hash["subscriptionExpirationDateTime"]?)
          )
        end

        # 注册变更订阅（POST /subscriptions；只订阅通知，绝不写事件/任务）
        def register_subscription(collection : CollectionDescriptor,
                                  notification_url : String,
                                  expiration_at : Time,
                                  change_type : String = "created,updated,deleted",
                                  client_state : String? = nil) : GraphSubscription
          validate_notification_url!(notification_url)
          resource = subscription_resource_path(collection)
          req_body = ::JSON.build do |json|
            json.object do
              json.field "changeType", change_type
              json.field "notificationUrl", notification_url
              json.field "resource", resource
              json.field "expirationDateTime", expiration_at.to_utc.to_rfc3339
              if state = client_state
                json.field "clientState", state unless state.empty?
              end
            end
          end

          resp = send_json("POST", "#{@base_url}/subscriptions", req_body, graph_prefer_headers)
          ensure_ok!(resp, "register_subscription", allow_cursor_expired: false)
          payload = parse_json_object!(resp.body, "register_subscription")

          sub_id = extract_non_empty_string(payload["id"]?)
          resp_resource = extract_non_empty_string(payload["resource"]?) || resource
          exp = normalize_rfc3339(payload["expirationDateTime"]?)
          if sub_id.nil? || exp.nil?
            raise UnknownSyncError.new("Graph subscriptions 响应缺少有效 id/expirationDateTime", "invalid_subscription_response")
          end
          GraphSubscription.new(
            subscription_id: sub_id,
            resource: resp_resource,
            expiration: exp,
            client_state: client_state
          )
        end

        # 删除订阅（DELETE /subscriptions/{id}；404 视为已过期返回 false）
        def delete_subscription(subscription_id : String) : Bool
          sid = subscription_id.strip
          return false if sid.empty?
          validate_path_segment!(sid, "subscription_id")
          url = "#{@base_url}/subscriptions/#{::URI.encode_path_segment(sid)}"
          resp = send_json("DELETE", url, nil)
          return false if resp.status_code == 404
          ensure_ok!(resp, "delete_subscription", allow_cursor_expired: false)
          true
        end

        # 过期检查与订阅重建（§7.3）：仅更新第 6 类 watch 列，绝不触碰第 5 类 graph_delta_link 游标
        def renew_subscription_if_needed(store : ::Sebas::Platform::Store::Store,
                                         collection : CollectionDescriptor,
                                         notification_url : String,
                                         now : Time = Time.utc,
                                         ttl : Time::Span = 2.days,
                                         client_state : String? = nil) : GraphSubscription?
          raise ArgumentError.new("subscription ttl 必须大于 0") unless ttl > Time::Span.zero
          row = store.external_collection(collection.provider, collection.account_id, collection.collection_id)
          return unless subscription_renewal_required?(row, now)

          if old_id = row.watch_id
            unless old_id.strip.empty?
              begin
                delete_subscription(old_id)
              rescue UnknownSyncError
                # 旧订阅可能已自然过期或被服务端回收，不阻塞新订阅重建
              end
            end
          end

          sub = register_subscription(collection, notification_url, now + ttl, client_state: client_state)
          store.set_collection_watch!(
            collection.provider, collection.account_id, collection.collection_id,
            sub.subscription_id, sub.resource, sub.expiration
          )
          sub
        end

        # ---- 条件写前提只读探测（§2.1 / §7.3：只探测不写，仅认 @odata.etag / changeKey）----
        #
        # 说明：Microsoft Graph 真实响应的 @odata.etag 为基于 changeKey 的弱 ETag（如 W/"CQAA..."）。
        # 遵循 RFC 9110 §13.1.1：仅对强 ETag 发送 If-Match 头；对 Graph 弱 @odata.etag 采用
        # 只读 GET 后精确字符串比对（同时支持 changeKey 独立或联合校验），绝不把 deltaLink 当写版本。
        def check_conditional_write_precondition(collection : CollectionDescriptor,
                                                 resource_id : String,
                                                 expected_etag : String? = nil,
                                                 expected_change_key : String? = nil) : GraphWritePreconditionSnapshot
          rid, exp_etag, exp_ck = validate_write_precondition_args!(collection, resource_id, expected_etag, expected_change_key)
          url = single_resource_url(collection, rid)
          extra = graph_prefer_headers
          extra["If-Match"] = exp_etag if exp_etag && !weak_etag?(exp_etag)

          resp = send_json("GET", url, nil, extra)
          if resp.status_code == 404 || resp.status_code == 410
            raise ConflictError.new("Graph 资源 #{rid} 已不存在（HTTP #{resp.status_code}），拒绝覆盖", "resource_deleted")
          end
          ensure_ok!(resp, "check_conditional_write_precondition", allow_cursor_expired: false)
          payload = parse_json_object!(resp.body, "check_conditional_write_precondition")

          actual_etag = extract_non_empty_string(payload["@odata.etag"]?) || normalize_header_etag(resp.header("ETag"))
          actual_ck = extract_non_empty_string(payload["changeKey"]?)
          verify_precondition_versions!(exp_etag, actual_etag, exp_ck, actual_ck)

          GraphWritePreconditionSnapshot.new(
            resource_id: extract_non_empty_string(payload["id"]?) || rid,
            etag: actual_etag,
            change_key: actual_ck,
            remote_updated_at: extract_non_empty_string(payload["lastModifiedDateTime"]?),
            raw_resource: payload
          )
        end

        # 从已落库 RawSnapshot JSON 还原结构化 recurrence、原始 reminder 与 extensions
        def self.extract_raw_extensions(raw_json : String) : GraphRawExtensions
          parsed = ::JSON.parse(raw_json)
          hash = parsed.as_h?
          raise UnknownSyncError.new("Graph RawSnapshot 载荷非 JSON 对象", "invalid_raw_json") if hash.nil?
          GraphRawExtensions.new(
            recurrence: hash["recurrence"]?,
            is_reminder_on: hash["isReminderOn"]?.try(&.as_bool?),
            reminder_minutes: hash["reminderMinutesBeforeStart"]?.try(&.as_i64?),
            reminder_date_time: hash["reminderDateTime"]?,
            extensions: hash["extensions"]?,
            show_as: hash["showAs"]?.try(&.as_s?),
            status: hash["status"]?.try(&.as_s?)
          )
        rescue ex : ::JSON::ParseException
          raise UnknownSyncError.new("Graph RawSnapshot JSON 解析失败：#{ex.message}", "invalid_raw_json")
        end

        # ---- 内部拉取路径 ----

        private def fetch_calendar_view_page(collection : CollectionDescriptor, scope : SyncScope,
                                             page_token : String?) : PageResult
          expected_prefix = collection_delta_path_prefix(collection)
          trimmed_token = page_token.try(&.strip)
          url = if trimmed_token && !trimmed_token.empty?
                  validate_same_origin_link!(trimmed_token, "nextLink", expected_prefix)
                  trimmed_token
                else
                  build_calendar_view_delta_url(collection.collection_id, scope)
                end

          resp = send_json("GET", url, nil, calendar_view_prefer_headers)
          ensure_ok!(resp, "fetch_page(calendarView/delta)", allow_cursor_expired: false)
          payload = parse_json_object!(resp.body, "fetch_page(calendarView/delta)")

          items = [] of MirrorResourceDraft
          errors = [] of ItemSyncError
          if raw_items = payload["value"]?.try(&.as_a?)
            raw_items.each do |entry|
              if entry.as_h?.nil?
                errors << ItemSyncError.new(nil, "invalid_resource_entry", "Graph calendarView value 包含非对象元素")
                next
              end
              next if removed_entry?(entry)
              parse_event_draft(entry, collection, items, errors)
            end
          end

          next_link = extract_validated_odata_link(payload, "@odata.nextLink", expected_prefix)
          final_cursor = if next_link.nil?
                           if delta_link = extract_validated_odata_link(payload, "@odata.deltaLink", expected_prefix)
                             SyncCursor.new("graph_delta_link", delta_link, scope.cursor_scope)
                           end
                         end

          PageResult.new(
            items: items,
            next_page_token: next_link,
            final_cursor: final_cursor,
            item_errors: errors
          )
        end

        private def fetch_todo_page(collection : CollectionDescriptor, scope : SyncScope,
                                    page_token : String?) : PageResult
          expected_prefix = collection_delta_path_prefix(collection)
          trimmed_token = page_token.try(&.strip)
          url = if trimmed_token && !trimmed_token.empty?
                  validate_same_origin_link!(trimmed_token, "nextLink", expected_prefix)
                  trimmed_token
                else
                  build_todo_delta_url(collection.collection_id)
                end

          resp = send_json("GET", url, nil, graph_prefer_headers)
          ensure_ok!(resp, "fetch_page(todo/tasks/delta)", allow_cursor_expired: false)
          payload = parse_json_object!(resp.body, "fetch_page(todo/tasks/delta)")

          items = [] of MirrorResourceDraft
          errors = [] of ItemSyncError
          if raw_items = payload["value"]?.try(&.as_a?)
            raw_items.each do |entry|
              if entry.as_h?.nil?
                errors << ItemSyncError.new(nil, "invalid_resource_entry", "Graph todo tasks value 包含非对象元素")
                next
              end
              next if removed_entry?(entry)
              parse_todo_draft(entry, items, errors)
            end
          end

          next_link = extract_validated_odata_link(payload, "@odata.nextLink", expected_prefix)
          final_cursor = if next_link.nil?
                           if delta_link = extract_validated_odata_link(payload, "@odata.deltaLink", expected_prefix)
                             SyncCursor.new("graph_delta_link", delta_link, scope.cursor_scope)
                           end
                         end

          PageResult.new(
            items: items,
            next_page_token: next_link,
            final_cursor: final_cursor,
            item_errors: errors
          )
        end

        private def parse_collection_item(entry : ::JSON::Any, collection : CollectionDescriptor,
                                          items : Array(MirrorResourceDraft),
                                          errors : Array(ItemSyncError)) : Nil
          if collection.collection_type == "todo_list"
            parse_todo_draft(entry, items, errors)
          else
            parse_event_draft(entry, collection, items, errors)
          end
        end

        # ---- Event 解析（Immutable ID + seriesMaster/occurrence/exception 独立身份 + 时间保真）----

        private def parse_event_draft(entry : ::JSON::Any, collection : CollectionDescriptor,
                                      items : Array(MirrorResourceDraft),
                                      errors : Array(ItemSyncError)) : Nil
          event_id = extract_non_empty_string(entry["id"]?)
          if event_id.nil?
            errors << ItemSyncError.new(nil, "missing_resource_id", "Graph Event 缺少 Immutable id 字段")
            return
          end

          event_type = (extract_non_empty_string(entry["type"]?) || "singleInstance").downcase
          series_master_id = extract_non_empty_string(entry["seriesMasterId"]?)
          recurrence_hash = entry["recurrence"]?.try(&.as_h?)

          series_id, original_key = resolve_event_recurrence_identity(
            event_id, event_type, series_master_id, recurrence_hash, entry, errors
          )
          return if original_key.nil?

          time_fields = parse_event_times(entry, collection.default_tz)
          cancelled = (entry["isCancelled"]?.try(&.as_bool?) == true)
          show_as = (extract_non_empty_string(entry["showAs"]?) || "").downcase
          busy = !cancelled && show_as != "free"

          instance = MirrorInstanceDraft.new(
            original_recurrence_key: original_key,
            uid: extract_non_empty_string(entry["iCalUId"]?),
            series_id: series_id,
            kind: "event",
            busy: busy,
            all_day: time_fields[:all_day],
            start_at: time_fields[:start_at],
            end_at: time_fields[:end_at],
            wall_start: time_fields[:wall_start],
            wall_end: time_fields[:wall_end],
            wall_tz: time_fields[:wall_tz],
            todo_state: nil,
            ambiguous_local_time: time_fields[:ambiguous]
          )

          raw = preserve_raw("application/json; charset=utf-8", entry.to_json)
          items << MirrorResourceDraft.new(
            resource_id: event_id,
            raw: raw,
            instances: [instance],
            resource_href: extract_non_empty_string(entry["@odata.id"]?) || extract_non_empty_string(entry["webLink"]?),
            etag: extract_non_empty_string(entry["@odata.etag"]?),
            change_key: extract_non_empty_string(entry["changeKey"]?),
            sequence: nil,
            remote_updated_at: extract_non_empty_string(entry["lastModifiedDateTime"]?)
          )
        rescue ex : Exception
          errors << ItemSyncError.new(extract_non_empty_string(entry["id"]?), "invalid_event", "Graph Event 解析失败：#{ex.message}")
        end

        private def resolve_event_recurrence_identity(event_id : String,
                                                      event_type : String,
                                                      series_master_id : String?,
                                                      recurrence_hash : Hash(String, ::JSON::Any)?,
                                                      entry : ::JSON::Any,
                                                      errors : Array(ItemSyncError)) : Tuple(String?, String?)
          if event_type == "exception" || event_type == "occurrence" || !series_master_id.nil?
            if series_master_id.nil?
              errors << ItemSyncError.new(event_id, "missing_series_master_id",
                "Graph 重复实例 #{event_id}（type=#{event_type}）缺少 seriesMasterId")
              return {nil, nil}
            end
            key = extract_original_start_key(entry, allow_start_fallback: event_type == "occurrence")
            if key.nil?
              errors << ItemSyncError.new(event_id, "missing_original_start",
                "Graph 重复例外 #{event_id} 缺少 originalStart，拒绝覆盖系列")
              return {nil, nil}
            end
            return {series_master_id, key}
          end

          if event_type == "seriesmaster" || !recurrence_hash.nil?
            return {event_id, ""}
          end
          {nil, ""}
        end

        # ---- To Do Task 解析（独立资源建模：kind="todo", busy=nil, uid=nil，不自动关 Commitment）----

        private def parse_todo_draft(entry : ::JSON::Any,
                                     items : Array(MirrorResourceDraft),
                                     errors : Array(ItemSyncError)) : Nil
          task_id = extract_non_empty_string(entry["id"]?)
          if task_id.nil?
            errors << ItemSyncError.new(nil, "missing_resource_id", "Graph To Do Task 缺少 id 字段")
            return
          end

          due_res = parse_graph_dtz(entry["dueDateTime"]?)
          start_res = parse_graph_dtz(entry["startDateTime"]?)
          effective_start = start_res[:instant] || due_res[:instant]
          effective_wall_start = start_res[:wall] || due_res[:wall]
          effective_wall_tz = start_res[:tz] || due_res[:tz]
          ambiguous = start_res[:ambiguous] || due_res[:ambiguous]

          instance = MirrorInstanceDraft.new(
            original_recurrence_key: "",
            uid: nil,
            series_id: nil,
            kind: "todo",
            busy: nil,
            all_day: false,
            start_at: effective_start,
            end_at: due_res[:instant],
            wall_start: effective_wall_start,
            wall_end: due_res[:wall],
            wall_tz: effective_wall_tz,
            todo_state: normalize_todo_state(extract_non_empty_string(entry["status"]?)),
            ambiguous_local_time: ambiguous
          )

          raw = preserve_raw("application/json; charset=utf-8", entry.to_json)
          items << MirrorResourceDraft.new(
            resource_id: task_id,
            raw: raw,
            instances: [instance],
            resource_href: extract_non_empty_string(entry["@odata.id"]?),
            etag: extract_non_empty_string(entry["@odata.etag"]?),
            change_key: extract_non_empty_string(entry["changeKey"]?),
            sequence: nil,
            remote_updated_at: extract_non_empty_string(entry["lastModifiedDateTime"]?)
          )
        rescue ex : Exception
          errors << ItemSyncError.new(extract_non_empty_string(entry["id"]?), "invalid_todo_task", "Graph To Do Task 解析失败：#{ex.message}")
        end

        private def normalize_todo_state(raw : String?) : String
          case raw.try(&.downcase)
          when "completed"       then "completed"
          when "inprogress"      then "in_progress"
          when "waitingonothers" then "waiting_on_others"
          when "deferred"        then "deferred"
          else                        "not_started"
          end
        end

        # ---- 时间语义解析（全天不绑时区 + Windows/IANA 时区验证 + DST 缺口/重复）----

        private def parse_event_times(entry : ::JSON::Any, default_tz : String?)
          start_hash = entry["start"]?.try(&.as_h?)
          end_hash = entry["end"]?.try(&.as_h?)
          return empty_time_fields if start_hash.nil?

          # 1. 全天事件（isAllDay: true → 提取纯 YYYY-MM-DD，不绑时区，非法日期显式报错）
          if entry["isAllDay"]?.try(&.as_bool?) == true
            raw_start = extract_non_empty_string(start_hash["dateTime"]?)
            raise ArgumentError.new("全天事件缺少 start.dateTime") if raw_start.nil?
            start_date = extract_iso_date_prefix!(raw_start)
            raw_end = end_hash.try { |obj| extract_non_empty_string(obj["dateTime"]?) }
            end_date = raw_end ? extract_iso_date_prefix!(raw_end) : nil
            return {
              all_day:    true,
              start_at:   nil.as(String?),
              end_at:     nil.as(String?),
              wall_start: start_date.as(String?),
              wall_end:   end_date.as(String?),
              wall_tz:    nil.as(String?),
              ambiguous:  false,
            }
          end

          # 2. 普通时刻 / 墙钟时刻（dateTimeTimeZone）
          s_res = parse_graph_dtz(entry["start"]?, default_tz)
          e_res = parse_graph_dtz(entry["end"]?, s_res[:tz] || default_tz)
          {
            all_day:    false,
            start_at:   s_res[:instant],
            end_at:     e_res[:instant],
            wall_start: s_res[:wall],
            wall_end:   e_res[:wall],
            wall_tz:    s_res[:tz],
            ambiguous:  s_res[:ambiguous] || e_res[:ambiguous],
          }
        end

        private def parse_graph_dtz(node : ::JSON::Any?, fallback_tz : String? = nil)
          hash = node.try(&.as_h?)
          return empty_dtz if hash.nil?
          raw_dt = extract_non_empty_string(hash["dateTime"]?)
          return empty_dtz if raw_dt.nil?
          raw_tz = extract_non_empty_string(hash["timeZone"]?) || normalized_tz(fallback_tz)
          resolve_graph_datetime(raw_dt, raw_tz)
        end

        private def empty_dtz
          {instant: nil.as(String?), wall: nil.as(String?), tz: nil.as(String?), ambiguous: false}
        end

        private def empty_time_fields
          {
            all_day:    false,
            start_at:   nil.as(String?),
            end_at:     nil.as(String?),
            wall_start: nil.as(String?),
            wall_end:   nil.as(String?),
            wall_tz:    nil.as(String?),
            ambiguous:  false,
          }
        end

        # 解析 Graph dateTime：仅当可映射到合法可加载 IANA 时区时落 wall_tz；
        # 未知 Windows 时区名不污染 wall_tz（落 nil，原始时区名已无损留存于 RawSnapshot）。
        private def resolve_graph_datetime(raw : String, tz_name : String?)
          iana_tz = resolve_valid_iana_tz(tz_name)
          if has_explicit_offset?(raw)
            parsed = ::Time.parse_rfc3339(raw)
            instant = parsed.to_utc.to_rfc3339
            if iana_tz && (loc = load_location(iana_tz))
              local_time = parsed.in(loc)
              wall = local_time.to_s("%Y-%m-%dT%H:%M:%S")
              lw = ::Sebas::Platform::TimeSemantics::LocalWall.new(
                local_time.year, local_time.month, local_time.day,
                local_time.hour, local_time.minute, local_time.second
              )
              resolution = ::Sebas::Platform::TimeSemantics.resolve_wall(lw, loc)
              return {instant: instant.as(String?), wall: wall.as(String?), tz: iana_tz.as(String?), ambiguous: resolution.ambiguous?}
            end
            return {instant: instant.as(String?), wall: nil.as(String?), tz: nil.as(String?), ambiguous: false}
          end

          lw = parse_naive_wall!(raw)
          wall_str = format_local_wall(lw)
          if iana_tz && (loc = load_location(iana_tz))
            resolution = ::Sebas::Platform::TimeSemantics.resolve_wall(lw, loc)
            if resolution.gap?
              return {instant: nil.as(String?), wall: wall_str.as(String?), tz: iana_tz.as(String?), ambiguous: true}
            end
            primary = resolution.primary
            instant = primary ? primary.to_utc.to_rfc3339 : nil
            return {instant: instant.as(String?), wall: wall_str.as(String?), tz: iana_tz.as(String?), ambiguous: resolution.ambiguous?}
          end
          {instant: nil.as(String?), wall: wall_str.as(String?), tz: nil.as(String?), ambiguous: false}
        end

        private def resolve_valid_iana_tz(raw_tz : String?) : String?
          mapped = map_to_iana_tz(raw_tz)
          return if mapped.nil?
          load_location(mapped) ? mapped : nil
        end

        private def map_to_iana_tz(raw_tz : String?) : String?
          tz = normalized_tz(raw_tz)
          return if tz.nil?
          WINDOWS_TO_IANA_TZ[tz]? || tz
        end

        private def normalized_tz(raw : String?) : String?
          trimmed = raw.try(&.strip)
          (trimmed.nil? || trimmed.empty?) ? nil : trimmed
        end

        private def load_location(tz_name : String) : ::Time::Location?
          trimmed = tz_name.strip
          return if trimmed.empty?
          ::Time::Location.load(trimmed)
        rescue ::Time::Location::InvalidLocationNameError | ::Time::Location::InvalidTimezoneOffsetError | ::Time::Location::InvalidTZDataError
          nil
        end

        private def has_explicit_offset?(raw : String) : Bool
          raw.ends_with?('Z') || raw.ends_with?('z') || !!(raw =~ /[+-]\d{2}:\d{2}\z/)
        end

        private def parse_naive_wall!(raw : String) : ::Sebas::Platform::TimeSemantics::LocalWall
          match = raw.match(/\A(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?\z/)
          raise ArgumentError.new("非法本地日期时间格式：#{raw}") if match.nil?
          lw = ::Sebas::Platform::TimeSemantics::LocalWall.new(
            match[1].to_i, match[2].to_i, match[3].to_i,
            match[4].to_i, match[5].to_i, match[6]?.try(&.to_i) || 0
          )
          raise ArgumentError.new("非法日历日期时间：#{raw}") unless ::Sebas::Platform::TimeSemantics.valid_wall?(lw)
          lw
        end

        private def extract_iso_date_prefix!(raw : String) : String
          match = raw.match(/\A(\d{4})-(\d{2})-(\d{2})(?:T|\z)/)
          raise ArgumentError.new("非法全天日期格式：#{raw}") if match.nil?
          lw = ::Sebas::Platform::TimeSemantics::LocalWall.new(match[1].to_i, match[2].to_i, match[3].to_i)
          raise ArgumentError.new("非法全天日历日期：#{raw}") unless ::Sebas::Platform::TimeSemantics.valid_wall?(lw)
          "#{match[1]}-#{match[2]}-#{match[3]}"
        end

        private def format_local_wall(lw : ::Sebas::Platform::TimeSemantics::LocalWall) : String
          "%04d-%02d-%02dT%02d:%02d:%02d" % {lw.year, lw.month, lw.day, lw.hour, lw.minute, lw.second}
        end

        private def parse_validated_window!(window_start : String, window_end : String) : Tuple(Time, Time)
          start_utc = parse_window_bound!(window_start, "window_start")
          end_utc = parse_window_bound!(window_end, "window_end")
          unless start_utc < end_utc
            raise ArgumentError.new("calendarView 时间窗非法：window_start 必须早于 window_end")
          end
          {start_utc, end_utc}
        end

        private def parse_window_bound!(raw : String, name : String) : Time
          trimmed = raw.strip
          raise ArgumentError.new("#{name} 不能为空") if trimmed.empty?
          Time.parse_rfc3339(trimmed).to_utc
        rescue Time::Format::Error
          raise ArgumentError.new("#{name} 必须为合法 RFC3339 时间戳：#{raw}")
        end

        # ---- 集合 / 能力矩阵 / 元数据辅助 ----

        private def parse_calendar_collection(account_id : String, entry : ::JSON::Any) : CollectionDescriptor?
          cid = extract_non_empty_string(entry["id"]?)
          return if cid.nil?
          can_edit = entry["canEdit"]?.try(&.as_bool?) == true
          # 将 Graph Windows 时区名归一并验真为 IANA 时区，避免 SyncEngine 全天锚点退回 UTC 漂移
          iana_default_tz = resolve_valid_iana_tz(extract_non_empty_string(entry["timeZone"]?))
          CollectionDescriptor.new(
            provider: provider,
            account_id: account_id,
            collection_id: cid,
            name: extract_non_empty_string(entry["name"]?),
            collection_type: "calendar",
            access: can_edit ? "read_write" : "read_only",
            default_tz: iana_default_tz,
            declared_components: ["VEVENT"]
          )
        end

        private def parse_todo_list_collection(account_id : String, entry : ::JSON::Any) : CollectionDescriptor?
          cid = extract_non_empty_string(entry["id"]?)
          return if cid.nil?
          is_owner = entry["isOwner"]?.try(&.as_bool?)
          is_shared = entry["isShared"]?.try(&.as_bool?)
          writable = (is_owner == true) || (is_owner.nil? && is_shared != true)
          CollectionDescriptor.new(
            provider: provider,
            account_id: account_id,
            collection_id: cid,
            name: extract_non_empty_string(entry["displayName"]?),
            collection_type: "todo_list",
            access: writable ? "read_write" : "read_only",
            default_tz: nil,
            declared_components: ["VTODO"]
          )
        end

        private def build_calendar_capability_matrix(can_edit : Bool) : CapabilityMatrix
          CapabilityMatrix.new(
            vevent_read_mirror: CapabilitySupport::Supported,
            vtodo_read_mirror: CapabilitySupport::Unsupported,
            valarm_preserve: CapabilitySupport::Supported,
            recurrence_master_and_exception: CapabilitySupport::Supported,
            recurrence_lossless_cross_platform: CapabilitySupport::Unclaimed,
            incremental_cursor: CapabilitySupport::Supported,
            conditional_write_probe: can_edit ? CapabilitySupport::Supported : CapabilitySupport::Unsupported,
            server_rewrite_zero_diff: CapabilitySupport::Unclaimed,
            bidirectional_full_sync: CapabilitySupport::Unsupported,
            change_push_hint: CapabilitySupport::Supported,
            push_as_complete_changelog: CapabilitySupport::Unsupported
          )
        end

        private def build_todo_capability_matrix(writable : Bool) : CapabilityMatrix
          CapabilityMatrix.new(
            vevent_read_mirror: CapabilitySupport::Unsupported,
            vtodo_read_mirror: CapabilitySupport::Supported,
            valarm_preserve: CapabilitySupport::Supported,
            recurrence_master_and_exception: CapabilitySupport::Supported,
            recurrence_lossless_cross_platform: CapabilitySupport::Unclaimed,
            incremental_cursor: CapabilitySupport::Supported,
            conditional_write_probe: writable ? CapabilitySupport::Supported : CapabilitySupport::Unsupported,
            server_rewrite_zero_diff: CapabilitySupport::Unclaimed,
            bidirectional_full_sync: CapabilitySupport::Unsupported,
            change_push_hint: CapabilitySupport::Supported,
            push_as_complete_changelog: CapabilitySupport::Unsupported
          )
        end

        private def extract_original_start_key(entry : ::JSON::Any, allow_start_fallback : Bool) : String?
          if orig = entry["originalStart"]?
            if str = extract_non_empty_string(orig)
              return str
            end
            if hash = orig.as_h?
              if key = extract_non_empty_string(hash["dateTime"]?) || extract_non_empty_string(hash["date"]?)
                return key
              end
            end
          end
          return unless allow_start_fallback
          entry["start"]?.try(&.as_h?).try { |start_hash| extract_non_empty_string(start_hash["dateTime"]?) }
        end

        private def removed_entry?(entry : ::JSON::Any) : Bool
          !entry["@removed"]?.nil?
        end

        # ---- URL 构造、严格同源与路径前缀守卫 ----

        private def mailbox_path_segment : String
          @mailbox == "me" ? "me" : "users/#{::URI.encode_path_segment(@mailbox)}"
        end

        private def mailbox_path_prefix : String
          "#{@base_path_prefix}/#{mailbox_path_segment}"
        end

        private def mailbox_prefix : String
          "#{@base_url}/#{mailbox_path_segment}"
        end

        private def collection_delta_path_prefix(collection : CollectionDescriptor) : String
          cid = validate_path_segment!(collection.collection_id, "collection_id")
          encoded = ::URI.encode_path_segment(cid)
          if collection.collection_type == "todo_list"
            "#{mailbox_path_prefix}/todo/lists/#{encoded}/tasks"
          else
            "#{mailbox_path_prefix}/calendars/#{encoded}/calendarView"
          end
        end

        private def subscription_resource_path(collection : CollectionDescriptor) : String
          cid = validate_path_segment!(collection.collection_id, "collection_id")
          encoded = ::URI.encode_path_segment(cid)
          if collection.collection_type == "todo_list"
            "#{mailbox_path_segment}/todo/lists/#{encoded}/tasks"
          else
            "#{mailbox_path_segment}/calendars/#{encoded}/events"
          end
        end

        private def single_resource_url(collection : CollectionDescriptor, resource_id : String) : String
          cid = ::URI.encode_path_segment(validate_path_segment!(collection.collection_id, "collection_id"))
          rid = ::URI.encode_path_segment(validate_path_segment!(resource_id, "resource_id"))
          if collection.collection_type == "todo_list"
            "#{mailbox_prefix}/todo/lists/#{cid}/tasks/#{rid}"
          else
            "#{mailbox_prefix}/calendars/#{cid}/events/#{rid}"
          end
        end

        private def build_calendar_view_delta_url(calendar_id : String, scope : SyncScope) : String
          ws = scope.window_start
          we = scope.window_end
          if ws.nil? || ws.strip.empty? || we.nil? || we.strip.empty?
            raise UnknownSyncError.new(
              "Graph calendarView/delta 必须声明完整时间窗（window_start/window_end，§5.1）",
              "missing_calendar_view_window"
            )
          end
          start_utc, end_utc = begin
            parse_validated_window!(ws, we)
          rescue ex : ArgumentError
            raise UnknownSyncError.new("Graph calendarView/delta 时间窗非法：#{ex.message}", "invalid_calendar_view_window")
          end
          cid = validate_path_segment!(calendar_id, "calendar_id")
          base = "#{mailbox_prefix}/calendars/#{::URI.encode_path_segment(cid)}/calendarView/delta"
          # calendarView/delta 不接受 `$top`：Graph 明确回 400
          # （ErrorInvalidUrlQuery：change tracking 下页大小无法保证），
          # 只能通过 `Prefer: odata.maxpagesize` 请求头表达页大小，见 calendar_view_prefer_headers。
          query = ::URI::Params.build do |form|
            form.add("startDateTime", start_utc.to_rfc3339)
            form.add("endDateTime", end_utc.to_rfc3339)
          end
          "#{base}?#{query}"
        end

        # calendarView/delta 的页大小只能走 Prefer 头；不可变 ID 偏好照旧保留
        # （同一条 Prefer 头内多个偏好用逗号分隔，换行发送会让部分网关拒绝）。
        private def calendar_view_prefer_headers : Hash(String, String)
          {"Prefer" => %(IdType="ImmutableId", odata.maxpagesize=#{DEFAULT_PAGE_SIZE})}
        end

        private def build_todo_delta_url(list_id : String) : String
          lid = validate_path_segment!(list_id, "todo list_id")
          "#{mailbox_prefix}/todo/lists/#{::URI.encode_path_segment(lid)}/tasks/delta"
        end

        private def list_all_pages(start_url : String, expected_prefix : String, op : String, & : ::JSON::Any -> Nil) : Nil
          seen_links = Set(String).new
          current_url : String? = start_url
          page_count = 0

          loop do
            link = current_url
            break if link.nil? || link.empty?
            page_count += 1
            if page_count > MAX_PAGES
              raise UnknownSyncError.new("Graph #{op} 分页超出上限 #{MAX_PAGES}", "page_limit_exceeded")
            end
            resp = send_json("GET", link, nil, graph_prefer_headers)
            ensure_ok!(resp, op, allow_cursor_expired: false)
            payload = parse_json_object!(resp.body, op)
            if items = payload["value"]?.try(&.as_a?)
              items.each do |entry|
                next if entry.as_h?.nil?
                yield entry
              end
            end
            next_link = extract_validated_odata_link(payload, "@odata.nextLink", expected_prefix)
            break if next_link.nil?
            if seen_links.includes?(next_link)
              raise UnknownSyncError.new("Graph #{op} 返回重复 @odata.nextLink", "duplicate_page_token")
            end
            seen_links << next_link
            current_url = next_link
          end
        end

        private def extract_validated_odata_link(payload : ::JSON::Any, key : String,
                                                 expected_prefix : String) : String?
          raw = payload[key]?.try(&.as_s?)
          return if raw.nil?
          return if raw.strip.empty?
          validate_same_origin_link!(raw, key, expected_prefix)
          raw
        end

        # 严格校验 OData nextLink / deltaLink：
        # 1. 禁止任意 C0/DEL 控制字节及未编码空白（不静默 strip）；
        # 2. 禁止 userinfo；
        # 3. 严格与 base_url 同源（scheme/host/有效端口）；
        # 4. 路径无 "." / ".." 穿越段且严格落在当前 base_url + mailbox + 集合端点前缀下。
        private def validate_same_origin_link!(url : String, label : String, expected_prefix : String) : Nil
          if url.empty? || contains_control_or_space?(url)
            raise UnknownSyncError.new("Graph #{label} 禁止包含控制字符或未编码空白", "invalid_odata_link")
          end
          uri = ::URI.parse(url)
          if uri.user || uri.password
            raise UnknownSyncError.new("Graph #{label} 禁止内嵌 userinfo", "invalid_odata_link")
          end
          assert_same_origin_uri!(uri, label)
          assert_path_within_prefix!(uri.path, expected_prefix, label)
        rescue ex : ::URI::Error
          raise UnknownSyncError.new("Graph #{label} URL 格式非法：#{ex.message}", "invalid_odata_link")
        end

        private def assert_same_origin_uri!(uri : ::URI, label : String) : Nil
          scheme = uri.scheme.try(&.downcase) || ""
          host = uri.hostname.try(&.downcase) || ""
          port = effective_port(uri, scheme)
          unless scheme == @base_scheme && host == @base_host && port == @base_port
            raise UnknownSyncError.new(
              "Graph 拒绝跨源 #{label}（目标 #{scheme}://#{host}:#{port} 与基址不同源，防止 OAuth 凭据外泄）",
              "cross_origin_rejected"
            )
          end
        end

        private def assert_path_within_prefix!(raw_path : String, expected_prefix : String, label : String) : Nil
          normalized = expand_odata_key_path(normalize_encoded_path(raw_path, label), label)
          segments = normalized.split('/')
          if segments.any? { |seg| seg == "." || seg == ".." }
            raise UnknownSyncError.new("Graph #{label} 路径包含禁止的穿越段", "invalid_odata_link")
          end
          prefix = expected_prefix.rstrip('/')
          unless normalized == prefix || normalized.starts_with?("#{prefix}/")
            raise UnknownSyncError.new(
              "Graph #{label} 路径越出当前集合作用域（期望前缀 #{prefix}）",
              "odata_link_scope_mismatch"
            )
          end
        end

        # 百分号编码不得被用来藏住穿越段或改变路径结构：
        #   `%2e%2e` 解码后就是 `..`，但按字面比较段名看不见它；
        #   `%2f` / `%5c` 会把一段拆成两段、`%25` 允许二次编码，一律拒绝。
        # 只把 `%2e` 解码成 `.`，其余百分号序列（例如 mailbox 里的 `%40`）保持原样，
        # 以免破坏与前缀的同口径比较。
        private def normalize_encoded_path(raw_path : String, label : String) : String
          if raw_path.matches?(/%2f|%5c|%25/i)
            raise UnknownSyncError.new(
              "Graph #{label} 路径禁止百分号编码的路径分隔符或百分号本身（会改变路径结构或二次编码）",
              "invalid_odata_link"
            )
          end
          raw_path.gsub(/%2e/i, ".")
        end

        # Graph 的 @odata.deltaLink 用 OData 键字面量描述集合：
        #   /v1.0/me/calendars('AAkALg…')/calendarView/delta
        # 而构造请求用的是路径段形式 /v1.0/me/calendars/AAkALg…/calendarView。
        # 两者等价，统一归一到路径段形式再与前缀比对——括号里的值仍受同一前缀约束，
        # 指向别的集合照样被拒绝（不会因为放宽形态而放过越界链接）。
        private def expand_odata_key_path(raw_path : String, label : String) : String
          raw_path.gsub(/\(('[^()]*')\)/) do |matched|
            # matched 形如 ('字面量')，两层切片去掉外层括号与单引号
            literal = matched[1..-2]
            value = literal[1..-2].gsub("''", "'")
            if value.includes?('/')
              raise UnknownSyncError.new("Graph #{label} OData 键字面量不得包含路径分隔符", "invalid_odata_link")
            end
            "/#{value}"
          end
        end

        private def validate_base_url!(url : String) : Tuple(String, String, Int32, String)
          uri, scheme, host = parse_safe_url!(url, "base_url")
          unless {"http", "https"}.includes?(scheme)
            raise ArgumentError.new("Microsoft Graph base_url 仅允许 https 或回环 http（收到 scheme=#{scheme}）")
          end
          if uri.query || uri.fragment
            raise ArgumentError.new("Microsoft Graph base_url 不得包含 query 或 fragment（host=#{host}）")
          end
          if scheme == "http" && !{"localhost", "127.0.0.1", "::1"}.includes?(host)
            raise ArgumentError.new(
              "Microsoft Graph base_url 非回环地址必须使用 https（host=#{host}），禁止明文传输 OAuth 凭据（CWE-319）"
            )
          end
          path_prefix = uri.path.rstrip('/')
          {scheme, host, effective_port(uri, scheme), path_prefix}
        end

        private def validate_notification_url!(url : String) : Nil
          _, scheme, host = parse_safe_url!(url, "subscription notification_url")
          unless scheme == "https"
            raise ArgumentError.new("Microsoft Graph subscription notification_url 必须使用 https（收到 scheme=#{scheme}, host=#{host}）")
          end
        end

        private def parse_safe_url!(url : String, label : String) : Tuple(::URI, String, String)
          if contains_control_chars?(url)
            raise ArgumentError.new("Microsoft Graph #{label} 禁止包含控制字符")
          end
          uri = ::URI.parse(url)
          scheme = uri.scheme.try(&.downcase) || ""
          host = uri.hostname.try(&.downcase) || ""
          if scheme.empty? || host.empty?
            raise ArgumentError.new(
              "Microsoft Graph #{label} 必须包含有效 scheme 与主机（收到 scheme=#{scheme.empty? ? "(empty)" : scheme}, host=#{host.empty? ? "(empty)" : host}）"
            )
          end
          if uri.user || uri.password
            raise ArgumentError.new("Microsoft Graph #{label} 禁止内嵌 userinfo 凭据（host=#{host}）")
          end
          {uri, scheme, host}
        rescue ex : ::URI::Error
          raise ArgumentError.new("Microsoft Graph #{label} 格式非法：#{ex.message}")
        end

        private def validate_path_segment!(raw : String, label : String) : String
          trimmed = raw.strip
          raise ArgumentError.new("#{label} 不能为空") if trimmed.empty?
          raise ArgumentError.new("#{label} 禁止包含控制字符") if contains_control_chars?(trimmed)
          if trimmed == "." || trimmed == ".."
            raise ArgumentError.new("#{label} 禁止为路径穿越段（. 或 ..）")
          end
          trimmed
        end

        private def effective_port(uri : ::URI, scheme : String) : Int32
          if port = uri.port
            return port
          end
          scheme == "https" ? 443 : 80
        end

        private def validate_write_precondition_args!(collection : CollectionDescriptor,
                                                      resource_id : String,
                                                      expected_etag : String?,
                                                      expected_change_key : String?) : Tuple(String, String?, String?)
          unless collection.access == "read_write"
            raise AuthRevokedError.new(
              "集合 #{collection.collection_id} 仅具备 #{collection.access} 权限，拒绝条件写前提",
              "read_only_collection"
            )
          end
          rid = resource_id.strip
          raise ConflictError.new("条件写前提校验缺少有效的 resource_id", "missing_resource_id") if rid.empty?
          if rid == "." || rid == ".." || contains_control_chars?(rid)
            raise ConflictError.new("条件写前提校验拒绝非法 resource_id", "invalid_resource_id")
          end
          exp_etag = normalize_optional_token(expected_etag)
          exp_ck = normalize_optional_token(expected_change_key)
          validate_precondition_tokens!(exp_etag, exp_ck)
          {rid, exp_etag, exp_ck}
        end

        private def normalize_optional_token(raw : String?) : String?
          trimmed = raw.try(&.strip)
          (trimmed.nil? || trimmed.empty?) ? nil : trimmed
        end

        private def validate_precondition_tokens!(exp_etag : String?, exp_ck : String?) : Nil
          if exp_etag.nil? && exp_ck.nil?
            raise ConflictError.new("条件写前提校验须提供 expected_etag 或 expected_change_key（禁止使用 deltaLink）", "missing_version")
          end
          if exp_etag && contains_control_chars?(exp_etag)
            raise ConflictError.new("条件写前提校验拒绝含控制字符的 ETag", "invalid_etag")
          end
          if exp_ck && contains_control_chars?(exp_ck)
            raise ConflictError.new("条件写前提校验拒绝含控制字符的 changeKey", "invalid_change_key")
          end
        end

        private def verify_precondition_versions!(exp_etag : String?, actual_etag : String?,
                                                  exp_ck : String?, actual_ck : String?) : Nil
          if exp_etag && (actual_etag.nil? || actual_etag != exp_etag)
            raise ConflictError.new(
              "Graph 资源 ETag 冲突（期望 #{exp_etag}，服务端最新 #{actual_etag || "nil"}），拒绝覆盖",
              "etag_mismatch"
            )
          end
          if exp_ck && (actual_ck.nil? || actual_ck != exp_ck)
            raise ConflictError.new(
              "Graph 资源 changeKey 冲突（期望 #{exp_ck}，服务端最新 #{actual_ck || "nil"}），拒绝覆盖",
              "change_key_mismatch"
            )
          end
        end

        private def graph_prefer_headers : Hash(String, String)
          {"Prefer" => %(IdType="ImmutableId")}
        end

        private def contains_control_chars?(value : String) : Bool
          value.bytes.any? { |byte| byte < 0x20_u8 || byte == 0x7f_u8 }
        end

        private def contains_control_or_space?(value : String) : Bool
          value.bytes.any? { |byte| byte <= 0x20_u8 || byte == 0x7f_u8 }
        end

        private def weak_etag?(etag : String) : Bool
          etag.starts_with?("W/") || etag.starts_with?("w/")
        end

        # ---- HTTP 传输与错误映射 ----

        private def send_json(method : String, url : String, body : String?,
                              extra_headers : Hash(String, String) = {} of String => String) : HttpResponse
          headers = {"Accept" => "application/json"}
          headers["Content-Type"] = "application/json; charset=utf-8" unless body.nil?
          if auth = resolve_auth_header
            headers["Authorization"] = auth
          end
          extra_headers.each do |key, val|
            if contains_control_chars?(key) || contains_control_chars?(val)
              raise UnknownSyncError.new("Microsoft Graph 请求头包含非法控制字符", "invalid_request_header")
            end
            headers[key] = val
          end
          @transport.request(method, url, headers, body)
        rescue ex : SyncError
          raise ex
        rescue ex : IO::Error | Socket::Error | ::OpenSSL::SSL::Error
          raise UnknownSyncError.new("Microsoft Graph 网络/TLS 请求失败（#{method}）：#{ex.message}", "network_error")
        rescue ex : ArgumentError | ::URI::Error
          raise UnknownSyncError.new("Microsoft Graph 请求参数非法（#{method}）：#{ex.message}", "invalid_request")
        end

        private def resolve_auth_header : String?
          token = if provider = @token_provider
                    begin
                      provider.call
                    rescue ex : SyncError
                      raise ex
                    rescue ex : Exception
                      raise UnknownSyncError.new("Microsoft Graph token_provider 获取凭据失败：#{ex.message}", "token_provider_error")
                    end
                  else
                    @bearer_token
                  end
          return if token.nil? || token.empty?
          if contains_control_chars?(token)
            raise UnknownSyncError.new("Microsoft Graph OAuth 凭据包含非法控制字符", "invalid_auth_header")
          end
          "Bearer #{token}"
        end

        private def ensure_ok!(resp : HttpResponse, op : String, allow_cursor_expired : Bool) : Nil
          code = resp.status_code
          return if (200..299).includes?(code)

          if allow_cursor_expired && (code == 410 || ((code == 400 || code == 404) && delta_expired_body?(resp.body)))
            raise CursorExpiredError.new("Microsoft Graph #{op} deltaLink 失效（HTTP #{code}）", "graph_delta_link_expired")
          end
          if code == 412
            raise ConflictError.new("Microsoft Graph #{op} 条件前提冲突（HTTP 412）", "precondition_failed")
          end
          if code == 401
            raise AuthRevokedError.new("Microsoft Graph #{op} OAuth 凭据失效（HTTP 401）", "http_401")
          end
          if code == 403
            if rate_limited_body?(resp.body)
              raise UnknownSyncError.new("Microsoft Graph #{op} 触发限流/配额限制（HTTP 403）", "rate_limited")
            end
            raise AuthRevokedError.new("Microsoft Graph #{op} 权限拒绝（HTTP 403）", "http_403")
          end
          if code == 429
            raise UnknownSyncError.new("Microsoft Graph #{op} 触发速率限制（HTTP 429）", "rate_limited")
          end
          raise UnknownSyncError.new("Microsoft Graph #{op} 失败（HTTP #{code}）", "http_#{code}")
        end

        private def delta_expired_body?(body : String) : Bool
          extract_graph_error_codes(body).any? { |err_code| DELTA_EXPIRED_CODES.includes?(err_code.downcase) }
        end

        private def rate_limited_body?(body : String) : Bool
          extract_graph_error_codes(body).any? { |err_code| RATE_LIMIT_CODES.includes?(err_code.downcase) }
        end

        private def extract_graph_error_codes(body : String) : Array(String)
          codes = [] of String
          return codes if body.strip.empty?
          parsed_hash = ::JSON.parse(body).as_h?
          return codes if parsed_hash.nil?
          current = parsed_hash["error"]?.try(&.as_h?)
          depth = 0
          while current && depth < MAX_INNER_ERROR_DEPTH
            if err_code = extract_non_empty_string(current["code"]?)
              codes << err_code
            end
            current = current["innerError"]?.try(&.as_h?)
            depth += 1
          end
          codes
        rescue ::JSON::ParseException
          [] of String
        end

        private def parse_json_object!(body : String, op : String) : ::JSON::Any
          trimmed = body.strip
          raise UnknownSyncError.new("Microsoft Graph #{op} 响应体为空", "empty_json") if trimmed.empty?
          parsed = ::JSON.parse(trimmed)
          raise UnknownSyncError.new("Microsoft Graph #{op} 响应非 JSON 对象", "invalid_json") if parsed.as_h?.nil?
          parsed
        rescue ex : ::JSON::ParseException
          raise UnknownSyncError.new("Microsoft Graph #{op} JSON 解析失败：#{ex.message}", "invalid_json")
        end

        private def subscription_renewal_required?(row : ::Sebas::Platform::Store::ExternalCollectionRow, now : Time) : Bool
          sub_id = row.watch_id
          sub_res = row.watch_resource_id
          exp = row.watch_expiration
          return true if sub_id.nil? || sub_id.strip.empty?
          return true if sub_res.nil? || sub_res.strip.empty?
          return true if exp.nil? || exp.strip.empty?
          Time.parse_rfc3339(exp) <= now
        rescue Time::Format::Error
          true
        end

        private def normalize_rfc3339(node : ::JSON::Any?) : String?
          raw = extract_non_empty_string(node)
          return if raw.nil?
          Time.parse_rfc3339(raw).to_utc.to_rfc3339
        rescue Time::Format::Error
          nil
        end

        private def normalize_header_etag(raw : String?) : String?
          return if raw.nil?
          trimmed = raw.strip
          trimmed.empty? ? nil : trimmed
        end

        private def extract_non_empty_string(node : ::JSON::Any?) : String?
          MicrosoftGraphAdapter.extract_str(node)
        end

        def self.extract_str(node : ::JSON::Any?) : String?
          str = node.try(&.as_s?)
          return if str.nil?
          trimmed = str.strip
          trimmed.empty? ? nil : trimmed
        end
      end
    end
  end
end
