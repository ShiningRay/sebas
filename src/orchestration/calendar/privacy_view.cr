require "json"
require "../../platform/store/store"
require "../../platform/time_semantics"
require "./ics_parser"
require "./verification"

# 外部日历/TODO 隐私档、对象六元可观测性、四失败态视图与连接器停用服务（M6.3-WP2，#85）。
#
# 契约来源：calendar-adapter-contract.md §6、§6.1、§7；
# commitments-calendar-integration.md §6.4。
#
# 核心不变量：
# 1. 隐私默认收紧（验收①「busy-only 账户查不到标题详情」）：
#    - 合法隐私档仅 busy_only（跨账户默认）与 details；未知或非法值一律 fail-closed 降级为 busy_only；
#    - 在 busy_only 模式下，视图层物理不读取/不解析 RawSnapshot 原文，严禁透出标题、描述、
#      参与者、地点、resource_href 或原始载荷，仅返回 (start_at, end_at, all_day, wall_start,
#      wall_end, busy, generic_label)；
#    - 跨账户读取（viewer_account_id 非空且 != collection.account_id）默认强制 busy_only，
#      仅当集合自身 privacy_profile == "details" 且调用方显式授权 allow_cross_account_details=true
#      时才开放详情；
#    - 容量估算专用入口 busy_windows 只读时间与 busy 标志，绝不接触原文，杜绝从容量反推详情。
# 2. 对象六元可观测展示（§7）：每条外部镜像对象均完整呈现 source / writer / access /
#    sync_direction / privacy_profile / last_reconcile_status(+last_reconciled_at)。
# 3. 四失败态可见（验收②「四失败态各有可见位」）：stale / conflicted / partial_failure /
#    unknown 四失败态（以及连接器撤权/停用 revoked）各自具备独立结构化桶位与风险行，
#    绝不将局部失败掩盖为 overall_healthy=true。
# 4. 连接器停用边界（验收③「停用连接器不删意图」）：停用须用户显式选择 projection_policy
#    （keep / cleanup，缺省或非法即 fail-closed 拒绝），同事务停用集合与置关联 revoked，
#    撤销该链路未投递 scheduled Delivery 与 pending Reminder，完整保留本地 Commitment、
#    历史转移记录与原文快照。
module Sebas
  module Orchestration
    module Calendar
      PRIVACY_PROFILES = ["busy_only", "details"]
      FAILURE_STATES   = ["stale", "conflicted", "partial_failure", "unknown"]

      GENERIC_BUSY_LABEL = "忙碌（外部日程）"
      GENERIC_FREE_LABEL = "空闲（外部日程）"
      GENERIC_TODO_LABEL = "外部待办"

      # 连接器停用时的投影处置策略（提案 §6.4：投影保留或清理由用户显式选择，禁隐式默认）
      enum ProjectionPolicy
        Keep
        Cleanup

        def to_wire : String
          case self
          when Keep    then "keep"
          when Cleanup then "cleanup"
          else              "keep"
          end
        end

        def self.parse!(raw : String?) : ProjectionPolicy
          case raw.try(&.strip.downcase)
          when "keep"    then Keep
          when "cleanup" then Cleanup
          else
            raise ArgumentError.new(
              "projection_policy 必须显式指定为 keep 或 cleanup（收到 #{raw.inspect}）"
            )
          end
        end
      end

      # 纯忙碌窗口（供容量计算消费：只含时间与 busy，物理隔离任何事件详情）
      record BusyWindow,
        provider : String,
        account_id : String,
        collection_id : String,
        start_at : String,
        end_at : String,
        busy : Bool do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "provider", provider
            json.field "account_id", account_id
            json.field "collection_id", collection_id
            json.field "start_at", start_at
            json.field "end_at", end_at
            json.field "busy", busy
          end
        end
      end

      # 单对象六元可观测视图（§7）
      record ExternalObjectView,
        source : String,
        writer : String,
        access : String,
        sync_direction : String,
        privacy_profile : String,
        last_reconcile_status : String,
        last_reconciled_at : String?,
        provider : String,
        account_id : String,
        collection_id : String,
        resource_id : String,
        original_recurrence_key : String,
        kind : String,
        busy : Bool?,
        all_day : Bool,
        start_at : String?,
        end_at : String?,
        wall_start : String?,
        wall_end : String?,
        todo_state : String?,
        label : String,
        title : String?,
        location : String?,
        description_excerpt : String?,
        resource_href : String? do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "source", source
            json.field "writer", writer
            json.field "access", access
            json.field "sync_direction", sync_direction
            json.field "privacy_profile", privacy_profile
            json.field "last_reconcile_status", last_reconcile_status
            json.field "last_reconciled_at", last_reconciled_at
            json.field "provider", provider
            json.field "account_id", account_id
            json.field "collection_id", collection_id
            json.field "resource_id", resource_id
            json.field "original_recurrence_key", original_recurrence_key
            json.field "kind", kind
            json.field "busy", busy
            json.field "all_day", all_day
            json.field "start_at", start_at
            json.field "end_at", end_at
            json.field "wall_start", wall_start
            json.field "wall_end", wall_end
            json.field "todo_state", todo_state
            json.field "label", label
            if privacy_profile == "details"
              json.field "title", title
              json.field "location", location
              json.field "description_excerpt", description_excerpt
              json.field "resource_href", resource_href
            end
          end
        end
      end

      # 单条失败/撤权状态条目（四失败态 + revoked 各有清晰诊断与 fail_closed 标识）
      record FailureStateEntry,
        status : String,
        source : String,
        provider : String,
        account_id : String,
        collection_id : String,
        last_reconciled_at : String?,
        affected_link_count : Int32,
        severity : String,
        fail_closed : Bool,
        message : String do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "status", status
            json.field "source", source
            json.field "provider", provider
            json.field "account_id", account_id
            json.field "collection_id", collection_id
            json.field "last_reconciled_at", last_reconciled_at
            json.field "affected_link_count", affected_link_count
            json.field "severity", severity
            json.field "fail_closed", fail_closed
            json.field "message", message
          end
        end
      end

      # 四失败态 + revoked 结构化汇总视图（供 TodayView 与管理面共同消费）
      record FailureSummaryView,
        stale : Array(FailureStateEntry),
        conflicted : Array(FailureStateEntry),
        partial_failure : Array(FailureStateEntry),
        unknown : Array(FailureStateEntry),
        revoked : Array(FailureStateEntry) do
        def overall_healthy? : Bool
          stale.empty? && conflicted.empty? && partial_failure.empty? &&
            unknown.empty? && revoked.empty?
        end

        def total_count : Int32
          stale.size + conflicted.size + partial_failure.size + unknown.size + revoked.size
        end

        # 生成 TodayView 风险段可见行（四失败态与 revoked 均显式标明来源与状态）
        def risk_lines : Array(String)
          lines = [] of String
          all_entries.each do |entry|
            lines << "外部同步[#{entry.status}] #{entry.source}：#{entry.message}"
          end
          lines
        end

        def all_entries : Array(FailureStateEntry)
          stale + conflicted + partial_failure + unknown + revoked
        end

        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "overall_healthy", overall_healthy?
            json.field "total_count", total_count
            json.field "stale", stale
            json.field "conflicted", conflicted
            json.field "partial_failure", partial_failure
            json.field "unknown", unknown
            json.field "revoked", revoked
          end
        end
      end

      # 连接器停用执行结果（审计回执，明确报告保留的本地 Commitment 数与投影策略）
      record DeactivateConnectorResult,
        provider : String,
        account_id : String,
        collection_id : String,
        projection_policy : String,
        revoked_links : Int64,
        revoked_reminders : Int32,
        revoked_deliveries : Int32,
        preserved_commitments : Int32,
        cleaned_projections : Int32 do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "provider", provider
            json.field "account_id", account_id
            json.field "collection_id", collection_id
            json.field "projection_policy", projection_policy
            json.field "revoked_links", revoked_links
            json.field "revoked_reminders", revoked_reminders
            json.field "revoked_deliveries", revoked_deliveries
            json.field "preserved_commitments", preserved_commitments
            json.field "cleaned_projections", cleaned_projections
          end
        end
      end

      # 运维恢复结果（#524）：把集合从「运维停用」或「凭据失效」拉回可用态。
      # 游标保留，恢复后走增量；不删本地承诺、历史或原文快照。
      record RestoreConnectorResult,
        provider : String,
        account_id : String,
        collection_id : String,
        restored_links : Int64 do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "provider", provider
            json.field "account_id", account_id
            json.field "collection_id", collection_id
            json.field "restored_links", restored_links
          end
        end
      end

      # provider 级验证状态（M6.4 门禁口径 / m6-gate 三条红线）：产品面必须能
      # 看到哪家是「实验/未验证」，不能把 L2 回放或 L3 假服务读成「已与真实服务互通」。
      record ProviderVerification,
        provider : String,
        status : String,
        label : String do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "provider", provider
            json.field "status", status
            json.field "label", label
          end
        end
      end

      # 隐私档投影、四失败态汇总与连接器停用唯一权威实现
      module PrivacyView
        extend self

        private record RawDetails, title : String?, location : String?, description_excerpt : String?

        # 解析有效隐私档：非白名单值一律 fail-closed 降级为 busy_only；
        # 匿名/未指明 viewer_account_id 或跨账户查看（viewer_account_id != collection.account_id）
        # 默认收紧为 busy_only，仅当集合显式授权 details 且（确认查看者即本账户或显式授权
        # allow_cross_account_details=true）时才开放 details。
        def effective_privacy_profile(collection_profile : String,
                                      collection_account_id : String,
                                      viewer_account_id : String? = nil,
                                      allow_cross_account_details : Bool = false) : String
          return "busy_only" unless collection_profile == "details"
          return "details" if allow_cross_account_details
          viewer = viewer_account_id.try(&.strip)
          return "busy_only" if viewer.nil? || viewer.empty?
          viewer == collection_account_id ? "details" : "busy_only"
        end

        # 列出外部镜像对象六元可观测视图（严格按隐私档裁切；busy_only 物理不读原文）
        def list_objects(store : ::Sebas::Platform::Store::Store,
                         provider : String? = nil,
                         account_id : String? = nil,
                         collection_id : String? = nil,
                         viewer_account_id : String? = nil,
                         allow_cross_account_details : Bool = false,
                         include_disabled : Bool = true) : Array(ExternalObjectView)
          views = [] of ExternalObjectView
          collections = store.external_collections(account_id: account_id, enabled_only: !include_disabled)
          collections.each do |col|
            next if provider && !provider.empty? && col.provider != provider
            next if collection_id && !collection_id.empty? && col.collection_id != collection_id
            profile = effective_privacy_profile(
              col.privacy_profile, col.account_id, viewer_account_id, allow_cross_account_details
            )
            reconcile_status = effective_collection_status(col)
            store.live_instances(col.provider, col.account_id, col.collection_id).each do |inst|
              views << build_object_view(store, col, inst, profile, reconcile_status)
            end
          end
          views
        end

        # 容量估算专用纯忙碌窗口查询（只读时间与 busy，物理不读 RawSnapshot 原文）
        def busy_windows(store : ::Sebas::Platform::Store::Store,
                         win_start : Time, win_end : Time,
                         account_id : String? = nil) : Array(BusyWindow)
          return [] of BusyWindow if win_end <= win_start
          windows = [] of BusyWindow
          store.external_collections(account_id: account_id, enabled_only: true).each do |col|
            col_loc = anchor_location(col.default_tz)
            store.live_instances(col.provider, col.account_id, col.collection_id).each do |inst|
              next unless inst.busy == true
              if bounds = instance_bounds(inst, col_loc)
                s_t, e_t = bounds
                next if e_t <= win_start || s_t >= win_end || e_t <= s_t
                clipped_s = s_t < win_start ? win_start : s_t
                clipped_e = e_t > win_end ? win_end : e_t
                windows << BusyWindow.new(
                  provider: col.provider,
                  account_id: col.account_id,
                  collection_id: col.collection_id,
                  start_at: clipped_s.to_utc.to_rfc3339,
                  end_at: clipped_e.to_utc.to_rfc3339,
                  busy: true
                )
              end
            end
          end
          windows
        end

        # 汇总全部集合与关联的四失败态 + revoked 可见位（绝不掩盖局部失败）
        def failure_summary(store : ::Sebas::Platform::Store::Store,
                            account_id : String? = nil) : FailureSummaryView
          stale = [] of FailureStateEntry
          conflicted = [] of FailureStateEntry
          partial_failure = [] of FailureStateEntry
          unknown = [] of FailureStateEntry
          revoked = [] of FailureStateEntry

          store.external_collections(account_id: account_id, enabled_only: false).each do |col|
            status = effective_collection_status(col)
            next if status == "synced"
            links = store.external_links_for_collection(col.provider, col.account_id, col.collection_id)
            entry = build_failure_entry(col, status, links.size)
            case status
            when "stale"           then stale << entry
            when "conflicted"      then conflicted << entry
            when "partial_failure" then partial_failure << entry
            when "revoked"         then revoked << entry
            else                        unknown << entry
            end
          end

          FailureSummaryView.new(
            stale: stale,
            conflicted: conflicted,
            partial_failure: partial_failure,
            unknown: unknown,
            revoked: revoked
          )
        end

        # provider 级验证状态（M6.4 门禁口径）：只列已登记集合涉及的 provider，
        # 由 Verification 单一事实源给出状态与可读文案。
        def provider_verification(store : ::Sebas::Platform::Store::Store,
                                  account_id : String? = nil) : Array(ProviderVerification)
          providers = store.external_collections(account_id: account_id, enabled_only: false)
            .map(&.provider).uniq!.sort!
          providers.map do |provider|
            ProviderVerification.new(provider: provider,
              status: Verification.for_provider(provider),
              label: Verification.label(provider))
          end
        end

        # 连接器停用（§7 / 验收③「停用连接器不删意图」）：
        # - projection_policy 必由用户显式指定为 keep / cleanup，缺失或非法 fail-closed 拒；
        # - 停用集合并同事务置关联 ExternalLink 为 revoked，撤销该链路未投递提醒与 scheduled Delivery；
        # - 完整保留全部本地 Commitment、历史转移记录与原文快照；记录停用与投影策略审计账本。
        def deactivate_connector!(store : ::Sebas::Platform::Store::Store,
                                  provider : String, account_id : String, collection_id : String,
                                  projection_policy : ProjectionPolicy,
                                  now : Time = Time.utc) : DeactivateConnectorResult
          now_iso = now.to_rfc3339
          # 预先检索该集合关联的本地 Commitment（停用前校验集合存在性由 revoke_collection! 兜底）
          links = store.external_links_for_collection(provider, account_id, collection_id)
          commitment_ids = links.select { |link| link.subject_type == "commitment" }
            .map(&.subject_id).uniq!

          revoked_links = store.revoke_collection!(provider, account_id, collection_id, now_iso)

          revoked_rem = 0
          revoked_dlv = 0
          preserved_commitments = 0
          commitment_ids.each do |cid|
            next if store.commitment?(cid).nil?
            preserved_commitments += 1
            # 若该本地 Commitment 仍存在指向其他活跃外部集合的非 revoked 关联，保留其提醒不误撤
            has_other_active_link = store.external_links_for_subject("commitment", cid)
              .any? { |link| link.sync_state != "revoked" }
            next if has_other_active_link
            store.pending_reminders_for(cid).each do |rem|
              store.cancel_reminder!(rem.id)
              revoked_rem += 1
            end
            if (pending = store.pending_delivery_for(cid)) && pending.state == "scheduled"
              store.transition_delivery!(pending.id, "scheduled", "superseded")
              revoked_dlv += 1
            end
          end

          # M6 阶段尚无远端投影写入（受控投影归 M7），cleanup 策略记录显式用户选择且清理数为 0
          cleaned_projections = 0
          audit_payload = ::JSON.build do |json|
            json.object do
              json.field "provider", provider
              json.field "account_id", account_id
              json.field "collection_id", collection_id
              json.field "projection_policy", projection_policy.to_wire
              json.field "revoked_links", revoked_links
              json.field "revoked_reminders", revoked_rem
              json.field "revoked_deliveries", revoked_dlv
              json.field "preserved_commitments", preserved_commitments
              json.field "cleaned_projections", cleaned_projections
            end
          end
          store.ledger_append("connector:#{provider}:#{account_id}:#{collection_id}",
            "connector.disabled", audit_payload)

          DeactivateConnectorResult.new(
            provider: provider,
            account_id: account_id,
            collection_id: collection_id,
            projection_policy: projection_policy.to_wire,
            revoked_links: revoked_links,
            revoked_reminders: revoked_rem,
            revoked_deliveries: revoked_dlv,
            preserved_commitments: preserved_commitments,
            cleaned_projections: cleaned_projections
          )
        end

        # 运维显式恢复（#524）：停用与凭据失效两条通道都能拉回可用态，
        # 不需要删镜像库。游标保留（恢复后走增量），本地承诺/历史/原文不动。
        # 记审计账本 connector.restored（与 connector.disabled 对称）。
        def restore_connector!(store : ::Sebas::Platform::Store::Store,
                               provider : String, account_id : String, collection_id : String,
                               now : Time = Time.utc) : RestoreConnectorResult
          now_iso = now.to_rfc3339
          restored_links = store.restore_collection!(provider, account_id, collection_id, now_iso)

          audit_payload = ::JSON.build do |json|
            json.object do
              json.field "provider", provider
              json.field "account_id", account_id
              json.field "collection_id", collection_id
              json.field "restored_links", restored_links
            end
          end
          store.ledger_append("connector:#{provider}:#{account_id}:#{collection_id}",
            "connector.restored", audit_payload)

          RestoreConnectorResult.new(
            provider: provider,
            account_id: account_id,
            collection_id: collection_id,
            restored_links: restored_links
          )
        end

        # ---- 内部视图与详情裁切辅助 ----

        private def build_object_view(store : ::Sebas::Platform::Store::Store,
                                      col : ::Sebas::Platform::Store::ExternalCollectionRow,
                                      inst : ::Sebas::Platform::Store::ExternalInstanceRow,
                                      profile : String,
                                      reconcile_status : String) : ExternalObjectView
          links = store.external_links_for_instance(
            col.provider, col.account_id, col.collection_id,
            inst.resource_id, inst.original_recurrence_key
          )
          writer = links.first?.try(&.writer) || "external"
          source = "#{col.provider}:#{col.account_id}:#{col.collection_id}"

          if profile == "details"
            res = store.external_resource?(col.provider, col.account_id, col.collection_id, inst.resource_id)
            details = res ? extract_details_from_raw(res.raw_payload) : RawDetails.new(nil, nil, nil)
            label = details.title || generic_label_for(inst)
            ExternalObjectView.new(
              source: source, writer: writer, access: col.access,
              sync_direction: col.sync_direction, privacy_profile: "details",
              last_reconcile_status: reconcile_status, last_reconciled_at: col.last_reconciled_at,
              provider: col.provider, account_id: col.account_id, collection_id: col.collection_id,
              resource_id: inst.resource_id, original_recurrence_key: inst.original_recurrence_key,
              kind: inst.kind, busy: inst.busy, all_day: inst.all_day,
              start_at: inst.start_at, end_at: inst.end_at,
              wall_start: inst.wall_start, wall_end: inst.wall_end,
              todo_state: inst.todo_state, label: label,
              title: details.title, location: details.location,
              description_excerpt: details.description_excerpt,
              resource_href: res.try(&.resource_href)
            )
          else
            # busy_only 硬护栏：物理不读取 RawSnapshot 与 resource_href，仅输出通用标签与时段
            ExternalObjectView.new(
              source: source, writer: writer, access: col.access,
              sync_direction: col.sync_direction, privacy_profile: "busy_only",
              last_reconcile_status: reconcile_status, last_reconciled_at: col.last_reconciled_at,
              provider: col.provider, account_id: col.account_id, collection_id: col.collection_id,
              resource_id: inst.resource_id, original_recurrence_key: inst.original_recurrence_key,
              kind: inst.kind, busy: inst.busy, all_day: inst.all_day,
              start_at: inst.start_at, end_at: inst.end_at,
              wall_start: inst.wall_start, wall_end: inst.wall_end,
              todo_state: inst.todo_state, label: generic_label_for(inst),
              title: nil, location: nil, description_excerpt: nil, resource_href: nil
            )
          end
        end

        private def generic_label_for(inst : ::Sebas::Platform::Store::ExternalInstanceRow) : String
          return GENERIC_TODO_LABEL if inst.kind == "todo"
          inst.busy == false ? GENERIC_FREE_LABEL : GENERIC_BUSY_LABEL
        end

        private VALID_RECONCILE_STATUSES = Set{"synced", "stale", "conflicted", "partial_failure", "unknown", "revoked"}

        private def effective_collection_status(col : ::Sebas::Platform::Store::ExternalCollectionRow) : String
          return "revoked" unless col.enabled
          status = col.last_reconcile_status.try(&.strip)
          return "unknown" if status.nil? || !VALID_RECONCILE_STATUSES.includes?(status)
          status
        end

        private def build_failure_entry(col : ::Sebas::Platform::Store::ExternalCollectionRow,
                                        status : String,
                                        affected_link_count : Int32) : FailureStateEntry
          source = "#{col.provider}:#{col.account_id}:#{col.collection_id}"
          ts = col.last_reconciled_at || "从未成功对账"
          severity, message = case status
                              when "stale"
                                {"warning", "镜像已过期（最后对账 #{ts}），暂缓基于过期镜像的自动建议，等待增量或全量对账"}
                              when "conflicted"
                                {"warning", "外部版本冲突（ETag/changeKey 变更），拒绝覆盖，待人工确认差异"}
                              when "partial_failure"
                                {"error", "局部同步失败（失败集合未前推游标），未成功对账对象按过期处理，不报告全量成功"}
                              when "revoked"
                                # #524：区分「运维停用」与「凭据失效」——后者可自愈，
                                # 必须把失败次数、最近错误码与下次自动探测时刻讲清楚，
                                # 否则用户只会看到「永久停摆」并去删库。
                                if col.enabled && col.auth_blocked
                                  {"error", "凭据失效（连续 #{col.auth_failed_count} 次，最近错误 " \
                                            "#{col.last_auth_error || "unknown"}；最早 " \
                                            "#{col.next_auth_probe_at || "下一轮"} 自动重试，换有效凭据后无需删库或人工恢复）" \
                                            "，本地承诺与历史已保留，未投递提醒已撤销"}
                                else
                                  {"error", "连接器已停用或凭据已撤销，本地承诺与历史已保留，未投递提醒已撤销" \
                                            "（运维可用 external.collections.restore 恢复）"}
                                end
                              else
                                {"error", "同步状态未知（fail-closed：不前推游标、不推断删除、不盲目重试）"}
                              end
          FailureStateEntry.new(
            status: status,
            source: source,
            provider: col.provider,
            account_id: col.account_id,
            collection_id: col.collection_id,
            last_reconciled_at: col.last_reconciled_at,
            affected_link_count: affected_link_count,
            severity: severity,
            fail_closed: true,
            message: message
          )
        end

        # 仅在 details 授权模式下解析原文标题/地点/摘要（支持 Google / Graph JSON 与 CalDAV ICS）
        private def extract_details_from_raw(raw_payload : String) : RawDetails
          trimmed = raw_payload.strip
          return RawDetails.new(nil, nil, nil) if trimmed.empty?
          if trimmed.starts_with?('{')
            return extract_json_details(trimmed)
          end
          extract_ics_details(trimmed)
        end

        private def extract_json_details(raw_json : String) : RawDetails
          hash = ::JSON.parse(raw_json).as_h?
          return RawDetails.new(nil, nil, nil) if hash.nil?
          title = non_empty_s(hash["summary"]?) || non_empty_s(hash["subject"]?) || non_empty_s(hash["title"]?)
          location = extract_json_location(hash["location"]?)
          desc = non_empty_s(hash["description"]?) || non_empty_s(hash["bodyPreview"]?) ||
                 hash["body"]?.try(&.as_h?).try { |body_h| non_empty_s(body_h["content"]?) }
          RawDetails.new(title, location, excerpt_text(desc))
        rescue ::JSON::ParseException
          RawDetails.new(nil, nil, nil)
        end

        private def extract_json_location(node : ::JSON::Any?) : String?
          return if node.nil?
          if str = non_empty_s(node)
            return str
          end
          node.as_h?.try { |loc_h| non_empty_s(loc_h["displayName"]?) }
        end

        private def extract_ics_details(raw_ics : String) : RawDetails
          comps = IcsParser.parse_components(raw_ics)
          first = comps.first?
          return RawDetails.new(nil, nil, nil) if first.nil?
          loc = first.location.try(&.strip)
          loc = nil if loc && loc.empty?
          RawDetails.new(first.summary, loc, excerpt_text(first.description))
        rescue
          RawDetails.new(nil, nil, nil)
        end

        private def excerpt_text(raw : String?) : String?
          return if raw.nil?
          clean = raw.strip
          return if clean.empty?
          clean.size > 160 ? "#{clean[0, 160]}..." : clean
        end

        private def non_empty_s(node : ::JSON::Any?) : String?
          str = node.try(&.as_s?)
          return if str.nil?
          trimmed = str.strip
          trimmed.empty? ? nil : trimmed
        end

        private def instance_bounds(inst : ::Sebas::Platform::Store::ExternalInstanceRow,
                                    col_loc : ::Time::Location) : Tuple(Time, Time)?
          if inst.all_day
            return all_day_bounds(inst.wall_start, inst.wall_end, col_loc)
          end
          s_str = inst.start_at
          e_str = inst.end_at
          return if s_str.nil? || e_str.nil?
          {::Time.parse_rfc3339(s_str).to_utc, ::Time.parse_rfc3339(e_str).to_utc}
        rescue Time::Format::Error
          nil
        end

        private def all_day_bounds(wall_start : String?, wall_end : String?,
                                   loc : ::Time::Location) : Tuple(Time, Time)?
          s_date = parse_local_date(wall_start)
          return if s_date.nil?
          e_date = parse_local_date(wall_end) || ::Sebas::Platform::TimeSemantics.next_day(s_date)
          e_date = ::Sebas::Platform::TimeSemantics.next_day(s_date) if e_date <= s_date
          {
            ::Sebas::Platform::TimeSemantics.day_anchor(s_date, loc).to_utc,
            ::Sebas::Platform::TimeSemantics.day_anchor(e_date, loc).to_utc,
          }
        rescue ::Sebas::Platform::TimeSemantics::GapError | ArgumentError
          nil
        end

        private def parse_local_date(raw : String?) : ::Sebas::Platform::TimeSemantics::LocalDate?
          return if raw.nil?
          match = raw.strip.match(/\A(\d{4})-(\d{2})-(\d{2})/)
          return if match.nil?
          date = ::Sebas::Platform::TimeSemantics::LocalDate.new(match[1].to_i, match[2].to_i, match[3].to_i)
          lw = ::Sebas::Platform::TimeSemantics::LocalWall.new(date.year, date.month, date.day)
          ::Sebas::Platform::TimeSemantics.valid_wall?(lw) ? date : nil
        end

        private def anchor_location(tz_name : String?) : ::Time::Location
          trimmed = tz_name.try(&.strip)
          return ::Time::Location::UTC if trimmed.nil? || trimmed.empty?
          ::Time::Location.load(trimmed)
        rescue ::Time::Location::InvalidLocationNameError | ::Time::Location::InvalidTimezoneOffsetError | ::Time::Location::InvalidTZDataError
          ::Time::Location::UTC
        end
      end
    end
  end
end
