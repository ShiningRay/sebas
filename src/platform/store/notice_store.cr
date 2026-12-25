require "json"
require "../../orchestration/notices/types"

# broadcasts / broadcast_deliveries 仓储（M12.6-WP1 #1065；契约
# agent-broadcast-notices.md §5.2）。DDL 常量由 store.cr 的 MIGRATIONS v23
# 引用；本文件只承载读写、计数与状态更新方法。
#
# 关键不变量：
# - broadcasts.broadcast_id 主键；fingerprint 只覆盖内容字段（kind/severity/
#   title/body/source），同 id 不同指纹由 Orchestration::Notices 判冲突；
# - broadcast_deliveries 主键 (broadcast_id, agent_id)，delivery_id 全局
#   UNIQUE 且确定性派生 notice:<broadcast_id>:<agent_id>；
# - status 闭集 accepted / rejected / skipped；reason 闭集
#   admission_rejected（rejected）、unknown_agent / session_archived（skipped）；
#   初始建行以 rejected/admission_rejected 作为可重试占位，回调成功后更新为
#   accepted，不把已 accepted 回退为 duplicate。
module Sebas
  module Platform
    module Store
      NOTICE_SCHEMA_V23 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS broadcasts (
            broadcast_id     TEXT PRIMARY KEY,
            fingerprint      TEXT NOT NULL,
            kind             TEXT NOT NULL,
            severity         TEXT NOT NULL CHECK (severity IN ('info', 'warning', 'critical')),
            title            TEXT,
            body             TEXT NOT NULL,
            source           TEXT NOT NULL,
            created_at       TEXT NOT NULL,
            targets_snapshot TEXT NOT NULL
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_broadcasts_created_at " \
        "ON broadcasts (created_at DESC, broadcast_id DESC)",
        <<-SQL,
          CREATE TABLE IF NOT EXISTS broadcast_deliveries (
            broadcast_id TEXT NOT NULL REFERENCES broadcasts(broadcast_id),
            agent_id     TEXT NOT NULL,
            delivery_id  TEXT NOT NULL UNIQUE,
            session_key  TEXT NOT NULL,
            status       TEXT NOT NULL CHECK (status IN ('accepted', 'rejected', 'skipped')),
            reason       TEXT,
            batch_id     TEXT,
            updated_at   TEXT NOT NULL,
            PRIMARY KEY (broadcast_id, agent_id),
            CHECK (
              (status = 'accepted' AND reason IS NULL) OR
              (status = 'rejected' AND reason = 'admission_rejected') OR
              (status = 'skipped' AND reason IN ('unknown_agent', 'session_archived'))
            )
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_broadcast_deliveries_status " \
        "ON broadcast_deliveries (broadcast_id, status)",
      ]

      # Store include 本 module 获得广播/投递读写方法（include 行在 store.cr class Store 内）。
      module NoticeStoreMethods
        private BROADCAST_COLUMNS =
          "broadcast_id, fingerprint, kind, severity, title, body, source, created_at, targets_snapshot"
        private DELIVERY_COLUMNS =
          "broadcast_id, agent_id, delivery_id, session_key, status, reason, batch_id, updated_at"

        # ---- 写入 ----

        # 单表插入（测试/导入用；冲突直接抛 SQLite 异常）。
        def insert_broadcast(broadcast : ::Sebas::Orchestration::Notices::Broadcast,
                             fingerprint : String? = nil) : Nil
          targets = broadcast.targets_snapshot.uniq
          targets.sort!
          @db.exec(
            "INSERT INTO broadcasts (#{BROADCAST_COLUMNS}) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            broadcast.broadcast_id, fingerprint || broadcast.fingerprint, broadcast.kind,
            broadcast.severity, broadcast.title, broadcast.body, broadcast.source,
            broadcast.created_at, targets.to_json
          )
        end

        # 单行投递插入（GET/测试用；主键或 delivery_id 冲突直接抛 SQLite 异常）。
        def insert_delivery(delivery : ::Sebas::Orchestration::Notices::BroadcastDelivery) : Nil
          delivery.validate!
          @db.exec(
            "INSERT INTO broadcast_deliveries (#{DELIVERY_COLUMNS}) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            delivery.broadcast_id, delivery.agent_id, delivery.delivery_id,
            delivery.session_key, delivery.status, delivery.reason, delivery.batch_id,
            delivery.updated_at
          )
        end

        # 首次发射原子写一行广播 + 每目标一行可重试占位 delivery。
        # 返回 true = 本次新建；false = broadcast_id 已存在（不写任何行）。
        def create_broadcast_with_deliveries(
          broadcast : ::Sebas::Orchestration::Notices::Broadcast,
          fingerprint : String? = nil,
        ) : Bool
          fp = fingerprint || broadcast.fingerprint
          targets = broadcast.targets_snapshot.uniq
          targets.sort!
          inserted = false
          @db.transaction do |tx|
            conn = tx.connection
            result = conn.exec(
              "INSERT OR IGNORE INTO broadcasts (#{BROADCAST_COLUMNS}) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
              broadcast.broadcast_id, fp, broadcast.kind, broadcast.severity,
              broadcast.title, broadcast.body, broadcast.source, broadcast.created_at,
              targets.to_json
            )
            if result.rows_affected > 0
              targets.each do |agent_id|
                conn.exec(
                  "INSERT INTO broadcast_deliveries (#{DELIVERY_COLUMNS}) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                  broadcast.broadcast_id, agent_id, broadcast.delivery_id_for(agent_id),
                  broadcast.session_key_for(agent_id), "rejected",
                  ::Sebas::Orchestration::Notices::ADMISSION_REJECTED_REASON, nil,
                  broadcast.created_at
                )
              end
              inserted = true
            end
          end
          inserted
        end

        def insert_broadcast_with_deliveries(
          broadcast : ::Sebas::Orchestration::Notices::Broadcast,
          fingerprint : String? = nil,
        ) : Bool
          create_broadcast_with_deliveries(broadcast, fingerprint)
        end

        # 按目标更新状态（返回是否命中一行）；状态/原因闭集在写前校验。
        def update_broadcast_delivery(broadcast_id : String, agent_id : String, status : String,
                                      reason : String? = nil, batch_id : String? = nil,
                                      updated_at : String? = nil) : Bool
          ::Sebas::Orchestration::Notices::Validation.validate_delivery_status!(status, reason)
          changed = @db.exec(
            "UPDATE broadcast_deliveries SET status = ?, reason = ?, batch_id = ?, updated_at = ? " \
            "WHERE broadcast_id = ? AND agent_id = ?",
            status, reason, batch_id, updated_at || now, broadcast_id, agent_id
          ).rows_affected
          changed > 0
        end

        def update_broadcast_delivery(delivery : ::Sebas::Orchestration::Notices::BroadcastDelivery) : Bool
          update_broadcast_delivery(
            delivery.broadcast_id, delivery.agent_id, delivery.status, delivery.reason,
            delivery.batch_id, delivery.updated_at
          )
        end

        def update_delivery(broadcast_id : String, agent_id : String, status : String,
                            reason : String? = nil, batch_id : String? = nil,
                            updated_at : String? = nil) : Bool
          update_broadcast_delivery(broadcast_id, agent_id, status, reason, batch_id, updated_at)
        end

        def update_delivery(delivery : ::Sebas::Orchestration::Notices::BroadcastDelivery) : Bool
          update_broadcast_delivery(delivery)
        end

        def update_delivery_status(broadcast_id : String, agent_id : String, status : String,
                                   reason : String? = nil, batch_id : String? = nil,
                                   updated_at : String? = nil) : Bool
          update_broadcast_delivery(broadcast_id, agent_id, status, reason, batch_id, updated_at)
        end

        def update_broadcast_delivery_status(broadcast_id : String, agent_id : String, status : String,
                                             reason : String? = nil, batch_id : String? = nil,
                                             updated_at : String? = nil) : Bool
          update_broadcast_delivery(broadcast_id, agent_id, status, reason, batch_id, updated_at)
        end

        # ---- 广播查询/计数 ----

        def broadcast?(broadcast_id : String) : ::Sebas::Orchestration::Notices::Broadcast?
          @db.query_one?(
            "SELECT #{BROADCAST_COLUMNS} FROM broadcasts WHERE broadcast_id = ?",
            broadcast_id
          ) { |result_set| read_notice_broadcast(result_set) }
        end

        def broadcast(broadcast_id : String) : ::Sebas::Orchestration::Notices::Broadcast
          row = broadcast?(broadcast_id)
          raise StoreError.new("unknown broadcast #{broadcast_id}") if row.nil?
          row
        end

        def broadcast_fingerprint(broadcast_id : String) : String?
          @db.query_one?("SELECT fingerprint FROM broadcasts WHERE broadcast_id = ?", broadcast_id) do |result_set|
            result_set.read(String)
          end
        end

        # 最近列表：created_at 倒序（同刻按 broadcast_id 倒序保证稳定）。
        def broadcasts(limit : Int32 = 50, offset : Int32 = 0) : Array(::Sebas::Orchestration::Notices::Broadcast)
          raise StoreError.new("broadcasts limit must be >= 0") if limit < 0
          raise StoreError.new("broadcasts offset must be >= 0") if offset < 0
          rows = [] of ::Sebas::Orchestration::Notices::Broadcast
          @db.query(
            "SELECT #{BROADCAST_COLUMNS} FROM broadcasts " \
            "ORDER BY created_at DESC, broadcast_id DESC LIMIT ? OFFSET ?",
            limit, offset
          ) do |result_set|
            result_set.each { rows << read_notice_broadcast(result_set) }
          end
          rows
        end

        def recent_broadcasts(limit : Int32 = 50, offset : Int32 = 0) : Array(::Sebas::Orchestration::Notices::Broadcast)
          broadcasts(limit, offset)
        end

        def list_broadcasts(limit : Int32 = 50, offset : Int32 = 0) : Array(::Sebas::Orchestration::Notices::Broadcast)
          broadcasts(limit, offset)
        end

        def broadcast_count : Int64
          @db.scalar("SELECT COUNT(*) FROM broadcasts").as(Int64)
        end

        def count_broadcasts : Int64
          broadcast_count
        end

        # ---- 投递查询/计数 ----

        def delivery?(broadcast_id : String, agent_id : String) : ::Sebas::Orchestration::Notices::BroadcastDelivery?
          @db.query_one?(
            "SELECT #{DELIVERY_COLUMNS} FROM broadcast_deliveries " \
            "WHERE broadcast_id = ? AND agent_id = ?",
            broadcast_id, agent_id
          ) { |result_set| read_notice_delivery(result_set) }
        end

        def broadcast_delivery?(broadcast_id : String, agent_id : String) : ::Sebas::Orchestration::Notices::BroadcastDelivery?
          delivery?(broadcast_id, agent_id)
        end

        def delivery(broadcast_id : String, agent_id : String) : ::Sebas::Orchestration::Notices::BroadcastDelivery
          row = delivery?(broadcast_id, agent_id)
          raise StoreError.new("unknown broadcast delivery #{broadcast_id}/#{agent_id}") if row.nil?
          row
        end

        def broadcast_delivery(broadcast_id : String, agent_id : String) : ::Sebas::Orchestration::Notices::BroadcastDelivery
          delivery(broadcast_id, agent_id)
        end

        # 按 agent_id 升序返回全部目标投递。
        def deliveries(broadcast_id : String) : Array(::Sebas::Orchestration::Notices::BroadcastDelivery)
          rows = [] of ::Sebas::Orchestration::Notices::BroadcastDelivery
          @db.query(
            "SELECT #{DELIVERY_COLUMNS} FROM broadcast_deliveries " \
            "WHERE broadcast_id = ? ORDER BY agent_id ASC",
            broadcast_id
          ) do |result_set|
            result_set.each { rows << read_notice_delivery(result_set) }
          end
          rows
        end

        def broadcast_deliveries(broadcast_id : String) : Array(::Sebas::Orchestration::Notices::BroadcastDelivery)
          deliveries(broadcast_id)
        end

        def list_deliveries(broadcast_id : String) : Array(::Sebas::Orchestration::Notices::BroadcastDelivery)
          deliveries(broadcast_id)
        end

        def deliveries_by_status(status : String, broadcast_id : String? = nil) : Array(::Sebas::Orchestration::Notices::BroadcastDelivery)
          unless ::Sebas::Orchestration::Notices::DELIVERY_STATUSES.includes?(status)
            raise StoreError.new("unknown delivery status #{status}")
          end
          rows = [] of ::Sebas::Orchestration::Notices::BroadcastDelivery
          if id = broadcast_id
            @db.query(
              "SELECT #{DELIVERY_COLUMNS} FROM broadcast_deliveries " \
              "WHERE broadcast_id = ? AND status = ? ORDER BY agent_id ASC",
              id, status
            ) { |result_set| result_set.each { rows << read_notice_delivery(result_set) } }
          else
            @db.query(
              "SELECT #{DELIVERY_COLUMNS} FROM broadcast_deliveries " \
              "WHERE status = ? ORDER BY broadcast_id ASC, agent_id ASC",
              status
            ) { |result_set| result_set.each { rows << read_notice_delivery(result_set) } }
          end
          rows
        end

        def delivery_count(broadcast_id : String? = nil, status : String? = nil) : Int64
          if status && !::Sebas::Orchestration::Notices::DELIVERY_STATUSES.includes?(status)
            raise StoreError.new("unknown delivery status #{status}")
          end
          sql = String.build do |io|
            io << "SELECT COUNT(*) FROM broadcast_deliveries WHERE 1 = 1"
            io << " AND broadcast_id = ?" if broadcast_id
            io << " AND status = ?" if status
          end
          args = [] of ::DB::Any
          args << broadcast_id if broadcast_id
          args << status if status
          @db.query_one(sql, args: args, &.read(Int64))
        end

        def count_deliveries(broadcast_id : String? = nil, status : String? = nil) : Int64
          delivery_count(broadcast_id, status)
        end

        def broadcast_delivery_count(broadcast_id : String? = nil, status : String? = nil) : Int64
          delivery_count(broadcast_id, status)
        end

        def broadcast_deliveries_count(broadcast_id : String? = nil, status : String? = nil) : Int64
          delivery_count(broadcast_id, status)
        end

        def deliveries_count(broadcast_id : String? = nil, status : String? = nil) : Int64
          delivery_count(broadcast_id, status)
        end

        def delivery_status_counts(broadcast_id : String) : Hash(String, Int64)
          counts = {} of String => Int64
          ::Sebas::Orchestration::Notices::DELIVERY_STATUSES.each { |status| counts[status] = 0_i64 }
          @db.query(
            "SELECT status, COUNT(*) FROM broadcast_deliveries " \
            "WHERE broadcast_id = ? GROUP BY status",
            broadcast_id
          ) do |result_set|
            result_set.each { counts[result_set.read(String)] = result_set.read(Int64) }
          end
          counts
        end

        def delivery_counts_by_status(broadcast_id : String) : Hash(String, Int64)
          delivery_status_counts(broadcast_id)
        end

        private def read_notice_broadcast(result_set : ::DB::ResultSet) : ::Sebas::Orchestration::Notices::Broadcast
          broadcast_id = result_set.read(String)
          result_set.read(String) # fingerprint 列由内部的 fingerprint 查询读取；此处仅消费列位
          kind = result_set.read(String)
          severity = result_set.read(String)
          title = result_set.read(String?)
          body = result_set.read(String)
          source = result_set.read(String)
          created_at = result_set.read(String)
          raw_targets = result_set.read(String)
          targets = begin
            ::Sebas::Orchestration::Notices::Validation.normalize_targets!(
              Array(String).from_json(raw_targets),
              ::Sebas::Orchestration::Notices::Limits.new(max_targets: Int32::MAX, max_body_bytes: Int32::MAX)
            )
          rescue ex : Exception
            raise StoreError.new("broadcasts.targets_snapshot 损坏：#{ex.message}")
          end
          ::Sebas::Orchestration::Notices::Broadcast.new(
            broadcast_id, kind, severity, title, body, source, created_at, targets
          )
        end

        private def read_notice_delivery(result_set : ::DB::ResultSet) : ::Sebas::Orchestration::Notices::BroadcastDelivery
          ::Sebas::Orchestration::Notices::BroadcastDelivery.new(
            result_set.read(String), result_set.read(String), result_set.read(String), result_set.read(String),
            result_set.read(String), result_set.read(String?), result_set.read(String?), result_set.read(String)
          )
        end
      end
    end
  end
end
