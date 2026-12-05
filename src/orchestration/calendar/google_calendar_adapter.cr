require "json"
require "openssl"
require "uri"
require "uuid"
require "../../platform/store/store"
require "../../platform/time_semantics"
require "./adapter"
require "./verification"
require "./http_transport"

# Google Calendar REST API v3 只读适配器（M6.2-WP2，#82）。
#
# 契约来源：calendar-adapter-contract.md §2、§2.1、§3、§4、§4.1、§5.1、§5.2、§6；
# commitments-calendar-integration.md §7.2、§9。
#
# 验证状态声明（提案 §9 第 6 条 / M6.4 门禁口径）：
# - 本卡尚未连接真实 Google OAuth 账户做真机 round-trip，产品面须标「实验/未验证」
#   （VERIFICATION_STATUS = "experimental_unverified"），真机验证归 M6.4-WP1（#86）。
#
# 反蔓延硬护栏（§2.1）：
# - 本类严格实现 ReadOnlyCalendarAdapter 五操作 + watch 通道观测生命周期（只作变化提示）
#   + 只读条件写前提探测（check_conditional_write_precondition 仅发 GET 核对 ETag 并返回
#   最新资源快照供未来 M7 字段级 diff）；
# - 绝不暴露 create_resource / update_resource / put_full_resource / delete_resource /
#   sync_bidirectional，绝不向服务端发送任何创建、修改或删除事件的写请求。
#
# 安全边界：
# - CWE-319：base_url 仅允许非空主机 https 或回环 http（localhost/127.0.0.1/::1），禁止
#   内嵌 userinfo、query/fragment 与控制字符；webhook_url 强制要求非空主机 https 且禁止
#   userinfo 与控制字符；异常消息只输出脱敏 scheme/host，绝不泄露凭据或 URL 参数；
# - 路径段与查询参数全部经 URI.encode_path_segment / URI::Params 编码；请求头拦截 CRLF；
# - 403 严格区分限流/配额（UnknownSyncError）与凭据/权限拒绝（AuthRevokedError）；
# - OpenSSL::SSL::Error 与 token_provider 异常统一转为 UnknownSyncError，不逃逸 SyncEngine。
module Sebas
  module Orchestration
    module Calendar
      # Google Calendar 适配器验证状态（真机 round-trip 前恒标实验/未验证）
      # Google Calendar 适配器验证状态（单一事实源见 verification.cr）：
      # L4 真机 round-trip 已成立（m6-gate §3 脚注 (1)），但「全天跨时区」一格的
      # America/Los_Angeles 侧交叉读取待重测，故记「部分验证」而不是全绿。
      GOOGLE_CALENDAR_VERIFICATION_STATUS = Verification::L4_PARTIAL

      # Google Push Watch 通道描述符（第 6 类变更订阅元数据，§3）
      record WatchChannel,
        channel_id : String,
        resource_id : String,
        expiration : String,
        token : String? = nil

      # Google Push Webhook 推送头解析结果（§4/§7.2：通知仅是 hint，不携带变更内容）
      record WatchNotification,
        channel_id : String,
        resource_id : String,
        resource_state : String,
        message_number : Int64? = nil,
        channel_expiration : String? = nil,
        channel_token : String? = nil do
        # sync 为注册握手确认；exists / not_exists 表示集合有变化需走增量对账
        def change_hint? : Bool
          resource_state == "exists" || resource_state == "not_exists"
        end
      end

      # 只读条件写前提快照（§7.2：未来 M7 写回须以最新资源为基础做字段级 diff，
      # 仅以 ETag 作条件写版本，绝不把 sequence 或 syncToken 当写版本）
      record WritePreconditionSnapshot,
        resource_id : String,
        etag : String,
        sequence : Int64?,
        remote_updated_at : String?,
        raw_event : ::JSON::Any

      # 从已落库 RawSnapshot JSON 还原的扩展元数据（验证提醒、扩展属性、重复规则与忙闲无损）
      record RawEventExtensions,
        reminders : ::JSON::Any?,
        extended_properties : ::JSON::Any?,
        recurrence : Array(String),
        transparency : String?,
        status : String?

      # Google Calendar REST API v3 只读适配器
      class GoogleCalendarAdapter < ReadOnlyCalendarAdapter
        DEFAULT_BASE_URL     = "https://www.googleapis.com/calendar/v3"
        MAX_COLLECTION_PAGES = 100
        RATE_LIMIT_REASONS   = {
          "rateLimitExceeded",
          "userRateLimitExceeded",
          "userRateLimitExceededUnreg",
          "quotaExceeded",
          "dailyLimitExceeded",
          "dailyLimitExceededUnreg",
          "calendarUsageLimitsExceeded",
        }

        getter base_url : String

        @transport : HttpTransport
        @bearer_token : String?
        @token_provider : (-> String)?

        def initialize(base_url : String = DEFAULT_BASE_URL,
                       bearer_token : String? = nil,
                       token_provider : (-> String)? = nil,
                       transport : HttpTransport? = nil)
          @base_url = base_url.rstrip('/')
          validate_base_url!(@base_url)
          @bearer_token = bearer_token
          @token_provider = token_provider
          @transport = transport || LiveHttpTransport.new
        end

        def provider : String
          "google"
        end

        def verification_status : String
          GOOGLE_CALENDAR_VERIFICATION_STATUS
        end

        # 枚举用户日历集合（GET /users/me/calendarList，自动翻页并防重复页死循环）
        def list_collections(account_id : String) : Array(CollectionDescriptor)
          collections = [] of CollectionDescriptor
          seen_tokens = Set(String).new
          page_token : String? = nil
          page_count = 0

          loop do
            page_count += 1
            if page_count > MAX_COLLECTION_PAGES
              raise UnknownSyncError.new("Google calendarList 分页超出上限 #{MAX_COLLECTION_PAGES}", "page_limit_exceeded")
            end
            url = build_calendar_list_url(page_token)
            resp = send_json("GET", url, nil)
            ensure_ok!(resp, "list_collections", allow_cursor_expired: false)
            payload = parse_json_object!(resp.body, "list_collections")

            if items = payload["items"]?.try(&.as_a?)
              items.each do |entry|
                next if entry.as_h?.nil?
                descriptor = parse_calendar_list_entry(account_id, entry)
                collections << descriptor if descriptor
              end
            end

            next_token = extract_non_empty_string(payload["nextPageToken"]?)
            break if next_token.nil?
            if seen_tokens.includes?(next_token)
              raise UnknownSyncError.new("Google calendarList 返回重复 nextPageToken", "duplicate_page_token")
            end
            seen_tokens << next_token
            page_token = next_token
          end

          collections
        end

        # 集合能力探测（GET /users/me/calendarList/{calendarId}，严格对照 §4 Google Calendar 列）
        def probe_capabilities(collection : CollectionDescriptor) : CapabilityMatrix
          url = "#{@base_url}/users/me/calendarList/#{::URI.encode_path_segment(collection.collection_id)}"
          resp = send_json("GET", url, nil)
          ensure_ok!(resp, "probe_capabilities", allow_cursor_expired: false)
          payload = parse_json_object!(resp.body, "probe_capabilities")

          access_role = extract_non_empty_string(payload["accessRole"]?) || ""
          write_probe = writable_access_role?(access_role) ? CapabilitySupport::Supported : CapabilitySupport::Unsupported

          CapabilityMatrix.new(
            vevent_read_mirror: CapabilitySupport::Supported,
            vtodo_read_mirror: CapabilitySupport::Unsupported,
            valarm_preserve: CapabilitySupport::Supported,
            recurrence_master_and_exception: CapabilitySupport::Supported,
            recurrence_lossless_cross_platform: CapabilitySupport::Unclaimed,
            incremental_cursor: CapabilitySupport::Supported,
            conditional_write_probe: write_probe,
            server_rewrite_zero_diff: CapabilitySupport::Unclaimed,
            bidirectional_full_sync: CapabilitySupport::Unsupported,
            change_push_hint: CapabilitySupport::Supported,
            push_as_complete_changelog: CapabilitySupport::Unsupported
          )
        end

        # 首次全量或时间窗分页拉取（GET /calendars/{calendarId}/events）：
        # - 绝不传 singleEvents=true，以保留主重复系列与单次例外并兼容 syncToken；
        # - 带 recurringEventId 的单次取消例外必须落库保留完整取消记录与原文（busy=false），
        #   避免下游按主系列 RRULE 展开时将已取消场次「复活」；仅跳过不带 recurringEventId
        #   的普通/主事件 cancelled 墓碑；
        # - 仅末页（nextPageToken 为空）且非时间窗拉取时才返回 final_cursor（google_sync_token），
        #   中间页强制 final_cursor = nil，保证分页中断绝不前推 token（#82 验收①）。
        def fetch_page(collection : CollectionDescriptor, scope : SyncScope,
                       page_token : String? = nil) : PageResult
          url = build_events_page_url(collection.collection_id, scope, page_token)
          resp = send_json("GET", url, nil)
          ensure_ok!(resp, "fetch_page", allow_cursor_expired: false)
          payload = parse_json_object!(resp.body, "fetch_page")

          items = [] of MirrorResourceDraft
          errors = [] of ItemSyncError
          if raw_items = payload["items"]?.try(&.as_a?)
            raw_items.each do |entry|
              if entry.as_h?.nil?
                errors << ItemSyncError.new(nil, "invalid_event_entry", "Google events.items 包含非对象元素")
                next
              end
              next if standalone_cancelled_event?(entry)
              parse_event_draft(entry, collection, items, errors)
            end
          end

          next_page = extract_non_empty_string(payload["nextPageToken"]?)
          final_cursor = if next_page.nil? && !scope.windowed?
                           if token = extract_non_empty_string(payload["nextSyncToken"]?)
                             SyncCursor.new("google_sync_token", token, scope.cursor_scope)
                           end
                         end

          PageResult.new(
            items: items,
            next_page_token: next_page,
            final_cursor: final_cursor,
            item_errors: errors
          )
        end

        # 增量同步拉取（GET /calendars/{calendarId}/events?syncToken=...）：
        # - HTTP 410 Gone 严格抛 CursorExpiredError，由 SyncEngine 清旧游标后全量重建；
        # - 不带 recurringEventId 的 status == "cancelled" 映射为 DeltaChange.delete(id)；
        #   带 recurringEventId 的单次取消例外映射为 DeltaChange.upsert（保留 status=cancelled
        #   原文、三层身份与 busy=false，防主系列展开复活）；
        # - 仅末页（nextPageToken 为空）返回可落库的 next_cursor，中间页强制 nil。
        def fetch_delta(collection : CollectionDescriptor, cursor : SyncCursor,
                        page_token : String? = nil) : DeltaResult
          if cursor.value.strip.empty?
            raise CursorExpiredError.new("Google syncToken 不能为空", "empty_sync_token")
          end
          url = build_events_delta_url(collection.collection_id, cursor.value, page_token)
          resp = send_json("GET", url, nil)
          ensure_ok!(resp, "fetch_delta", allow_cursor_expired: true)
          payload = parse_json_object!(resp.body, "fetch_delta")

          changes = [] of DeltaChange
          errors = [] of ItemSyncError
          if raw_items = payload["items"]?.try(&.as_a?)
            raw_items.each do |entry|
              if entry.as_h?.nil?
                errors << ItemSyncError.new(nil, "invalid_event_entry", "Google delta items 包含非对象元素")
                next
              end
              if standalone_cancelled_event?(entry)
                if event_id = extract_event_id(entry)
                  changes << DeltaChange.delete(event_id)
                else
                  errors << ItemSyncError.new(nil, "missing_event_id", "Google cancelled 事件缺少 id")
                end
              else
                drafts = [] of MirrorResourceDraft
                parse_event_draft(entry, collection, drafts, errors)
                drafts.each { |draft| changes << DeltaChange.upsert(draft) }
              end
            end
          end

          next_page = extract_non_empty_string(payload["nextPageToken"]?)
          next_cursor = if next_page.nil?
                          if token = extract_non_empty_string(payload["nextSyncToken"]?)
                            SyncCursor.new("google_sync_token", token, cursor.scope)
                          end
                        end

          DeltaResult.new(
            changes: changes,
            next_page_token: next_page,
            next_cursor: next_cursor,
            item_errors: errors
          )
        end

        # ---- Watch 变更推送提示与 channel 过期重建（§3 第 6 类 / §7.2 / #82 验收②）----

        # 解析 Google Push Webhook 推送头（大小写不敏感；通知只是 hint，不含变更详情）
        def self.parse_watch_headers(headers : Hash(String, String)) : WatchNotification
          channel_id = lookup_header(headers, "x-goog-channel-id")
          resource_id = lookup_header(headers, "x-goog-resource-id")
          resource_state = lookup_header(headers, "x-goog-resource-state").downcase
          if channel_id.empty? || resource_id.empty? || resource_state.empty?
            raise UnknownSyncError.new(
              "Google watch 推送缺少必要请求头（X-Goog-Channel-ID / Resource-ID / Resource-State）",
              "invalid_watch_headers"
            )
          end
          msg_num = lookup_header(headers, "x-goog-message-number").to_i64?
          exp = lookup_header(headers, "x-goog-channel-expiration")
          tok = lookup_header(headers, "x-goog-channel-token")
          WatchNotification.new(
            channel_id: channel_id,
            resource_id: resource_id,
            resource_state: resource_state,
            message_number: msg_num,
            channel_expiration: exp.empty? ? nil : exp,
            channel_token: tok.empty? ? nil : tok
          )
        end

        # 注册集合变更推送通道（POST /calendars/{calendarId}/events/watch；只订阅通知，不写事件）
        def register_watch(collection : CollectionDescriptor,
                           channel_id : String,
                           webhook_url : String,
                           token : String? = nil,
                           ttl_seconds : Int64? = nil) : WatchChannel
          cid = channel_id.strip
          raise ArgumentError.new("watch channel_id 不能为空") if cid.empty?
          validate_webhook_url!(webhook_url)

          req_body = ::JSON.build do |json|
            json.object do
              json.field "id", cid
              json.field "type", "web_hook"
              json.field "address", webhook_url
              if tok = token
                json.field "token", tok unless tok.empty?
              end
              if ttl = ttl_seconds
                raise ArgumentError.new("watch ttl_seconds 必须为正整数") unless ttl.positive?
                json.field "params" do
                  json.object { json.field "ttl", ttl.to_s }
                end
              end
            end
          end

          url = "#{@base_url}/calendars/#{::URI.encode_path_segment(collection.collection_id)}/events/watch"
          resp = send_json("POST", url, req_body)
          ensure_ok!(resp, "register_watch", allow_cursor_expired: false)
          payload = parse_json_object!(resp.body, "register_watch")

          resp_id = extract_non_empty_string(payload["id"]?)
          resp_resource_id = extract_non_empty_string(payload["resourceId"]?)
          resp_exp = normalize_watch_expiration(payload["expiration"]?)
          if resp_id.nil? || resp_resource_id.nil? || resp_exp.nil?
            raise UnknownSyncError.new("Google events.watch 响应缺少有效 id/resourceId/expiration", "invalid_watch_response")
          end
          WatchChannel.new(channel_id: resp_id, resource_id: resp_resource_id, expiration: resp_exp, token: token)
        end

        # 停止已注册的 watch 通道（POST /channels/stop；404 视为已过期返回 false）
        def stop_watch(channel_id : String, resource_id : String) : Bool
          cid = channel_id.strip
          rid = resource_id.strip
          return false if cid.empty? || rid.empty?

          req_body = ::JSON.build do |json|
            json.object do
              json.field "id", cid
              json.field "resourceId", rid
            end
          end
          url = "#{@base_url}/channels/stop"
          resp = send_json("POST", url, req_body)
          return false if resp.status_code == 404
          ensure_ok!(resp, "stop_watch", allow_cursor_expired: false)
          true
        end

        # 过期检查与 channel 重建（§7.2）：仅更新仓储第 6 类 watch 元数据，绝不触碰第 5 类 syncToken
        def renew_watch_if_needed(store : ::Sebas::Platform::Store::Store,
                                  collection : CollectionDescriptor,
                                  webhook_url : String,
                                  now : Time = Time.utc,
                                  channel_id : String = ::UUID.random.to_s,
                                  token : String? = nil,
                                  ttl_seconds : Int64? = nil) : WatchChannel?
          row = store.external_collection(collection.provider, collection.account_id, collection.collection_id)
          return unless watch_renewal_required?(row, now)

          if (old_id = row.watch_id) && (old_rid = row.watch_resource_id)
            begin
              stop_watch(old_id, old_rid)
            rescue UnknownSyncError
              # 旧通道可能已自然过期或被服务端回收，不阻塞新通道重建
            end
          end

          channel = register_watch(collection, channel_id, webhook_url, token: token, ttl_seconds: ttl_seconds)
          store.set_collection_watch!(
            collection.provider, collection.account_id, collection.collection_id,
            channel.channel_id, channel.resource_id, channel.expiration
          )
          channel
        end

        # ---- 条件写前提只读探测（§2.1 / §7.2：只探测不写，拒绝以 sequence/syncToken 当写版本）----

        def check_conditional_write_precondition(collection : CollectionDescriptor,
                                                 event_id : String,
                                                 expected_etag : String) : WritePreconditionSnapshot
          eid, expected = validate_write_precondition_args!(collection, event_id, expected_etag)
          url = "#{@base_url}/calendars/#{::URI.encode_path_segment(collection.collection_id)}/events/#{::URI.encode_path_segment(eid)}"
          resp = send_json("GET", url, nil, {"If-Match" => expected})
          if resp.status_code == 404 || resp.status_code == 410
            raise ConflictError.new(
              "Google Event #{eid} 已不存在（HTTP #{resp.status_code}），拒绝覆盖",
              "resource_deleted"
            )
          end
          ensure_ok!(resp, "check_conditional_write_precondition", allow_cursor_expired: false)
          payload = parse_json_object!(resp.body, "check_conditional_write_precondition")

          actual = extract_non_empty_string(payload["etag"]?) || normalize_header_etag(resp.header("ETag"))
          if actual.nil? || weak_etag?(actual) || actual != expected
            raise ConflictError.new(
              "Google Event ETag 冲突（期望 #{expected}，服务端最新 #{actual || "nil"}），拒绝覆盖",
              "etag_mismatch"
            )
          end

          WritePreconditionSnapshot.new(
            resource_id: extract_event_id(payload) || eid,
            etag: actual,
            sequence: payload["sequence"]?.try(&.as_i64?),
            remote_updated_at: extract_non_empty_string(payload["updated"]?),
            raw_event: payload
          )
        end

        private def validate_write_precondition_args!(collection : CollectionDescriptor,
                                                      event_id : String,
                                                      expected_etag : String) : Tuple(String, String)
          unless collection.access == "read_write"
            raise AuthRevokedError.new(
              "集合 #{collection.collection_id} 仅具备 #{collection.access} 权限，拒绝条件写前提",
              "read_only_collection"
            )
          end
          eid = event_id.strip
          raise ConflictError.new("条件写前提校验缺少有效的 event_id", "missing_event_id") if eid.empty?
          expected = expected_etag.strip
          raise ConflictError.new("条件写前提校验缺少 expected_etag（禁止使用 sequence 或 syncToken）", "missing_etag") if expected.empty?
          raise ConflictError.new("条件写前提校验拒绝含控制字符的 expected_etag", "invalid_etag") if contains_control_chars?(expected)
          raise ConflictError.new("条件写前提校验拒绝弱 ETag：#{expected}", "weak_etag_rejected") if weak_etag?(expected)
          {eid, expected}
        end

        # 从已落库 RawSnapshot JSON 还原提醒、扩展属性、重复规则与忙闲（本地无损重放用）
        def self.extract_raw_extensions(raw_json : String) : RawEventExtensions
          parsed = ::JSON.parse(raw_json)
          rec = [] of String
          if arr = parsed["recurrence"]?.try(&.as_a?)
            arr.each do |entry|
              if str = entry.as_s?
                rec << str
              end
            end
          end
          RawEventExtensions.new(
            reminders: parsed["reminders"]?,
            extended_properties: parsed["extendedProperties"]?,
            recurrence: rec,
            transparency: parsed["transparency"]?.try(&.as_s?),
            status: parsed["status"]?.try(&.as_s?)
          )
        end

        # ---- 事件 JSON 解析（重复实例三层身份 + 四类时间保真 + 完整原文快照）----

        private def parse_event_draft(entry : ::JSON::Any,
                                      collection : CollectionDescriptor,
                                      items : Array(MirrorResourceDraft),
                                      errors : Array(ItemSyncError)) : Nil
          event_id = extract_event_id(entry)
          if event_id.nil?
            errors << ItemSyncError.new(nil, "missing_event_id", "Google Event 缺少 id 字段")
            return
          end

          recurring_event_id = extract_non_empty_string(entry["recurringEventId"]?)
          recurrence_rules = extract_recurrence_rules(entry)
          original_key = if recurring_event_id
                           key = extract_original_recurrence_key(entry["originalStartTime"]?)
                           if key.nil?
                             errors << ItemSyncError.new(
                               event_id, "missing_original_start_time",
                               "Google 重复例外事件 #{event_id} 缺少 originalStartTime，拒绝覆盖主系列"
                             )
                             return
                           end
                           key
                         else
                           ""
                         end

          series_id = if recurring_event_id
                        recurring_event_id
                      elsif !recurrence_rules.empty?
                        event_id
                      end

          time_fields = parse_event_times(entry, collection.default_tz)
          # 已取消的重复例外不占忙碌容量；其余按 transparency 判断
          busy = !cancelled_event?(entry) && (extract_non_empty_string(entry["transparency"]?) != "transparent")
          instance = MirrorInstanceDraft.new(
            original_recurrence_key: original_key,
            uid: extract_non_empty_string(entry["iCalUID"]?),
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
            resource_href: extract_non_empty_string(entry["htmlLink"]?),
            etag: extract_non_empty_string(entry["etag"]?),
            change_key: nil,
            sequence: entry["sequence"]?.try(&.as_i64?),
            remote_updated_at: extract_non_empty_string(entry["updated"]?)
          )
        rescue ex : Exception
          errors << ItemSyncError.new(extract_event_id(entry), "invalid_event", "Google Event 解析失败：#{ex.message}")
        end

        private def parse_event_times(entry : ::JSON::Any, default_tz : String?)
          start_hash = entry["start"]?.try(&.as_h?)
          end_hash = entry["end"]?.try(&.as_h?)
          return empty_time_fields if start_hash.nil?

          # 1. 全天 DATE（§5.2：不绑时区，跨时区读取不漂移）
          if start_date = extract_non_empty_string(start_hash["date"]?)
            validate_iso_date!(start_date)
            end_date = end_hash.try { |obj| extract_non_empty_string(obj["date"]?) }
            validate_iso_date!(end_date) if end_date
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

          # 2. 精确时刻 / 墙钟时刻（dateTime + 可选 timeZone）
          start_dt = extract_non_empty_string(start_hash["dateTime"]?)
          return empty_time_fields if start_dt.nil?
          norm_default_tz = default_tz.try(&.strip)
          norm_default_tz = nil if norm_default_tz && norm_default_tz.empty?
          start_tz = extract_non_empty_string(start_hash["timeZone"]?) || norm_default_tz
          end_dt = end_hash.try { |obj| extract_non_empty_string(obj["dateTime"]?) }
          end_tz = end_hash.try { |obj| extract_non_empty_string(obj["timeZone"]?) } || start_tz

          s_res = resolve_google_datetime(start_dt, start_tz)
          e_res = end_dt ? resolve_google_datetime(end_dt, end_tz) : {instant: nil.as(String?), wall: nil.as(String?), tz: nil.as(String?), ambiguous: false}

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

        # 解析 Google dateTime：
        # - 带显式偏移或 Z 的 RFC3339：保留精确 UTC instant；若提供 IANA timeZone 则同步提取
        #   墙钟并用 TimeSemantics.resolve_wall 判定秋季重复 ambiguous_local_time（不漂移 1 小时）；
        # - 无偏移本地时间 + IANA timeZone：经 TimeSemantics.resolve_wall 解析，春季缺口标
        #   ambiguous_local_time 且不平移伪造；
        # - 无偏移无时区：Floating 仅留 wall，不绑时区。
        private def resolve_google_datetime(raw : String, tz_name : String?)
          if has_explicit_offset?(raw)
            parsed = ::Time.parse_rfc3339(raw)
            instant = parsed.to_utc.to_rfc3339
            if tz_name && (loc = load_location(tz_name))
              local_time = parsed.in(loc)
              wall = local_time.to_s("%Y-%m-%dT%H:%M:%S")
              lw = ::Sebas::Platform::TimeSemantics::LocalWall.new(
                local_time.year, local_time.month, local_time.day,
                local_time.hour, local_time.minute, local_time.second
              )
              resolution = ::Sebas::Platform::TimeSemantics.resolve_wall(lw, loc)
              return {instant: instant.as(String?), wall: wall.as(String?), tz: tz_name.as(String?), ambiguous: resolution.ambiguous?}
            end
            return {instant: instant.as(String?), wall: nil.as(String?), tz: nil.as(String?), ambiguous: false}
          end

          lw = parse_naive_wall!(raw)
          wall_str = format_local_wall(lw)
          if tz_name && (loc = load_location(tz_name))
            resolution = ::Sebas::Platform::TimeSemantics.resolve_wall(lw, loc)
            if resolution.gap?
              return {instant: nil.as(String?), wall: wall_str.as(String?), tz: tz_name.as(String?), ambiguous: true}
            end
            primary = resolution.primary
            instant = primary ? primary.to_utc.to_rfc3339 : nil
            return {instant: instant.as(String?), wall: wall_str.as(String?), tz: tz_name.as(String?), ambiguous: resolution.ambiguous?}
          end
          {instant: nil.as(String?), wall: wall_str.as(String?), tz: nil.as(String?), ambiguous: false}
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

        private def format_local_wall(lw : ::Sebas::Platform::TimeSemantics::LocalWall) : String
          "%04d-%02d-%02dT%02d:%02d:%02d" % {lw.year, lw.month, lw.day, lw.hour, lw.minute, lw.second}
        end

        private def validate_iso_date!(raw : String) : Nil
          match = raw.match(/\A(\d{4})-(\d{2})-(\d{2})\z/)
          raise ArgumentError.new("非法全天日期格式：#{raw}") if match.nil?
          lw = ::Sebas::Platform::TimeSemantics::LocalWall.new(match[1].to_i, match[2].to_i, match[3].to_i)
          raise ArgumentError.new("非法全天日历日期：#{raw}") unless ::Sebas::Platform::TimeSemantics.valid_wall?(lw)
        end

        private def load_location(tz_name : String) : ::Time::Location?
          trimmed = tz_name.strip
          return if trimmed.empty?
          ::Time::Location.load(trimmed)
        rescue ::Time::Location::InvalidLocationNameError | ::Time::Location::InvalidTimezoneOffsetError | ::Time::Location::InvalidTZDataError
          nil
        end

        private def extract_original_recurrence_key(node : ::JSON::Any?) : String?
          hash = node.try(&.as_h?)
          return if hash.nil?
          extract_non_empty_string(hash["dateTime"]?) || extract_non_empty_string(hash["date"]?)
        end

        private def extract_recurrence_rules(entry : ::JSON::Any) : Array(String)
          rules = [] of String
          if arr = entry["recurrence"]?.try(&.as_a?)
            arr.each do |item|
              if str = extract_non_empty_string(item)
                rules << str
              end
            end
          end
          rules
        end

        private def extract_event_id(entry : ::JSON::Any) : String?
          extract_non_empty_string(entry["id"]?)
        end

        private def cancelled_event?(entry : ::JSON::Any) : Bool
          extract_non_empty_string(entry["status"]?) == "cancelled"
        end

        # 独立（非重复例外）的取消事件：不带 recurringEventId 时在全量跳过、在增量发 Delete；
        # 带 recurringEventId 的单次取消例外必须落库保留原文与三层身份（§2.1 / §4 / §7.2）。
        private def standalone_cancelled_event?(entry : ::JSON::Any) : Bool
          cancelled_event?(entry) && extract_non_empty_string(entry["recurringEventId"]?).nil?
        end

        private def parse_calendar_list_entry(account_id : String, entry : ::JSON::Any) : CollectionDescriptor?
          cid = extract_non_empty_string(entry["id"]?)
          return if cid.nil?
          access_role = extract_non_empty_string(entry["accessRole"]?) || ""
          access = writable_access_role?(access_role) ? "read_write" : "read_only"
          name = extract_non_empty_string(entry["summaryOverride"]?) || extract_non_empty_string(entry["summary"]?)
          CollectionDescriptor.new(
            provider: provider,
            account_id: account_id,
            collection_id: cid,
            name: name,
            collection_type: "calendar",
            access: access,
            default_tz: extract_non_empty_string(entry["timeZone"]?),
            declared_components: ["VEVENT"]
          )
        end

        private def writable_access_role?(role : String) : Bool
          role == "owner" || role == "writer"
        end

        # ---- URL 构造与安全校验（CWE-319 + 控制字符/userinfo/query 拦截 + 脱敏）----

        private def build_calendar_list_url(page_token : String?) : String
          base = "#{@base_url}/users/me/calendarList"
          return base if page_token.nil? || page_token.empty?
          query = ::URI::Params.build(&.add("pageToken", page_token))
          "#{base}?#{query}"
        end

        private def build_events_page_url(calendar_id : String, scope : SyncScope, page_token : String?) : String
          base = "#{@base_url}/calendars/#{::URI.encode_path_segment(calendar_id)}/events"
          query = ::URI::Params.build do |form|
            if scope.windowed?
              if ws = scope.window_start
                form.add("timeMin", ws) unless ws.empty?
              end
              if we = scope.window_end
                form.add("timeMax", we) unless we.empty?
              end
            end
            if token = page_token
              form.add("pageToken", token) unless token.empty?
            end
          end
          query.empty? ? base : "#{base}?#{query}"
        end

        private def build_events_delta_url(calendar_id : String, sync_token : String, page_token : String?) : String
          base = "#{@base_url}/calendars/#{::URI.encode_path_segment(calendar_id)}/events"
          query = ::URI::Params.build do |form|
            form.add("syncToken", sync_token)
            if token = page_token
              form.add("pageToken", token) unless token.empty?
            end
          end
          "#{base}?#{query}"
        end

        private def validate_base_url!(url : String) : Nil
          uri, scheme, host = parse_safe_url!(url, "base_url")
          unless {"http", "https"}.includes?(scheme)
            raise ArgumentError.new("Google Calendar base_url 仅允许 https 或回环 http（收到 scheme=#{scheme}）")
          end
          if uri.query || uri.fragment
            raise ArgumentError.new("Google Calendar base_url 不得包含 query 或 fragment（host=#{host}）")
          end
          if scheme == "http" && !{"localhost", "127.0.0.1", "::1"}.includes?(host)
            raise ArgumentError.new(
              "Google Calendar base_url 非回环地址必须使用 https（host=#{host}），禁止明文传输 OAuth 凭据（CWE-319）"
            )
          end
        end

        private def validate_webhook_url!(url : String) : Nil
          _, scheme, host = parse_safe_url!(url, "watch webhook_url")
          unless scheme == "https"
            raise ArgumentError.new("Google Calendar watch webhook_url 必须使用 https（收到 scheme=#{scheme}, host=#{host}）")
          end
        end

        private def parse_safe_url!(url : String, label : String) : Tuple(::URI, String, String)
          if contains_control_chars?(url)
            raise ArgumentError.new("Google Calendar #{label} 禁止包含控制字符（CR/LF/NUL）")
          end
          uri = ::URI.parse(url)
          scheme = uri.scheme.try(&.downcase) || ""
          host = uri.hostname.try(&.downcase) || ""
          if scheme.empty? || host.empty?
            raise ArgumentError.new(
              "Google Calendar #{label} 必须包含有效 scheme 与主机（收到 scheme=#{scheme.empty? ? "(empty)" : scheme}, host=#{host.empty? ? "(empty)" : host}）"
            )
          end
          if uri.user || uri.password
            raise ArgumentError.new("Google Calendar #{label} 禁止内嵌 userinfo 凭据（host=#{host}）")
          end
          {uri, scheme, host}
        rescue ex : ::URI::Error
          raise ArgumentError.new("Google Calendar #{label} 格式非法：#{ex.message}")
        end

        private def contains_control_chars?(value : String) : Bool
          value.includes?('\r') || value.includes?('\n') || value.includes?('\0')
        end

        # ---- HTTP 传输与错误映射（410 / 412 / 403 限流区分 / 401 撤销 / SSL 与网络未知）----

        private def send_json(method : String, url : String, body : String?,
                              extra_headers : Hash(String, String) = {} of String => String) : HttpResponse
          headers = {"Accept" => "application/json"}
          headers["Content-Type"] = "application/json; charset=utf-8" unless body.nil?
          if auth = resolve_auth_header
            headers["Authorization"] = auth
          end
          extra_headers.each do |key, val|
            if contains_control_chars?(key) || contains_control_chars?(val)
              raise UnknownSyncError.new("Google Calendar 请求头包含非法控制字符", "invalid_request_header")
            end
            headers[key] = val
          end
          @transport.request(method, url, headers, body)
        rescue ex : SyncError
          raise ex
        rescue ex : IO::Error | Socket::Error | ::OpenSSL::SSL::Error
          raise UnknownSyncError.new("Google Calendar 网络/TLS 请求失败（#{method}）：#{ex.message}", "network_error")
        rescue ex : ArgumentError
          raise UnknownSyncError.new("Google Calendar 请求参数非法（#{method}）：#{ex.message}", "invalid_request")
        end

        private def resolve_auth_header : String?
          token = if provider = @token_provider
                    begin
                      provider.call
                    rescue ex : SyncError
                      raise ex
                    rescue ex : Exception
                      raise UnknownSyncError.new("Google Calendar token_provider 获取凭据失败：#{ex.message}", "token_provider_error")
                    end
                  else
                    @bearer_token
                  end
          return if token.nil? || token.empty?
          if contains_control_chars?(token)
            raise UnknownSyncError.new("Google Calendar OAuth 凭据包含非法控制字符", "invalid_auth_header")
          end
          "Bearer #{token}"
        end

        private def ensure_ok!(resp : HttpResponse, op : String, allow_cursor_expired : Bool) : Nil
          code = resp.status_code
          return if (200..299).includes?(code)

          if code == 410 && allow_cursor_expired
            raise CursorExpiredError.new("Google Calendar #{op} 同步游标失效（HTTP 410 Gone）", "google_sync_token_expired")
          end
          # 真机实测：拿一个**格式非法**的 syncToken 请求 events 时，Google 回的是
          # 400 `Invalid sync token value.`（不是 410 Gone）。这种响应同样只靠全量重建才能恢复；
          # 若落到下面的通用分支就会变成 unknown + fail-closed，游标永远推进不了。
          # 只对「游标类操作 + 服务端明确说 sync token」的 400 生效，避免把普通请求错误也当游标失效。
          if code == 400 && allow_cursor_expired && invalid_sync_token_body?(resp.body)
            raise CursorExpiredError.new("Google Calendar #{op} 同步游标被服务端判为无效（HTTP 400，需全量重建）", "google_sync_token_invalid")
          end
          if code == 412
            raise ConflictError.new("Google Calendar #{op} 条件前提冲突（HTTP 412）", "precondition_failed")
          end
          if code == 401
            raise AuthRevokedError.new("Google Calendar #{op} OAuth 凭据失效（HTTP 401）", "http_401")
          end
          if code == 403
            if rate_limited_body?(resp.body)
              raise UnknownSyncError.new("Google Calendar #{op} 触发限流/配额限制（HTTP 403）", "rate_limited")
            end
            raise AuthRevokedError.new("Google Calendar #{op} 权限拒绝（HTTP 403）", "http_403")
          end
          if code == 429
            raise UnknownSyncError.new("Google Calendar #{op} 触发速率限制（HTTP 429）", "rate_limited")
          end
          raise UnknownSyncError.new("Google Calendar #{op} 失败（HTTP #{code}）", "http_#{code}")
        end

        # 服务端明确说是 sync token 无效（`Invalid sync token value.` / `Invalid syncToken`）。
        # 只看措辞、不看具体 JSON 结构：Google 这类 400 的 `errors[].reason` 有时是 `invalid`、
        # 有时只在 `message` 里出现，措辞匹配比结构猜测稳。
        private def invalid_sync_token_body?(body : String) : Bool
          return false if body.strip.empty?

          body.downcase.includes?("sync token") || body.downcase.includes?("synctoken")
        end

        private def rate_limited_body?(body : String) : Bool
          return false if body.strip.empty?
          parsed_hash = ::JSON.parse(body).as_h?
          return false if parsed_hash.nil?
          error_hash = parsed_hash["error"]?.try(&.as_h?)
          return false if error_hash.nil?

          return true if error_hash["status"]?.try(&.as_s?) == "RESOURCE_EXHAUSTED"
          if errs = error_hash["errors"]?.try(&.as_a?)
            return errs.any? do |err_entry|
              entry_hash = err_entry.as_h?
              next false if entry_hash.nil?
              domain = entry_hash["domain"]?.try(&.as_s?)
              reason = entry_hash["reason"]?.try(&.as_s?)
              domain == "usageLimits" || (reason && RATE_LIMIT_REASONS.includes?(reason))
            end
          end
          false
        rescue ::JSON::ParseException
          false
        end

        private def parse_json_object!(body : String, op : String) : ::JSON::Any
          trimmed = body.strip
          raise UnknownSyncError.new("Google Calendar #{op} 响应体为空", "empty_json") if trimmed.empty?
          parsed = ::JSON.parse(trimmed)
          raise UnknownSyncError.new("Google Calendar #{op} 响应非 JSON 对象", "invalid_json") if parsed.as_h?.nil?
          parsed
        rescue ex : ::JSON::ParseException
          raise UnknownSyncError.new("Google Calendar #{op} JSON 解析失败：#{ex.message}", "invalid_json")
        end

        private def watch_renewal_required?(row : ::Sebas::Platform::Store::ExternalCollectionRow, now : Time) : Bool
          watch_id = row.watch_id
          watch_rid = row.watch_resource_id
          exp = row.watch_expiration
          return true if watch_id.nil? || watch_id.strip.empty?
          return true if watch_rid.nil? || watch_rid.strip.empty?
          return true if exp.nil? || exp.strip.empty?
          Time.parse_rfc3339(exp) <= now
        rescue Time::Format::Error
          true
        end

        # Google events.watch 返回毫秒级 Unix 时间戳字符串（如 "1764720000000"），归一为 UTC RFC3339
        private def normalize_watch_expiration(node : ::JSON::Any?) : String?
          return if node.nil?
          raw = node.as_s? || node.as_i64?.try(&.to_s)
          return if raw.nil? || raw.strip.empty?
          trimmed = raw.strip
          if trimmed =~ /\A\d+\z/
            ms = trimmed.to_i64?
            return if ms.nil? || ms <= 0
            return Time.unix_ms(ms).to_utc.to_rfc3339
          end
          Time.parse_rfc3339(trimmed).to_utc.to_rfc3339
        rescue Time::Format::Error | ArgumentError
          nil
        end

        private def normalize_header_etag(raw : String?) : String?
          return if raw.nil?
          trimmed = raw.strip
          trimmed.empty? ? nil : trimmed
        end

        private def weak_etag?(etag : String) : Bool
          etag.starts_with?("W/") || etag.starts_with?("w/")
        end

        private def extract_non_empty_string(node : ::JSON::Any?) : String?
          str = node.try(&.as_s?)
          return if str.nil?
          trimmed = str.strip
          trimmed.empty? ? nil : trimmed
        end

        private def self.lookup_header(headers : Hash(String, String), target_down : String) : String
          headers.each do |key, val|
            return val.strip if key.downcase == target_down
          end
          ""
        end
      end
    end
  end
end
