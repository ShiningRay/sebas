require "db"
require "sqlite3"
require "json"

# commitments/checkpoints/reminders/notification_deliveries 仓储（M5.1-WP2）：
# Store 的 reopen 拆分——DDL 在 store.cr 的 COMMITMENTS_SCHEMA_V2（唯一定义处），
# 本文件只承载读写方法与状态机入口（循 expectations_store.cr 同款拆分约定）。
#
# 状态机纪律（卡面风险条款）：九态迁移只允许经 `transition_commitment!` 单一
# 入口（转移合法性按 commitments-calendar-semantics.md §3.2 转移矩阵的
# from→to 对判定；触发/拒绝条件的语义校验属评估器层，不在存储层复判）。
# 字段更新经 `update_commitment`——不触碰 state 列，state 只经 transition!。
# 不变式 1（同一意图最多一个未决通知）由 DB 级部分唯一索引 + 触发器强制
# （§5）；仓储插入第二条未决投递会收到 SQLite3::Exception，不做应用层复检。
module Sebas
  module Platform
    module Store
      # ---- 行记录（Store 模块级：调用方以 Store::CommitmentRow 引用）----

      record CommitmentRow,
        id : String, outcome : String, source : String, owner : String, state : String,
        due_at : String?, prepare_window : String?, due_wall : String?, due_tz : String?,
        completion_condition : String?, followup_policy : String?, remind_policy : String?,
        plan_version : Int32, paused : Bool, missing_fields : String?, clarify_by : String?,
        next_wake_at : String?, wake_anchor_stale : Bool, ambiguous_local_time : Bool,
        created_at : String, updated_at : String

      record CheckpointRow,
        id : String, commitment_id : String, reason : String, condition : String?,
        context_version : Int64, result : String, next_action : String?, evaluated_at : String

      record ReminderRow,
        id : String, commitment_id : String, why : String, escalate_budget : Int32,
        due_at : String?, state : String, created_at : String

      record DeliveryRow,
        id : String, reminder_id : String, commitment_id : String, trigger_reason : String,
        plan_version : Int64, channel : String, state : String, supersedes : String?,
        sent_at : String?, created_at : String, message_id : String? = nil

      # 延期历史行（M5.2-WP4）：日终四操作的可查询迁移序列一条记录
      record CommitmentTransitionRow, commitment_id : String, op : String,
        from_state : String, to_state : String, old_planned_at : String?,
        new_planned_at : String?, reason : String?, operated_at : String

      # Delivery 七态合法迁移（M5.2-WP3，提案 §3.3「sent/seen/actioned 都是
      # Delivery 状态，不能自动关闭 Commitment」+ §6.4 失败口径）：
      #   scheduled → sent        渠道发送成功（落 message_id/sent_at）
      #   scheduled → superseded  被新投递替代（supersede_delivery! 专用路径）
      #   scheduled → expired     重试预算耗尽或期限已过
      #   scheduled → unknown     发送后结果不确定（无 adapter / 渠道异常）
      #   sent/seen → seen/actioned  用户已读/已处理（渠道回执或管理面）
      #   unknown  → expired      不确定结果经人工/回执确认为过期
      # 不存在 completed 态：投递结果不反推 Commitment 完成（§3.3），
      # 完成判定归评估器（M5.2-WP1）。
      DELIVERY_TRANSITIONS = {
        "scheduled"  => ["sent", "superseded", "expired", "unknown"],
        "sent"       => ["seen", "actioned"],
        "seen"       => ["actioned"],
        "unknown"    => ["expired"],
        "actioned"   => [] of String,
        "superseded" => [] of String,
        "expired"    => [] of String,
      }

      # Store include 本 module 获得承诺与提醒四表读写方法（include 行在 store.cr class Store 内）。
      module CommitmentStoreMethods
        # 九态（§3.1）
        COMMITMENT_STATES = ["dormant", "needs_clarification", "waiting_condition", "ready",
                             "active", "at_risk", "overdue", "completed", "cancelled"]

        # 转移矩阵 from→to 合法对（§3.2 T01–T28；T01–T04 是创建入口的初始态选择，
        # 由调用方定初始 state，不在本表）。T26 静默续眠 = 活跃态自环；
        # completed/cancelled 为终态，无出边（completed→active 越权在矩阵级拒绝）。
        # T29 退回 Inbox（M5.2-WP4 #72，语义文档 §3.2 同步）：ready/active/
        # at_risk → dormant——日终「退回 Inbox」的状态边（§3.4 四操作）。
        COMMITMENT_TRANSITIONS = {
          "dormant"             => ["ready", "cancelled", "overdue", "dormant", "waiting_condition"],
          "needs_clarification" => ["dormant", "waiting_condition", "ready", "cancelled"],
          "waiting_condition"   => ["ready", "dormant", "cancelled", "overdue", "waiting_condition"],
          "ready"               => ["active", "at_risk", "overdue", "cancelled", "ready", "dormant"],
          "active"              => ["completed", "at_risk", "overdue", "cancelled", "active", "dormant"],
          "at_risk"             => ["active", "overdue", "completed", "cancelled", "at_risk", "dormant"],
          "overdue"             => ["completed", "cancelled", "overdue"],
        }
        # dormant → waiting_condition：T07/T08 暂缓路径（语义 §3.2 T07 明文
        # 「needs_clarification 或 dormant（T08 暂缓路径）→ waiting_condition」，
        # 条件优先于 dormant）。此前矩阵缺此边，暂缓行条件补全被 fail-closed
        # 拒绝（#374 review ③ 补齐）；矩阵只收合法性，普通 dormant 行的条件
        # 迁移仍须经补全入口校验，不放开无条件迁移。

        # 时间窗/唤醒查询参与的状态：completed/cancelled 终态不再唤醒；
        # needs_clarification 参与是 T09 clarify_by 到期取消与 T07 补全重判的唤醒底座
        WAKABLE_STATES = ["dormant", "needs_clarification", "waiting_condition", "ready",
                          "active", "at_risk", "overdue"]

        # ---- commitments：创建 / 读取 / 字段更新 / 状态迁移 ----

        def insert_commitment(row : CommitmentRow) : Nil
          @db.exec(
            "INSERT INTO commitments (id, outcome, source, owner, state, due_at, prepare_window, due_wall, due_tz, " \
            "completion_condition, followup_policy, remind_policy, plan_version, paused, missing_fields, clarify_by, " \
            "next_wake_at, wake_anchor_stale, ambiguous_local_time, created_at, updated_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            row.id, row.outcome, row.source, row.owner, row.state, row.due_at, row.prepare_window,
            row.due_wall, row.due_tz, row.completion_condition, row.followup_policy, row.remind_policy,
            row.plan_version, row.paused ? 1 : 0, row.missing_fields, row.clarify_by,
            row.next_wake_at, row.wake_anchor_stale ? 1 : 0, row.ambiguous_local_time ? 1 : 0,
            row.created_at, row.updated_at
          )
        end

        def commitment(id : String) : CommitmentRow
          c = commitment?(id)
          raise ::Sebas::Platform::Store::StoreError.new("unknown commitment #{id}") if c.nil?
          c
        end

        def commitment?(id : String) : CommitmentRow?
          row = @db.query_one?(
            "SELECT #{COMMITMENT_COLUMNS} FROM commitments WHERE id = ?", id
          ) { |result_set| read_commitment(result_set) }
          row
        end

        # 字段更新：全列写回但**不含 state**——状态只经 transition_commitment!
        # 迁移（卡面风险条款）；行不存在或并发删除时报错（rows_affected 守卫）。
        def update_commitment(row : CommitmentRow) : Nil
          changed = @db.exec(
            "UPDATE commitments SET outcome = ?, source = ?, owner = ?, due_at = ?, prepare_window = ?, " \
            "due_wall = ?, due_tz = ?, completion_condition = ?, followup_policy = ?, remind_policy = ?, " \
            "plan_version = ?, paused = ?, missing_fields = ?, clarify_by = ?, next_wake_at = ?, " \
            "wake_anchor_stale = ?, ambiguous_local_time = ?, updated_at = ? WHERE id = ?",
            row.outcome, row.source, row.owner, row.due_at, row.prepare_window,
            row.due_wall, row.due_tz, row.completion_condition, row.followup_policy, row.remind_policy,
            row.plan_version, row.paused ? 1 : 0, row.missing_fields, row.clarify_by,
            row.next_wake_at, row.wake_anchor_stale ? 1 : 0, row.ambiguous_local_time ? 1 : 0,
            now, row.id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new("unknown commitment #{row.id}") if changed == 0
        end

        # 状态迁移唯一入口（卡面风险条款）：from→to 合法性先按转移矩阵判定
        # （越权对直接拒绝并说明矩阵依据），再以 guarded UPDATE（WHERE state = from）
        # 落库——并发下状态已变同样拒绝，矩阵判定与行级守卫双保险。
        def transition_commitment!(id : String, to : String) : CommitmentRow
          current = commitment(id)
          allowed = COMMITMENT_TRANSITIONS[current.state]?
          unless allowed && allowed.includes?(to)
            raise ::Sebas::Platform::Store::StoreError.new(
              "承诺 #{id} 状态迁移越权：#{current.state} → #{to} 不在转移矩阵（§3.2）")
          end
          changed = @db.exec(
            "UPDATE commitments SET state = ?, updated_at = ? WHERE id = ? AND state = ?",
            to, now, id, current.state
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "承诺 #{id} 状态迁移失败：#{current.state} → #{to}，行已被他处迁移") if changed == 0
          commitment(id)
        end

        # 澄清补全原子入口（M5.3-WP1 #73，#374 review ④）：状态迁移与字段更新
        # （清 missing_fields/clarify_by、排 next_wake_at、按需补 due_at/
        # prepare_window）同语句提交——分两步会在中间留「已迁移未清缺」或
        # 反向半状态，且 ready/waiting_condition 行重试会被补全入口的态门
        # 拒绝。矩阵合法性预检归 clarify_target（调用方），此处仍按
        # from→to 复核 + guarded UPDATE（WHERE state = from）双保险。
        def clarify_complete!(from_state : String, row : CommitmentRow) : CommitmentRow
          allowed = COMMITMENT_TRANSITIONS[from_state]? || [] of String
          raise ::Sebas::Platform::Store::StoreError.new(
            "承诺 #{row.id} 补全迁移越权：#{from_state} → #{row.state} 不在转移矩阵（§3.2）") unless allowed.includes?(row.state)
          changed = @db.exec(
            "UPDATE commitments SET state = ?, outcome = ?, source = ?, owner = ?, due_at = ?, prepare_window = ?, " \
            "due_wall = ?, due_tz = ?, completion_condition = ?, followup_policy = ?, remind_policy = ?, " \
            "plan_version = ?, paused = ?, missing_fields = ?, clarify_by = ?, next_wake_at = ?, " \
            "wake_anchor_stale = ?, ambiguous_local_time = ?, updated_at = ? WHERE id = ? AND state = ?",
            row.state, row.outcome, row.source, row.owner, row.due_at, row.prepare_window,
            row.due_wall, row.due_tz, row.completion_condition, row.followup_policy, row.remind_policy,
            row.plan_version, row.paused ? 1 : 0, row.missing_fields, row.clarify_by,
            row.next_wake_at, row.wake_anchor_stale ? 1 : 0, row.ambiguous_local_time ? 1 : 0,
            row.updated_at, row.id, from_state
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "承诺 #{row.id} 补全失败：期望 from=#{from_state}，行已被他处迁移") if changed == 0
          commitment(row.id)
        end

        # 按时间窗查询（§3 存储层排序约定）：以 UTC instant 为排序键取下一批唤醒，
        # 过滤待重算锚（wake_anchor_stale）与暂停行（paused），终态行不参与。
        def commitments_due(before_utc : String, limit : Int32 = 100) : Array(CommitmentRow)
          rows = [] of CommitmentRow
          states = WAKABLE_STATES.map { |state| "'#{state}'" }.join(", ")
          @db.query(
            "SELECT #{COMMITMENT_COLUMNS} FROM commitments " \
            "WHERE state IN (#{states}) " \
            "AND next_wake_at IS NOT NULL AND next_wake_at <= ? " \
            "AND wake_anchor_stale = 0 AND paused = 0 ORDER BY next_wake_at LIMIT ?",
            before_utc, limit
          ) do |result_set|
            result_set.each { rows << read_commitment(result_set) }
          end
          rows
        end

        # 管理面全量列举（M5.3-WP2 #74，可选 state 过滤）：跨 owner 单用户期
        # 口径，created_at 升序，limit 防全量拖尾
        def commitments_list(state : String? = nil, limit : Int32 = 200) : Array(CommitmentRow)
          rows = [] of CommitmentRow
          if state
            @db.query(
              "SELECT #{COMMITMENT_COLUMNS} FROM commitments WHERE state = ? ORDER BY created_at LIMIT ?",
              state, limit
            ) do |result_set|
              result_set.each { rows << read_commitment(result_set) }
            end
          else
            @db.query(
              "SELECT #{COMMITMENT_COLUMNS} FROM commitments ORDER BY created_at LIMIT ?",
              limit
            ) do |result_set|
              result_set.each { rows << read_commitment(result_set) }
            end
          end
          rows
        end

        # 意图的投递历史（管理面 deliveries.list 过滤口径），created_at 升序
        def deliveries_for(commitment_id : String) : Array(DeliveryRow)
          rows = [] of DeliveryRow
          @db.query(
            "SELECT #{DELIVERY_COLUMNS} FROM notification_deliveries WHERE commitment_id = ? ORDER BY created_at",
            commitment_id
          ) do |result_set|
            result_set.each { rows << read_delivery(result_set) }
          end
          rows
        end

        # 投递清单（管理面 deliveries.list 无过滤口径），created_at 升序带上限
        def deliveries_recent(limit : Int32 = 200) : Array(DeliveryRow)
          rows = [] of DeliveryRow
          @db.query(
            "SELECT #{DELIVERY_COLUMNS} FROM notification_deliveries ORDER BY created_at LIMIT ?",
            limit
          ) do |result_set|
            result_set.each { rows << read_delivery(result_set) }
          end
          rows
        end

        # 按 owner 列举（可选 state 过滤），created_at 升序
        def commitments_by_owner(owner : String, state : String? = nil) : Array(CommitmentRow)
          rows = [] of CommitmentRow
          if state
            @db.query(
              "SELECT #{COMMITMENT_COLUMNS} FROM commitments WHERE owner = ? AND state = ? ORDER BY created_at",
              owner, state
            ) do |result_set|
              result_set.each { rows << read_commitment(result_set) }
            end
          else
            @db.query(
              "SELECT #{COMMITMENT_COLUMNS} FROM commitments WHERE owner = ? ORDER BY created_at",
              owner
            ) do |result_set|
              result_set.each { rows << read_commitment(result_set) }
            end
          end
          rows
        end

        # ---- checkpoints：一次时间或条件评估的持久记录 ----

        def insert_checkpoint(row : CheckpointRow) : Nil
          @db.exec(
            "INSERT INTO checkpoints (id, commitment_id, reason, condition, context_version, result, next_action, evaluated_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            row.id, row.commitment_id, row.reason, row.condition, row.context_version,
            row.result, row.next_action, row.evaluated_at
          )
        end

        # 幂等评估写（M5.2-WP1）：checkpoint id 确定性派生（承诺+原因+上下文版本）
        # ——同因同版本重复评估不产生第二行（INSERT OR IGNORE），返回 false = 已评估。
        def insert_checkpoint?(row : CheckpointRow) : Bool
          @db.exec(
            "INSERT OR IGNORE INTO checkpoints (id, commitment_id, reason, condition, context_version, result, next_action, evaluated_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            row.id, row.commitment_id, row.reason, row.condition, row.context_version,
            row.result, row.next_action, row.evaluated_at
          ).rows_affected > 0
        end

        def checkpoints_for(commitment_id : String) : Array(CheckpointRow)
          rows = [] of CheckpointRow
          @db.query(
            "SELECT id, commitment_id, reason, condition, context_version, result, next_action, evaluated_at " \
            "FROM checkpoints WHERE commitment_id = ? ORDER BY evaluated_at", commitment_id
          ) do |result_set|
            result_set.each do
              rows << CheckpointRow.new(
                result_set.read(String), result_set.read(String), result_set.read(String), result_set.read(String?),
                result_set.read(Int64), result_set.read(String), result_set.read(String?), result_set.read(String)
              )
            end
          end
          rows
        end

        # ---- reminders：提醒意图 ----

        def insert_reminder(row : ReminderRow) : Nil
          @db.exec(
            "INSERT INTO reminders (id, commitment_id, why, escalate_budget, due_at, state, created_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
            row.id, row.commitment_id, row.why, row.escalate_budget, row.due_at, row.state, row.created_at
          )
        end

        def reminder?(id : String) : ReminderRow?
          @db.query_one?(
            "SELECT id, commitment_id, why, escalate_budget, due_at, state, created_at " \
            "FROM reminders WHERE id = ?", id
          ) do |result_set|
            ReminderRow.new(
              result_set.read(String), result_set.read(String), result_set.read(String),
              result_set.read(Int64).to_i32, result_set.read(String?), result_set.read(String),
              result_set.read(String)
            )
          end
        end

        # 意图的未决投递（scheduled/sent/seen 且无替代者）：不变式 1 的读侧口径
        # （评估器「同因同版本不重推」判定输入）。与 DB 触发器同一豁免语义。
        def pending_delivery_for(commitment_id : String) : DeliveryRow?
          @db.query_one?(
            "SELECT #{DELIVERY_COLUMNS} FROM notification_deliveries d WHERE d.commitment_id = ? " \
            "AND d.state IN ('scheduled','sent','seen') AND NOT EXISTS (" \
            "SELECT 1 FROM notification_deliveries s WHERE s.supersedes = d.id)",
            commitment_id
          ) { |result_set| read_delivery(result_set) }
        end

        # 意图的未决提醒（pending 态）：完成/外部失效收口时批量取消的目标集。
        def pending_reminders_for(commitment_id : String) : Array(ReminderRow)
          rows = [] of ReminderRow
          @db.query(
            "SELECT id, commitment_id, why, escalate_budget, due_at, state, created_at " \
            "FROM reminders WHERE commitment_id = ? AND state = 'pending'", commitment_id
          ) do |result_set|
            result_set.each do
              rows << ReminderRow.new(
                result_set.read(String), result_set.read(String), result_set.read(String),
                result_set.read(Int64).to_i32, result_set.read(String?), result_set.read(String),
                result_set.read(String)
              )
            end
          end
          rows
        end

        # 全量提醒清单（管理面 reminders.list 无过滤口径），created_at 升序带上限
        def reminders_list(limit : Int32 = 200) : Array(ReminderRow)
          rows = [] of ReminderRow
          @db.query(
            "SELECT id, commitment_id, why, escalate_budget, due_at, state, created_at " \
            "FROM reminders ORDER BY created_at LIMIT ?",
            limit
          ) do |result_set|
            result_set.each do
              rows << ReminderRow.new(
                result_set.read(String), result_set.read(String), result_set.read(String),
                result_set.read(Int64).to_i32, result_set.read(String?), result_set.read(String),
                result_set.read(String)
              )
            end
          end
          rows
        end

        # 提醒收口（guarded）：仅 pending → cancelled；completed/delivered 不动。
        def cancel_reminder!(id : String) : Nil
          changed = @db.exec(
            "UPDATE reminders SET state = 'cancelled' WHERE id = ? AND state = 'pending'", id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "提醒 #{id} 取消失败：当前非 pending 态") if changed == 0
        end

        # ---- notification_deliveries：一次渠道投递 ----
        #
        # 不变式 1 由 DB 强制：插入第二条未决投递（scheduled 直撞部分唯一索引；
        # sent/seen 撞触发器）抛 SQLite3::Exception——仓储不做应用层复检（§5 口径）。

        def insert_delivery(row : DeliveryRow) : Nil
          @db.exec(
            "INSERT INTO notification_deliveries (id, reminder_id, commitment_id, trigger_reason, plan_version, channel, state, supersedes, sent_at, created_at, message_id) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            row.id, row.reminder_id, row.commitment_id, row.trigger_reason, row.plan_version,
            row.channel, row.state, row.supersedes, row.sent_at, row.created_at, row.message_id
          )
        end

        def delivery(id : String) : DeliveryRow
          d = delivery?(id)
          raise ::Sebas::Platform::Store::StoreError.new("unknown delivery #{id}") if d.nil?
          d
        end

        def delivery?(id : String) : DeliveryRow?
          @db.query_one?(
            "SELECT #{DELIVERY_COLUMNS} FROM notification_deliveries WHERE id = ?", id
          ) { |result_set| read_delivery(result_set) }
        end

        # 七态迁移合法性（DELIVERY_TRANSITIONS 表驱动，纯函数；迁移本身经
        # transition_delivery! 的 guarded UPDATE）
        def valid_delivery_transition?(from : String, to : String) : Bool
          (DELIVERY_TRANSITIONS[from]? || [] of String).includes?(to)
        end

        # 投递状态迁移（guarded：from 不符即拒绝）。不变式 1 的触发器在 DB 级
        # 拦截越权进入未决态（如已有替代者的行转 sent）。
        def transition_delivery!(id : String, from : String, to : String, sent_at : String? = nil) : Nil
          raise ::Sebas::Platform::Store::StoreError.new(
            "投递 #{id} 迁移 #{from}→#{to} 不在七态迁移表（§3.3）") unless valid_delivery_transition?(from, to)
          changed = @db.exec(
            "UPDATE notification_deliveries SET state = ?, " \
            "sent_at = CASE WHEN ? IS NULL THEN sent_at ELSE ? END WHERE id = ? AND state = ?",
            to, sent_at, sent_at, id, from
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "投递 #{id} 状态迁移失败：期望 from=#{from}，当前非该状态") if changed == 0
        end

        # 渠道发送成功收口（M5.2-WP3）：scheduled → sent，同语句落 message_id
        # 与 sent_at（v4 列；渠道回执的持久落点，卡面「接线 send 并落 message_id」）。
        def mark_delivery_sent!(id : String, message_id : String?, sent_at : String) : Nil
          changed = @db.exec(
            "UPDATE notification_deliveries SET state = 'sent', message_id = ?, sent_at = ? " \
            "WHERE id = ? AND state = 'scheduled'",
            message_id, sent_at, id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "投递 #{id} 发送收口失败：当前非 scheduled 态") if changed == 0
        end

        # 提醒预算递减（重试口径）：escalate_budget 下探到 0 为止，返回剩余值；
        # 仅 pending 提醒可耗（收口后的提醒不参与重试）。
        def consume_reminder_budget!(id : String) : Int32
          @db.exec(
            "UPDATE reminders SET escalate_budget = MAX(escalate_budget - 1, 0) WHERE id = ? AND state = 'pending'",
            id
          )
          reminder?(id).try(&.escalate_budget) || 0
        end

        # ---- 日终四操作与延期历史（M5.2-WP4，提案 §3.4）----
        #
        # 「四操作之外无第二条改期路径」（卡面验收）：改期（due_at 变更）唯一
        # 入口是 day_end_operation! 的 reschedule 操作——同事务完成状态迁移
        # （guarded，矩阵判定复用 transition 语义）、due_at 更新与延期历史写入，
        # 崩溃不留「已迁移未记录」半状态。完成判定不在此（归评估器 met 路径），
        # 日终 complete 是用户显式收口通道（T 矩阵可直达态）。

        # 日终操作（原子）：状态迁移 + （reschedule 时）due_at 更新 + 延期历史
        # 同事务提交。op 文法：complete/reschedule/narrow/to_inbox。
        #   complete  → completed（仅 T 矩阵可直达态）
        #   reschedule→ 状态按 op_state 保持/迁移（非 overdue 活跃态自环保活），
        #               due_at 推后至 new_planned_at（硬期限语义：overdue 不可
        #               改期——按 §3.2 T25 口径逾期承诺无 reschedule 出边）
        #   narrow    → 缩范围：状态自环保活，outcome 原样（范围语义由调用方
        #               随新 completion_condition 经 update_commitment 承载），
        #               历史记录缩范围事实
        #   to_inbox  → dormant（退回暂候，§3.4 Inbox）
        # ameba:disable Metrics/CyclomaticComplexity — 四操作语义直译，拆分割裂配对/越权/预算口径阅读顺序
        def day_end_operation!(id : String, op : String, to_state : String,
                               new_planned_at : String? = nil, reason : String? = nil,
                               operated_at : String = ::Time.utc.to_rfc3339) : CommitmentRow
          raise ::Sebas::Platform::Store::StoreError.new(
            "日终操作 #{op} 不在四操作文法") unless {"complete", "reschedule", "narrow", "to_inbox"}.includes?(op)
          current = commitment(id)
          # 操作↔目标态配对（#360 review ③ 同源口径，CodeRabbit #363）：op 的
          # 效果必须与 to_state 一致，防「complete 但仍 active」的假收口
          expected_target = case op
                            when "complete" then "completed"
                            when "to_inbox" then "dormant"
                            else                 current.state # narrow/reschedule 自环保活
                            end
          unless to_state == expected_target
            raise ::Sebas::Platform::Store::StoreError.new(
              "承诺 #{id} 日终 #{op} 目标态不配对：期望 #{expected_target}，得到 #{to_state}")
          end
          # 逾期承诺不擅自延后硬期限（提案 §3.2 T25：如改期则新开 Commitment）
          # ——矩阵 overdue 自环（T26 续眠）合法，但 reschedule 的改期语义在此
          # 语义层显式拒绝（触发/拒绝条件的语义校验属本层，存储层不复判）。
          if op == "reschedule" && current.state == "overdue"
            raise ::Sebas::Platform::Store::StoreError.new(
              "承诺 #{id} 已逾期：reschedule 拒绝（T25 口径——如改期则新开 Commitment）")
          end
          # 墙钟截止承诺不支持 instant 改期：due_wall 与 due_at 互斥（DB CHECK），
          # 直接改 due_at 会撞约束——fail-closed 冻结（改期须新开承诺或经管理面）
          if op == "reschedule" && current.due_wall
            raise ::Sebas::Platform::Store::StoreError.new(
              "承诺 #{id} 为墙钟截止（due_wall=#{current.due_wall}）：reschedule 首版不支持，须新开承诺或经管理面改期")
          end
          allowed = COMMITMENT_TRANSITIONS[current.state]?
          unless allowed && allowed.includes?(to_state)
            raise ::Sebas::Platform::Store::StoreError.new(
              "承诺 #{id} 日终 #{op} 越权：#{current.state} → #{to_state} 不在转移矩阵（§3.2）")
          end

          @db.transaction do |tx|
            connection = tx.connection
            # 守卫含计划时间（CodeRabbit #363）：两个并发 reschedule 读到同一
            # ready/T0 时仅守 state 会让第二调用覆写计划时间——due_at 一并比较
            # （SQLite IS 对 NULL 安全），历史行随之互斥可指认
            changed = connection.exec(
              "UPDATE commitments SET state = ?, updated_at = ? WHERE id = ? AND state = ? AND due_at IS ?",
              to_state, operated_at, id, current.state, current.due_at
            ).rows_affected
            raise ::Sebas::Platform::Store::StoreError.new(
              "承诺 #{id} 状态或计划时间已被他处迁移") if changed == 0
            if op == "reschedule"
              raise ::Sebas::Platform::Store::StoreError.new(
                "reschedule 须携带新计划时间 new_planned_at") if new_planned_at.nil?
              connection.exec(
                "UPDATE commitments SET due_at = ? WHERE id = ?", new_planned_at, id
              )
            end
            connection.exec(
              "INSERT INTO commitment_transitions (commitment_id, op, from_state, to_state, old_planned_at, new_planned_at, reason, operated_at) " \
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
              id, op, current.state, to_state, current.due_at, new_planned_at, reason, operated_at
            )
          end
          commitment(id)
        end

        # 延期历史读取（卡面 history(commitment_id) 接口）：按 id 升序的全量
        # 迁移序列，供 today.view 只读展示（#74 消费，不得另实现取数口径）。
        def commitment_history(commitment_id : String) : Array(CommitmentTransitionRow)
          rows = [] of CommitmentTransitionRow
          @db.query(
            "SELECT commitment_id, op, from_state, to_state, old_planned_at, new_planned_at, reason, operated_at " \
            "FROM commitment_transitions WHERE commitment_id = ? ORDER BY id", commitment_id
          ) do |result_set|
            result_set.each do
              rows << CommitmentTransitionRow.new(
                result_set.read(String), result_set.read(String), result_set.read(String),
                result_set.read(String), result_set.read(String?), result_set.read(String?),
                result_set.read(String?), result_set.read(String)
              )
            end
          end
          rows
        end

        # 替代：旧投递置 superseded 与新投递（supersedes=旧）插入同事务——
        # 分开提交会在两步间留「新行已建、旧行未收口」中间态（§4.5 墓碑教训同源）。
        # 次序必须是先置旧再插新：uq_deliveries_scheduled 快路径对 scheduled 无
        # supersedes 豁免（§5 注），旧 scheduled 行不先收口则新 scheduled 插入直撞
        # 唯一索引；sent/seen 旧行的 supersedes 豁免由触发器承担，先置后插对其
        # 同样成立。同事务保证回滚不留半替代状态。
        def supersede_delivery!(old_id : String, new_row : DeliveryRow) : Nil
          old = delivery(old_id)
          unless {"scheduled", "sent", "seen"}.includes?(old.state)
            raise ::Sebas::Platform::Store::StoreError.new(
              "投递 #{old_id} 处于 #{old.state}，仅未决态（scheduled/sent/seen）可被替代")
          end
          @db.transaction do |tx|
            connection = tx.connection
            connection.exec(
              "UPDATE notification_deliveries SET state = 'superseded' WHERE id = ? AND state = ?",
              old_id, old.state
            )
            connection.exec(
              "INSERT INTO notification_deliveries (id, reminder_id, commitment_id, trigger_reason, plan_version, channel, state, supersedes, sent_at, created_at, message_id) " \
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              new_row.id, new_row.reminder_id, new_row.commitment_id, new_row.trigger_reason,
              new_row.plan_version, new_row.channel, new_row.state, old_id, new_row.sent_at, new_row.created_at, new_row.message_id
            )
          end
        end

        # ---- 列常量与行读取 ----

        private COMMITMENT_COLUMNS = "id, outcome, source, owner, state, due_at, prepare_window, " \
                                     "due_wall, due_tz, completion_condition, followup_policy, remind_policy, " \
                                     "plan_version, paused, missing_fields, clarify_by, next_wake_at, " \
                                     "wake_anchor_stale, ambiguous_local_time, created_at, updated_at"

        private DELIVERY_COLUMNS = "id, reminder_id, commitment_id, trigger_reason, plan_version, " \
                                   "channel, state, supersedes, sent_at, created_at, message_id"

        private def read_commitment(rs) : CommitmentRow
          CommitmentRow.new(
            rs.read(String), rs.read(String), rs.read(String), rs.read(String), rs.read(String),
            rs.read(String?), rs.read(String?), rs.read(String?), rs.read(String?),
            rs.read(String?), rs.read(String?), rs.read(String?),
            rs.read(Int64).to_i32, rs.read(Int64) != 0, rs.read(String?), rs.read(String?),
            rs.read(String?), rs.read(Int64) != 0, rs.read(Int64) != 0,
            rs.read(String), rs.read(String)
          )
        end

        private def read_delivery(rs) : DeliveryRow
          DeliveryRow.new(
            rs.read(String), rs.read(String), rs.read(String), rs.read(String),
            rs.read(Int64), rs.read(String), rs.read(String), rs.read(String?),
            rs.read(String?), rs.read(String), rs.read(String?)
          )
        end
      end
    end
  end
end
