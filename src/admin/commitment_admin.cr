require "json"
require "../log"
require "../platform/store/store"
require "../orchestration/capture"
require "../orchestration/capture_clarification"
require "../orchestration/today"
require "../orchestration/calendar/privacy_view"
require "./external_mirror_admin"

# 承诺与提醒管理面（M5.3-WP2 #74，commitments-calendar-integration.md §1–§5、§9）：
# IPC 与 HTTP 双入口**同一语义实现**（scheduling_admin 同款注入模式）——
# 本类只产 (code, body)，两个入口各自负责认证闸与传输封装。
#
# 命令集闭集（卡面风险条款：新增走后续包）：
#   读：commitments.list/get、checkpoints.list、deliveries.list、reminders.list、
#       today.view
#   写：commitments.create/update/pause/snooze/complete/cancel、today.dayend
#   外部镜像（#85、§9.13）：读 external.objects/failures/collections.list，
#       写 external.connectors.disable、external.collections.restore、external.sync.trigger
#
# 归属边界（卡面）：Today 取数/排序/容量缺口与四操作语义归 #72（TodayView +
# store.day_end_operation!），本类只做命令暴露与渲染接线；延期历史读
# commitment_history 只读展示。状态迁移一律走转移矩阵唯一入口
# transition_commitment!/day_end_operation!——越权迁移自然被拒（卡面验收）。
#
# 纪律：snooze 必须形成新时间或条件（§3.3「不是暂时隐藏」）——两者皆缺即拒；
# next_wake_at 必须可解析且在未来。update 不触碰 state（状态只经矩阵入口）。
module Sebas
  module Admin
    class CommitmentAdmin
      include ExternalMirrorAdmin

      Log = ::Sebas::Log.for("admin.commitments")

      READ_COMMANDS = %w[commitments.list commitments.get checkpoints.list
        deliveries.list reminders.list today.view
        external.objects.list external.failures.list external.collections.list]
      WRITE_COMMANDS = %w[commitments.create commitments.update commitments.pause
        commitments.snooze commitments.complete commitments.cancel
        today.dayend external.connectors.disable external.collections.restore
        external.sync.trigger]
      # 创建入口四态（语义 §3.2 T01–T04）
      CREATE_STATES = %w[dormant needs_clarification waiting_condition ready]

      # 冻结口径的提醒产品面标注（#77 条件②）：提醒投递走独立通道，未并入
      # 统一 admission——与 TodayView::ADMISSION_NOTICE 同口径，覆盖「提醒」
      # 一侧（deliveries.list / checkpoints.list 的响应顶层字段）。
      ADMISSION_NOTICE = "提醒通道：未并入统一 admission（不与用户消息共用批次与字节预算；" \
                         "接线归 #4/#5）"

      getter store : ::Sebas::Platform::Store::Store

      def initialize(@store : ::Sebas::Platform::Store::Store)
      end

      # 统一入口：返回 (HTTP 语义状态码, JSON body)；IPC 侧 200/202 → ok_response
      # 命令表分发，分支即命令本身（同 IPC dispatch 口径）
      # ameba:disable Metrics/CyclomaticComplexity
      def handle(command : String, params : JSON::Any) : Tuple(Int32, String)
        case command
        when "commitments.list"   then list(params)
        when "commitments.get"    then get(params)
        when "commitments.create" then create(params)
        when "commitments.update" then update(params)
        when "commitments.pause"  then set_paused(params, true)
        when "commitments.snooze" then snooze(params)
        when "commitments.complete", "commitments.cancel"
          finish(params, command == "commitments.complete" ? "completed" : "cancelled")
        when "checkpoints.list"             then checkpoints(params)
        when "deliveries.list"              then deliveries(params)
        when "reminders.list"               then reminders(params)
        when "today.view"                   then today_view(params)
        when "today.dayend"                 then dayend(params)
        when "external.objects.list"        then external_objects_list(params)
        when "external.failures.list"       then external_failures_list(params)
        when "external.connectors.disable"  then external_connector_disable(params)
        when "external.collections.restore" then external_collection_restore(params)
        when "external.collections.list"    then external_collections_list(params)
        when "external.sync.trigger"        then external_sync_trigger(params)
        else
          {400, %({"error": "unknown command: #{command}"})}
        end
      rescue ex : ::Sebas::Platform::Store::StoreError
        {409, %({"error": #{ex.message.to_s.inspect}})}
      rescue ex : ArgumentError
        {400, %({"error": #{ex.message.to_s.inspect}})}
      end

      # ---- 读命令 ----

      private def list(params : JSON::Any) : Tuple(Int32, String)
        state = param_s(params, "state")
        rows = store.commitments_list(state)
        {200, {commitments: rows.map { |row| row_json(row) }}.to_json}
      end

      private def get(params : JSON::Any) : Tuple(Int32, String)
        row = store.commitment?(param_s(params, "id").to_s)
        row ? {200, {commitment: row_json(row)}.to_json} : {404, %({"error": "commitment not found"})}
      end

      private def checkpoints(params : JSON::Any) : Tuple(Int32, String)
        id = param_s(params, "commitment_id").to_s
        store.commitment?(id) || return {404, %({"error": "commitment not found"})}
        rows = store.checkpoints_for(id).map { |chk| checkpoint_json(chk) }
        {200, {checkpoints: rows, channel_notices: [ADMISSION_NOTICE]}.to_json}
      end

      private def deliveries(params : JSON::Any) : Tuple(Int32, String)
        id = param_s(params, "commitment_id")
        rows = id ? store.deliveries_for(id) : store.deliveries_recent
        {200, {
          deliveries:      rows.map { |dlv| delivery_json(dlv) },
          channel_notices: [ADMISSION_NOTICE],
        }.to_json}
      end

      # 提醒清单（月历摊平用）：全量 created_at 升序带上限，无过滤口径；
      # 未决提醒按承诺过滤走 store.pending_reminders_for（捕获侧口径），不经本命令
      private def reminders(params : JSON::Any) : Tuple(Int32, String)
        rows = store.reminders_list
        {200, {
          reminders:       rows.map { |row| reminder_json(row) },
          channel_notices: [ADMISSION_NOTICE],
        }.to_json}
      end

      private def today_view(params : JSON::Any) : Tuple(Int32, String)
        owner = param_s(params, "owner") || "user"
        capacity = param_i(params, "capacity") || 1
        ext_failures = ::Sebas::Orchestration::Calendar::PrivacyView.failure_summary(store)
        ext_verification = ::Sebas::Orchestration::Calendar::PrivacyView.provider_verification(store)
        view = ::Sebas::Orchestration::TodayView.build(
          store.commitments_by_owner(owner), Time.utc, capacity, external_failures: ext_failures
        )
        fixed = view.next_fixed
        {200, {
          current:                        view.current.map { |row| row_json(row) },
          next_fixed:                     fixed ? row_json(fixed) : JSON::Any.new(nil),
          tasks:                          view.tasks.map { |row| row_json(row) },
          projections:                    view.projections.map { |proj| JSON::Any.new({commitment_id: proj.commitment_id, planned_window: proj.planned_window, actual: proj.actual}.to_json) },
          work_sessions:                  view.work_sessions.map { |proj| JSON::Any.new({commitment_id: proj.commitment_id, planned_window: proj.planned_window, actual: proj.actual}.to_json) },
          inbox:                          view.inbox.map { |row| row_json(row) },
          risks:                          view.risks.map { |risk| JSON::Any.new(risk) },
          external_failures:              JSON.parse(ext_failures.to_json),
          external_provider_verification: JSON.parse(ext_verification.to_json),
        }.to_json}
      end

      # 外部镜像对象六元可观测清单（M6.3-WP2 #85：严格按隐私档裁切，busy_only 禁透详情）
      private def external_objects_list(params : JSON::Any) : Tuple(Int32, String)
        allow_cross = param_bool(params, "allow_cross_account_details")
        objects = ::Sebas::Orchestration::Calendar::PrivacyView.list_objects(
          store,
          provider: param_s(params, "provider"),
          account_id: param_s(params, "account_id"),
          collection_id: param_s(params, "collection_id"),
          viewer_account_id: param_s(params, "viewer_account_id"),
          allow_cross_account_details: allow_cross
        )
        {200, {objects: objects}.to_json}
      end

      # 外部同步四失败态 + revoked 可见汇总（M6.3-WP2 #85：不掩盖局部失败）；
      # provider_verification 为 M6.4 门禁口径的验证状态标注（实验/未验证的 provider
      # 必须在产品面可见，不能把 L2/L3 读成「已互通」）。
      private def external_failures_list(params : JSON::Any) : Tuple(Int32, String)
        summary = ::Sebas::Orchestration::Calendar::PrivacyView.failure_summary(
          store, account_id: param_s(params, "account_id")
        )
        verification = ::Sebas::Orchestration::Calendar::PrivacyView.provider_verification(
          store, account_id: param_s(params, "account_id")
        )
        {200, {failures: summary, provider_verification: verification}.to_json}
      end

      # 停用外部连接器集合（M6.3-WP2 #85：须显式选 projection_policy=keep|cleanup，不删本地意图）
      private def external_connector_disable(params : JSON::Any) : Tuple(Int32, String)
        provider = param_s(params, "provider")
        account_id = param_s(params, "account_id")
        collection_id = param_s(params, "collection_id")
        if provider.nil? || provider.strip.empty? || account_id.nil? || account_id.strip.empty? ||
           collection_id.nil? || collection_id.strip.empty?
          return {400, %({"error": "provider, account_id, and collection_id are required"})}
        end
        policy = ::Sebas::Orchestration::Calendar::ProjectionPolicy.parse!(param_s(params, "projection_policy"))
        result = ::Sebas::Orchestration::Calendar::PrivacyView.deactivate_connector!(
          store, provider, account_id, collection_id, policy, Time.utc
        )
        {200, {deactivated: result}.to_json}
      end

      # 恢复外部集合（#524）：停用与凭据失效两条通道都能拉回可用态，不必删镜像库。
      # 游标保留，恢复后走增量；本地承诺/历史/原文不动，审计记 connector.restored。
      private def external_collection_restore(params : JSON::Any) : Tuple(Int32, String)
        provider = param_s(params, "provider")
        account_id = param_s(params, "account_id")
        collection_id = param_s(params, "collection_id")
        if provider.nil? || provider.strip.empty? || account_id.nil? || account_id.strip.empty? ||
           collection_id.nil? || collection_id.strip.empty?
          return {400, %({"error": "provider, account_id, and collection_id are required"})}
        end
        result = ::Sebas::Orchestration::Calendar::PrivacyView.restore_connector!(
          store, provider, account_id, collection_id, Time.utc
        )
        {200, {restored: result}.to_json}
      end

      private def param_bool(params : JSON::Any, key : String) : Bool
        node = params.as_h?.try(&.[key]?)
        return false if node.nil?
        return true if node.as_bool? == true
        node.as_s?.try(&.strip.downcase) == "true"
      end

      # ---- 写命令 ----

      private def create(params : JSON::Any) : Tuple(Int32, String)
        outcome = param_s(params, "outcome")
        return {400, %({"error": "outcome is required"})} if outcome.nil? || outcome.empty?
        state = param_s(params, "state") || "dormant"
        return {400, %({"error": "state must be a creation state (#{CREATE_STATES.join("/")})"})} unless CREATE_STATES.includes?(state)
        wake = param_s(params, "next_wake_at")
        if wake
          parsed = parse_instant(wake)
          return {400, %({"error": "next_wake_at must be an RFC3339 instant"})} unless parsed
        end
        # 澄清态两字段（#414）：needs_clarification 必带非空 missing_fields 与
        # clarify_by（DB CHECK 同口径）。这里先解析再前置校验——旧实现把二者
        # 硬编码 nil，客户端传了也丢弃，必然撞 CHECK 后以 500 穿透。
        missing_fields = param_strings(params, "missing_fields")
        clarify_by = param_s(params, "clarify_by")
        if error = clarification_field_error(state, missing_fields, clarify_by)
          return {400, %({"error": #{error.inspect}})}
        end
        draft = ::Sebas::Orchestration::CommitmentCapture::Draft.new(
          outcome: outcome, source: param_s(params, "source") || "管理面手工创建",
          owner: param_s(params, "owner") || "user", state: state,
          due_at: param_s(params, "due_at"), prepare_window: param_s(params, "prepare_window"),
          completion_condition: param_s(params, "completion_condition"),
          followup_policy: param_s(params, "followup_policy"),
          missing_fields: missing_fields, clarify_by: clarify_by,
          next_wake_at: wake, ambiguous_local_time: false
        )
        applier = ::Sebas::Orchestration::CommitmentCapture::Applier.new(store)
        row = applier.capture(draft, "cmt:#{Random::Secure.hex(8)}", Time.utc)
        {200, {commitment: row_json(row)}.to_json}
      rescue ex : ArgumentError
        {400, %({"error": #{ex.message.to_s.inspect}})}
      end

      # 字段更新（不触碰 state 列——状态只经矩阵入口；不含 due_at/next_wake_at：
      # 改期唯一入口是 today.dayend reschedule、唤醒唯一入口是 snooze——#72 立
      # 的「四操作之外无第二条改期路径」条款，绕道写入会丢延期历史且不校验
      # RFC3339，字典序排序列被污染 #375 review ②）。paused 允许显式回 false
      # （解除暂停）——键存在判定，不能用 || 兜底（false || true 仍 true）。
      # 参数守卫直译（键存在判定 + 类型校验 + 可写面闭集），拆分打乱拒绝顺序
      # ameba:disable Metrics/CyclomaticComplexity
      private def update(params : JSON::Any) : Tuple(Int32, String)
        row = store.commitment?(param_s(params, "id").to_s)
        row || return {404, %({"error": "commitment not found"})}
        return {400, %({"error": "due_at/next_wake_at are not writable via update; use today.dayend reschedule / commitments.snooze"})} if params.as_h?.try(&.has_key?("due_at")) || params.as_h?.try(&.has_key?("next_wake_at"))
        paused_override = if params.as_h?.try(&.has_key?("paused"))
                            given = params["paused"]?.try(&.as_bool?)
                            return {400, %({"error": "paused must be a boolean"})} if given.nil?
                            given
                          end
        merged = row.class.new(
          id: row.id,
          outcome: param_s(params, "outcome") || row.outcome,
          source: param_s(params, "source") || row.source,
          owner: row.owner, state: row.state,
          due_at: row.due_at, prepare_window: params["prepare_window"]?.try(&.as_s?) || row.prepare_window,
          due_wall: row.due_wall, due_tz: row.due_tz,
          completion_condition: params["completion_condition"]?.try(&.as_s?) || row.completion_condition,
          followup_policy: params["followup_policy"]?.try(&.as_s?) || row.followup_policy,
          remind_policy: params["remind_policy"]?.try(&.as_s?) || row.remind_policy,
          plan_version: row.plan_version,
          paused: paused_override.nil? ? row.paused : paused_override,
          missing_fields: row.missing_fields, clarify_by: row.clarify_by,
          next_wake_at: row.next_wake_at,
          wake_anchor_stale: row.wake_anchor_stale, ambiguous_local_time: row.ambiguous_local_time,
          created_at: row.created_at, updated_at: Time.utc.to_rfc3339
        )
        store.update_commitment(merged)
        {200, {commitment: row_json(store.commitment(row.id))}.to_json}
      end

      private def set_paused(params : JSON::Any, paused : Bool) : Tuple(Int32, String)
        row = store.commitment?(param_s(params, "id").to_s)
        row || return {404, %({"error": "commitment not found"})}
        store.update_commitment(rebuilt(row, state: row.state, paused: paused))
        {200, {commitment: row_json(store.commitment(row.id))}.to_json}
      end

      # snooze（§3.3）：必须形成新时间或条件，不接受「隐藏」——两者皆缺 400；
      # next_wake_at 须可解析且在未来（过去的时刻不是「新时间」）
      private def snooze(params : JSON::Any) : Tuple(Int32, String)
        row = store.commitment?(param_s(params, "id").to_s)
        row || return {404, %({"error": "commitment not found"})}
        wake_raw = param_s(params, "next_wake_at")
        condition = param_s(params, "condition")
        return {400, %({"error": "snooze requires next_wake_at (future) or condition; hiding is not allowed"})} if wake_raw.nil? && condition.nil?
        wake = wake_raw.try { |raw| parse_instant(raw) }
        return {400, %({"error": "next_wake_at must be an RFC3339 instant"})} if wake_raw && wake.nil?
        return {400, %({"error": "next_wake_at must be in the future"})} if wake && wake <= Time.utc
        store.update_commitment(rebuilt(row, state: row.state, paused: row.paused,
          next_wake_at: wake.try(&.to_rfc3339) || row.next_wake_at,
          followup_policy: merge_condition(row.followup_policy, condition)))
        {200, {commitment: row_json(store.commitment(row.id))}.to_json}
      end

      private def finish(params : JSON::Any, to_state : String) : Tuple(Int32, String)
        id = param_s(params, "id").to_s
        store.commitment?(id) || return {404, %({"error": "commitment not found"})}
        row = store.transition_commitment!(id, to_state)
        {200, {commitment: row_json(row)}.to_json}
      end

      # 日终四操作入口（语义归 #72 的 day_end_operation!；narrow 的范围语义按
      # 其口径先经 update_commitment 承载新 completion_condition，再记历史）
      private def dayend(params : JSON::Any) : Tuple(Int32, String)
        id = param_s(params, "id").to_s
        op = param_s(params, "op").to_s
        current = store.commitment?(id)
        current || return {404, %({"error": "commitment not found"})}
        return {400, %({"error": "op must be one of complete/reschedule/narrow/to_inbox"})} unless {"complete", "reschedule", "narrow", "to_inbox"}.includes?(op)
        # 目标态按 day_end_operation! 的 expected_target 配对口径：complete→
        # completed、to_inbox→dormant、narrow/reschedule 自环保活（当前态）
        live = current || raise ::Sebas::Platform::Store::StoreError.new("unknown commitment #{id}")
        target = case op
                 when "complete" then "completed"
                 when "to_inbox" then "dormant"
                 else                 live.state
                 end
        if op == "narrow" && (cond = param_s(params, "completion_condition"))
          store.update_commitment(rebuilt(live, state: live.state,
            paused: live.paused, completion_condition: cond))
        end
        updated = store.day_end_operation!(id, op, target,
          new_planned_at: param_s(params, "new_planned_at"), reason: param_s(params, "reason"))
        {200, {commitment: row_json(updated), history: store.commitment_history(id).map { |transition| transition_json(transition) }}.to_json}
      end

      # ---- JSON 形状 ----

      private def row_json(row : ::Sebas::Platform::Store::CommitmentRow) : JSON::Any
        JSON::Any.new({
          "id"                   => JSON::Any.new(row.id),
          "outcome"              => JSON::Any.new(row.outcome),
          "source"               => JSON::Any.new(row.source),
          "owner"                => JSON::Any.new(row.owner),
          "state"                => JSON::Any.new(row.state),
          "due_at"               => JSON::Any.new(row.due_at),
          "due_wall"             => JSON::Any.new(row.due_wall),
          "due_tz"               => JSON::Any.new(row.due_tz),
          "prepare_window"       => JSON::Any.new(row.prepare_window),
          "completion_condition" => JSON::Any.new(row.completion_condition),
          "followup_policy"      => JSON::Any.new(row.followup_policy),
          "paused"               => JSON::Any.new(row.paused),
          "missing_fields"       => JSON::Any.new(row.missing_fields),
          "clarify_by"           => JSON::Any.new(row.clarify_by),
          "next_wake_at"         => JSON::Any.new(row.next_wake_at),
          "created_at"           => JSON::Any.new(row.created_at),
          "updated_at"           => JSON::Any.new(row.updated_at),
        }.as(Hash(String, JSON::Any)))
      end

      private def checkpoint_json(c : ::Sebas::Platform::Store::CheckpointRow) : JSON::Any
        JSON::Any.new({
          "id"              => JSON::Any.new(c.id),
          "commitment_id"   => JSON::Any.new(c.commitment_id),
          "reason"          => JSON::Any.new(c.reason),
          "condition"       => JSON::Any.new(c.condition),
          "context_version" => JSON::Any.new(c.context_version),
          "result"          => JSON::Any.new(c.result),
          "next_action"     => JSON::Any.new(c.next_action),
          "evaluated_at"    => JSON::Any.new(c.evaluated_at),
        }.as(Hash(String, JSON::Any)))
      end

      private def delivery_json(d : ::Sebas::Platform::Store::DeliveryRow) : JSON::Any
        JSON::Any.new({
          "id"             => JSON::Any.new(d.id),
          "reminder_id"    => JSON::Any.new(d.reminder_id),
          "commitment_id"  => JSON::Any.new(d.commitment_id),
          "trigger_reason" => JSON::Any.new(d.trigger_reason),
          "plan_version"   => JSON::Any.new(d.plan_version),
          "channel"        => JSON::Any.new(d.channel),
          "state"          => JSON::Any.new(d.state),
          "sent_at"        => JSON::Any.new(d.sent_at),
          "created_at"     => JSON::Any.new(d.created_at),
        }.as(Hash(String, JSON::Any)))
      end

      private def reminder_json(r : ::Sebas::Platform::Store::ReminderRow) : JSON::Any
        JSON::Any.new({
          "id"              => JSON::Any.new(r.id),
          "commitment_id"   => JSON::Any.new(r.commitment_id),
          "why"             => JSON::Any.new(r.why),
          "escalate_budget" => JSON::Any.new(r.escalate_budget.to_i64),
          "due_at"          => JSON::Any.new(r.due_at),
          "state"           => JSON::Any.new(r.state),
          "created_at"      => JSON::Any.new(r.created_at),
        }.as(Hash(String, JSON::Any)))
      end

      private def transition_json(t : ::Sebas::Platform::Store::CommitmentTransitionRow) : JSON::Any
        JSON::Any.new({
          "op"             => JSON::Any.new(t.op),
          "from_state"     => JSON::Any.new(t.from_state),
          "to_state"       => JSON::Any.new(t.to_state),
          "old_planned_at" => JSON::Any.new(t.old_planned_at),
          "new_planned_at" => JSON::Any.new(t.new_planned_at),
          "reason"         => JSON::Any.new(t.reason),
          "operated_at"    => JSON::Any.new(t.operated_at),
        }.as(Hash(String, JSON::Any)))
      end

      # ---- 参数与小工具 ----

      private def param_s(params : JSON::Any, key : String) : String?
        return unless params.as_h?
        params[key]?.try(&.as_s?)
      end

      private def param_i(params : JSON::Any, key : String) : Int32?
        return unless params.as_h?
        params[key]?.try(&.as_i?).try(&.to_i32)
      end

      private def parse_instant(s : String) : Time?
        Time.parse_rfc3339(s)
      rescue
        nil
      end

      # 澄清态字段校验（#414）：返回错误消息或 nil。
      # - needs_clarification：missing_fields 非空 + clarify_by 合法 RFC3339；
      # - 其余创建态：两列均不得出现（避免「有缺失字段却不在澄清态」的矛盾行）。
      private def clarification_field_error(state : String, missing_fields : Array(String)?,
                                            clarify_by : String?) : String?
        if state == "needs_clarification"
          return "state=needs_clarification requires non-empty missing_fields (string array)" if missing_fields.nil? || missing_fields.empty?
          return "state=needs_clarification requires clarify_by (RFC3339 instant)" if clarify_by.nil? || clarify_by.empty?
          return "clarify_by must be an RFC3339 instant" unless parse_instant(clarify_by)
          nil
        elsif !missing_fields.nil? || !clarify_by.nil?
          "missing_fields/clarify_by are only valid with state=needs_clarification"
        end
      end

      # 字符串数组参数（#414 的 missing_fields）：缺省返回 nil（未提供），
      # 形状非法直接 ArgumentError → 400，不静默丢弃。
      private def param_strings(params : JSON::Any, key : String) : Array(String)?
        return unless params.as_h?
        raw = params[key]?
        return if raw.nil?
        arr = raw.as_a? || raise ArgumentError.new("#{key} must be a string array")
        arr.map do |item|
          item.as_s? || raise ArgumentError.new("#{key} must contain only strings")
        end
      end

      # CommitmentRow 不可变 record 的字段覆写（record 无 copy-with）：显式全列
      # 重建，state 恒由调用方显式给（本类不提供经 update 的改态路径）
      private def rebuilt(row : ::Sebas::Platform::Store::CommitmentRow, state : String,
                          paused : Bool, next_wake_at : String? = row.next_wake_at,
                          followup_policy : String? = row.followup_policy,
                          completion_condition : String? = row.completion_condition,
                          due_at : String? = row.due_at,
                          prepare_window : String? = row.prepare_window) : ::Sebas::Platform::Store::CommitmentRow
        ::Sebas::Platform::Store::CommitmentRow.new(
          id: row.id, outcome: row.outcome, source: row.source, owner: row.owner,
          state: state, due_at: due_at, prepare_window: prepare_window,
          due_wall: row.due_wall, due_tz: row.due_tz,
          completion_condition: completion_condition,
          followup_policy: followup_policy, remind_policy: row.remind_policy,
          plan_version: row.plan_version, paused: paused,
          missing_fields: row.missing_fields, clarify_by: row.clarify_by,
          next_wake_at: next_wake_at, wake_anchor_stale: row.wake_anchor_stale,
          ambiguous_local_time: row.ambiguous_local_time,
          created_at: row.created_at, updated_at: Time.utc.to_rfc3339
        )
      end

      private def merge_condition(policy : String?, condition : String?) : String?
        return policy if condition.nil?
        h = policy ? JSON.parse(policy).as_h : Hash(String, JSON::Any).new
        h["condition"] = JSON::Any.new(condition)
        h["kind"] = JSON::Any.new("wait") unless h.has_key?("kind")
        h.to_json
      end
    end
  end
end
