require "db"

# 受控投影持久层（M7.1-WP1 #88 建表，M7.1-WP2 #89 补撤销审计列；
# 契约 docs/design/proposals/calendar-adapter-contract.md §9.2–§9.7）。
#
# 两张表：batch 是撤销单元，member 是批次内单条写。幂等键在 member 上且全局
# 唯一——同一个键不可能落成两行，重放只回读不新增（§9.3）。批次状态机
# （§9.2）的未终态（staged/confirmed/committing）与撤销侧（revoking）都可能
# 停住，因此状态全部显式列在 CHECK 里，不靠外部推断。
#
# v16（#89）补三列：member.sync_state 承载 §9.5 的 stale/conflicted 标记，
# batch.revoked_by/revoked_at 记录「谁在何时发起撤销」——撤销本身也是审计
# 记录（§9.5 收尾条），actor 与时刻必须落在批次行上，不能只写在日志里。
module Sebas
  module Platform
    module Store
      PROJECTION_SCHEMA_V15 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS projection_batches (
            batch_id      TEXT PRIMARY KEY CHECK (batch_id != ''),
            provider      TEXT NOT NULL CHECK (provider != ''),
            account_id    TEXT NOT NULL CHECK (account_id != ''),
            collection_id TEXT NOT NULL CHECK (collection_id != ''),
            source_type   TEXT NOT NULL CHECK (source_type IN ('commitment','task','work_session','user')),
            source_id     TEXT NOT NULL CHECK (source_id != ''),
            decided_at    TEXT NOT NULL CHECK (decided_at != ''),
            approved_by   TEXT NOT NULL CHECK (approved_by != ''),
            status        TEXT NOT NULL CHECK (status IN
                            ('staged','confirmed','committing','committed','partial_failure','failed',
                             'revoking','revoked','revoke_failed')),
            created_at    TEXT NOT NULL,
            updated_at    TEXT NOT NULL
          )
          SQL
        <<-SQL,
          CREATE TABLE IF NOT EXISTS projection_members (
            member_id       TEXT PRIMARY KEY CHECK (member_id != ''),
            batch_id        TEXT NOT NULL REFERENCES projection_batches(batch_id),
            member_index    INTEGER NOT NULL CHECK (member_index >= 0),
            operation       TEXT NOT NULL CHECK (operation IN ('create','update','delete')),
            subject_type    TEXT NOT NULL CHECK (subject_type != ''),
            subject_id      TEXT NOT NULL CHECK (subject_id != ''),
            idempotency_key TEXT NOT NULL UNIQUE CHECK (idempotency_key != ''),
            payload_digest  TEXT NOT NULL CHECK (payload_digest != ''),
            payload         TEXT NOT NULL,
            remote_ref      TEXT,
            remote_etag     TEXT,
            attempt         INTEGER NOT NULL DEFAULT 0,
            result          TEXT NOT NULL DEFAULT 'pending' CHECK (result IN
                              ('pending','created','updated','adopted','skipped','failed','unknown')),
            error_code      TEXT,
            revoke_state    TEXT NOT NULL DEFAULT 'not_applicable' CHECK (revoke_state IN
                              ('not_applicable','pending','revoked','revoke_failed')),
            created_at      TEXT NOT NULL,
            updated_at      TEXT NOT NULL,
            UNIQUE (batch_id, member_index)
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_projection_members_batch ON projection_members(batch_id)",
      ]

      # v16（M7.1-WP2 #89）：撤销审计与同步态补列。SQLite 只能逐列 ALTER，
      # 故拆成三条单语句；同步态默认 current，老行升级后语义不变。
      PROJECTION_SCHEMA_V16 = [
        "ALTER TABLE projection_members ADD COLUMN sync_state TEXT NOT NULL DEFAULT 'current'",
        "ALTER TABLE projection_batches ADD COLUMN revoked_by TEXT",
        "ALTER TABLE projection_batches ADD COLUMN revoked_at TEXT",
      ]

      # v17（#647）：成员 result 白名单补 conflicted/absent/deleted。
      # 传输层的三种结局原本落不进 CHECK，UPDATE 触发违例后被写端口宽 rescue
      # 掩成 unknown/transport_error，真机 412/404/delete 的证据就此丢失。
      # SQLite 改不了 CHECK，只能「建新表 → 全列拷贝 → 删旧 → 改名 → 重建索引」；
      # 拷贝列必须含 v16 的 sync_state，否则升级会丢同步态。
      PROJECTION_SCHEMA_V17 = [
        <<-SQL,
          CREATE TABLE projection_members_v17 (
            member_id       TEXT PRIMARY KEY CHECK (member_id != ''),
            batch_id        TEXT NOT NULL REFERENCES projection_batches(batch_id),
            member_index    INTEGER NOT NULL CHECK (member_index >= 0),
            operation       TEXT NOT NULL CHECK (operation IN ('create','update','delete')),
            subject_type    TEXT NOT NULL CHECK (subject_type != ''),
            subject_id      TEXT NOT NULL CHECK (subject_id != ''),
            idempotency_key TEXT NOT NULL UNIQUE CHECK (idempotency_key != ''),
            payload_digest  TEXT NOT NULL CHECK (payload_digest != ''),
            payload         TEXT NOT NULL,
            remote_ref      TEXT,
            remote_etag     TEXT,
            attempt         INTEGER NOT NULL DEFAULT 0,
            result          TEXT NOT NULL DEFAULT 'pending' CHECK (result IN
                              ('pending','created','updated','adopted','skipped','failed','unknown',
                               'conflicted','absent','deleted')),
            error_code      TEXT,
            revoke_state    TEXT NOT NULL DEFAULT 'not_applicable' CHECK (revoke_state IN
                              ('not_applicable','pending','revoked','revoke_failed')),
            created_at      TEXT NOT NULL,
            updated_at      TEXT NOT NULL,
            sync_state      TEXT NOT NULL DEFAULT 'current',
            UNIQUE (batch_id, member_index)
          )
          SQL
        <<-SQL,
          INSERT INTO projection_members_v17 (
            member_id, batch_id, member_index, operation, subject_type, subject_id,
            idempotency_key, payload_digest, payload, remote_ref, remote_etag, attempt,
            result, error_code, revoke_state, created_at, updated_at, sync_state
          )
            SELECT member_id, batch_id, member_index, operation, subject_type, subject_id,
                   idempotency_key, payload_digest, payload, remote_ref, remote_etag, attempt,
                   result, error_code, revoke_state, created_at, updated_at, sync_state
            FROM projection_members
          SQL
        "DROP TABLE projection_members",
        "ALTER TABLE projection_members_v17 RENAME TO projection_members",
        "CREATE INDEX IF NOT EXISTS idx_projection_members_batch ON projection_members(batch_id)",
      ]

      PROJECTION_BATCH_COLUMNS = "batch_id, provider, account_id, collection_id, source_type, " \
                                 "source_id, decided_at, approved_by, status, created_at, updated_at, " \
                                 "revoked_by, revoked_at"

      PROJECTION_MEMBER_COLUMNS = "member_id, batch_id, member_index, operation, subject_type, " \
                                  "subject_id, idempotency_key, payload_digest, payload, remote_ref, " \
                                  "remote_etag, attempt, result, error_code, revoke_state, created_at, " \
                                  "updated_at, sync_state"

      record ProjectionBatchRow,
        batch_id : String,
        provider : String,
        account_id : String,
        collection_id : String,
        source_type : String,
        source_id : String,
        decided_at : String,
        approved_by : String,
        status : String,
        created_at : String,
        updated_at : String,
        revoked_by : String? = nil,
        revoked_at : String? = nil

      record ProjectionMemberRow,
        member_id : String,
        batch_id : String,
        member_index : Int32,
        operation : String,
        subject_type : String,
        subject_id : String,
        idempotency_key : String,
        payload_digest : String,
        payload : String,
        remote_ref : String?,
        remote_etag : String?,
        attempt : Int32,
        result : String,
        error_code : String?,
        revoke_state : String,
        created_at : String,
        updated_at : String,
        sync_state : String = "current"

      # 撤销摘要：批次行 + 成员结果计数（管理面 projections.list 的取数口径）
      record ProjectionBatchSummary,
        batch : ProjectionBatchRow,
        member_count : Int32,
        written_count : Int32,
        revoked_count : Int32,
        failed_revoke_count : Int32,
        conflicted_count : Int32 do
        # 管理面展示用的计数（「4 成功 1 失败」的事实来源）
        def counts : Hash(String, Int32)
          {
            "members"    => member_count,
            "written"    => written_count,
            "revoked"    => revoked_count,
            "failed"     => failed_revoke_count,
            "conflicted" => conflicted_count,
          }
        end
      end

      module ProjectionStoreMethods
        # 批次与成员意图在同一事务内落库：幂等键必须先于远端请求持久化
        # （契约 §9.3「先落库写入意图，再发远端请求」）
        def insert_projection_batch(batch : ProjectionBatchRow,
                                    members : Array(ProjectionMemberRow)) : Nil
          @db.transaction do |tx|
            connection = tx.connection
            connection.exec(
              "INSERT INTO projection_batches (#{PROJECTION_BATCH_COLUMNS}) " \
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              batch.batch_id, batch.provider, batch.account_id, batch.collection_id,
              batch.source_type, batch.source_id, batch.decided_at, batch.approved_by,
              batch.status, batch.created_at, batch.updated_at, batch.revoked_by, batch.revoked_at
            )
            members.each do |member|
              connection.exec(
                "INSERT INTO projection_members (#{PROJECTION_MEMBER_COLUMNS}) " \
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                member.member_id, member.batch_id, member.member_index, member.operation,
                member.subject_type, member.subject_id, member.idempotency_key,
                member.payload_digest, member.payload, member.remote_ref, member.remote_etag,
                member.attempt, member.result, member.error_code, member.revoke_state,
                member.created_at, member.updated_at, member.sync_state
              )
            end
          end
        end

        def projection_batch(batch_id : String) : ProjectionBatchRow?
          @db.query_one?(
            "SELECT #{PROJECTION_BATCH_COLUMNS} FROM projection_batches WHERE batch_id = ?",
            batch_id
          ) { |result_set| read_projection_batch(result_set) }
        end

        # 审计查询（§9.5）：批次按 created_at 倒序，可按 status 与时间窗过滤。
        # 时间窗是半开区间 [since, before)，比较用同一 RFC3339 纳秒口径写库值。
        def projection_batches(status : String? = nil, limit : Int32 = 20,
                               since : String? = nil, before : String? = nil) : Array(ProjectionBatchRow)
          rows = [] of ProjectionBatchRow
          sql = String.build do |io|
            io << "SELECT " << PROJECTION_BATCH_COLUMNS << " FROM projection_batches WHERE 1 = 1"
            io << " AND status = ?" if status
            io << " AND created_at >= ?" if since
            io << " AND created_at < ?" if before
            io << " ORDER BY created_at DESC LIMIT ?"
          end
          params = [] of ::DB::Any
          if status
            params << status
          end
          if since
            params << since
          end
          if before
            params << before
          end
          params << limit
          @db.query(sql, args: params) do |result_set|
            result_set.each { rows << read_projection_batch(result_set) }
          end
          rows
        end

        def set_projection_batch_status!(batch_id : String, status : String) : Nil
          @db.exec(
            "UPDATE projection_batches SET status = ?, updated_at = ? WHERE batch_id = ?",
            status, projection_now, batch_id
          )
        end

        # 撤销记录（§9.5 收尾条）：actor 与时刻落批次行，撤销本身可审计
        def set_projection_batch_revoke!(batch_id : String, status : String,
                                         revoked_by : String, revoked_at : String) : Nil
          @db.exec(
            "UPDATE projection_batches SET status = ?, revoked_by = ?, revoked_at = ?, " \
            "updated_at = ? WHERE batch_id = ?",
            status, revoked_by, revoked_at, projection_now, batch_id
          )
        end

        def projection_members(batch_id : String) : Array(ProjectionMemberRow)
          rows = [] of ProjectionMemberRow
          @db.query(
            "SELECT #{PROJECTION_MEMBER_COLUMNS} FROM projection_members " \
            "WHERE batch_id = ? ORDER BY member_index", batch_id
          ) do |result_set|
            result_set.each { rows << read_projection_member(result_set) }
          end
          rows
        end

        # 单条结果回填：attempt 自增，只有失败的成员才允许再次进入
        def update_projection_member_result!(member_id : String, result : String,
                                             remote_ref : String?, remote_etag : String?,
                                             error_code : String?) : Nil
          @db.exec(
            "UPDATE projection_members SET result = ?, remote_ref = COALESCE(?, remote_ref), " \
            "remote_etag = COALESCE(?, remote_etag), error_code = ?, attempt = attempt + 1, " \
            "updated_at = ? WHERE member_id = ?",
            result, remote_ref, remote_etag, error_code, projection_now, member_id
          )
        end

        # 撤销结果回填（#89）：不改 result（写入结果属历史，只追加撤销结论），
        # sync_state 承载 conflicted/stale 标记，error_code 留证据
        def set_projection_member_revoke!(member_id : String, revoke_state : String,
                                          sync_state : String, error_code : String?) : Nil
          @db.exec(
            "UPDATE projection_members SET revoke_state = ?, sync_state = ?, error_code = ?, " \
            "updated_at = ? WHERE member_id = ?",
            revoke_state, sync_state, error_code, projection_now, member_id
          )
        end

        # 批次成员的撤销/失败计数（管理面展示「4 成功 1 失败」的事实来源）
        def projection_batch_summary(batch : ProjectionBatchRow) : ProjectionBatchSummary
          members = projection_members(batch.batch_id)
          written = members.count { |member| member.result.in?("created", "updated", "adopted", "deleted") }
          revoked = members.count { |member| member.revoke_state == "revoked" }
          failed_revoke = members.count { |member| member.revoke_state == "revoke_failed" }
          conflicted = members.count { |member| member.sync_state == "conflicted" }
          ProjectionBatchSummary.new(batch, members.size, written, revoked, failed_revoke, conflicted)
        end

        private def read_projection_batch(result_set : ::DB::ResultSet) : ProjectionBatchRow
          ProjectionBatchRow.new(
            batch_id: result_set.read(String),
            provider: result_set.read(String),
            account_id: result_set.read(String),
            collection_id: result_set.read(String),
            source_type: result_set.read(String),
            source_id: result_set.read(String),
            decided_at: result_set.read(String),
            approved_by: result_set.read(String),
            status: result_set.read(String),
            created_at: result_set.read(String),
            updated_at: result_set.read(String),
            revoked_by: result_set.read(String?),
            revoked_at: result_set.read(String?)
          )
        end

        private def read_projection_member(result_set : ::DB::ResultSet) : ProjectionMemberRow
          ProjectionMemberRow.new(
            member_id: result_set.read(String),
            batch_id: result_set.read(String),
            member_index: result_set.read(Int32),
            operation: result_set.read(String),
            subject_type: result_set.read(String),
            subject_id: result_set.read(String),
            idempotency_key: result_set.read(String),
            payload_digest: result_set.read(String),
            payload: result_set.read(String),
            remote_ref: result_set.read(String?),
            remote_etag: result_set.read(String?),
            attempt: result_set.read(Int32),
            result: result_set.read(String),
            error_code: result_set.read(String?),
            revoke_state: result_set.read(String),
            created_at: result_set.read(String),
            updated_at: result_set.read(String),
            sync_state: result_set.read(String)
          )
        end

        private def projection_now : String
          ::Time.utc.to_rfc3339(fraction_digits: 9)
        end
      end
    end
  end
end
