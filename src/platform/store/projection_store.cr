# 受控投影批次与审计存储（M7.1-WP1 #88；契约 calendar-adapter-contract.md
# §9.2 批次身份 / §9.3 写幂等键 / §9.5 审计字段 / §9.7 失败与撤销语义）。
#
# 两条表把「批次」与「批次内单条写」分开：
# - projection_batches 是撤销单元，`batch_id` 由调用侧按契约派生，创建后不可变；
# - projection_members 是批次成员，`idempotency_key` 全局唯一——同键重放由
#   UNIQUE 约束兜底，先落库再写远端，崩溃恢复不会产生第二个远端实体。
#
# 本卡只交付写路径与幂等：批次状态机的前段（staged/confirmed/committing/
# committed/partial_failure/failed）与 revoke_state 列已就位，撤销动作本身
# 属后续工作包（#89），此处不实现 revoke 方法。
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

      PROJECTION_BATCH_COLUMNS = "batch_id, provider, account_id, collection_id, source_type, " \
                                 "source_id, decided_at, approved_by, status, created_at, updated_at"

      PROJECTION_MEMBER_COLUMNS = "member_id, batch_id, member_index, operation, subject_type, " \
                                  "subject_id, idempotency_key, payload_digest, payload, remote_ref, " \
                                  "remote_etag, attempt, result, error_code, revoke_state, created_at, updated_at"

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
        updated_at : String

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
        updated_at : String

      module ProjectionStoreMethods
        # 批次与成员意图在同一事务内落库：幂等键必须先于远端请求持久化
        # （契约 §9.3「先落库写入意图，再发远端请求」）
        def insert_projection_batch(batch : ProjectionBatchRow,
                                    members : Array(ProjectionMemberRow)) : Nil
          @db.transaction do |tx|
            connection = tx.connection
            connection.exec(
              "INSERT INTO projection_batches (#{PROJECTION_BATCH_COLUMNS}) " \
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              batch.batch_id, batch.provider, batch.account_id, batch.collection_id,
              batch.source_type, batch.source_id, batch.decided_at, batch.approved_by,
              batch.status, batch.created_at, batch.updated_at
            )
            members.each do |member|
              connection.exec(
                "INSERT INTO projection_members (#{PROJECTION_MEMBER_COLUMNS}) " \
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                member.member_id, member.batch_id, member.member_index, member.operation,
                member.subject_type, member.subject_id, member.idempotency_key,
                member.payload_digest, member.payload, member.remote_ref, member.remote_etag,
                member.attempt, member.result, member.error_code, member.revoke_state,
                member.created_at, member.updated_at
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

        def projection_batches(status : String? = nil, limit : Int32 = 20) : Array(ProjectionBatchRow)
          rows = [] of ProjectionBatchRow
          if status.nil?
            @db.query(
              "SELECT #{PROJECTION_BATCH_COLUMNS} FROM projection_batches " \
              "ORDER BY created_at DESC LIMIT ?", limit
            ) do |result_set|
              result_set.each { rows << read_projection_batch(result_set) }
            end
          else
            @db.query(
              "SELECT #{PROJECTION_BATCH_COLUMNS} FROM projection_batches WHERE status = ? " \
              "ORDER BY created_at DESC LIMIT ?", status, limit
            ) do |result_set|
              result_set.each { rows << read_projection_batch(result_set) }
            end
          end
          rows
        end

        def set_projection_batch_status!(batch_id : String, status : String) : Nil
          @db.exec(
            "UPDATE projection_batches SET status = ?, updated_at = ? WHERE batch_id = ?",
            status, projection_now, batch_id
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
            updated_at: result_set.read(String)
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
            updated_at: result_set.read(String)
          )
        end

        private def projection_now : String
          ::Time.utc.to_rfc3339(fraction_digits: 9)
        end
      end
    end
  end
end
