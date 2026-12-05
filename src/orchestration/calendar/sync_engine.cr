require "uuid"
require "json"
require "../../platform/store/store"
require "../../platform/time_semantics"
require "../../log"
require "./adapter"

# 外部日历与 TODO 增量同步引擎骨架与对账（M6.1-WP2，#80）。
#
# 契约来源：calendar-adapter-contract.md §1、§2、§3.1、§4.1、§6、§6.1、§7；
# commitments-calendar-integration.md §6.3、§7.2–§7.3。
#
# 核心不变量：
# 1. 全量 → 增量 → 对账三段可靠：
#    - 首次无游标或 delta_mode=window_full_scan → 全量分页（fetch_page）；
#    - 有同作用域游标且支持增量 → 增量分页（fetch_delta）；
#    - 遇 410 / CursorExpiredError 或 cursor_scope 变化 → 先清除旧游标，再全量重建。
# 2. 游标前推事务边界（§3.1.4，验收①）：
#    - 仅在完整一轮分页零错误完成且镜像全部提交后才调用 set_collection_cursor!；
#    - 分页中断、模拟 kill、partial_failure、unknown、conflicted 一律严禁前推游标，
#      且严禁执行差集删除；重启重拉重复页幂等 upsert，不产生第二行。
# 3. 观测域内差集删除（§3.1.7）：
#    - 全集合扫描下对全集合做差集删除；
#    - 时间窗全量扫描下仅对与 [window_start, window_end] 相交的对象做差集删除，
#      窗口外或未覆盖对象绝不误删。
# 4. 失败语义与不掩盖局部失败（§6，验收③）：
#    - 单对象或单集合失败落 partial_failure（失败集合不前推游标，成功集合独立落库）；
#    - 凭据失效（AuthRevokedError）同事务置集合与关联 revoked，保留本地 Commitment；
#    - 未知异常（UnknownSyncError / IO::Error）fail-closed 标 unknown。
# 5. 变化边界与批量合并（§1 / §6.3）：
#    - 同步引擎只落本地镜像并经 ChangeCoalescer 合并为单条 EvaluationTrigger 派发；
#    - 绝不直接发通知、绝不直接修改 commitments / reminders / notification_deliveries。
module Sebas
  module Orchestration
    module Calendar
      # 单条外部资源变化摘要（供评估触发器与审计追踪）
      record ExternalChangeSummary,
        provider : String,
        account_id : String,
        collection_id : String,
        resource_id : String,
        change_kind : String

      # 受影响的内部对象（仅按显式 ExternalLink 反查，不做启发式推断）
      record AffectedSubject,
        subject_type : String,
        subject_id : String,
        link_ids : Array(String)

      # 合并后的单次评估触发事件（派发给 M6.3 重估器，同步层不直接改 Commitment）
      record EvaluationTrigger,
        batch_id : String,
        occurred_at : String,
        reconcile_status : String,
        affected_subjects : Array(AffectedSubject),
        changes : Array(ExternalChangeSummary)

      # 单集合同步报告
      record CollectionSyncReport,
        provider : String,
        account_id : String,
        collection_id : String,
        mode : String,
        status : String,
        upserted_resources : Int32,
        deleted_resources : Int32,
        cursor_advanced : Bool,
        cursor_cleared : Bool,
        watch_renewal_needed : Bool,
        errors : Array(ItemSyncError)

      # 多集合账户级同步报告（绝不将局部失败掩盖为全量成功）
      record AccountSyncReport,
        provider : String,
        account_id : String,
        overall_status : String,
        collections : Array(CollectionSyncReport),
        evaluation_trigger : EvaluationTrigger?

      # 对账状态严重度（用于合并多集合或短时批量变化时的最严状态口径）
      RECONCILE_SEVERITY = {
        "synced"          => 0,
        "stale"           => 1,
        "conflicted"      => 2,
        "partial_failure" => 3,
        "unknown"         => 4,
        "revoked"         => 5,
      }

      # 短时批量变化合并器（提案 §6.3 + #80 范围：短时批量变化合并为一次评估）。
      # 支持显式时钟注入：窗口内多次外部同步变化持续累积并按 (subject_type, subject_id)
      # 去重合并，到窗或显式 flush 时只产出一条 EvaluationTrigger。
      class ChangeCoalescer
        getter window : Time::Span

        @window_opened_at : Time? = nil
        @changes = [] of ExternalChangeSummary
        @subjects = Hash(Tuple(String, String), Set(String)).new
        @status : String = "synced"

        def initialize(@window : Time::Span = 5.seconds)
          raise ArgumentError.new("coalesce window must be non-negative") if @window < Time::Span.zero
        end

        def empty? : Bool
          @changes.empty? && @subjects.empty?
        end

        def pending_change_count : Int32
          @changes.size
        end

        def record(changes : Array(ExternalChangeSummary), affected : Array(AffectedSubject),
                   reconcile_status : String, now : Time) : Nil
          return if changes.empty? && affected.empty?
          @window_opened_at ||= now
          @changes.concat(changes)
          affected.each do |subject|
            key = {subject.subject_type, subject.subject_id}
            set = (@subjects[key] ||= Set(String).new)
            subject.link_ids.each { |link_id| set << link_id }
          end
          if severity_of(reconcile_status) > severity_of(@status)
            @status = reconcile_status
          end
        end

        def due?(now : Time) : Bool
          opened = @window_opened_at
          return false if opened.nil? || empty?
          (now - opened) >= @window
        end

        # 输出一条去重合并后的 EvaluationTrigger 并清空缓冲；无缓冲时返回 nil
        def flush(now : Time) : EvaluationTrigger?
          return if empty?
          merged_subjects = @subjects.keys.sort!.map do |key|
            AffectedSubject.new(key[0], key[1], @subjects[key].to_a.sort)
          end
          trigger = EvaluationTrigger.new(
            batch_id: "sync-eval:#{::UUID.random}",
            occurred_at: now.to_rfc3339,
            reconcile_status: @status,
            affected_subjects: merged_subjects,
            changes: @changes.dup
          )
          reset!
          trigger
        end

        def reset! : Nil
          @window_opened_at = nil
          @changes.clear
          @subjects.clear
          @status = "synced"
        end

        private def severity_of(status : String) : Int32
          RECONCILE_SEVERITY[status]? || RECONCILE_SEVERITY["unknown"]
        end
      end

      # 增量同步引擎骨架（M6.1-WP2）：面向统一 ReadOnlyCalendarAdapter，不按
      # provider 名称分叉；游标与作用域作为不透明三元组透传。
      class SyncEngine
        Log = ::Sebas::Log.for("orchestration.calendar.sync")

        DEFAULT_MAX_PAGES = 1000

        getter store : ::Sebas::Platform::Store::Store
        getter max_pages : Int32
        getter coalescer : ChangeCoalescer?

        @on_evaluation : (EvaluationTrigger -> Nil)?
        @clock : (-> Time)

        def initialize(
          @store : ::Sebas::Platform::Store::Store,
          @on_evaluation : (EvaluationTrigger -> Nil)? = nil,
          @coalescer : ChangeCoalescer? = nil,
          @max_pages : Int32 = DEFAULT_MAX_PAGES,
          @clock : (-> Time) = -> { Time.utc },
        )
          raise ArgumentError.new("max_pages must be positive") unless @max_pages.positive?
        end

        # 触发短时批量合并器到窗/显式冲刷：产出单条合并 EvaluationTrigger 并通知回调
        def flush_coalesced(now : Time = @clock.call, force : Bool = false) : EvaluationTrigger?
          buf = @coalescer
          return if buf.nil?
          return unless force || buf.due?(now)
          trigger = buf.flush(now)
          @on_evaluation.try(&.call(trigger)) if trigger
          trigger
        end

        # 变更推送/订阅过期提示入口（§4：通知只是 hint，绝不当作完整变更日志；
        # 漏通知或 watch 过期一律靠增量/全量对账收敛）
        def handle_watch_hint(adapter : ReadOnlyCalendarAdapter, collection : CollectionDescriptor,
                              scope : SyncScope, now : Time = @clock.call) : CollectionSyncReport
          sync_collection(adapter, collection, scope, now: now)
        end

        # 单集合同步入口：全量 → 增量 → 410 重建 → 对账，并在本轮结束后按需合并派发评估触发
        def sync_collection(adapter : ReadOnlyCalendarAdapter, collection : CollectionDescriptor,
                            scope : SyncScope, now : Time = @clock.call) : CollectionSyncReport
          changes = [] of ExternalChangeSummary
          report = run_collection_sync(adapter, collection, scope, now, changes)
          dispatch_or_coalesce(changes, report.status, now)
          report
        end

        # 多集合账户同步入口：逐集合独立执行与落库，单集合失败不阻断其余集合，
        # 账户总状态绝不将局部失败掩盖为 synced；多集合变更合并为单条 EvaluationTrigger
        def sync_account(adapter : ReadOnlyCalendarAdapter, account_id : String,
                         collections : Array(CollectionDescriptor),
                         now : Time = @clock.call,
                         & : CollectionDescriptor -> SyncScope) : AccountSyncReport
          reports = [] of CollectionSyncReport
          all_changes = [] of ExternalChangeSummary
          collections.each do |collection|
            unless collection.provider == adapter.provider && collection.account_id == account_id
              reports << CollectionSyncReport.new(
                provider: collection.provider,
                account_id: collection.account_id,
                collection_id: collection.collection_id,
                mode: "rejected",
                status: "unknown",
                upserted_resources: 0,
                deleted_resources: 0,
                cursor_advanced: false,
                cursor_cleared: false,
                watch_renewal_needed: false,
                errors: [ItemSyncError.new(nil, "account_mismatch",
                  "集合 #{collection.provider}/#{collection.account_id}/#{collection.collection_id} " \
                  "与适配器 #{adapter.provider}/#{account_id} 不匹配")]
              )
              next
            end
            scope = yield collection
            reports << run_collection_sync(adapter, collection, scope, now, all_changes)
          end
          overall = aggregate_account_status(reports)
          trigger = dispatch_or_coalesce(all_changes, overall, now)
          AccountSyncReport.new(
            provider: adapter.provider,
            account_id: account_id,
            overall_status: overall,
            collections: reports,
            evaluation_trigger: trigger
          )
        end

        # 单轮分页进度计数器（可变引用，保证分页中途抛错时 rescue 报告真实已落库数）
        private class SyncProgress
          property upserted : Int32 = 0
          property deleted : Int32 = 0
        end

        # ---- 单集合同步核心执行器 ----

        private def run_collection_sync(adapter : ReadOnlyCalendarAdapter,
                                        collection : CollectionDescriptor,
                                        scope : SyncScope,
                                        now : Time,
                                        changes_out : Array(ExternalChangeSummary)) : CollectionSyncReport
          unless collection.provider == adapter.provider
            return rejected_collection_report(collection, "provider_mismatch",
              "集合 provider=#{collection.provider} 与适配器 #{adapter.provider} 不匹配")
          end

          channel = ensure_collection_channel_safe(adapter, collection, now)
          return channel if channel.is_a?(CollectionSyncReport)

          unless channel.enabled
            # 运维停用（§7）才短路：管理员显式停用的集合不再打 provider。
            # 凭据失效不在这里——它走下面的 auth_blocked 退避通道（#524），
            # 否则一次 401 就把集合永久钉死、只能删镜像库。
            return CollectionSyncReport.new(
              provider: collection.provider,
              account_id: collection.account_id,
              collection_id: collection.collection_id,
              mode: "revoked",
              status: "revoked",
              upserted_resources: 0,
              deleted_resources: 0,
              cursor_advanced: false,
              cursor_cleared: false,
              watch_renewal_needed: false,
              errors: [] of ItemSyncError
            )
          end

          # 凭据失效退避（#524）：退避期内不再打 provider，但**到期后必须允许
          # 再试**——换有效 token 后无需人工恢复。首次失败只在原地等一下，
          # 不是终态。
          if channel.auth_blocked
            retry_at = auth_probe_retry_at(channel)
            return auth_backoff_report(collection, channel, retry_at) if retry_at && retry_at > now
          end

          watch_renewal = watch_expired?(channel.watch_expiration, now)
          if channel.delta_mode == "window_full_scan"
            return execute_full_sync(adapter, collection, scope, now,
              mode: "window_full_scan", allow_cursor_write: false,
              cursor_cleared: false, watch_renewal: watch_renewal, changes_out: changes_out)
          end

          stored_cursor = read_stored_cursor(channel)
          if stored_cursor.nil?
            return execute_full_sync(adapter, collection, scope, now,
              mode: "full", allow_cursor_write: true,
              cursor_cleared: false, watch_renewal: watch_renewal, changes_out: changes_out)
          end

          # §3.1.5：cursor_scope 变化（如 Graph 时间窗变化）必须先清旧游标再全量重建
          if stored_cursor.scope != scope.cursor_scope
            @store.clear_collection_cursor!(collection.provider, collection.account_id, collection.collection_id)
            return execute_full_sync(adapter, collection, scope, now,
              mode: "rebuild_after_expired", allow_cursor_write: true,
              cursor_cleared: true, watch_renewal: watch_renewal, changes_out: changes_out)
          end

          execute_delta_sync(adapter, collection, scope, stored_cursor, now,
            watch_renewal: watch_renewal, changes_out: changes_out)
        end

        private def rejected_collection_report(collection : CollectionDescriptor,
                                               code : String, message : String) : CollectionSyncReport
          CollectionSyncReport.new(
            provider: collection.provider,
            account_id: collection.account_id,
            collection_id: collection.collection_id,
            mode: "rejected",
            status: "unknown",
            upserted_resources: 0,
            deleted_resources: 0,
            cursor_advanced: false,
            cursor_cleared: false,
            watch_renewal_needed: false,
            errors: [ItemSyncError.new(nil, code, message)]
          )
        end

        # 首次通道探测异常隔离：避免新集合 probe_capabilities 报错穿透中断多集合 sync_account
        private def ensure_collection_channel_safe(adapter : ReadOnlyCalendarAdapter,
                                                   collection : CollectionDescriptor,
                                                   now : Time) : ::Sebas::Platform::Store::ExternalCollectionRow | CollectionSyncReport
          ensure_collection_channel(adapter, collection, now)
        rescue ex : AuthRevokedError
          probe_failure_report(collection, "revoked", ex.code, ex.message.to_s)
        rescue ex : ConflictError
          probe_failure_report(collection, "conflicted", ex.code, ex.message.to_s)
        rescue ex : CursorExpiredError | UnknownSyncError | IO::Error
          code = ex.is_a?(SyncError) ? ex.code : "io_error"
          probe_failure_report(collection, "unknown", code, ex.message.to_s)
        end

        private def probe_failure_report(collection : CollectionDescriptor, status : String,
                                         code : String, message : String) : CollectionSyncReport
          CollectionSyncReport.new(
            provider: collection.provider,
            account_id: collection.account_id,
            collection_id: collection.collection_id,
            mode: "probe",
            status: status,
            upserted_resources: 0,
            deleted_resources: 0,
            cursor_advanced: false,
            cursor_cleared: false,
            watch_renewal_needed: false,
            errors: [ItemSyncError.new(nil, code, message)]
          )
        end

        private def ensure_collection_channel(adapter : ReadOnlyCalendarAdapter,
                                              collection : CollectionDescriptor,
                                              now : Time) : ::Sebas::Platform::Store::ExternalCollectionRow
          existing = @store.external_collection?(collection.provider, collection.account_id, collection.collection_id)
          return existing if existing

          matrix = adapter.probe_capabilities(collection)
          now_iso = now.to_rfc3339
          row = ::Sebas::Platform::Store::ExternalCollectionRow.new(
            provider: collection.provider,
            account_id: collection.account_id,
            collection_id: collection.collection_id,
            name: collection.name,
            collection_type: collection.collection_type,
            access: collection.access,
            default_tz: collection.default_tz,
            declared_components: collection.declared_components.to_json,
            delta_mode: matrix.delta_mode,
            privacy_profile: "busy_only",
            sync_direction: "inbound_read_only",
            cursor_kind: nil,
            cursor_value: nil,
            cursor_scope: nil,
            watch_id: nil,
            watch_resource_id: nil,
            watch_expiration: nil,
            last_reconcile_status: nil,
            last_reconciled_at: nil,
            enabled: true,
            created_at: now_iso,
            updated_at: now_iso
          )
          @store.upsert_external_collection(row)
          @store.external_collection(collection.provider, collection.account_id, collection.collection_id)
        end

        # 全量 / 时间窗全量 / 410 重建三者共用的分页拉取与观测域差集对账实现
        private def execute_full_sync(adapter : ReadOnlyCalendarAdapter,
                                      collection : CollectionDescriptor,
                                      scope : SyncScope,
                                      now : Time,
                                      mode : String,
                                      allow_cursor_write : Bool,
                                      cursor_cleared : Bool,
                                      watch_renewal : Bool,
                                      changes_out : Array(ExternalChangeSummary),
                                      pre_deleted_ids : Set(String) = Set(String).new) : CollectionSyncReport
          now_iso = now.to_rfc3339
          seen_resources = Set(String).new
          errors = [] of ItemSyncError
          progress = SyncProgress.new

          begin
            final_cursor = fetch_all_pages(
              adapter, collection, scope, now_iso, seen_resources, errors, changes_out, progress
            )
            complete_full_sync(
              collection, scope, mode, allow_cursor_write, cursor_cleared, watch_renewal,
              progress, final_cursor, seen_resources, pre_deleted_ids, errors, now_iso, changes_out
            )
          rescue ex : AuthRevokedError
            handle_auth_revoked(collection, mode, progress.upserted, progress.deleted,
              cursor_cleared, watch_renewal, ex, now_iso)
          rescue ex : ConflictError
            finalize_failure(collection, mode, "conflicted", progress.upserted, progress.deleted,
              cursor_cleared, watch_renewal, [ItemSyncError.new(nil, ex.code, ex.message.to_s)], now_iso)
          rescue ex : CursorExpiredError | UnknownSyncError | IO::Error
            code = ex.is_a?(SyncError) ? ex.code : "io_error"
            finalize_failure(collection, mode, "unknown", progress.upserted, progress.deleted,
              cursor_cleared, watch_renewal, [ItemSyncError.new(nil, code, ex.message.to_s)], now_iso)
          end
        end

        private def fetch_all_pages(adapter : ReadOnlyCalendarAdapter,
                                    collection : CollectionDescriptor,
                                    scope : SyncScope,
                                    now_iso : String,
                                    seen_resources : Set(String),
                                    errors : Array(ItemSyncError),
                                    changes_out : Array(ExternalChangeSummary),
                                    progress : SyncProgress) : SyncCursor?
          seen_tokens = Set(String).new
          page_token : String? = nil
          page_count = 0

          loop do
            page_count += 1
            check_page_limit!(page_count, "全量")
            page = adapter.fetch_page(collection, scope, page_token)
            errors.concat(page.item_errors) unless page.item_errors.empty?
            progress.upserted += apply_page_items(collection, page.items, now_iso, seen_resources, errors, changes_out)

            next_token = page.next_page_token
            return page.final_cursor if next_token.nil? || next_token.empty?
            record_page_token!(seen_tokens, next_token, "全量")
            page_token = next_token
          end
        end

        private def apply_page_items(collection : CollectionDescriptor,
                                     items : Array(MirrorResourceDraft),
                                     now_iso : String,
                                     seen_resources : Set(String),
                                     errors : Array(ItemSyncError),
                                     changes_out : Array(ExternalChangeSummary)) : Int32
          count = 0
          items.each do |draft|
            next unless persist_draft(collection, draft, now_iso, errors)
            seen_resources << draft.resource_id
            count += 1
            changes_out << ExternalChangeSummary.new(
              collection.provider, collection.account_id, collection.collection_id,
              draft.resource_id, "upsert"
            )
          end
          count
        end

        private def complete_full_sync(collection : CollectionDescriptor,
                                       scope : SyncScope,
                                       mode : String,
                                       allow_cursor_write : Bool,
                                       cursor_cleared : Bool,
                                       watch_renewal : Bool,
                                       progress : SyncProgress,
                                       final_cursor : SyncCursor?,
                                       seen_resources : Set(String),
                                       pre_deleted_ids : Set(String),
                                       errors : Array(ItemSyncError),
                                       now_iso : String,
                                       changes_out : Array(ExternalChangeSummary)) : CollectionSyncReport
          unless errors.empty?
            return finalize_partial_failure(collection, mode, progress.upserted, progress.deleted,
              cursor_cleared, watch_renewal, errors, now_iso)
          end
          target_cursor = allow_cursor_write ? final_cursor : nil
          if cursor_err = validate_cursor_for_commit(target_cursor, scope)
            return finalize_failure(collection, mode, "unknown", progress.upserted, progress.deleted,
              cursor_cleared, watch_renewal, [cursor_err], now_iso)
          end

          deleted = reconcile_missing_in_scope(collection, scope, seen_resources, now_iso, changes_out)
          deleted += account_pre_deleted_in_rebuild(collection, seen_resources, pre_deleted_ids, changes_out)
          progress.deleted = deleted
          cursor_advanced = commit_cursor_if_present(collection, target_cursor)
          finish_synced_collection(collection, mode, progress.upserted, progress.deleted, cursor_advanced,
            cursor_cleared, watch_renewal, now_iso)
        end

        # 增量第 1 页已墓碑化、随后 410 重建未复活的资源：补记删除数与 delete 摘要，既不漏计也不矛盾
        private def account_pre_deleted_in_rebuild(collection : CollectionDescriptor,
                                                   seen_resources : Set(String),
                                                   pre_deleted_ids : Set(String),
                                                   changes_out : Array(ExternalChangeSummary)) : Int32
          extra = 0
          pre_deleted_ids.each do |res_id|
            next if seen_resources.includes?(res_id)
            extra += 1
            changes_out << ExternalChangeSummary.new(
              collection.provider, collection.account_id, collection.collection_id,
              res_id, "delete"
            )
          end
          extra
        end

        # 增量分页拉取（fetch_delta）：遇 CursorExpiredError（410）立即清旧游标并全量重建；
        # 增量局部缓冲 delta_changes 与 pre_deleted_ids，防止多页增量中途 410 污染 changes_out
        private def execute_delta_sync(adapter : ReadOnlyCalendarAdapter,
                                       collection : CollectionDescriptor,
                                       scope : SyncScope,
                                       cursor : SyncCursor,
                                       now : Time,
                                       watch_renewal : Bool,
                                       changes_out : Array(ExternalChangeSummary)) : CollectionSyncReport
          now_iso = now.to_rfc3339
          errors = [] of ItemSyncError
          delta_changes = [] of ExternalChangeSummary
          pre_deleted_ids = Set(String).new
          progress = SyncProgress.new

          begin
            next_cursor = fetch_all_deltas(
              adapter, collection, cursor, now_iso, errors, delta_changes, pre_deleted_ids, progress
            )
            changes_out.concat(delta_changes)
            complete_delta_sync(
              collection, scope, watch_renewal, progress, next_cursor, errors, now_iso
            )
          rescue CursorExpiredError
            # §3.1.5（验收②）：收到 410 / CursorExpiredError 先立即清除旧游标，
            # 丢弃失效增量的未收口变更摘要，再对同一作用域执行全量重建
            @store.clear_collection_cursor!(collection.provider, collection.account_id, collection.collection_id)
            execute_full_sync(adapter, collection, scope, now,
              mode: "rebuild_after_expired", allow_cursor_write: true,
              cursor_cleared: true, watch_renewal: watch_renewal,
              changes_out: changes_out, pre_deleted_ids: pre_deleted_ids)
          rescue ex : AuthRevokedError
            changes_out.concat(delta_changes)
            handle_auth_revoked(collection, "delta", progress.upserted, progress.deleted,
              false, watch_renewal, ex, now_iso)
          rescue ex : ConflictError
            changes_out.concat(delta_changes)
            finalize_failure(collection, "delta", "conflicted", progress.upserted, progress.deleted,
              false, watch_renewal, [ItemSyncError.new(nil, ex.code, ex.message.to_s)], now_iso)
          rescue ex : UnknownSyncError | IO::Error
            changes_out.concat(delta_changes)
            code = ex.is_a?(SyncError) ? ex.code : "io_error"
            finalize_failure(collection, "delta", "unknown", progress.upserted, progress.deleted,
              false, watch_renewal, [ItemSyncError.new(nil, code, ex.message.to_s)], now_iso)
          end
        end

        private def fetch_all_deltas(adapter : ReadOnlyCalendarAdapter,
                                     collection : CollectionDescriptor,
                                     cursor : SyncCursor,
                                     now_iso : String,
                                     errors : Array(ItemSyncError),
                                     changes_out : Array(ExternalChangeSummary),
                                     pre_deleted_ids : Set(String),
                                     progress : SyncProgress) : SyncCursor?
          seen_tokens = Set(String).new
          page_token : String? = nil
          page_count = 0

          loop do
            page_count += 1
            check_page_limit!(page_count, "增量")
            delta = adapter.fetch_delta(collection, cursor, page_token)
            errors.concat(delta.item_errors) unless delta.item_errors.empty?
            apply_delta_changes(collection, delta.changes, now_iso, errors, changes_out, pre_deleted_ids, progress)

            next_token = delta.next_page_token
            return delta.next_cursor if next_token.nil? || next_token.empty?
            record_page_token!(seen_tokens, next_token, "增量")
            page_token = next_token
          end
        end

        private def apply_delta_changes(collection : CollectionDescriptor,
                                        changes : Array(DeltaChange),
                                        now_iso : String,
                                        errors : Array(ItemSyncError),
                                        changes_out : Array(ExternalChangeSummary),
                                        pre_deleted_ids : Set(String),
                                        progress : SyncProgress) : Nil
          changes.each do |change|
            case change.kind
            when DeltaKind::Upsert
              draft = change.resource
              if draft.nil?
                errors << ItemSyncError.new(change.resource_id, "invalid_delta_upsert", "增量 upsert 缺少资源载荷")
              elsif persist_draft(collection, draft, now_iso, errors)
                pre_deleted_ids.delete(draft.resource_id)
                progress.upserted += 1
                changes_out << ExternalChangeSummary.new(
                  collection.provider, collection.account_id, collection.collection_id,
                  draft.resource_id, "upsert"
                )
              end
            when DeltaKind::Delete
              if apply_delta_delete(collection, change.resource_id, now_iso)
                pre_deleted_ids << change.resource_id
                progress.deleted += 1
                changes_out << ExternalChangeSummary.new(
                  collection.provider, collection.account_id, collection.collection_id,
                  change.resource_id, "delete"
                )
              end
            end
          end
        end

        private def complete_delta_sync(collection : CollectionDescriptor,
                                        scope : SyncScope,
                                        watch_renewal : Bool,
                                        progress : SyncProgress,
                                        next_cursor : SyncCursor?,
                                        errors : Array(ItemSyncError),
                                        now_iso : String) : CollectionSyncReport
          unless errors.empty?
            return finalize_partial_failure(collection, "delta", progress.upserted, progress.deleted,
              false, watch_renewal, errors, now_iso)
          end
          if cursor_err = validate_cursor_for_commit(next_cursor, scope)
            return finalize_failure(collection, "delta", "unknown", progress.upserted, progress.deleted,
              false, watch_renewal, [cursor_err], now_iso)
          end

          cursor_advanced = commit_cursor_if_present(collection, next_cursor)
          finish_synced_collection(collection, "delta", progress.upserted, progress.deleted,
            cursor_advanced, false, watch_renewal, now_iso)
        end

        private def check_page_limit!(page_count : Int32, label : String) : Nil
          return if page_count <= @max_pages
          raise UnknownSyncError.new("#{label}分页超过上限 #{@max_pages}，中止并拒绝前推游标", "page_limit_exceeded")
        end

        private def record_page_token!(seen_tokens : Set(String), next_token : String, label : String) : Nil
          if seen_tokens.includes?(next_token)
            raise UnknownSyncError.new("检测到重复#{label}分页游标 #{next_token}，中止并拒绝前推游标", "duplicate_page_token")
          end
          seen_tokens << next_token
        end

        # 差集删除与游标落库前完整校验目标游标，防止非法游标「先删数据、后抛 StoreError」
        private def validate_cursor_for_commit(cursor : SyncCursor?, scope : SyncScope) : ItemSyncError?
          return if cursor.nil?
          unless ::Sebas::Platform::Store::ExternalMirrorStoreMethods::CURSOR_KINDS.includes?(cursor.kind)
            return ItemSyncError.new(nil, "invalid_cursor_kind", "游标类型 #{cursor.kind} 非法")
          end
          if cursor.value.empty? || cursor.scope.empty?
            return ItemSyncError.new(nil, "invalid_cursor_value", "游标值或作用域为空")
          end
          return if cursor.scope == scope.cursor_scope
          ItemSyncError.new(nil, "cursor_scope_mismatch",
            "游标作用域 #{cursor.scope} 与请求作用域 #{scope.cursor_scope} 不一致")
        end

        private def commit_cursor_if_present(collection : CollectionDescriptor, cursor : SyncCursor?) : Bool
          return false if cursor.nil?
          @store.set_collection_cursor!(
            collection.provider, collection.account_id, collection.collection_id,
            cursor.kind, cursor.value, cursor.scope
          )
          true
        end

        private def finish_synced_collection(collection : CollectionDescriptor, mode : String,
                                             upserted : Int32, deleted : Int32,
                                             cursor_advanced : Bool, cursor_cleared : Bool,
                                             watch_renewal : Bool, now_iso : String) : CollectionSyncReport
          # #524：走到了正常收口说明凭据可用——自动解除 auth 退避/失效标记，
          # 并把仅因凭据失效被置 revoked 的关联退回 stale（下面的
          # mark_collection_links_reconcile 会按真实结果再覆盖一次）。
          clear_auth_block_after_success(collection, now_iso)
          @store.record_collection_reconcile!(
            collection.provider, collection.account_id, collection.collection_id, "synced", now_iso
          )
          mark_collection_links_reconcile(collection, "synced", now_iso)
          CollectionSyncReport.new(
            provider: collection.provider,
            account_id: collection.account_id,
            collection_id: collection.collection_id,
            mode: mode,
            status: "synced",
            upserted_resources: upserted,
            deleted_resources: deleted,
            cursor_advanced: cursor_advanced,
            cursor_cleared: cursor_cleared,
            watch_renewal_needed: watch_renewal,
            errors: [] of ItemSyncError
          )
        end

        # ---- 落库、观测域差集删除与失败收口辅助 ----

        private def persist_draft(collection : CollectionDescriptor, draft : MirrorResourceDraft,
                                  now_iso : String, errors : Array(ItemSyncError)) : Bool
          resource_row = ::Sebas::Platform::Store::ExternalResourceRow.new(
            provider: collection.provider,
            account_id: collection.account_id,
            collection_id: collection.collection_id,
            resource_id: draft.resource_id,
            resource_href: draft.resource_href,
            etag: draft.etag,
            change_key: draft.change_key,
            sequence: draft.sequence,
            remote_updated_at: draft.remote_updated_at,
            raw_content_type: draft.raw.content_type,
            raw_encoding: draft.raw.encoding,
            raw_payload: draft.raw.payload,
            raw_sha256: draft.raw.sha256,
            raw_fetched_at: now_iso,
            deleted_at: nil,
            created_at: now_iso,
            updated_at: now_iso
          )
          instance_rows = draft.instances.map do |inst|
            ::Sebas::Platform::Store::ExternalInstanceRow.new(
              provider: collection.provider,
              account_id: collection.account_id,
              collection_id: collection.collection_id,
              resource_id: draft.resource_id,
              original_recurrence_key: inst.original_recurrence_key,
              uid: inst.uid,
              series_id: inst.series_id,
              kind: inst.kind,
              busy: inst.busy,
              all_day: inst.all_day,
              start_at: inst.start_at,
              end_at: inst.end_at,
              wall_start: inst.wall_start,
              wall_end: inst.wall_end,
              wall_tz: inst.wall_tz,
              todo_state: inst.todo_state,
              ambiguous_local_time: inst.ambiguous_local_time,
              deleted_at: nil,
              created_at: now_iso,
              updated_at: now_iso
            )
          end
          @store.upsert_external_resource_with_instances(
            resource_row, instance_rows, reconcile_removed_instances: true, deleted_at: now_iso
          )
          true
        rescue ex : ::Sebas::Platform::Store::StoreError | ::SQLite3::Exception
          errors << ItemSyncError.new(draft.resource_id, "persist_failed", ex.message.to_s)
          false
        end

        private def apply_delta_delete(collection : CollectionDescriptor, resource_id : String,
                                       now_iso : String) : Bool
          existing = @store.external_resource?(
            collection.provider, collection.account_id, collection.collection_id, resource_id
          )
          return false if existing.nil? || !existing.deleted_at.nil?
          @store.mark_resource_deleted!(
            collection.provider, collection.account_id, collection.collection_id, resource_id, now_iso
          )
          true
        end

        # §3.1.7 差集删除的观测域边界：
        # - 非时间窗全量扫描：观测域为整个集合；
        # - 时间窗全量扫描：仅删除至少有一个存活实例与 [window_start, window_end]
        #   相交的对象；窗口外或未覆盖对象绝不推断删除（防止往返重复事件误删）。
        private def reconcile_missing_in_scope(collection : CollectionDescriptor,
                                               scope : SyncScope,
                                               seen_resources : Set(String),
                                               now_iso : String,
                                               changes_out : Array(ExternalChangeSummary)) : Int32
          window = parse_observation_window(scope)
          # 声明了时间窗但起止格式不可解析时 fail-closed：不推断任何删除
          return 0 if scope.windowed? && window.nil?

          # 全天/浮动实例的日界/墙上时刻锚定时区取集合 default_tz（缺省 UTC，§5.2）
          channel_tz = @store.external_collection?(
            collection.provider, collection.account_id, collection.collection_id
          ).try(&.default_tz)

          deleted = 0
          @store.live_resources(collection.provider, collection.account_id, collection.collection_id).each do |resource|
            next if seen_resources.includes?(resource.resource_id)
            if window
              next unless resource_in_window?(collection, resource.resource_id, window[0], window[1], channel_tz)
            end
            @store.mark_resource_deleted!(
              collection.provider, collection.account_id, collection.collection_id,
              resource.resource_id, now_iso
            )
            deleted += 1
            changes_out << ExternalChangeSummary.new(
              collection.provider, collection.account_id, collection.collection_id,
              resource.resource_id, "delete"
            )
          end
          deleted
        end

        private def parse_observation_window(scope : SyncScope) : Tuple(Time, Time)?
          start_str = scope.window_start
          end_str = scope.window_end
          return if start_str.nil? || end_str.nil?
          win_start = Time.parse_rfc3339(start_str)
          win_end = Time.parse_rfc3339(end_str)
          return if win_start > win_end
          {win_start, win_end}
        rescue Time::Format::Error
          nil
        end

        private def resource_in_window?(collection : CollectionDescriptor, resource_id : String,
                                        win_start : Time, win_end : Time, channel_tz : String?) : Bool
          instances = @store.instances_for_resource(
            collection.provider, collection.account_id, collection.collection_id,
            resource_id, include_deleted: false
          )
          instances.any? do |inst|
            instance_intersects_window?(inst, win_start, win_end, channel_tz)
          end
        end

        # 观测窗交集判定（#437 review：全天/浮动时间按墙上时间边界参与窗口判定，
        # 不再因 start_at 缺失被排除在观测域之外）：
        # - 精确 UTC 实例：start_at/end_at 直接求交；
        # - 全天（all_day）：wall_start/wall_end 的 DATE 区间按集合 default_tz
        #   （缺省 UTC）锚定日界后求交（跨时区 DATE 值本身不变，M6.4 验收口径）；
        # - 浮动（wall_start 有值但无精确 UTC）：按实例 wall_tz 或集合 default_tz
        #   锚定墙上时刻求交；锚定失败 fail-closed 视为不匹配，不误删。
        private def instance_intersects_window?(inst : ::Sebas::Platform::Store::ExternalInstanceRow,
                                                win_start : Time, win_end : Time,
                                                channel_tz : String?) : Bool
          if start_str = inst.start_at
            return instant_overlaps_window?(start_str, inst.end_at, win_start, win_end)
          end
          if inst.all_day
            return all_day_overlaps_window?(inst, win_start, win_end, channel_tz)
          end
          return false if inst.wall_start.nil?
          floating_overlaps_window?(inst, win_start, win_end, channel_tz)
        end

        private def instant_overlaps_window?(start_str : String, end_str : String?,
                                             win_start : Time, win_end : Time) : Bool
          inst_start = Time.parse_rfc3339(start_str)
          if end_str.nil?
            inst_start >= win_start && inst_start <= win_end
          else
            inst_end = Time.parse_rfc3339(end_str)
            if inst_end <= inst_start
              inst_start >= win_start && inst_start <= win_end
            else
              inst_start < win_end && inst_end > win_start
            end
          end
        rescue Time::Format::Error
          false
        end

        # 全天事件半开日区间 [start_date, end_date)：对齐 RFC 5545 §3.6.1 排他 DTEND；
        # 若缺 wall_end 或 wall_end <= wall_start，缺省按单日事件取 next_day(start_date)。
        private def all_day_overlaps_window?(inst : ::Sebas::Platform::Store::ExternalInstanceRow,
                                             win_start : Time, win_end : Time, channel_tz : String?) : Bool
          start_date = parse_ical_date(inst.wall_start)
          return false if start_date.nil?
          parsed_end = parse_ical_date(inst.wall_end)
          end_date = if parsed_end && parsed_end > start_date
                       parsed_end
                     else
                       next_day(start_date)
                     end
          loc = anchor_location(channel_tz)
          bounds_start = resolve_day_anchor(start_date, loc)
          bounds_end = resolve_day_anchor(end_date, loc)
          return false if bounds_start.nil? || bounds_end.nil?
          bounds_start < win_end && bounds_end > win_start
        end

        private def floating_overlaps_window?(inst : ::Sebas::Platform::Store::ExternalInstanceRow,
                                              win_start : Time, win_end : Time, channel_tz : String?) : Bool
          start_wall = parse_wall_iso(inst.wall_start)
          return false if start_wall.nil?
          end_wall = parse_wall_iso(inst.wall_end) || start_wall
          loc = anchor_location(inst.wall_tz || channel_tz)
          bounds_start = resolve_wall_in_tz(start_wall, loc)
          bounds_end = resolve_wall_in_tz(end_wall, loc)
          return false if bounds_start.nil? || bounds_end.nil?
          bounds_start <= win_end && bounds_end >= win_start
        end

        private def parse_ical_date(text : String?) : ::Sebas::Platform::TimeSemantics::LocalWall?
          return if text.nil?
          cleaned = text.strip
          return unless cleaned.size == 10 && cleaned[4] == '-' && cleaned[7] == '-'
          year = cleaned[0, 4].to_i?
          month = cleaned[5, 2].to_i?
          day = cleaned[8, 2].to_i?
          return unless year && month && day
          Time.utc(year, month, day) # 校验合法日历日
          ::Sebas::Platform::TimeSemantics::LocalWall.new(year, month, day)
        rescue ArgumentError
          nil
        end

        private def parse_wall_iso(text : String?) : ::Sebas::Platform::TimeSemantics::LocalWall?
          return if text.nil?
          cleaned = text.strip
          if date = parse_ical_date(cleaned)
            return date
          end
          parsed = Time.parse(cleaned, "%Y-%m-%dT%H:%M:%S", Time::Location::UTC)
          ::Sebas::Platform::TimeSemantics::LocalWall.new(
            parsed.year, parsed.month, parsed.day, parsed.hour, parsed.minute, parsed.second
          )
        rescue Time::Format::Error | ArgumentError
          nil
        end

        # 日历日 +1 天：经 UTC 日期算术回转，避免手写月末/闰年边界
        private def next_day(date : ::Sebas::Platform::TimeSemantics::LocalWall) : ::Sebas::Platform::TimeSemantics::LocalWall
          advanced = Time.utc(date.year, date.month, date.day) + 1.day
          ::Sebas::Platform::TimeSemantics::LocalWall.new(advanced.year, advanced.month, advanced.day)
        end

        private def anchor_location(tz_name : String?) : ::Time::Location
          return ::Time::Location::UTC if tz_name.nil? || tz_name.empty?
          ::Time::Location.load(tz_name)
        rescue Time::Location::InvalidLocationNameError | Time::Location::InvalidTZDataError
          ::Time::Location::UTC
        end

        # DATE 日界锚定：Gap（如某些时区夏令时切换日零点不存在）回退 UTC 日界，
        # 绝不静默平移到错误日期边界
        private def resolve_day_anchor(date : ::Sebas::Platform::TimeSemantics::LocalWall,
                                       loc : ::Time::Location) : Time?
          res = ::Sebas::Platform::TimeSemantics.resolve_wall(date, loc)
          return res.primary if res.primary
          Time.utc(date.year, date.month, date.day)
        end

        private def resolve_wall_in_tz(wall : ::Sebas::Platform::TimeSemantics::LocalWall,
                                       loc : ::Time::Location) : Time?
          res = ::Sebas::Platform::TimeSemantics.resolve_wall(wall, loc)
          res.primary
        end

        private def finalize_partial_failure(collection : CollectionDescriptor, mode : String,
                                             upserted : Int32, deleted : Int32,
                                             cursor_cleared : Bool, watch_renewal : Bool,
                                             errors : Array(ItemSyncError),
                                             now_iso : String) : CollectionSyncReport
          @store.record_collection_reconcile!(
            collection.provider, collection.account_id, collection.collection_id,
            "partial_failure", now_iso
          )
          failed_ids = errors.compact_map(&.resource_id).to_set
          @store.external_links_for_collection(
            collection.provider, collection.account_id, collection.collection_id
          ).each do |link|
            next if link.sync_state == "revoked"
            target_status = failed_ids.includes?(link.resource_id) ? "partial_failure" : "stale"
            @store.record_link_reconcile!(link.id, target_status, now_iso)
          end
          CollectionSyncReport.new(
            provider: collection.provider,
            account_id: collection.account_id,
            collection_id: collection.collection_id,
            mode: mode,
            status: "partial_failure",
            upserted_resources: upserted,
            deleted_resources: deleted,
            cursor_advanced: false,
            cursor_cleared: cursor_cleared,
            watch_renewal_needed: watch_renewal,
            errors: errors
          )
        end

        private def finalize_failure(collection : CollectionDescriptor, mode : String, status : String,
                                     upserted : Int32, deleted : Int32,
                                     cursor_cleared : Bool, watch_renewal : Bool,
                                     errors : Array(ItemSyncError),
                                     now_iso : String) : CollectionSyncReport
          # 非 auth 类失败说明适配器已经应答（凭据可用），auth 状态同样该清。
          clear_auth_block_after_success(collection, now_iso)
          @store.record_collection_reconcile!(
            collection.provider, collection.account_id, collection.collection_id, status, now_iso
          )
          mark_collection_links_reconcile(collection, status, now_iso)
          CollectionSyncReport.new(
            provider: collection.provider,
            account_id: collection.account_id,
            collection_id: collection.collection_id,
            mode: mode,
            status: status,
            upserted_resources: upserted,
            deleted_resources: deleted,
            cursor_advanced: false,
            cursor_cleared: cursor_cleared,
            watch_renewal_needed: watch_renewal,
            errors: errors
          )
        end

        private def handle_auth_revoked(collection : CollectionDescriptor, mode : String,
                                        upserted : Int32, deleted : Int32,
                                        cursor_cleared : Bool, watch_renewal : Bool,
                                        ex : AuthRevokedError, now_iso : String) : CollectionSyncReport
          # #524：凭据失效不再复用运维停用位（那会把集合永久钉死）。记 auth
          # 失效 + 退避；退避到期后下一轮同步会自行重试，成功即自动清零。
          count, next_probe_at = @store.record_collection_auth_failure!(
            collection.provider, collection.account_id, collection.collection_id, now_iso, ex.code
          )
          CollectionSyncReport.new(
            provider: collection.provider,
            account_id: collection.account_id,
            collection_id: collection.collection_id,
            mode: mode,
            status: "revoked",
            upserted_resources: upserted,
            deleted_resources: deleted,
            cursor_advanced: false,
            cursor_cleared: cursor_cleared,
            watch_renewal_needed: watch_renewal,
            errors: [ItemSyncError.new(nil, ex.code,
              "#{ex.message}（凭据失效第 #{count} 次，最早 #{next_probe_at} 自动重试；" \
              "换有效凭据后无需人工恢复）")]
          )
        end

        # 退避期内不再打 provider 的报告（#524）：状态仍是 revoked（链路确实断了），
        # 但错误码区分成 auth_backoff，并把计数与最近错误码带出来便于排查。
        private def auth_backoff_report(collection : CollectionDescriptor,
                                        channel : ::Sebas::Platform::Store::ExternalCollectionRow,
                                        retry_at : Time) : CollectionSyncReport
          CollectionSyncReport.new(
            provider: collection.provider,
            account_id: collection.account_id,
            collection_id: collection.collection_id,
            mode: "revoked",
            status: "revoked",
            upserted_resources: 0,
            deleted_resources: 0,
            cursor_advanced: false,
            cursor_cleared: false,
            watch_renewal_needed: false,
            errors: [ItemSyncError.new(nil, "auth_backoff",
              "凭据失效退避中（第 #{channel.auth_failed_count} 次，最近错误 " \
              "#{channel.last_auth_error || "unknown"}）：最早 #{retry_at.to_rfc3339} 自动重试，换有效凭据后无需人工恢复")]
          )
        end

        private def auth_probe_retry_at(channel : ::Sebas::Platform::Store::ExternalCollectionRow) : Time?
          raw = channel.next_auth_probe_at
          return if raw.nil? || raw.empty?

          Time.parse_rfc3339(raw)
        rescue Time::Format::Error
          # 时间戳坏掉时按「可以探测」处理：宁可多打一次 provider，也不要把
          # 恢复路径卡在一个读不出来的退避时刻上（那就是 #524 的旧症状）。
          nil
        end

        # 成功收口后解除凭据失效标记（#524）：只在 auth_blocked 时生效，正常
        # 集合是幂等 no-op。见 Store#clear_collection_auth_block!。
        private def clear_auth_block_after_success(collection : CollectionDescriptor, now_iso : String) : Nil
          @store.clear_collection_auth_block!(
            collection.provider, collection.account_id, collection.collection_id, now_iso
          )
        end

        private def mark_collection_links_reconcile(collection : CollectionDescriptor,
                                                    status : String, now_iso : String) : Nil
          @store.external_links_for_collection(
            collection.provider, collection.account_id, collection.collection_id
          ).each do |link|
            next if link.sync_state == "revoked"
            @store.record_link_reconcile!(link.id, status, now_iso)
          end
        end

        private def read_stored_cursor(channel : ::Sebas::Platform::Store::ExternalCollectionRow) : SyncCursor?
          kind = channel.cursor_kind
          value = channel.cursor_value
          scope = channel.cursor_scope
          return if kind.nil? || value.nil? || scope.nil?
          SyncCursor.new(kind, value, scope)
        end

        private def watch_expired?(expiration : String?, now : Time) : Bool
          return false if expiration.nil? || expiration.empty?
          Time.parse_rfc3339(expiration) <= now
        rescue Time::Format::Error
          true
        end

        private def aggregate_account_status(reports : Array(CollectionSyncReport)) : String
          return "synced" if reports.empty?
          statuses = reports.map(&.status)
          return "synced" if statuses.all? { |status| status == "synced" }
          return "partial_failure" if statuses.any? { |status| status == "synced" }
          statuses.max_by { |status| RECONCILE_SEVERITY[status]? || RECONCILE_SEVERITY["unknown"] }
        end

        # 按显式 ExternalLink 反查受影响的内部对象并合并派发单条 EvaluationTrigger
        private def dispatch_or_coalesce(changes : Array(ExternalChangeSummary),
                                         reconcile_status : String,
                                         now : Time) : EvaluationTrigger?
          return if changes.empty?
          affected = resolve_affected_subjects(changes)
          if buf = @coalescer
            buf.record(changes, affected, reconcile_status, now)
            return unless buf.due?(now)
            trigger = buf.flush(now)
            @on_evaluation.try(&.call(trigger)) if trigger
            return trigger
          end
          trigger = EvaluationTrigger.new(
            batch_id: "sync-eval:#{::UUID.random}",
            occurred_at: now.to_rfc3339,
            reconcile_status: reconcile_status,
            affected_subjects: affected,
            changes: changes
          )
          @on_evaluation.try(&.call(trigger))
          trigger
        end

        private def resolve_affected_subjects(changes : Array(ExternalChangeSummary)) : Array(AffectedSubject)
          seen_resources = Set(Tuple(String, String, String, String)).new
          by_subject = Hash(Tuple(String, String), Set(String)).new
          changes.each do |change|
            res_key = {change.provider, change.account_id, change.collection_id, change.resource_id}
            next if seen_resources.includes?(res_key)
            seen_resources << res_key
            @store.external_links_for_resource(
              change.provider, change.account_id, change.collection_id, change.resource_id
            ).each do |link|
              subj_key = {link.subject_type, link.subject_id}
              (by_subject[subj_key] ||= Set(String).new) << link.id
            end
          end
          by_subject.keys.sort!.map do |subj_key|
            AffectedSubject.new(subj_key[0], subj_key[1], by_subject[subj_key].to_a.sort)
          end
        end
      end
    end
  end
end
