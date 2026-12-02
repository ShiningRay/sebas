require "digest/sha256"
require "json"

# 外部日历与 TODO 统一只读适配器契约（M6.1-WP2；契约 calendar-adapter-contract.md §2–§6）。
#
# 定位与反蔓延硬护栏（§1 / §2.1）：
# - 本文件只定义只读拉取与条件写前提探测五类接口：
#     list_collections / fetch_page / fetch_delta / probe_capabilities / preserve_raw
# - 明确禁止暴露 create_resource / update_resource / put_full_resource /
#   delete_resource / sync_bidirectional（M7 受控投影预留，M6 不提前引入）。
# - 三 provider（CalDAV / Google Calendar / Microsoft Graph）共用本抽象，
#   差异全部落在 CapabilityMatrix（三值：Supported / Unsupported / Unclaimed）与
#   各适配器内部，调用方（同步引擎、仓储、重估器）不得按 provider 名称分叉流程。
module Sebas
  module Orchestration
    module Calendar
      # 能力矩阵三值枚举（§4：零空格、零「假设支持」）
      enum CapabilitySupport
        Supported
        Unsupported
        Unclaimed

        def to_wire : String
          case self
          when Supported   then "supported"
          when Unsupported then "unsupported"
          when Unclaimed   then "unclaimed"
          else                  "unclaimed"
          end
        end
      end

      # 三 Provider 11 项能力矩阵（§4 完整结构，每格严格三值，无可选空格）
      struct CapabilityMatrix
        getter vevent_read_mirror : CapabilitySupport
        getter vtodo_read_mirror : CapabilitySupport
        getter valarm_preserve : CapabilitySupport
        getter recurrence_master_and_exception : CapabilitySupport
        getter recurrence_lossless_cross_platform : CapabilitySupport
        getter incremental_cursor : CapabilitySupport
        getter conditional_write_probe : CapabilitySupport
        getter server_rewrite_zero_diff : CapabilitySupport
        getter bidirectional_full_sync : CapabilitySupport
        getter change_push_hint : CapabilitySupport
        getter push_as_complete_changelog : CapabilitySupport

        def initialize(
          @vevent_read_mirror : CapabilitySupport = CapabilitySupport::Supported,
          @vtodo_read_mirror : CapabilitySupport = CapabilitySupport::Unclaimed,
          @valarm_preserve : CapabilitySupport = CapabilitySupport::Unclaimed,
          @recurrence_master_and_exception : CapabilitySupport = CapabilitySupport::Supported,
          @recurrence_lossless_cross_platform : CapabilitySupport = CapabilitySupport::Unclaimed,
          @incremental_cursor : CapabilitySupport = CapabilitySupport::Unclaimed,
          @conditional_write_probe : CapabilitySupport = CapabilitySupport::Supported,
          @server_rewrite_zero_diff : CapabilitySupport = CapabilitySupport::Unclaimed,
          @bidirectional_full_sync : CapabilitySupport = CapabilitySupport::Unsupported,
          @change_push_hint : CapabilitySupport = CapabilitySupport::Unclaimed,
          @push_as_complete_changelog : CapabilitySupport = CapabilitySupport::Unsupported,
        )
        end

        # §4.1 增量游标降级口径：仅明确 Supported 走服务端游标增量，
        # Unclaimed / Unsupported 一律降级为时间窗全量对账（window_full_scan）
        def delta_mode : String
          incremental_cursor.supported? ? "delta" : "window_full_scan"
        end

        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "vevent_read_mirror", vevent_read_mirror.to_wire
            json.field "vtodo_read_mirror", vtodo_read_mirror.to_wire
            json.field "valarm_preserve", valarm_preserve.to_wire
            json.field "recurrence_master_and_exception", recurrence_master_and_exception.to_wire
            json.field "recurrence_lossless_cross_platform", recurrence_lossless_cross_platform.to_wire
            json.field "incremental_cursor", incremental_cursor.to_wire
            json.field "conditional_write_probe", conditional_write_probe.to_wire
            json.field "server_rewrite_zero_diff", server_rewrite_zero_diff.to_wire
            json.field "bidirectional_full_sync", bidirectional_full_sync.to_wire
            json.field "change_push_hint", change_push_hint.to_wire
            json.field "push_as_complete_changelog", push_as_complete_changelog.to_wire
          end
        end
      end

      # 集合描述（list_collections 输出，§2）
      record CollectionDescriptor,
        provider : String,
        account_id : String,
        collection_id : String,
        name : String? = nil,
        collection_type : String = "calendar",
        access : String = "read_only",
        default_tz : String? = nil,
        declared_components : Array(String) = ["VEVENT"]

      # 原始载荷快照（preserve_raw 输出，§2 / §2.1）
      record RawSnapshot,
        content_type : String,
        encoding : String,
        payload : String,
        sha256 : String do
        def self.build(content_type : String, payload : String, encoding : String = "utf-8") : RawSnapshot
          new(content_type, encoding, payload, ::Digest::SHA256.hexdigest(payload))
        end
      end

      # 单资源下的逻辑实例草稿（主组件 original_recurrence_key = ""，例外为原开始键）。
      # 全天/浮动时间以 wall_start/wall_end 承载结束边界（start_at/end_at 仅在可
      # 确定精确 UTC 时刻时填写）；wall_end 为可选结束墙上时间，供观测窗交集判定。
      record MirrorInstanceDraft,
        original_recurrence_key : String = "",
        uid : String? = nil,
        series_id : String? = nil,
        kind : String = "event",
        busy : Bool? = true,
        all_day : Bool = false,
        start_at : String? = nil,
        end_at : String? = nil,
        wall_start : String? = nil,
        wall_end : String? = nil,
        wall_tz : String? = nil,
        todo_state : String? = nil,
        ambiguous_local_time : Bool = false

      # 单资源镜像草稿（第 2/4 类元数据 + 资源级 RawSnapshot + 名下逻辑实例）
      record MirrorResourceDraft,
        resource_id : String,
        raw : RawSnapshot,
        instances : Array(MirrorInstanceDraft),
        resource_href : String? = nil,
        etag : String? = nil,
        change_key : String? = nil,
        sequence : Int64? = nil,
        remote_updated_at : String? = nil

      # 同步观测作用域（§3.1.4 / §3.1.7）：
      # cursor_scope 为不透明作用域标识；任一端非空即视为声明了时间窗观测域
      # （半边缺失、格式错误或 start > end 均由引擎 fail-closed 拒绝推断删除）
      record SyncScope,
        cursor_scope : String,
        window_start : String? = nil,
        window_end : String? = nil do
        def windowed? : Bool
          !window_start.nil? || !window_end.nil?
        end
      end

      # 不透明同步游标（第 5 类：引擎只认 kind + value + scope，不解析内部格式）
      record SyncCursor,
        kind : String,
        value : String,
        scope : String

      # 单项/单资源局部错误（触发 partial_failure 而不丢失同批已成功对象）
      record ItemSyncError,
        resource_id : String?,
        code : String,
        message : String

      # 全量/时间窗分页响应（fetch_page 输出，§2）
      record PageResult,
        items : Array(MirrorResourceDraft),
        next_page_token : String? = nil,
        final_cursor : SyncCursor? = nil,
        item_errors : Array(ItemSyncError) = [] of ItemSyncError

      # 增量变更种类（fetch_delta 输出，§2）
      enum DeltaKind
        Upsert
        Delete
      end

      # 单条增量变更（Upsert 必带 resource；Delete 只需 resource_id）
      record DeltaChange,
        kind : DeltaKind,
        resource_id : String,
        resource : MirrorResourceDraft? = nil do
        def self.upsert(resource : MirrorResourceDraft) : DeltaChange
          new(DeltaKind::Upsert, resource.resource_id, resource)
        end

        def self.delete(resource_id : String) : DeltaChange
          new(DeltaKind::Delete, resource_id, nil)
        end
      end

      # 增量分页响应（fetch_delta 输出，§2：仅末页返回可落库的 next_cursor）
      record DeltaResult,
        changes : Array(DeltaChange),
        next_page_token : String? = nil,
        next_cursor : SyncCursor? = nil,
        item_errors : Array(ItemSyncError) = [] of ItemSyncError

      # ---- 同步异常层次（映射 §6 四失败态 + 410 游标失效 + 凭据撤销）----

      class SyncError < ::Exception
        getter code : String

        def initialize(message : String, @code : String = "sync_error")
          super(message)
        end
      end

      # 游标失效（Google HTTP 410 / CalDAV valid-sync-token 失败 / Graph deltaLink 失效）
      class CursorExpiredError < SyncError
        def initialize(message : String = "sync cursor expired", code : String = "cursor_expired")
          super(message, code)
        end
      end

      # 凭据失效或权限持久拒绝（401 / 403 → revoked）
      class AuthRevokedError < SyncError
        def initialize(message : String = "external connector authorization revoked", code : String = "auth_revoked")
          super(message, code)
        end
      end

      # 版本/状态冲突（conflicted → ExternalLink.sync_state = stale）
      class ConflictError < SyncError
        def initialize(message : String = "external resource version conflict", code : String = "conflicted")
          super(message, code)
        end
      end

      # 网络超时、响应截断或未知协议错误（unknown → fail-closed）
      class UnknownSyncError < SyncError
        def initialize(message : String = "unknown external sync error", code : String = "unknown")
          super(message, code)
        end
      end

      # 统一只读适配器抽象（§2 五操作；严禁在此或子类声明任何写回/双向同步方法）
      abstract class ReadOnlyCalendarAdapter
        abstract def provider : String

        abstract def list_collections(account_id : String) : Array(CollectionDescriptor)

        abstract def fetch_page(collection : CollectionDescriptor, scope : SyncScope,
                                page_token : String? = nil) : PageResult

        abstract def fetch_delta(collection : CollectionDescriptor, cursor : SyncCursor,
                                 page_token : String? = nil) : DeltaResult

        abstract def probe_capabilities(collection : CollectionDescriptor) : CapabilityMatrix

        # 原始载荷保留契约：原样交付上层本地留存并计算 SHA-256，不裁剪未知属性
        def preserve_raw(content_type : String, payload : String, encoding : String = "utf-8") : RawSnapshot
          RawSnapshot.build(content_type, payload, encoding)
        end
      end
    end
  end
end
