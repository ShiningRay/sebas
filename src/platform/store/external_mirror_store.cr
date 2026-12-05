require "db"
require "sqlite3"
require "digest/sha256"

# 外部日历/TODO 只读镜像仓储（M6.1-WP1）：Store 的 reopen 拆分——DDL 在
# store.cr 的 EXTERNAL_MIRROR_SCHEMA_V6（唯一定义处），本文件只承载读写方法
# （循 commitments_store.cr 同款拆分约定）。
#
# 契约：calendar-adapter-contract.md §3（六类同步元数据与主键）、§3.1（分列
# 存储与游标不变量）、§6.1（sync_state 四态映射）、§7（隐私档与六元展示）。
# 三条硬约束在此层落地：
# ① 重复 upsert 不产生第二行——逻辑实例唯一自然键是五元组复合主键
#   (provider, account_id, collection_id, resource_id, original_recurrence_key)，
#   UID/iCalUID 只是普通可查询列，绝不作跨平台或单表主键（禁 UID 归并，§3.1.1）；
# ② 游标与资源版本分列互不覆盖——第 4 类资源版本归 external_mirror_resources，
#   第 5 类同步游标与第 6 类变更订阅归 external_collections；资源/集合元数据
#   upsert 永不触碰游标与订阅，游标只经 set_collection_cursor! /
#   clear_collection_cursor! 显式前推或清除（前推事务边界归同步引擎 M6.1-WP2）；
# ③ 原文本地留存可完整重放——RawSnapshot 按四元组 (provider, account_id,
#   collection_id, resource_id) 归属资源级，写入校验 SHA-256，重放读取复验
#   SHA-256；逻辑实例行经复合键归属同一资源，同资源重拉差集收口与资源删除
#   均走 deleted_at 墓碑，不物理删除原文（§3.1.2/§3.1.7）。
#
# 引用完整性：SQLite 外键需连接级 PRAGMA foreign_keys=ON 才生效，DDL 声明
# 完整复合 REFERENCES（开启外键时零悬空外键），同时仓储在应用层前置存在性
# 校验以在默认连接配置下同样 fail-closed（单写者 pool=1 下检查-插入串行）。
module Sebas
  module Platform
    module Store
      # ---- 行记录（Store 模块级：调用方以 Store::ExternalCollectionRow 引用）----

      # 集合通道行：第 1 类作用域 + 集合描述 + 第 5 类同步游标 + 第 6 类变更订阅
      # + 六元展示的集合侧字段（access/sync_direction/privacy_profile/
      # last_reconcile_status）
      record ExternalCollectionRow,
        provider : String, account_id : String, collection_id : String, name : String?,
        collection_type : String, access : String, default_tz : String?,
        declared_components : String?, delta_mode : String, privacy_profile : String,
        sync_direction : String, cursor_kind : String?, cursor_value : String?,
        cursor_scope : String?, watch_id : String?, watch_resource_id : String?,
        watch_expiration : String?, last_reconcile_status : String?,
        last_reconciled_at : String?, enabled : Bool, created_at : String, updated_at : String,
        auth_blocked : Bool = false, auth_failed_count : Int32 = 0,
        last_auth_error : String? = nil, next_auth_probe_at : String? = nil

      # 资源级镜像行：第 2 类资源定位 + 第 4 类资源版本（与集合游标物理分表）
      # + RawSnapshot 原文本地留存（content_type/encoding/payload/sha256）
      record ExternalResourceRow,
        provider : String, account_id : String, collection_id : String, resource_id : String,
        resource_href : String?, etag : String?, change_key : String?, sequence : Int64?,
        remote_updated_at : String?, raw_content_type : String, raw_encoding : String,
        raw_payload : String, raw_sha256 : String, raw_fetched_at : String,
        deleted_at : String?, created_at : String, updated_at : String do
        def valid_raw_checksum? : Bool
          ::Digest::SHA256.hexdigest(raw_payload) == raw_sha256
        end
      end

      # 逻辑实例行：第 3 类重复身份（uid/series_id/original_recurrence_key）
      # + 可观察投影（kind/busy/时间列/todo_state/ambiguous_local_time/deleted_at）。
      # 非重复或整资源主组件 original_recurrence_key = ""（§3.1.1）。
      # wall_start/wall_end 承载全天与浮动时间的起止墙上时间（结束边界供观测窗交集判定）。
      record ExternalInstanceRow,
        provider : String, account_id : String, collection_id : String, resource_id : String,
        original_recurrence_key : String, uid : String?, series_id : String?, kind : String,
        busy : Bool?, all_day : Bool, start_at : String?, end_at : String?,
        wall_start : String?, wall_tz : String?, todo_state : String?,
        ambiguous_local_time : Bool, deleted_at : String?, created_at : String, updated_at : String,
        wall_end : String? = nil

      # 显式关联行（语义文档 §2.10 + 适配器契约 §3.1.6/§6.1/§7）：
      # 内部对象经五元组复合键指向外部镜像实例，携带来源/写入方/权限/同步方向/
      # 隐私档/同步状态/最后对账结果。
      record ExternalLinkRow,
        id : String, subject_type : String, subject_id : String, provider : String,
        account_id : String, collection_id : String, resource_id : String,
        original_recurrence_key : String, writer : String, access : String,
        sync_direction : String, privacy_profile : String, sync_state : String,
        last_reconcile_status : String, last_reconciled_at : String?,
        created_at : String, updated_at : String do
        # 对齐 commitments-calendar-semantics.md §2.10 的 external_id 语义
        def external_id : String
          resource_id
        end
      end

      # Store include 本 module 获得外部镜像四表读写方法（include 行在 store.cr class Store 内）。
      module ExternalMirrorStoreMethods
        # 领域枚举保留 todoist，M6 三 provider 实现范围为 caldav/google/microsoft
        EXTERNAL_PROVIDERS = ["caldav", "google", "microsoft", "todoist"]
        CURSOR_KINDS       = ["caldav_sync_token", "google_sync_token", "graph_delta_link"]
        RECONCILE_STATUSES = ["synced", "stale", "conflicted", "partial_failure", "unknown", "revoked"]
        LINK_SYNC_STATES   = ["synced", "stale", "failed", "revoked"]

        # 适配器契约 §6.1：运行/对账状态 → ExternalLink.sync_state 的唯一权威映射
        def self.sync_state_for_reconcile(status : String) : String
          case status
          when "synced"                     then "synced"
          when "stale", "conflicted"        then "stale"
          when "partial_failure", "unknown" then "failed"
          when "revoked"                    then "revoked"
          else
            raise ::Sebas::Platform::Store::StoreError.new(
              "对账状态 #{status} 不在六值枚举（§6/§6.1）")
          end
        end

        # ---- external_collections：集合通道登记与通道状态 ----

        # 集合登记（幂等 upsert）：仅更新集合描述、权限与能力面——第 5 类同步游标、
        # 第 6 类变更订阅、对账结果与停用态（enabled）均保留原值，重新登记绝不静默
        # 覆写游标或复活已停用集合（§3.1.3 / §7）
        def upsert_external_collection(row : ExternalCollectionRow) : Nil
          @db.exec(
            "INSERT INTO external_collections (provider, account_id, collection_id, name, collection_type, " \
            "access, default_tz, declared_components, delta_mode, privacy_profile, sync_direction, " \
            "cursor_kind, cursor_value, cursor_scope, watch_id, watch_resource_id, watch_expiration, " \
            "last_reconcile_status, last_reconciled_at, enabled, created_at, updated_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) " \
            "ON CONFLICT (provider, account_id, collection_id) DO UPDATE SET " \
            "name = excluded.name, collection_type = excluded.collection_type, access = excluded.access, " \
            "default_tz = excluded.default_tz, declared_components = excluded.declared_components, " \
            "delta_mode = excluded.delta_mode, privacy_profile = excluded.privacy_profile, " \
            "updated_at = excluded.updated_at",
            row.provider, row.account_id, row.collection_id, row.name, row.collection_type,
            row.access, row.default_tz, row.declared_components, row.delta_mode,
            row.privacy_profile, row.sync_direction, row.cursor_kind, row.cursor_value,
            row.cursor_scope, row.watch_id, row.watch_resource_id, row.watch_expiration,
            row.last_reconcile_status, row.last_reconciled_at, row.enabled ? 1 : 0,
            row.created_at, row.updated_at
          )
        end

        def external_collection?(provider : String, account_id : String,
                                 collection_id : String) : ExternalCollectionRow?
          @db.query_one?(
            "SELECT #{EXTERNAL_COLLECTION_COLUMNS} FROM external_collections " \
            "WHERE provider = ? AND account_id = ? AND collection_id = ?",
            provider, account_id, collection_id
          ) { |result_set| read_external_collection(result_set) }
        end

        def external_collection(provider : String, account_id : String,
                                collection_id : String) : ExternalCollectionRow
          row = external_collection?(provider, account_id, collection_id)
          raise ::Sebas::Platform::Store::StoreError.new(
            "外部集合 #{provider}/#{account_id}/#{collection_id} 不存在") if row.nil?
          row
        end

        def external_collections(account_id : String? = nil,
                                 enabled_only : Bool = false) : Array(ExternalCollectionRow)
          rows = [] of ExternalCollectionRow
          clauses = ["1 = 1"]
          params = [] of ::DB::Any
          unless account_id.nil?
            clauses << "account_id = ?"
            params << account_id
          end
          clauses << "enabled = 1" if enabled_only
          @db.query(
            "SELECT #{EXTERNAL_COLLECTION_COLUMNS} FROM external_collections WHERE #{clauses.join(" AND ")} " \
            "ORDER BY provider, account_id, collection_id",
            args: params
          ) do |result_set|
            result_set.each { rows << read_external_collection(result_set) }
          end
          rows
        end

        # 游标前推（§3.1.4 的存储侧入口）：唯一合法的游标写入点，同步引擎只在
        # 完整一轮分页全部成功且镜像写入提交后调用；仅更新第 5 类游标三列，
        # 不触碰变更订阅与资源版本列
        def set_collection_cursor!(provider : String, account_id : String, collection_id : String,
                                   cursor_kind : String, cursor_value : String,
                                   cursor_scope : String) : Nil
          unless CURSOR_KINDS.includes?(cursor_kind)
            raise ::Sebas::Platform::Store::StoreError.new("游标类型 #{cursor_kind} 非法")
          end
          if cursor_value.empty? || cursor_scope.empty?
            raise ::Sebas::Platform::Store::StoreError.new("游标值与作用域均不能为空（§3.1.4）")
          end
          changed = @db.exec(
            "UPDATE external_collections SET cursor_kind = ?, cursor_value = ?, cursor_scope = ?, updated_at = ? " \
            "WHERE provider = ? AND account_id = ? AND collection_id = ?",
            cursor_kind, cursor_value, cursor_scope, now, provider, account_id, collection_id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "外部集合 #{provider}/#{account_id}/#{collection_id} 不存在，游标前推拒绝") if changed == 0
        end

        # 游标清除（§3.1.5 CursorExpired / 410 / cursor_scope 变化）：先清旧游标再全量重建
        def clear_collection_cursor!(provider : String, account_id : String,
                                     collection_id : String) : Nil
          changed = @db.exec(
            "UPDATE external_collections SET cursor_kind = NULL, cursor_value = NULL, " \
            "cursor_scope = NULL, updated_at = ? WHERE provider = ? AND account_id = ? AND collection_id = ?",
            now, provider, account_id, collection_id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "外部集合 #{provider}/#{account_id}/#{collection_id} 不存在，游标清除拒绝") if changed == 0
        end

        # 变更订阅登记/清除（第 6 类；CalDAV 不宣称时保持 NULL，§4.1）；不触碰游标列
        def set_collection_watch!(provider : String, account_id : String, collection_id : String,
                                  watch_id : String?, watch_resource_id : String?,
                                  watch_expiration : String?) : Nil
          changed = @db.exec(
            "UPDATE external_collections SET watch_id = ?, watch_resource_id = ?, watch_expiration = ?, " \
            "updated_at = ? WHERE provider = ? AND account_id = ? AND collection_id = ?",
            watch_id, watch_resource_id, watch_expiration, now, provider, account_id, collection_id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "外部集合 #{provider}/#{account_id}/#{collection_id} 不存在，订阅登记拒绝") if changed == 0
        end

        # 最后对账结果（六元展示末元，§7）：只写对账状态与时间戳，失败时不前推游标；
        # 停用须经 revoke_collection! 同事务置 enabled=0 与关联 revoked，禁止在此直写 revoked
        def record_collection_reconcile!(provider : String, account_id : String, collection_id : String,
                                         status : String, reconciled_at : String) : Nil
          if status == "revoked"
            raise ::Sebas::Platform::Store::StoreError.new(
              "集合停用须经 revoke_collection! 同事务执行，禁止通过 record_collection_reconcile! 直写 revoked")
          end
          unless RECONCILE_STATUSES.includes?(status)
            raise ::Sebas::Platform::Store::StoreError.new(
              "对账状态 #{status} 不在六值枚举（§6/§6.1）")
          end
          changed = @db.exec(
            "UPDATE external_collections SET last_reconcile_status = ?, last_reconciled_at = ?, " \
            "updated_at = ? WHERE provider = ? AND account_id = ? AND collection_id = ?",
            status, reconciled_at, now, provider, account_id, collection_id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "外部集合 #{provider}/#{account_id}/#{collection_id} 不存在，对账结果登记拒绝") if changed == 0
        end

        # 连接器停用（§7 停用边界）：**运维停用**语义——停用集合拉取并将该集合下
        # 全部 external_links 同事务置为 revoked；保留本地 Commitment、镜像历史与
        # 原文快照。
        #
        # #524 起停止复用：凭据失效不再走这里（那会永久钉死集合），改走
        # `record_collection_auth_failure!` 的 auth_blocked 通道。停用时顺手清掉
        # auth_* 状态，避免「已运维停用但仍显示凭据退避中」的矛盾展示。
        def revoke_collection!(provider : String, account_id : String, collection_id : String,
                               revoked_at : String) : Int64
          ts = now
          revoked_links = 0_i64
          @db.transaction do |tx|
            connection = tx.connection
            changed = connection.exec(
              "UPDATE external_collections SET enabled = 0, auth_blocked = 0, auth_failed_count = 0, " \
              "last_auth_error = NULL, next_auth_probe_at = NULL, " \
              "last_reconcile_status = 'revoked', " \
              "last_reconciled_at = ?, updated_at = ? WHERE provider = ? AND account_id = ? AND collection_id = ?",
              revoked_at, ts, provider, account_id, collection_id
            ).rows_affected
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部集合 #{provider}/#{account_id}/#{collection_id} 不存在，停用拒绝") if changed == 0
            revoked_links = connection.exec(
              "UPDATE external_links SET sync_state = 'revoked', last_reconcile_status = 'revoked', " \
              "last_reconciled_at = ?, updated_at = ? " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ?",
              revoked_at, ts, provider, account_id, collection_id
            ).rows_affected
          end
          revoked_links
        end

        # 凭据失效登记（#524）：与运维停用**分列**——enabled 保持 1，只置
        # auth_blocked=1；同事务把该集合关联置 revoked（展示口径不变：链路确实
        # 断了），并累加失败计数、记录最近错误码与下一次允许探测的时刻。
        #
        # 返回 {失败次数, 下一次允许探测的时刻}。退避策略见
        # `self.auth_backoff_seconds`：重复拿坏 token 打 provider 没有收益，
        # 但退避到期后必须允许再试——否则就退回本 issue 的「永久停摆」。
        def record_collection_auth_failure!(provider : String, account_id : String, collection_id : String,
                                            failed_at : String, error_code : String) : Tuple(Int32, String)
          ts = now
          count = 0
          next_probe_at = failed_at
          @db.transaction do |tx|
            connection = tx.connection
            previous = connection.query_one?(
              "SELECT auth_failed_count FROM external_collections " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ?",
              provider, account_id, collection_id
            ) { |result_set| result_set.read(Int64) }
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部集合 #{provider}/#{account_id}/#{collection_id} 不存在，凭据失效登记拒绝") if previous.nil?
            count = previous.to_i32 + 1
            next_probe_at = (Time.parse_rfc3339(failed_at) +
                             ExternalMirrorStoreMethods.auth_backoff_seconds(count).seconds).to_rfc3339
            connection.exec(
              "UPDATE external_collections SET auth_blocked = 1, auth_failed_count = ?, " \
              "last_auth_error = ?, next_auth_probe_at = ?, " \
              "last_reconcile_status = 'revoked', last_reconciled_at = ?, updated_at = ? " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ?",
              count, error_code, next_probe_at, failed_at, ts, provider, account_id, collection_id
            )
            connection.exec(
              "UPDATE external_links SET sync_state = 'revoked', last_reconcile_status = 'revoked', " \
              "last_reconciled_at = ?, updated_at = ? " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ?",
              failed_at, ts, provider, account_id, collection_id
            )
          end
          {count, next_probe_at}
        end

        # 凭据恢复（自动）：探测成功后清 auth 状态，并把该集合下仅因凭据失效
        # 而 revoked 的关联退回 stale（reconcile 随后按真实结果覆盖）。只在
        # auth_blocked=1 时生效——正常集合是幂等 no-op，返回 0。
        def clear_collection_auth_block!(provider : String, account_id : String, collection_id : String,
                                         cleared_at : String) : Int64
          ts = now
          restored = 0_i64
          @db.transaction do |tx|
            connection = tx.connection
            changed = connection.exec(
              "UPDATE external_collections SET auth_blocked = 0, auth_failed_count = 0, " \
              "last_auth_error = NULL, next_auth_probe_at = NULL, updated_at = ? " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ? AND auth_blocked = 1",
              ts, provider, account_id, collection_id
            ).rows_affected
            next if changed == 0
            restored = connection.exec(
              "UPDATE external_links SET sync_state = 'stale', last_reconcile_status = 'stale', " \
              "last_reconciled_at = ?, updated_at = ? " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ? AND sync_state = 'revoked'",
              cleared_at, ts, provider, account_id, collection_id
            ).rows_affected
          end
          restored
        end

        # 运维显式恢复入口（#524）：把集合从停用 / 凭据失效拉回可用态——
        # enabled=1、清空 auth_* 状态、对账状态 revoked → stale，并把该集合下
        # revoked 关联退回 stale；**游标保留**（已实测可行：恢复后走 delta 即可）。
        # 返回被恢复的关联数。
        def restore_collection!(provider : String, account_id : String, collection_id : String,
                                restored_at : String) : Int64
          ts = now
          restored = 0_i64
          @db.transaction do |tx|
            connection = tx.connection
            changed = connection.exec(
              "UPDATE external_collections SET enabled = 1, auth_blocked = 0, auth_failed_count = 0, " \
              "last_auth_error = NULL, next_auth_probe_at = NULL, " \
              "last_reconcile_status = CASE WHEN last_reconcile_status = 'revoked' " \
              "THEN 'stale' ELSE last_reconcile_status END, updated_at = ? " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ?",
              ts, provider, account_id, collection_id
            ).rows_affected
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部集合 #{provider}/#{account_id}/#{collection_id} 不存在，恢复拒绝") if changed == 0
            restored = connection.exec(
              "UPDATE external_links SET sync_state = 'stale', last_reconcile_status = 'stale', " \
              "last_reconciled_at = ?, updated_at = ? " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ? AND sync_state = 'revoked'",
              restored_at, ts, provider, account_id, collection_id
            ).rows_affected
          end
          restored
        end

        # 凭据失效退避（#524 落地要点 3）：指数退避，首次 60s，翻倍到 30 分钟封顶。
        # 重复拿坏 token 打 provider 既无收益又可能触发风控；封顶保证「换好 token
        # 后最多半小时自愈」，不需要人工删库或重启。
        AUTH_BACKOFF_BASE_SECONDS =    60
        AUTH_BACKOFF_MAX_SECONDS  = 1_800

        def self.auth_backoff_seconds(failure_count : Int32) : Int32
          return 0 if failure_count <= 0

          exponent = failure_count - 1
          exponent = 10 if exponent > 10 # 2^10 已超过封顶，避免移位溢出
          Math.min(AUTH_BACKOFF_BASE_SECONDS * (1 << exponent), AUTH_BACKOFF_MAX_SECONDS)
        end

        # ---- external_mirror_resources：资源级镜像（版本列 + 原文留存）----

        # 资源 upsert：同一四元组 (provider, account_id, collection_id, resource_id)
        # 原地更新不产生第二行；写入前强校验 raw_payload 非空且 raw_sha256 匹配
        # SHA-256（空串自动补算），保留 created_at，复活 deleted_at = NULL；
        # 绝不触碰 external_collections 游标列
        def upsert_external_resource(row : ExternalResourceRow) : ExternalResourceRow
          unless external_collection?(row.provider, row.account_id, row.collection_id)
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部集合 #{row.provider}/#{row.account_id}/#{row.collection_id} 未登记，资源写入拒绝")
          end
          sha = verified_raw_sha256(row.raw_payload, row.raw_sha256)
          exec_upsert_resource(@db, row, sha)
          external_resource(row.provider, row.account_id, row.collection_id, row.resource_id)
        end

        # 资源 + 逻辑实例原子 upsert（§3.1.2 资源级原文归属）：
        # CalDAV 单个 .ics 可含主重复组件与多条 RECURRENCE-ID 例外——单事务内
        # 落盘原文快照与全部逻辑实例；reconcile_removed_instances=true 时将同
        # resource_id 下不再出现的旧存活例外标 deleted_at 墓碑收口
        def upsert_external_resource_with_instances(resource : ExternalResourceRow,
                                                    instances : Array(ExternalInstanceRow),
                                                    reconcile_removed_instances : Bool = false,
                                                    deleted_at : String? = nil) : ExternalResourceRow
          unless external_collection?(resource.provider, resource.account_id, resource.collection_id)
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部集合 #{resource.provider}/#{resource.account_id}/#{resource.collection_id} 未登记，资源写入拒绝")
          end
          sha = verified_raw_sha256(resource.raw_payload, resource.raw_sha256)
          instances.each do |inst|
            unless inst.provider == resource.provider && inst.account_id == resource.account_id &&
                   inst.collection_id == resource.collection_id && inst.resource_id == resource.resource_id
              raise ::Sebas::Platform::Store::StoreError.new(
                "逻辑实例归属 #{inst.provider}/#{inst.account_id}/#{inst.collection_id}/#{inst.resource_id} " \
                "与资源 #{resource.provider}/#{resource.account_id}/#{resource.collection_id}/#{resource.resource_id} 不一致")
            end
          end
          @db.transaction do |tx|
            connection = tx.connection
            exec_upsert_resource(connection, resource, sha)
            kept_keys = Set(String).new
            instances.each do |inst|
              kept_keys << inst.original_recurrence_key
              exec_upsert_instance(connection, inst)
            end
            if reconcile_removed_instances
              tombstone_ts = deleted_at || resource.updated_at
              existing_keys = [] of String
              connection.query(
                "SELECT original_recurrence_key FROM external_mirror_instances " \
                "WHERE provider = ? AND account_id = ? AND collection_id = ? AND resource_id = ? " \
                "AND deleted_at IS NULL",
                resource.provider, resource.account_id, resource.collection_id, resource.resource_id
              ) do |result_set|
                result_set.each { existing_keys << result_set.read(String) }
              end
              existing_keys.each do |key|
                next if kept_keys.includes?(key)
                connection.exec(
                  "UPDATE external_mirror_instances SET deleted_at = ?, updated_at = ? " \
                  "WHERE provider = ? AND account_id = ? AND collection_id = ? AND resource_id = ? " \
                  "AND original_recurrence_key = ? AND deleted_at IS NULL",
                  tombstone_ts, tombstone_ts, resource.provider, resource.account_id,
                  resource.collection_id, resource.resource_id, key
                )
              end
            end
          end
          external_resource(resource.provider, resource.account_id, resource.collection_id, resource.resource_id)
        end

        def external_resource?(provider : String, account_id : String, collection_id : String,
                               resource_id : String) : ExternalResourceRow?
          @db.query_one?(
            "SELECT #{EXTERNAL_RESOURCE_COLUMNS} FROM external_mirror_resources " \
            "WHERE provider = ? AND account_id = ? AND collection_id = ? AND resource_id = ?",
            provider, account_id, collection_id, resource_id
          ) { |result_set| read_external_resource(result_set) }
        end

        def external_resource(provider : String, account_id : String, collection_id : String,
                              resource_id : String) : ExternalResourceRow
          row = external_resource?(provider, account_id, collection_id, resource_id)
          raise ::Sebas::Platform::Store::StoreError.new(
            "外部资源 #{provider}/#{account_id}/#{collection_id}/#{resource_id} 不存在") if row.nil?
          row
        end

        # 原文重放读取（验收③）：从本地完整读出 RawSnapshot 并复验 SHA-256，
        # 不依赖远端回取；摘要不匹配 fail-closed 抛错，防止解析损坏原文
        def replay_external_raw(provider : String, account_id : String, collection_id : String,
                                resource_id : String) : ExternalResourceRow
          row = external_resource(provider, account_id, collection_id, resource_id)
          unless row.valid_raw_checksum?
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部资源 #{provider}/#{account_id}/#{collection_id}/#{resource_id} 原文 SHA-256 校验失败")
          end
          row
        end

        # 差集删除收口（§3.1.7 同观测域）：同事务给资源与名下存活实例落 deleted_at
        # 墓碑，不物理删——原文与版本列保留，重放与审计不依赖远端回取
        def mark_resource_deleted!(provider : String, account_id : String, collection_id : String,
                                   resource_id : String, deleted_at : String) : Nil
          ts = now
          @db.transaction do |tx|
            connection = tx.connection
            changed = connection.exec(
              "UPDATE external_mirror_resources SET deleted_at = ?, updated_at = ? " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ? AND resource_id = ? AND deleted_at IS NULL",
              deleted_at, ts, provider, account_id, collection_id, resource_id
            ).rows_affected
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部资源 #{provider}/#{account_id}/#{collection_id}/#{resource_id} 不存在或已墓碑，删除收口拒绝") if changed == 0
            connection.exec(
              "UPDATE external_mirror_instances SET deleted_at = ?, updated_at = ? " \
              "WHERE provider = ? AND account_id = ? AND collection_id = ? AND resource_id = ? AND deleted_at IS NULL",
              deleted_at, ts, provider, account_id, collection_id, resource_id
            )
          end
        end

        def live_resources(provider : String, account_id : String,
                           collection_id : String) : Array(ExternalResourceRow)
          rows = [] of ExternalResourceRow
          @db.query(
            "SELECT #{EXTERNAL_RESOURCE_COLUMNS} FROM external_mirror_resources " \
            "WHERE provider = ? AND account_id = ? AND collection_id = ? AND deleted_at IS NULL " \
            "ORDER BY resource_id",
            provider, account_id, collection_id
          ) do |result_set|
            result_set.each { rows << read_external_resource(result_set) }
          end
          rows
        end

        # ---- external_mirror_instances：逻辑实例（五元组复合主键）----

        # 实例 upsert：同一五元组原地更新，绝不产生第二行（验收①，复合 PK 强制）。
        # 集合未登记、资源不存在或父资源已落墓碑（deleted_at 非空）均 fail-closed——
        # 复活已删资源须经 upsert_external_resource / upsert_external_resource_with_instances，
        # 防止「父资源已墓碑、子实例存活」的视图分裂
        def upsert_external_instance(row : ExternalInstanceRow) : ExternalInstanceRow
          unless external_collection?(row.provider, row.account_id, row.collection_id)
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部集合 #{row.provider}/#{row.account_id}/#{row.collection_id} 未登记，实例写入拒绝")
          end
          resource = external_resource?(row.provider, row.account_id, row.collection_id, row.resource_id)
          if resource.nil?
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部资源 #{row.provider}/#{row.account_id}/#{row.collection_id}/#{row.resource_id} 不存在，实例写入拒绝")
          end
          unless resource.deleted_at.nil?
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部资源 #{row.provider}/#{row.account_id}/#{row.collection_id}/#{row.resource_id} 已墓碑，" \
              "实例写入拒绝（须先经资源 upsert 复活）")
          end
          exec_upsert_instance(@db, row)
          external_instance(row.provider, row.account_id, row.collection_id,
            row.resource_id, row.original_recurrence_key)
        end

        def external_instance?(provider : String, account_id : String, collection_id : String,
                               resource_id : String,
                               original_recurrence_key : String = "") : ExternalInstanceRow?
          @db.query_one?(
            "SELECT #{EXTERNAL_INSTANCE_COLUMNS} FROM external_mirror_instances " \
            "WHERE provider = ? AND account_id = ? AND collection_id = ? AND resource_id = ? " \
            "AND original_recurrence_key = ?",
            provider, account_id, collection_id, resource_id, original_recurrence_key
          ) { |result_set| read_external_instance(result_set) }
        end

        def external_instance(provider : String, account_id : String, collection_id : String,
                              resource_id : String,
                              original_recurrence_key : String = "") : ExternalInstanceRow
          row = external_instance?(provider, account_id, collection_id, resource_id, original_recurrence_key)
          raise ::Sebas::Platform::Store::StoreError.new(
            "镜像实例 #{provider}/#{account_id}/#{collection_id}/#{resource_id}/#{original_recurrence_key} 不存在") if row.nil?
          row
        end

        # 集合内存活实例（资源与实例均未墓碑）；差集删除对账的目标域（§3.1.7）
        def live_instances(provider : String, account_id : String,
                           collection_id : String) : Array(ExternalInstanceRow)
          rows = [] of ExternalInstanceRow
          @db.query(
            "SELECT #{EXTERNAL_INSTANCE_COLUMNS.split(", ").map { |column| "i.#{column}" }.join(", ")} " \
            "FROM external_mirror_instances i " \
            "JOIN external_mirror_resources r ON r.provider = i.provider AND r.account_id = i.account_id " \
            "AND r.collection_id = i.collection_id AND r.resource_id = i.resource_id " \
            "WHERE i.provider = ? AND i.account_id = ? AND i.collection_id = ? " \
            "AND r.deleted_at IS NULL AND i.deleted_at IS NULL " \
            "ORDER BY i.uid, i.resource_id, i.original_recurrence_key",
            provider, account_id, collection_id
          ) do |result_set|
            result_set.each { rows << read_external_instance(result_set) }
          end
          rows
        end

        def instances_for_resource(provider : String, account_id : String, collection_id : String,
                                   resource_id : String,
                                   include_deleted : Bool = false) : Array(ExternalInstanceRow)
          rows = [] of ExternalInstanceRow
          sql = "SELECT #{EXTERNAL_INSTANCE_COLUMNS} FROM external_mirror_instances " \
                "WHERE provider = ? AND account_id = ? AND collection_id = ? AND resource_id = ?"
          sql += " AND deleted_at IS NULL" unless include_deleted
          sql += " ORDER BY original_recurrence_key"
          @db.query(sql, provider, account_id, collection_id, resource_id) do |result_set|
            result_set.each { rows << read_external_instance(result_set) }
          end
          rows
        end

        # 按单集合内 UID 查询系列成员（UID 非主键，明确限定在单集合内，§3.1.1 禁跨平台归并）
        def instances_by_uid(provider : String, account_id : String, collection_id : String,
                             uid : String, include_deleted : Bool = false) : Array(ExternalInstanceRow)
          rows = [] of ExternalInstanceRow
          sql = "SELECT #{EXTERNAL_INSTANCE_COLUMNS} FROM external_mirror_instances " \
                "WHERE provider = ? AND account_id = ? AND collection_id = ? AND uid = ?"
          sql += " AND deleted_at IS NULL" unless include_deleted
          sql += " ORDER BY resource_id, original_recurrence_key"
          @db.query(sql, provider, account_id, collection_id, uid) do |result_set|
            result_set.each { rows << read_external_instance(result_set) }
          end
          rows
        end

        # ---- external_links：内部对象 ↔ 外部资源显式关联 ----

        # 关联 upsert：同一内部对象与同一外部逻辑实例重复关联不产生第二行，
        # 保留原 id 与 created_at（绝不静默漂移既有 id）；sync_state 与
        # last_reconcile_status 一致性由前置校验 + DB CHECK 双重强制（§6.1）。
        # 目标镜像实例不存在时 fail-closed 拒绝
        def upsert_external_link(row : ExternalLinkRow) : ExternalLinkRow
          unless external_instance?(row.provider, row.account_id, row.collection_id,
                   row.resource_id, row.original_recurrence_key)
            raise ::Sebas::Platform::Store::StoreError.new(
              "镜像实例 #{row.provider}/#{row.account_id}/#{row.collection_id}/#{row.resource_id}/" \
              "#{row.original_recurrence_key} 不存在，关联写入拒绝")
          end
          expected_state = ExternalMirrorStoreMethods.sync_state_for_reconcile(row.last_reconcile_status)
          unless row.sync_state == expected_state
            raise ::Sebas::Platform::Store::StoreError.new(
              "外部关联 sync_state=#{row.sync_state} 与 last_reconcile_status=#{row.last_reconcile_status} " \
              "矛盾（§6.1 期望 #{expected_state}）")
          end
          @db.exec(
            "INSERT INTO external_links (id, subject_type, subject_id, provider, account_id, collection_id, " \
            "resource_id, original_recurrence_key, writer, access, sync_direction, privacy_profile, " \
            "sync_state, last_reconcile_status, last_reconciled_at, created_at, updated_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) " \
            "ON CONFLICT (subject_type, subject_id, provider, account_id, collection_id, resource_id, " \
            "original_recurrence_key) DO UPDATE SET writer = excluded.writer, access = excluded.access, " \
            "sync_direction = excluded.sync_direction, privacy_profile = excluded.privacy_profile, " \
            "sync_state = excluded.sync_state, last_reconcile_status = excluded.last_reconcile_status, " \
            "last_reconciled_at = excluded.last_reconciled_at, updated_at = excluded.updated_at",
            row.id, row.subject_type, row.subject_id, row.provider, row.account_id, row.collection_id,
            row.resource_id, row.original_recurrence_key, row.writer, row.access, row.sync_direction,
            row.privacy_profile, row.sync_state, row.last_reconcile_status, row.last_reconciled_at,
            row.created_at, row.updated_at
          )
          @db.query_one(
            "SELECT #{EXTERNAL_LINK_COLUMNS} FROM external_links " \
            "WHERE subject_type = ? AND subject_id = ? AND provider = ? AND account_id = ? " \
            "AND collection_id = ? AND resource_id = ? AND original_recurrence_key = ?",
            row.subject_type, row.subject_id, row.provider, row.account_id, row.collection_id,
            row.resource_id, row.original_recurrence_key
          ) { |result_set| read_external_link(result_set) }
        end

        def external_link?(id : String) : ExternalLinkRow?
          @db.query_one?(
            "SELECT #{EXTERNAL_LINK_COLUMNS} FROM external_links WHERE id = ?", id
          ) { |result_set| read_external_link(result_set) }
        end

        def external_link(id : String) : ExternalLinkRow
          row = external_link?(id)
          raise ::Sebas::Platform::Store::StoreError.new("外部关联 #{id} 不存在") if row.nil?
          row
        end

        def external_links_for_subject(subject_type : String, subject_id : String) : Array(ExternalLinkRow)
          rows = [] of ExternalLinkRow
          @db.query(
            "SELECT #{EXTERNAL_LINK_COLUMNS} FROM external_links " \
            "WHERE subject_type = ? AND subject_id = ? " \
            "ORDER BY provider, account_id, collection_id, resource_id, original_recurrence_key",
            subject_type, subject_id
          ) do |result_set|
            result_set.each { rows << read_external_link(result_set) }
          end
          rows
        end

        # 按外部逻辑实例反查受影响的内部对象（M6.3 重估链路入口）
        def external_links_for_instance(provider : String, account_id : String, collection_id : String,
                                        resource_id : String,
                                        original_recurrence_key : String = "") : Array(ExternalLinkRow)
          rows = [] of ExternalLinkRow
          @db.query(
            "SELECT #{EXTERNAL_LINK_COLUMNS} FROM external_links " \
            "WHERE provider = ? AND account_id = ? AND collection_id = ? AND resource_id = ? " \
            "AND original_recurrence_key = ? ORDER BY subject_type, subject_id",
            provider, account_id, collection_id, resource_id, original_recurrence_key
          ) do |result_set|
            result_set.each { rows << read_external_link(result_set) }
          end
          rows
        end

        # 按单资源反查受影响的内部关联（覆盖该资源主组件与全部例外实例）
        def external_links_for_resource(provider : String, account_id : String, collection_id : String,
                                        resource_id : String) : Array(ExternalLinkRow)
          rows = [] of ExternalLinkRow
          @db.query(
            "SELECT #{EXTERNAL_LINK_COLUMNS} FROM external_links " \
            "WHERE provider = ? AND account_id = ? AND collection_id = ? AND resource_id = ? " \
            "ORDER BY original_recurrence_key, subject_type, subject_id",
            provider, account_id, collection_id, resource_id
          ) do |result_set|
            result_set.each { rows << read_external_link(result_set) }
          end
          rows
        end

        # 按集合列出所有外部关联（供同步引擎对账收敛与失败态标注）
        def external_links_for_collection(provider : String, account_id : String,
                                          collection_id : String) : Array(ExternalLinkRow)
          rows = [] of ExternalLinkRow
          @db.query(
            "SELECT #{EXTERNAL_LINK_COLUMNS} FROM external_links " \
            "WHERE provider = ? AND account_id = ? AND collection_id = ? " \
            "ORDER BY resource_id, original_recurrence_key, subject_type, subject_id",
            provider, account_id, collection_id
          ) do |result_set|
            result_set.each { rows << read_external_link(result_set) }
          end
          rows
        end

        # 关联对账状态更新（§6.1 唯一口径）：由 last_reconcile_status 自动派生
        # sync_state 并同语句写回，确保两列恒保持映射一致；revoked 对未投递
        # Delivery 的撤销联动归 M6.3 语义层
        def record_link_reconcile!(id : String, status : String, reconciled_at : String) : ExternalLinkRow
          sync_state = ExternalMirrorStoreMethods.sync_state_for_reconcile(status)
          changed = @db.exec(
            "UPDATE external_links SET sync_state = ?, last_reconcile_status = ?, " \
            "last_reconciled_at = ?, updated_at = ? WHERE id = ?",
            sync_state, status, reconciled_at, now, id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "外部关联 #{id} 不存在，对账状态迁移拒绝") if changed == 0
          external_link(id)
        end

        # ---- 内部辅助：校验、SQL 复用与行读取 ----

        private EXTERNAL_COLLECTION_COLUMNS = "provider, account_id, collection_id, name, collection_type, " \
                                              "access, default_tz, declared_components, delta_mode, " \
                                              "privacy_profile, sync_direction, cursor_kind, cursor_value, " \
                                              "cursor_scope, watch_id, watch_resource_id, watch_expiration, " \
                                              "last_reconcile_status, last_reconciled_at, enabled, " \
                                              "created_at, updated_at, " \
                                              "auth_blocked, auth_failed_count, last_auth_error, next_auth_probe_at"

        private EXTERNAL_RESOURCE_COLUMNS = "provider, account_id, collection_id, resource_id, " \
                                            "resource_href, etag, change_key, sequence, remote_updated_at, " \
                                            "raw_content_type, raw_encoding, raw_payload, raw_sha256, " \
                                            "raw_fetched_at, deleted_at, created_at, updated_at"

        private EXTERNAL_INSTANCE_COLUMNS = "provider, account_id, collection_id, resource_id, " \
                                            "original_recurrence_key, uid, series_id, kind, busy, all_day, " \
                                            "start_at, end_at, wall_start, wall_end, wall_tz, todo_state, " \
                                            "ambiguous_local_time, deleted_at, created_at, updated_at"

        private EXTERNAL_LINK_COLUMNS = "id, subject_type, subject_id, provider, account_id, " \
                                        "collection_id, resource_id, original_recurrence_key, writer, access, " \
                                        "sync_direction, privacy_profile, sync_state, last_reconcile_status, " \
                                        "last_reconciled_at, created_at, updated_at"

        private def verified_raw_sha256(payload : String, declared_sha256 : String) : String
          if payload.empty?
            raise ::Sebas::Platform::Store::StoreError.new("raw_payload 不能为空（§2.1 原文保留底线）")
          end
          computed = ::Digest::SHA256.hexdigest(payload)
          return computed if declared_sha256.empty?
          unless declared_sha256 == computed
            raise ::Sebas::Platform::Store::StoreError.new(
              "raw_sha256 与 raw_payload 不匹配：期望 #{computed}，得到 #{declared_sha256}")
          end
          declared_sha256
        end

        private def exec_upsert_resource(target, row : ExternalResourceRow, sha : String) : Nil
          target.exec(
            "INSERT INTO external_mirror_resources (provider, account_id, collection_id, resource_id, " \
            "resource_href, etag, change_key, sequence, remote_updated_at, raw_content_type, raw_encoding, " \
            "raw_payload, raw_sha256, raw_fetched_at, deleted_at, created_at, updated_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?) " \
            "ON CONFLICT (provider, account_id, collection_id, resource_id) DO UPDATE SET " \
            "resource_href = excluded.resource_href, etag = excluded.etag, change_key = excluded.change_key, " \
            "sequence = excluded.sequence, remote_updated_at = excluded.remote_updated_at, " \
            "raw_content_type = excluded.raw_content_type, raw_encoding = excluded.raw_encoding, " \
            "raw_payload = excluded.raw_payload, raw_sha256 = excluded.raw_sha256, " \
            "raw_fetched_at = excluded.raw_fetched_at, deleted_at = NULL, updated_at = excluded.updated_at",
            row.provider, row.account_id, row.collection_id, row.resource_id, row.resource_href,
            row.etag, row.change_key, row.sequence, row.remote_updated_at,
            row.raw_content_type, row.raw_encoding, row.raw_payload, sha,
            row.raw_fetched_at, row.created_at, row.updated_at
          )
        end

        private def exec_upsert_instance(target, row : ExternalInstanceRow) : Nil
          target.exec(
            "INSERT INTO external_mirror_instances (provider, account_id, collection_id, resource_id, " \
            "original_recurrence_key, uid, series_id, kind, busy, all_day, start_at, end_at, wall_start, " \
            "wall_end, wall_tz, todo_state, ambiguous_local_time, deleted_at, created_at, updated_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?) " \
            "ON CONFLICT (provider, account_id, collection_id, resource_id, original_recurrence_key) DO UPDATE SET " \
            "uid = excluded.uid, series_id = excluded.series_id, kind = excluded.kind, busy = excluded.busy, " \
            "all_day = excluded.all_day, start_at = excluded.start_at, end_at = excluded.end_at, " \
            "wall_start = excluded.wall_start, wall_end = excluded.wall_end, wall_tz = excluded.wall_tz, " \
            "todo_state = excluded.todo_state, ambiguous_local_time = excluded.ambiguous_local_time, " \
            "deleted_at = NULL, updated_at = excluded.updated_at",
            row.provider, row.account_id, row.collection_id, row.resource_id,
            row.original_recurrence_key, row.uid, row.series_id, row.kind,
            row.busy.nil? ? nil : (row.busy ? 1 : 0), row.all_day ? 1 : 0,
            row.start_at, row.end_at, row.wall_start, row.wall_end, row.wall_tz, row.todo_state,
            row.ambiguous_local_time ? 1 : 0, row.created_at, row.updated_at
          )
        end

        private def read_external_collection(rs) : ExternalCollectionRow
          ExternalCollectionRow.new(
            rs.read(String), rs.read(String), rs.read(String), rs.read(String?),
            rs.read(String), rs.read(String), rs.read(String?), rs.read(String?),
            rs.read(String), rs.read(String), rs.read(String),
            rs.read(String?), rs.read(String?), rs.read(String?),
            rs.read(String?), rs.read(String?), rs.read(String?),
            rs.read(String?), rs.read(String?), rs.read(Int64) != 0,
            rs.read(String), rs.read(String),
            rs.read(Int64) != 0, rs.read(Int64).to_i32, rs.read(String?), rs.read(String?)
          )
        end

        private def read_external_resource(rs) : ExternalResourceRow
          ExternalResourceRow.new(
            rs.read(String), rs.read(String), rs.read(String), rs.read(String),
            rs.read(String?), rs.read(String?), rs.read(String?), rs.read(Int64?),
            rs.read(String?), rs.read(String), rs.read(String), rs.read(String),
            rs.read(String), rs.read(String), rs.read(String?),
            rs.read(String), rs.read(String)
          )
        end

        private def read_external_instance(rs) : ExternalInstanceRow
          provider = rs.read(String)
          account_id = rs.read(String)
          collection_id = rs.read(String)
          resource_id = rs.read(String)
          original_recurrence_key = rs.read(String)
          uid = rs.read(String?)
          series_id = rs.read(String?)
          kind = rs.read(String)
          busy_value = rs.read(Int64?)
          all_day = rs.read(Int64) != 0
          start_at = rs.read(String?)
          end_at = rs.read(String?)
          wall_start = rs.read(String?)
          wall_end = rs.read(String?)
          wall_tz = rs.read(String?)
          todo_state = rs.read(String?)
          ambiguous_local_time = rs.read(Int64) != 0
          deleted_at = rs.read(String?)
          created_at = rs.read(String)
          updated_at = rs.read(String)
          ExternalInstanceRow.new(
            provider, account_id, collection_id, resource_id,
            original_recurrence_key, uid, series_id, kind,
            busy_value.nil? ? nil : busy_value != 0, all_day,
            start_at, end_at, wall_start, wall_tz, todo_state,
            ambiguous_local_time, deleted_at, created_at, updated_at,
            wall_end: wall_end
          )
        end

        private def read_external_link(rs) : ExternalLinkRow
          ExternalLinkRow.new(
            rs.read(String), rs.read(String), rs.read(String), rs.read(String),
            rs.read(String), rs.read(String), rs.read(String), rs.read(String),
            rs.read(String), rs.read(String), rs.read(String), rs.read(String),
            rs.read(String), rs.read(String), rs.read(String?),
            rs.read(String), rs.read(String)
          )
        end
      end
    end
  end
end
