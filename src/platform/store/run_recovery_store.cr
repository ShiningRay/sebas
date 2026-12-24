require "json"
require "digest/sha256"

# Run 恢复层仓储（M5.1-WP4 建，M10-WP2 #830 扩）：Store 的 reopen 拆分——无新表
# （Q1 裁决「复用 occurrences 扩展，不新建 RecoveryCase 表」），本文件承载
# outcome_unknown 标记读写与持久恢复记录（恢复 occurrence）读写（循 wake_store.cr
# 同款拆分约定）。
#
# 恢复记录 = occurrences 行，挂在 enabled=0 的共享 schedule（RECOVERY_SCHEDULE_ID）
# 下：wake 调度器的 expand_all 与 due_occurrences 都按 s.enabled=1 过滤，恢复行
# 对其不可见；到期扫描用本文件的 due_run_recoveries（WP3 派发接线消费）。
# 恢复身份按原 Run + 失败 action 确定性派生（SHA-256 前缀），slot 承载身份，
# UNIQUE (schedule_id, slot) 保证同一组合至多一条记录；活动态冲突 fail-closed。
module Sebas
  module Platform
    module Store
      # 恢复记录描述（recovery_payload JSON 列，RunRecoveryPayload.from_json 读回）。
      # 安全构造约束（卡面验收「列表与详情不泄露参数正文或凭据」）：只允许
      # id / 稳定码 / 计数 / 标注 / 时间戳——禁止 args、output、URL 与任何
      # 凭据类字段；脱敏投影只读这些字段，泄露面在写入口即收窄。
      class RunRecoveryPayload
        include JSON::Serializable

        property original_run_id : String
        property action_id : String
        property tool : String
        property replay : String
        property? idempotent : Bool
        property checkpoint : String?
        property error_code : String
        property error_category : String?
        property attempts : Int32
        property deadline_at : String?
        property failed_at : String

        # 程序化构造（JSON::Serializable 只给 from_json/to_json，不给关键字 new）。
        def initialize(original_run_id : String, action_id : String, tool : String,
                       replay : String, idempotent : Bool, checkpoint : String?,
                       error_code : String, error_category : String?, attempts : Int32,
                       deadline_at : String?, failed_at : String)
          @original_run_id = original_run_id
          @action_id = action_id
          @tool = tool
          @replay = replay
          @idempotent = idempotent
          @checkpoint = checkpoint
          @error_code = error_code
          @error_category = error_category
          @attempts = attempts
          @deadline_at = deadline_at
          @failed_at = failed_at
        end
      end

      # 恢复记录行（payload 已解析；坏 JSON fail-closed 抛 StoreError）。
      record RunRecoveryRow, id : String, slot : String, due_at : String?, state : String,
        original_wall : String?, claimed_by : String?, claim_expires_at : String?,
        payload : RunRecoveryPayload, created_at : String

      # Store include 本 module 获得 Run 恢复层读写方法（include 行在 store.cr class Store 内）。
      module RunRecoveryStoreMethods
        # 恢复记录共享 schedule（enabled=0：wake 调度器不可见，见文件头注释）。
        RECOVERY_SCHEDULE_ID = "run-recovery"

        # 持久恢复态闭集（§5）；'claimed' 是共享 lease 态不算持久恢复态。
        ACTIVE_RECOVERY_STATES     = %w[retry_wait waiting_user reconciling needs_attention]
        RECOVERY_TERMINAL_STATES   = %w[skipped superseded]
        RECOVERY_SETTLEABLE_STATES = ACTIVE_RECOVERY_STATES + RECOVERY_TERMINAL_STATES

        private RECOVERY_COLUMNS = "id, slot, due_at, state, original_wall, claimed_by, " \
                                   "claim_expires_at, recovery_payload, created_at"

        # ---- outcome_unknown 标记（M5.1-WP4）----

        # outcome_unknown 标记（验收②「走人工/下一检查点复核路径而非盲目重试」）：
        # result 写结构化 JSON（RunRecovery.unknown_result 产物）。仅非终态任务
        # 可标——done/failed 已有确定结果，不得覆写（终态保护，guard UPDATE）。
        def record_run_outcome_unknown(task_id : String, result : String) : Nil
          changed = @db.exec(
            "UPDATE tasks SET result = ?, updated_at = ? WHERE id = ? AND status NOT IN ('done', 'failed')",
            result, now, task_id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "outcome_unknown 标记失败：任务 #{task_id} 不存在或已终态") if changed == 0
        end

        # 任务 result 读取（Run 三态读回用，与 task_payload 对称）。
        def task_result(task_id : String) : String?
          @db.query_one?("SELECT result FROM tasks WHERE id = ?", task_id) do |reader|
            reader.read(String?)
          end
        end

        # ---- 恢复记录（M10-WP2 #830）----

        # 恢复身份确定性派生（§5「恢复身份按原 Run 与失败 action 确定性派生」）：
        # 同一组合恒得同一 id/slot——id 即主键，UNIQUE (schedule_id, slot) 双保险。
        def run_recovery_identity(original_run_id : String, action_id : String) : {String, String}
          digest = ::Digest::SHA256.hexdigest("run=#{original_run_id}|action=#{action_id}")[0, 24]
          {"rec-#{digest}", digest}
        end

        # 共享 schedule 兜底（enabled=0、kind='once'、catch_up='skip'：任何
        # 展开口径都不会为它生成行）。
        def ensure_run_recovery_schedule : Nil
          @db.exec(
            "INSERT OR IGNORE INTO wake_schedules " \
            "(id, kind, spec, tz, starts_at, ends_at, enabled, catch_up_policy, created_at) " \
            "VALUES (?, 'once', '{\"kind\":\"run_recovery\"}', NULL, NULL, NULL, 0, 'skip', ?)",
            RECOVERY_SCHEDULE_ID, now
          )
        end

        # 建恢复记录（进 retry_wait，due_at=下次自动检查时间）。同一身份已有
        # 活动记录（含 claimed）→ :active（fail-closed，不覆盖）；已有终态记录
        # （skipped/superseded 等用户处置后同因复发）→ 原位复活为 retry_wait。
        def create_run_recovery(payload : RunRecoveryPayload, due_at : String) : Symbol
          ensure_run_recovery_schedule
          id, slot = run_recovery_identity(payload.original_run_id, payload.action_id)
          changed = @db.exec(
            "INSERT OR IGNORE INTO occurrences " \
            "(id, schedule_id, slot, due_at, state, original_wall, original_tz, " \
            "claimed_by, claim_expires_at, recovery_payload, created_at) " \
            "VALUES (?, ?, ?, ?, 'retry_wait', NULL, NULL, NULL, NULL, ?, ?)",
            id, RECOVERY_SCHEDULE_ID, slot, due_at, payload.to_json, now
          ).rows_affected
          return :created if changed > 0
          # 主键撞上既有记录：活动即冲突；终态即原位复活（guarded UPDATE，
          # 并发下被抢先则仍按冲突处理）。
          revived = @db.exec(
            "UPDATE occurrences SET state = 'retry_wait', due_at = ?, " \
            "original_wall = NULL, original_tz = NULL, claimed_by = NULL, " \
            "claim_expires_at = NULL, recovery_payload = ? " \
            "WHERE id = ? AND state IN ('done','skipped','superseded','merged','invalid')",
            due_at, payload.to_json, id
          ).rows_affected
          revived > 0 ? :revived : :active
        end

        # 按目标态建恢复记录（M10-WP3 #831；WP5 #833 扩 reconciling）：retry_wait
        # 复用 create_run_recovery 语义；waiting_user / needs_attention 无自动
        # 唤醒——due_at 置空、original_wall 落失败时刻（表级 CHECK：无 due 态
        # 必带 wall/tz，settle_run_recovery 同约定）；reconciling 带即时 due
        # （对账流由到期扫描认领，WP5）。终态/claimed 不在此入口（状态机入口
        # 只有 retry_wait / 无唤醒态 / reconciling）。
        def create_run_recovery_stateful(payload : RunRecoveryPayload, state : String,
                                         due_at : String?, failed_wall : String) : Symbol
          unless {"retry_wait", "waiting_user", "needs_attention", "reconciling"}.includes?(state)
            raise ::Sebas::Platform::Store::StoreError.new(
              "恢复记录创建态非法：#{state}（允许 retry_wait/waiting_user/needs_attention/reconciling）")
          end
          if state == "retry_wait"
            due = due_at
            raise ::Sebas::Platform::Store::StoreError.new(
              "恢复记录创建 retry_wait 必带 due_at") if due.nil?
            return create_run_recovery(payload, due)
          end
          ensure_run_recovery_schedule
          id, slot = run_recovery_identity(payload.original_run_id, payload.action_id)
          if state == "reconciling"
            due = due_at
            raise ::Sebas::Platform::Store::StoreError.new(
              "恢复记录创建 reconciling 必带 due_at") if due.nil?
            changed = @db.exec(
              "INSERT OR IGNORE INTO occurrences " \
              "(id, schedule_id, slot, due_at, state, original_wall, original_tz, " \
              "claimed_by, claim_expires_at, recovery_payload, created_at) " \
              "VALUES (?, ?, ?, ?, 'reconciling', NULL, NULL, NULL, NULL, ?, ?)",
              id, RECOVERY_SCHEDULE_ID, slot, due, payload.to_json, now
            ).rows_affected
            return :created if changed > 0
            revived = @db.exec(
              "UPDATE occurrences SET state = 'reconciling', due_at = ?, " \
              "original_wall = NULL, original_tz = NULL, claimed_by = NULL, " \
              "claim_expires_at = NULL, recovery_payload = ? " \
              "WHERE id = ? AND state IN ('done','skipped','superseded','merged','invalid')",
              due, payload.to_json, id
            ).rows_affected
            return revived > 0 ? :revived : :active
          end
          changed = @db.exec(
            "INSERT OR IGNORE INTO occurrences " \
            "(id, schedule_id, slot, due_at, state, original_wall, original_tz, " \
            "claimed_by, claim_expires_at, recovery_payload, created_at) " \
            "VALUES (?, ?, ?, NULL, ?, ?, 'UTC', NULL, NULL, ?, ?)",
            id, RECOVERY_SCHEDULE_ID, slot, state, failed_wall, payload.to_json, now
          ).rows_affected
          return :created if changed > 0
          revived = @db.exec(
            "UPDATE occurrences SET state = ?, due_at = NULL, " \
            "original_wall = ?, original_tz = 'UTC', claimed_by = NULL, " \
            "claim_expires_at = NULL, recovery_payload = ? " \
            "WHERE id = ? AND state IN ('done','skipped','superseded','merged','invalid')",
            state, failed_wall, payload.to_json, id
          ).rows_affected
          revived > 0 ? :revived : :active
        end

        # 失败事实刷新（M10-WP3 #831）：Attempt（含手工 replay）失败时由 Engine
        # 失败路径调用——只换 payload（新错误码/分类/计数/失败时刻），不动
        # state/due_at/claim（调度权归 dispatcher）。等待用户/预算耗尽等任何
        # 活动态与 claimed（派发窗口）均可刷新；记录不存在（enabled 关闭期
        # 首次失败等）返回 false，调用方按需走创建。
        def refresh_run_recovery_payload(original_run_id : String, action_id : String,
                                         payload : RunRecoveryPayload) : Bool
          id, _ = run_recovery_identity(original_run_id, action_id)
          changed = @db.exec(
            "UPDATE occurrences SET recovery_payload = ? " \
            "WHERE id = ? AND recovery_payload IS NOT NULL AND " \
            "state IN ('retry_wait','waiting_user','reconciling','needs_attention','claimed')",
            payload.to_json, id
          ).rows_affected
          changed > 0
        end

        # 恢复完成收口（M10-WP3 #831）：claimed → done 并清 payload。与
        # settle_run_recovery 的「回持久恢复态」分列——Attempt 成功即恢复目标
        # 达成，记录生命周期终结（消费语义与 wake occurrence claimed→done 同型；
        # v19 payload CHECK 有意不含 done：终局行只留 ledger 审计）。worker 必须
        # 与认领者一致；due_at/wall 原样保留满足表级 CHECK（retry_wait 认领而
        # 来：due 非空、wall 空）。
        def complete_run_recovery(id : String, worker : String) : Bool
          changed = @db.exec(
            "UPDATE occurrences SET state = 'done', recovery_payload = NULL, " \
            "claimed_by = NULL, claim_expires_at = NULL " \
            "WHERE id = ? AND state = 'claimed' AND claimed_by = ? AND recovery_payload IS NOT NULL",
            id, worker
          ).rows_affected
          changed > 0
        end

        # 手工 replay 认领（M10-WP3 #831，§8「手工 replay 共用原子 claim」）：
        # 从 retry_wait / needs_attention / reconciling 认领——用户 retry 权限
        # 覆盖未到期退避与预算耗尽态；waiting_user 不在此列（须先补凭据/信息
        # 显式 resume，直接 replay 只会原样再败）。租约口径与自动 claim 一致。
        # v19 表级 CHECK 要求 claimed 行 due_at 非空、original_wall 空——从无
        # due 态（needs_attention/reconciling）认领时以租约到期点充 due、清
        # wall；收口 settle/complete 按目标态恢复正确形状。
        def claim_run_recovery_manual(id : String, worker : String, ttl : Time::Span,
                                      now : Time) : Bool
          changed = @db.exec(
            "UPDATE occurrences SET state = 'claimed', claimed_by = ?, claim_expires_at = ?, " \
            "due_at = ?, original_wall = NULL, original_tz = NULL " \
            "WHERE id = ? AND recovery_payload IS NOT NULL AND " \
            "state IN ('retry_wait','needs_attention','reconciling') AND " \
            "(claimed_by IS NULL OR claim_expires_at IS NULL OR claim_expires_at < ?)",
            worker, (now + ttl).to_rfc3339, (now + ttl).to_rfc3339, id, now.to_rfc3339
          ).rows_affected
          changed > 0
        end

        # 单条读取（payload 解析失败 fail-closed——坏行不可静默当不存在）。
        def run_recovery(id : String) : RunRecoveryRow?
          row = nil
          @db.query(
            "SELECT #{RECOVERY_COLUMNS} FROM occurrences WHERE id = ? AND recovery_payload IS NOT NULL", id
          ) do |result_set|
            result_set.each { row = read_run_recovery(result_set) }
          end
          row
        end

        # 恢复记录列表：active_only=true 只取四个持久恢复态（投影待办视角），
        # false = 含用户终态的审计全集；有序 created_at 降序 + id 兜底稳定。
        # 状态集合是本文件闭集常量的字面量（不拼调用方输入，无注入面）。
        def run_recoveries(active_only : Bool = false) : Array(RunRecoveryRow)
          rows = [] of RunRecoveryRow
          sql = "SELECT #{RECOVERY_COLUMNS} FROM occurrences WHERE recovery_payload IS NOT NULL"
          if active_only
            sql += " AND state IN ('#{ACTIVE_RECOVERY_STATES.join("','")}')"
          end
          sql += " ORDER BY created_at DESC, id"
          @db.query(sql) do |result_set|
            result_set.each { rows << read_run_recovery(result_set) }
          end
          rows
        end

        # 原 Run 是否存在活动恢复记录（M11.4-WP3 #966 回执暂缓判定）：四个持久
        # 恢复态或租约态 claimed 任一即存在；按 payload.original_run_id 跨 action
        # 匹配。坏 payload fail-closed 视作存在（保守暂缓，不冒险双报）。
        def active_run_recovery_for?(original_run_id : String) : Bool
          active = [] of String
          @db.query(
            "SELECT recovery_payload FROM occurrences WHERE recovery_payload IS NOT NULL AND " \
            "state IN ('#{ACTIVE_RECOVERY_STATES.join("','")}','claimed')"
          ) do |result_set|
            result_set.each { active << result_set.read(String) }
          end
          active.any? do |raw|
            RunRecoveryPayload.from_json(raw).original_run_id == original_run_id
          rescue
            true
          end
        end

        # 到期可派发行（WP3 扫描入口；WP5 #833 扩 reconciling）：retry_wait 到
        # 期、reconciling 到期（对账流认领）或 claimed 租约过期（认领后崩溃即
        # 丢派发的恢复口径，与 claim_occurrence 同型）。
        def due_run_recoveries(now_rfc3339 : String, limit : Int32 = 50) : Array(RunRecoveryRow)
          rows = [] of RunRecoveryRow
          @db.query(
            "SELECT #{RECOVERY_COLUMNS} FROM occurrences " \
            "WHERE recovery_payload IS NOT NULL AND " \
            "((state = 'retry_wait' AND due_at IS NOT NULL AND due_at <= ?) OR " \
            "(state = 'reconciling' AND due_at IS NOT NULL AND due_at <= ?) OR " \
            "(state = 'claimed' AND claim_expires_at IS NOT NULL AND claim_expires_at < ?)) " \
            "ORDER BY due_at, id LIMIT ?", now_rfc3339, now_rfc3339, now_rfc3339, limit
          ) do |result_set|
            result_set.each { rows << read_run_recovery(result_set) }
          end
          rows
        end

        # 原子 claim（§5「claim_expires_at 与既有原子 claim 保证单执行者」）：
        # guarded UPDATE，SQLite 写串行化背书恰一胜出；false = 已被他人持有或
        # 不可认领（等待用户/预算耗尽态不得被自动扫描领走）。WP5 扩 reconciling
        # 到期认领（对账流）。
        def claim_run_recovery(id : String, worker : String, ttl : Time::Span, now : Time) : Bool
          changed = @db.exec(
            "UPDATE occurrences SET state = 'claimed', claimed_by = ?, claim_expires_at = ? " \
            "WHERE id = ? AND recovery_payload IS NOT NULL AND " \
            "(state = 'retry_wait' AND due_at IS NOT NULL AND due_at <= ? OR " \
            "state = 'reconciling' AND due_at IS NOT NULL AND due_at <= ? OR " \
            "state = 'claimed' AND claim_expires_at IS NOT NULL AND claim_expires_at < ?)",
            worker, (now + ttl).to_rfc3339, id, now.to_rfc3339, now.to_rfc3339, now.to_rfc3339
          ).rows_affected
          changed > 0
        end

        # 派发收口：claimed → 持久恢复态（或用户终态）。due_at 按目标态语义给：
        # retry_wait 必带下次时间；waiting_user/needs_attention 无自动唤醒，
        # due_at 置空并落 failed_wall/original_tz 满足表级 CHECK；终态同。
        # worker 必须与认领者一致（租约所有权，不认匿名收口）；目标态闭集外
        # fail-closed 抛错（状态机语义在 RecoveryDecision.TRANSITIONS，本层只
        # 守闭集成员）。
        def settle_run_recovery(id : String, worker : String, to_state : String,
                                due_at : String?, failed_wall : String? = nil) : Bool
          unless RECOVERY_SETTLEABLE_STATES.includes?(to_state)
            raise ::Sebas::Platform::Store::StoreError.new(
              "恢复收口目标态非法：#{to_state}（闭集：#{RECOVERY_SETTLEABLE_STATES.join("/")}）")
          end
          if to_state == "retry_wait"
            raise ::Sebas::Platform::Store::StoreError.new(
              "恢复收口 retry_wait 必带 due_at") if due_at.nil?
          elsif due_at.nil? && failed_wall.nil?
            raise ::Sebas::Platform::Store::StoreError.new(
              "恢复收口无 due 态（#{to_state}）必带 failed_wall")
          end
          wall, tz = due_at ? {nil, nil} : {failed_wall, "UTC"}
          # from 态闭集：claimed（自动/手工派发窗口）与 reconciling（WP5 对账
          # 窗口）——两态都是 lease 态。落 reconciling 时保留 claimed_by/租约
          # （对账仍由同一 worker 收口）；落其它态时清租约标记。
          changed = @db.exec(
            "UPDATE occurrences SET state = ?, due_at = ?, original_wall = ?, original_tz = ?, " \
            "claimed_by = CASE WHEN ? = 'reconciling' THEN claimed_by ELSE NULL END, " \
            "claim_expires_at = CASE WHEN ? = 'reconciling' THEN claim_expires_at ELSE NULL END " \
            "WHERE id = ? AND state IN ('claimed','reconciling') AND claimed_by = ? AND recovery_payload IS NOT NULL",
            to_state, due_at, wall, tz, to_state, to_state, id, worker
          ).rows_affected
          changed > 0
        end

        # 通用 guarded 迁移（WP4 用户命令入口用）：from→to 校验交给调用方
        # （RecoveryDecision.valid_transition?），本层只守目标态闭集。
        def transition_run_recovery(id : String, from : String, to : String) : Bool
          unless RECOVERY_SETTLEABLE_STATES.includes?(to)
            raise ::Sebas::Platform::Store::StoreError.new(
              "恢复迁移目标态非法：#{to}")
          end
          changed = @db.exec(
            "UPDATE occurrences SET state = ? WHERE id = ? AND state = ? AND recovery_payload IS NOT NULL",
            to, id, from
          ).rows_affected > 0
          # 用户处置终态（skipped / superseded）落库后通知回执收口（#966）。
          # 回调异常只记日志，不改变迁移结果。
          if changed && RECOVERY_TERMINAL_STATES.includes?(to)
            begin
              @on_run_recovery_terminated.try(&.call(id, to))
            rescue ex
              ::Sebas::Log.warn(exception: ex) { "run recovery terminated callback failed: #{id} (#{to})" }
            end
          end
          changed
        end

        # 用户侧 resume（M10-WP4 #832，§9「凭据更新或信息补齐后……显式 resume」）：
        # waiting_user → retry_wait（due=now，下一次到期扫描即派发）。waiting_user
        # 无 due 态（wall 落失败时刻）——回 due 集合须清 wall（表级 CHECK）。
        def resume_run_recovery(id : String, due_at : String) : Bool
          changed = @db.exec(
            "UPDATE occurrences SET state = 'retry_wait', due_at = ?, " \
            "original_wall = NULL, original_tz = NULL, claimed_by = NULL, claim_expires_at = NULL " \
            "WHERE id = ? AND state = 'waiting_user' AND recovery_payload IS NOT NULL",
            due_at, id
          ).rows_affected
          changed > 0
        end

        # Attempt 谱系读取（投影「最近 Attempt / 次数」）：原 Run + 其 replay
        # 链（run id 形状 `run:<wf>:<event>`、replay 追加 `:replay:<n>`，
        # run_replay_writer.cr 同口径）；kind='run' 排除 fork_child 等他类任务。
        def attempt_runs(original_run_id : String) : Array(RunRow)
          rows = [] of RunRow
          @db.query(
            "SELECT id, status, updated_at FROM tasks " \
            "WHERE kind = 'run' AND (id = ? OR id LIKE ?) ORDER BY updated_at, id",
            original_run_id, "#{original_run_id}:replay:%"
          ) do |result_set|
            result_set.each do
              rows << RunRow.new(
                result_set.read(String), result_set.read(String), result_set.read(String))
            end
          end
          rows
        end

        # 下一个空闲 Attempt run id（M10-WP3 #831，§8「确定性 id 和回读对账」）：
        # `<orig>:replay:<n>` 逐号回读——真实 Attempt（有任务）与孤儿意向
        # （有意向无任务，创建中途崩溃）都跳号，首个空闲号即本轮 Attempt。
        # 手工 replay 与自动恢复共用本口径，两侧编号不打架；孤儿意向留库作
        # 审计，不删不改。返回 {run_id, attempt_no}。
        def next_run_replay_id(original_run_id : String) : {String, Int32}
          n = 1
          while n < 10_000
            candidate = "#{original_run_id}:replay:#{n}"
            if task_status?(candidate).nil? && intent_status(candidate).nil?
              return {candidate, n}
            end
            n += 1
          end
          raise ::Sebas::Platform::Store::StoreError.new("attempt id space exhausted for #{original_run_id}")
        end

        private def read_run_recovery(result_set) : RunRecoveryRow
          id = result_set.read(String)
          slot = result_set.read(String)
          due_at = result_set.read(String?)
          state = result_set.read(String)
          original_wall = result_set.read(String?)
          claimed_by = result_set.read(String?)
          claim_expires_at = result_set.read(String?)
          payload = RunRecoveryPayload.from_json(result_set.read(String))
          created_at = result_set.read(String)
          RunRecoveryRow.new(id, slot, due_at, state, original_wall, claimed_by,
            claim_expires_at, payload, created_at)
        rescue ex : JSON::ParseException
          raise ::Sebas::Platform::Store::StoreError.new("recovery payload 损坏：#{ex.message}")
        end
      end
    end
  end
end
