require "db"
require "sqlite3"
require "json"

# wake_schedules/occurrences 仓储（M5.1-WP3）：Store 的 reopen 拆分——
# DDL 在 store.cr 的 WAKE_SCHEMA_V3（唯一定义处），本文件只承载读写方法
# 与原子 claim（循 expectations_store.cr 同款拆分约定）。
#
# 原子 claim 契约（卡面验收①）：跨连接/跨进程并发认领同一 occurrence 仅一胜——
# guarded UPDATE（WHERE state='pending' 或过期租约可回收）由 SQLite 写串行化
# 背书，rows_affected==1 即胜出；败者读到 0 行换下一行。
# slot 唯一约束（schedule_id, slot）即重叠窗口重展开的去重契约（§4.4 稳定身份）。
module Sebas
  module Platform
    module Store
      record WakeScheduleRow,
        id : String, kind : String, spec : String, tz : String?, starts_at : String?,
        ends_at : String?, enabled : Bool, catch_up_policy : String, expanded_to : String? = nil,
        created_at : String = ""

      record OccurrenceRow,
        id : String, schedule_id : String, slot : String, due_at : String?, state : String,
        original_wall : String?, original_tz : String?, source_wall : String?, source_tz : String?,
        resolves_slot : String?, claimed_by : String?, claim_expires_at : String?,
        generated_for : String?, created_at : String

      # Store include 本 module 获得持久调度两表读写方法（include 行在 store.cr class Store 内）。
      module WakeStoreMethods
        private SCHEDULE_COLUMNS = "id, kind, spec, tz, starts_at, ends_at, enabled, catch_up_policy, expanded_to, created_at"

        private OCCURRENCE_COLUMNS = "id, schedule_id, slot, due_at, state, original_wall, original_tz, " \
                                     "source_wall, source_tz, resolves_slot, claimed_by, claim_expires_at, " \
                                     "generated_for, created_at"

        # ---- wake_schedules：定义登记（幂等 upsert：同 id 重登不覆盖已收口状态）----

        def upsert_wake_schedule(row : WakeScheduleRow) : Nil
          @db.exec(
            "INSERT INTO wake_schedules (id, kind, spec, tz, starts_at, ends_at, enabled, catch_up_policy, created_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) " \
            "ON CONFLICT(id) DO UPDATE SET kind = excluded.kind, spec = excluded.spec, tz = excluded.tz, " \
            "starts_at = excluded.starts_at, ends_at = excluded.ends_at, enabled = excluded.enabled, " \
            "catch_up_policy = excluded.catch_up_policy",
            row.id, row.kind, row.spec, row.tz, row.starts_at, row.ends_at,
            row.enabled ? 1 : 0, row.catch_up_policy, row.created_at
          )
        end

        def wake_schedule(id : String) : WakeScheduleRow?
          @db.query_one?(
            "SELECT #{SCHEDULE_COLUMNS} FROM wake_schedules WHERE id = ?", id
          ) { |result_set| read_schedule(result_set) }
        end

        def wake_schedules(enabled_only : Bool = false) : Array(WakeScheduleRow)
          rows = [] of WakeScheduleRow
          sql = "SELECT #{SCHEDULE_COLUMNS} FROM wake_schedules"
          sql += " WHERE enabled = 1" if enabled_only
          @db.query(sql) do |result_set|
            result_set.each { rows << read_schedule(result_set) }
          end
          rows
        end

        # 停用（workflow 移除 cron 或改型，#348 review）：保留行与历史实例，
        # 仅不再展开/认领——否则改型后的旧 cron 会继续周期触发
        def disable_wake_schedule(id : String) : Nil
          @db.exec("UPDATE wake_schedules SET enabled = 0 WHERE id = ?", id)
        end

        # 推进展开进度锚（#348 review）：错过簇处置完毕后由调度器写；簇内
        # 代表行之外的实例不落行（coalesce/skip），进度必须独立于代表行的
        # due_at 持久化，否则代表行被认领转终态后整个簇降级为逐条唤醒
        def set_wake_expanded_to(id : String, boundary_rfc3339 : String) : Nil
          @db.exec(
            "UPDATE wake_schedules SET expanded_to = MAX(COALESCE(expanded_to, ?), ?) WHERE id = ?",
            boundary_rfc3339, boundary_rfc3339, id
          )
        end

        # ---- occurrences：写入（INSERT OR IGNORE 借 slot 唯一约束去重）----

        # 返回 true = 本调用新插入（首现）；false = slot 已存在（重叠窗口/重启
        # 重展开命中既有行，不重复生成）。幂等补跑的底座。
        def insert_occurrence(row : OccurrenceRow) : Bool
          @db.exec(
            "INSERT OR IGNORE INTO occurrences (id, schedule_id, slot, due_at, state, original_wall, original_tz, " \
            "source_wall, source_tz, resolves_slot, claimed_by, claim_expires_at, generated_for, created_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            row.id, row.schedule_id, row.slot, row.due_at, row.state, row.original_wall, row.original_tz,
            row.source_wall, row.source_tz, row.resolves_slot, row.claimed_by, row.claim_expires_at,
            row.generated_for, row.created_at
          ).rows_affected > 0
        end

        def occurrence(id : String) : OccurrenceRow
          o = occurrence?(id)
          raise ::Sebas::Platform::Store::StoreError.new("unknown occurrence #{id}") if o.nil?
          o
        end

        # nilable 探测（与 expectation? 同款命名约定）：供展开面做簇代表行存在性检查
        def occurrence?(id : String) : OccurrenceRow?
          @db.query_one?(
            "SELECT #{OCCURRENCE_COLUMNS} FROM occurrences WHERE id = ?", id
          ) { |result_set| read_occurrence(result_set) }
        end

        # 到期可认领行（due_at <= now，schedule enabled），due_at 升序。
        # 停机补跑的底座：pending 不丢，重启扫描按到期序逐个认领。
        # 候选含租约过期的 claimed 行（claim 后崩溃即丢唤醒的恢复口径，#348
        # review）——认领守卫的回收分支会重新认领；消费侧 engine intent 幂等
        # 兜底不重复执行。
        def due_occurrences(now_rfc3339 : String, limit : Int32 = 50) : Array(OccurrenceRow)
          rows = [] of OccurrenceRow
          # JOIN 里两表同有 id 列：occurrence 侧列全部以 o. 限定，避免歧义列名
          @db.query(
            "SELECT #{OCCURRENCE_COLUMNS.split(", ").map { |column| "o.#{column}" }.join(", ")} FROM occurrences o " \
            "JOIN wake_schedules s ON s.id = o.schedule_id " \
            "WHERE s.enabled = 1 AND o.due_at IS NOT NULL AND o.due_at <= ? AND " \
            "(o.state = 'pending' OR (o.state = 'claimed' AND o.claim_expires_at IS NOT NULL AND o.claim_expires_at < ?)) " \
            "ORDER BY o.due_at, o.id LIMIT ?", now_rfc3339, now_rfc3339, limit
          ) do |result_set|
            result_set.each { rows << read_occurrence(result_set) }
          end
          rows
        end

        # 同 schedule 的全部到期 pending 行（coalesce 合并的兄弟集合）
        def due_occurrences_for_schedule(schedule_id : String, now_rfc3339 : String) : Array(OccurrenceRow)
          rows = [] of OccurrenceRow
          @db.query(
            "SELECT #{OCCURRENCE_COLUMNS} FROM occurrences " \
            "WHERE schedule_id = ? AND state = 'pending' AND due_at IS NOT NULL AND due_at <= ? " \
            "ORDER BY due_at, id", schedule_id, now_rfc3339
          ) do |result_set|
            result_set.each { rows << read_occurrence(result_set) }
          end
          rows
        end

        # 该 schedule 最近一条已生成 occurrence 的 due_at（增量展开的下界锚点；
        # 无行返回 nil = 全新 schedule 从窗口下界展开）
        def latest_occurrence_due_at(schedule_id : String) : String?
          @db.query_one?(
            "SELECT MAX(due_at) FROM occurrences WHERE schedule_id = ? AND due_at IS NOT NULL",
            schedule_id, as: String?
          )
        end

        # ---- 原子 claim（验收①）----
        #
        # guarded UPDATE：pending 直接可领；claimed 且租约过期可回收（F 口径）。
        # SQLite 写串行化背书恰一胜出；返回 false = 已被他人持有/已迁移。
        def claim_occurrence(id : String, worker : String, ttl : Time::Span, now : Time) : Bool
          changed = @db.exec(
            "UPDATE occurrences SET state = 'claimed', claimed_by = ?, claim_expires_at = ? " \
            "WHERE id = ? AND (state = 'pending' OR (state = 'claimed' AND claim_expires_at IS NOT NULL AND claim_expires_at < ?))",
            worker, (now + ttl).to_rfc3339, id, now.to_rfc3339
          ).rows_affected
          changed > 0
        end

        # keeper 认领 + coalesce 兄弟合并的原子复合（#348 review）：两步同事务，
        # 认领失败即回滚不合并——否则另一协调者的过期快照会把新插入的到期行
        # 合并进一条最终认领失败的 keeper，唤醒凭空丢失。显式事务管理循
        # SchemaMigrator（crystal-db 把 commit 放 ensure，提交异常不走回滚分支）。
        # 返回 false = 认领失败（已被他者持有/已迁移），兄弟行未动。
        def claim_and_merge(schedule_id : String, keeper_id : String, worker : String,
                            ttl : Time::Span, now : Time, merge_siblings : Bool) : Bool
          connection = @db.checkout
          begin
            tx = connection.begin_transaction
            begin
              changed = connection.exec(
                "UPDATE occurrences SET state = 'claimed', claimed_by = ?, claim_expires_at = ? " \
                "WHERE id = ? AND (state = 'pending' OR (state = 'claimed' AND claim_expires_at IS NOT NULL AND claim_expires_at < ?))",
                worker, (now + ttl).to_rfc3339, keeper_id, now.to_rfc3339
              ).rows_affected
              raise ::DB::Rollback.new unless changed > 0
              if merge_siblings
                connection.exec(
                  "UPDATE occurrences SET state = 'merged' " \
                  "WHERE schedule_id = ? AND state = 'pending' AND due_at IS NOT NULL AND due_at <= ? AND id != ?",
                  schedule_id, now.to_rfc3339, keeper_id
                )
              end
              tx.commit
              true
            rescue e
              tx.rollback unless tx.closed?
              raise e
            end
          ensure
            connection.release
          end
        rescue ::DB::Rollback
          false
        end

        # 状态迁移（guarded）：done / skipped 等收口动作；from 不符即拒绝。
        def transition_occurrence!(id : String, from : String, to : String) : Nil
          changed = @db.exec(
            "UPDATE occurrences SET state = ? WHERE id = ? AND state = ?", to, id, from
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "occurrence #{id} 状态迁移失败：期望 from=#{from}，当前非该状态") if changed == 0
        end

        # coalesce 合并：同 schedule 的其余到期 pending 行置 merged（ keeper 由调用方
        # 继续认领触发一次唤醒）。guarded，仅合并仍处 pending 的行。
        def merge_due_siblings(schedule_id : String, keeper_id : String, now_rfc3339 : String) : Int64
          @db.exec(
            "UPDATE occurrences SET state = 'merged' " \
            "WHERE schedule_id = ? AND state = 'pending' AND due_at IS NOT NULL AND due_at <= ? AND id != ?",
            schedule_id, now_rfc3339, keeper_id
          ).rows_affected
        end

        # ---- 行读取 ----

        private def read_schedule(result_set) : WakeScheduleRow
          WakeScheduleRow.new(
            result_set.read(String), result_set.read(String), result_set.read(String), result_set.read(String?),
            result_set.read(String?), result_set.read(String?), result_set.read(Int64) != 0,
            result_set.read(String), result_set.read(String?), result_set.read(String)
          )
        end

        private def read_occurrence(result_set) : OccurrenceRow
          OccurrenceRow.new(
            result_set.read(String), result_set.read(String), result_set.read(String), result_set.read(String?),
            result_set.read(String), result_set.read(String?), result_set.read(String?),
            result_set.read(String?), result_set.read(String?), result_set.read(String?),
            result_set.read(String?), result_set.read(String?), result_set.read(String?), result_set.read(String)
          )
        end
      end
    end
  end
end
