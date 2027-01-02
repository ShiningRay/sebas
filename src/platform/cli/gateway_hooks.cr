require "json"
require "./gateway_dispatch"
require "../../admin/http/hook_auth"
require "../../admin/http/hook_observability"
require "../keys/hook_hmac"
require "../keys/hook_secret_store"
require "../../orchestration/workflow_directory"
require "../../orchestration/run_session"
require "../../orchestration/reload/workflow_reloader"
require "../../orchestration/recovery_dispatcher"
require "../../orchestration/report_delivery"
require "../../orchestration/run_end_compaction"
require "../../admin/service/workflow_writer"
require "../../admin/service/workflow_run_writer"
require "../../admin/service/run_replay_writer"
require "../../admin/service/recovery_writer"
require "../../sessions/scheduling/steer"
require "../../sessions/scheduling/policy"
require "../../sessions/compaction/run_terminal_sealer"
require "../../log"

module Sebas
  module Platform
    module CLI
      # webhook 会话接入（M4.5-WP5，自 gateway 拆分）：/hooks/<name> 提交面
      # （持久 admission → 202 快速返回）+ hooks 会话批次执行（逐事件 fire
      # 或显式批量合成一个 run）。include mixin，实例变量由宿主 Gateway 提供
      # （@store/@config/@triggers/@engine/@scheduling/@lifecycle_store）。
      module GatewayHooks
        Log = Sebas::Log.for("gateway")
        # M12.2-WP3 #1028：per-hook 限流/计数器（wire_hook_handler 装配）
        getter hook_metrics : ::Sebas::Admin::HTTP::HookMetrics? = nil

        # hooks 提交回执（HTTP 层透传 code/body，类型零耦合）
        record HookReceipt, code : Int32, body : String

        # 会话路由（M4.5-WP5）：同一 hook 复用会话（peer 段 = hook 名），
        # 不同 hook 不串会话；channel 段固定 "hooks" 供 run_batch_job 分流
        # workflow YAML 装载（data_dir/workflows/*.yaml）：目录不存在即空
        # （向后兼容，无 workflow 部署时行为不变）；装载失败单文件 fail-logged
        # 不阻断其余。disabled（enabled: false）不注册（a4nz）；webhook source
        # 含 ":" 跳过（event_id 分隔歧义，aD5g）。注册前过 Validator.validate
        # （M4x-Comm-WP3 #244 review）：白名单/幂等键/duplicate id 等校验此前只在
        # 测试里跑，生产装载从不校验——非法工作流会注册成功、run 中途才失败
        # （前序动作副作用已发生）。校验不过按装载失败同口径 fail-logged 跳过。
        private def load_workflows(engine : Orchestration::Engine) : Nil
          account_ids = ->(channel : String) { @config.channels.account_ids(channel) }
          entries = Orchestration::WorkflowDirectory.scan(
            @data_dir / "workflows", @config.agents.keys, account_ids)
          entries.each do |entry|
            workflow = entry.workflow
            label = workflow.try(&.id) || entry.file
            case entry.status
            when .loaded?
              engine.register(workflow.as(::Sebas::Orchestration::DSL::Workflow))
            when .disabled?
              Log.warn { "workflow disabled, skipped: #{label}" }
            when .duplicate_id?
              Log.error { "workflow duplicate id, skipped: #{label} (#{entry.file})" }
            else
              detail = entry.errors.join("; ")
              Log.error { "workflow #{entry.status.reason}, skipped: #{label} (#{detail})" }
            end
          end
          triggers.load_from_registry
        end

        # workflows.list 对账（M9.2-WP1 #708）：装载集合以引擎为准，目录扫描只
        # 负责「有文件但没装载」的 skipped 段。
        private def wire_workflows_list : Nil
          @ipc.commands.workflow_ids_getter = -> { @engine.workflows.keys }
          wire_runs_view
          wire_recoveries_view
          wire_workflow_writer
          wire_workflow_run
          wire_run_cancel
          wire_run_replay
          wire_tools_view
          wire_skills_view
          wire_providers_view
          wire_models_view
          wire_providers_writer
          wire_bindings_writer
          wire_plugins_view
          wire_plugins_writer
        end

        # providers.list / providers.get 装配（M9.4-WP1 #720）：配置真相源取
        # `Config::CURRENT`（热更新后立即可见），密钥状态与 GatewaySecrets 同源
        # （同一 vault 实例）。只注入读视图，写命令不在本卡范围。
        private def wire_providers_view : Nil
          @ipc.commands.providers_view = ::Sebas::Admin::Service::ProvidersView.new(
            -> { ::Sebas::Platform::Config::CURRENT.get.providers }, @vault)
        end

        # models.list / models.refresh 装配（M9.5-WP2 #727）：配置真相源同
        # providers 视图（Config::CURRENT 热更新可见），密钥与 GatewaySecrets 同源。
        # 缓存实例随网关注入，进程内每 provider 一条（TTL 600s）。
        private def wire_models_view : Nil
          view = ::Sebas::Admin::Service::ModelsView.new(
            -> { ::Sebas::Platform::Config::CURRENT.get.providers }, @vault)
          @ipc.commands.models_view = view
          # agents.create / update 软校验（M9.5-WP3 #728）：共用同一缓存实例，
          # 只读缓存不拉取。
          @ipc.commands.model_catalog = ->(provider : String) { view.cached_model_ids(provider) }
        end

        # plugins.list / get / validate 装配（M9.7-WP1 #743）：服务实例按 gateway
        # data_dir 装配（plugins/registry.json 的根）。只装配只读视图；写命令
        # 由后续工作包注入，未注入时回 501。
        private def wire_plugins_view : Nil
          @ipc.commands.plugins_view = ::Sebas::Admin::Service::PluginsView.new(
            ::Sebas::Plugins::PluginService.new(@ipc.commands.data_dir))
        end

        # plugins 状态机写命令装配（M9.7-WP3 #745）：与只读视图共用同一份
        # data_dir 服务；config 根取配置文件所在目录（引用扫描口径与 uninstall
        # 一致），未落盘时按无引用处理。
        private def wire_plugins_writer : Nil
          service = ::Sebas::Plugins::PluginService.new(@ipc.commands.data_dir)
          config_root = @config_path.empty? ? nil : Path[Path[@config_path].dirname]
          @ipc.commands.plugins_writer = ::Sebas::Admin::Service::PluginsWriter.new(service, config_root)
        end

        # providers.create / update / delete 装配（M9.4-WP2 #721）：与运行中的
        # ReloadManager 共用同一份「先验后换」通道；无热重载上下文（config 未落盘
        # 或嵌入式）时不注入，命令回 501，不自行写配置文件。
        # bindings.list / create / remove 装配（M9.5 扩展）：与 providers writer
        # 同一份 ReloadManager 通道；绑定规则随 reload 热换（build_rules），
        # 无热重载上下文时不注入，命令回 501。
        private def wire_bindings_writer : Nil
          manager = @reload_manager
          return if manager.nil?
          path = @config_path
          return if path.empty?
          @ipc.commands.bindings_writer = ::Sebas::Admin::Service::BindingsWriter.new(
            Path[path],
            ->(text : String) { manager.reload_from_content(text) },
            -> { ::Sebas::Platform::Config::CURRENT.get.bindings },
            -> { ::Sebas::Platform::Config::CURRENT.get.channels },
            -> { ::Sebas::Platform::Config::CURRENT.get.agents }
          )
        end

        private def wire_providers_writer : Nil
          manager = @reload_manager
          return if manager.nil?
          path = @config_path
          return if path.empty?
          @ipc.commands.providers_writer = ::Sebas::Admin::Service::ProvidersWriter.new(
            Path[path],
            ->(text : String) { manager.reload_from_content(text) },
            -> { ::Sebas::Platform::Config::CURRENT.get.providers },
            -> { ::Sebas::Platform::Config::CURRENT.get.agents },
            @vault
          )
        end

        # tools.list 只读视图装配（M9.3-WP2 #715）：IPC/HTTP 共用同一实例；
        # 装配参数与 turn 期 Face 同源（渠道表 / 协作面 / 技能根 / 配置热值）。
        private def wire_tools_view : Nil
          @ipc.commands.tools_view = ::Sebas::Admin::Service::ToolsView.new(
            @channels, @collaboration_messenger, @skills_root)
        end

        # skills.list / skills.view 只读视图装配（M9.3-WP3 #716）：技能库根与
        # agent 侧 Face 同源，避免管理面看到另一份目录。显式 `use_default_skills_root`
        # 之外 `skills_root` 可能为 nil 时保持未注入（命令回 501），不猜路径。
        private def wire_skills_view : Nil
          root = @skills_root
          return if root.nil?
          @ipc.commands.skills_view = ::Sebas::Admin::Service::SkillsView.new(root)
        end

        # runs 查询视图装配（M9.2-WP4 #711）：IPC/HTTP 共用同一实例，生产
        # runs.list 不再恒空；账本与其它管理面同源。
        private def wire_runs_view : Nil
          view = ::Sebas::Orchestration::RunsView.new(@store, Orchestration::Ledger.new(@store))
          @ipc.runs_view = view
          @http.runs_view = view
        end

        # recoveries 只读投影装配（M10-WP2 #830）：IPC/HTTP 共用同一实例，
        # runs_view 同款双入口。
        private def wire_recoveries_view : Nil
          view = ::Sebas::Orchestration::RecoveriesView.new(@store)
          @ipc.recoveries_view = view
          @http.recoveries_view = view
        end

        # 恢复派发器（M10-WP3 #831）：getter 供诊断/后续写命令面取用。
        getter recovery_dispatcher : ::Sebas::Orchestration::RecoveryDispatcher? = nil

        # 恢复写服务（M10-WP4 #832）：recoveries.resume/retry/skip/cancel 语义。
        getter recovery_writer : ::Sebas::Admin::Service::RecoveryWriteService? = nil

        # 恢复派发器装配（M10-WP3 #831）：Engine 失败路径挂钩（失败审计落定后
        # 建/刷新恢复记录）与到期扫描共用一份实例及其 ledger；TriggerManager
        # cron 循环消费 dispatch_due。M10-WP4 #832 扩：通知器（四类迁移通知，
        # 同因去重；投递走来源会话出站三元组——message.send 语义直发 adapter）
        # 与恢复写服务一并装配，IPC/HTTP 双入口共用。
        private def wire_recovery_dispatcher(engine : ::Sebas::Orchestration::Engine) : ::Sebas::Orchestration::RecoveryDispatcher
          unless ledger = engine.ledger
            raise Store::StoreError.new("recovery dispatcher requires engine ledger（gateway 构造 Engine 时传入）")
          end
          # 通知投递：来源会话五段键解析出站三元组，直发 adapter（幂等键含
          # recovery_id+reason；engine/orchestration 内部会话无外部收件人 →
          # notifier 内仅账本留痕）
          deliver = ->(notice : ::Sebas::Orchestration::RecoveryNotifier::Notice) do
            target = notice.ctx_session.try(&.split(":"))
            if target && target.size >= 5 && (adapter = @channels.resolve(target[3], target[2]))
              adapter.send(target[4...].join(":"),
                "恢复通知 [#{notice.reason}] #{notice.original_run_id}: #{notice.message}",
                idempotency_key: "recovery-notify:#{notice.recovery_id}:#{notice.reason}")
            else
              ::Sebas::Channels::SendResult.error("no outbound target/adapter")
            end
          end
          notifier = ::Sebas::Orchestration::RecoveryNotifier.new(@store, ledger, deliver)
          # replan provider 复用池内默认 agent（solo 唯一 agent，非 solo main）实例（只读查找，不触发工厂——
          # provider 装配次数不受影响）；池未命中 → 无重计划，恢复按确定性
          # 路径继续。池随热换 replace，建议始终用当前密钥。
          replan_provider = @providers.provider_for(@config.default_agent_id)
          dispatcher = ::Sebas::Orchestration::RecoveryDispatcher.new(@store, engine, ledger,
            notifier: notifier, registry: @tools_registry, replan_provider: replan_provider)
          @recovery_dispatcher = dispatcher
          engine.on_action_failed = ->(wf : ::Sebas::Orchestration::DSL::Workflow, run_id : String, action : ::Sebas::Orchestration::DSL::Action, result : ::Sebas::Tools::ToolResult) do
            dispatcher.on_action_failed(wf, run_id, action, result)
          end
          report_delivery = ::Sebas::Orchestration::ReportDelivery.new(@store, @executor, ledger)
          engine.on_run_terminal = ->(wf : ::Sebas::Orchestration::DSL::Workflow, run_id : String, ctx_session : String, status : String, failed_action : String?, error : String?) do
            report_delivery.on_run_terminal(wf, run_id, ctx_session, status, failed_action, error)
          end
          wire_run_end_compaction(engine)
          writer = ::Sebas::Admin::Service::RecoveryWriteService.new(@store, engine, dispatcher, ledger)
          @recovery_writer = writer
          @ipc.commands.recovery_writer = writer
          dispatcher
        end

        # run 终态封口装配（M11.7-WP2 #1213）：挂 Engine 终态单一出口的
        # 第二个回调，排在回执挂钩之后；nil 语义由 Engine 保持（不接 = 现状）。
        # 回调内取已提交的 @config 快照做适用判定（与 Engine config_provider 同源，
        # 不读候选期提前替换的 CURRENT），runner/compactor 经 @idle_sealer 取当前装配。
        private def wire_run_end_compaction(engine : ::Sebas::Orchestration::Engine) : Nil
          engine.on_run_terminal_seal = ->(wf : ::Sebas::Orchestration::DSL::Workflow, run_id : String, ctx_session : String, status : String, _failed_action : String?, _error : String?) do
            evaluate_run_end_compaction(wf, run_id, ctx_session, status)
            nil
          end
        end

        # 每次评估记一条日志（run id、会话键、结果、段 id），不落正文；
        # 适用判定、压缩器、存储层任一步抛错只记 warn，段保持 open、不重试。
        private def evaluate_run_end_compaction(workflow : ::Sebas::Orchestration::DSL::Workflow,
                                                run_id : String, ctx_session : String, status : String) : Nil
          result = "failed"
          segment_id : String? = nil
          begin
            config = @config
            if ::Sebas::Orchestration::RunEndCompaction.applicable?(workflow, ctx_session, config)
              settings = ::Sebas::Sessions::Compaction::Settings.resolve(
                config, ::Sebas::Orchestration::RunEndCompaction.agent_id(workflow, config))
              sealer = ::Sebas::Sessions::Compaction::RunTerminalSealer.new(@store, @lifecycle_store)
              outcome = sealer.seal(ctx_session, settings.min_tokens,
                @idle_sealer.try(&.runner), @idle_sealer.try(&.compactor))
              result = outcome.outcome
              segment_id = outcome.segment_id
            else
              result = "not_applicable"
            end
          rescue ex : ::Exception
            Log.warn(exception: ex) do
              "run-end compaction evaluated run=#{run_id} session=#{ctx_session} status=#{status} " \
              "result=failed segment=#{segment_id || "none"}"
            end
            return
          end
          Log.info do
            "run-end compaction evaluated run=#{run_id} session=#{ctx_session} status=#{status} " \
            "result=#{result} segment=#{segment_id || "none"}"
          end
        end

        # runs.replay 装配（M9.2-WP4 #711）：语义在 RunReplayWriter（前置校验 +
        # attempt 计数 + 账本两事件），执行复用 Engine#replay。
        private def wire_run_replay : Nil
          ledger = Orchestration::Ledger.new(@store)
          @ipc.commands.run_replay_writer = ::Sebas::Admin::Service::RunReplayWriter.new(
            @store, @engine,
            ->(task_id : String, event : String, payload : String) { ledger.append(task_id, event, payload) }
          )
        end

        # workflow 写命令装配（M9.2-WP2 #709）：全量重载器 + 四写命令共用一份
        # 语义（parse/validate → tmp+fsync → rename → reload）。agent 白名单取
        # Config::CURRENT（热更新后立即可见），不冻结构造期快照。
        private def wire_workflow_writer : Nil
          workflows_dir = @data_dir / "workflows"
          config_getter = -> { ::Sebas::Platform::Config::CURRENT.get }
          agent_ids = -> { config_getter.call.agents.keys }
          account_ids = ->(channel : String) { config_getter.call.channels.account_ids(channel) }
          reloader = Orchestration::WorkflowReloader.new(
            @engine, @triggers, workflows_dir, agent_ids, account_ids)
          reloader.prime_revisions
          ledger = Orchestration::Ledger.new(@store)
          writer = ::Sebas::Admin::Service::WorkflowWriter.new(
            @store, workflows_dir, -> { report = reloader.reload; after_workflow_reload; report },
            ->(id : String) { reloader.registered?(id) }, agent_ids, account_ids,
            ->(task_id : String, event : String, payload : String) { ledger.append(task_id, event, payload) }
          )
          @ipc.commands.workflow_writer = writer
        end

        # runs.cancel 装配（M9.2-WP3 #710）：与引擎共享同一份取消标记实例，
        # 命令登记后由执行循环在动作边界消费；账本复用配置面同一入口。
        private def wire_run_cancel : Nil
          ledger = Orchestration::Ledger.new(@store)
          @ipc.commands.run_cancel_writer = ::Sebas::Admin::Service::RunCancelWriter.new(
            @store, @engine.cancellations,
            ->(task_id : String, event : String, payload : String) { ledger.append(task_id, event, payload) }
          )
        end

        # HTTP hook_handler 接线（gateway 构造调用）：回执转 (code, body)
        def wire_hook_handler : Nil
          metrics = ::Sebas::Admin::HTTP::HookMetrics.new
          @hook_metrics = metrics
          @ipc.commands.hook_metrics = metrics
          @http.hook_metrics = metrics
          sync_hook_observability
          @http.hook_policy_resolver = ->(name : String) { hook_policy_for(name) }
          @http.hook_verifier = ->(name : String, policy : ::Sebas::Admin::HTTP::HookPolicy, timestamp : String, signature : String, body : String) do
            verify_hook_hmac(name, policy, timestamp, signature, body)
          end
          @http.hook_audit = ->(name : String, reason : String, status : Int32) do
            audit_hook_rejection(name, reason, status)
          end
          @http.hook_handler = ->(name : String, payload : String, key : String?) do
            receipt = handle_hook_submission(name, payload, key)
            {receipt.code, receipt.body}
          end
        end

        # M12.2-WP3 #1028：工作流装载/重载后按当前引擎注册表重建 per-hook
        # 限流桶（旧桶清零）并刷新 mode/rate_limit；counters 保留。
        def sync_hook_observability : Nil
          metrics = @hook_metrics
          return unless metrics
          metrics.configure(hook_descriptors)
        end

        # 非回环 bind 且存在 effective mode=none 的已装载 webhook 时启动/重载
        # 各记一条 warn（含 bind、hook 数与名单），不阻断启动/重载。
        def warn_hook_exposure : Nil
          bind = @http.bind
          return if ::Sebas::Admin::HTTP::HookMetrics.loopback_bind?(bind)
          names = exposed_hook_names
          return if names.empty?
          Log.warn do
            "webhook exposure warning: non-loopback bind=#{bind} hook_count=#{names.size} " \
            "hooks=#{names.join(",")} effective_mode=none"
          end
        end

        # 每请求从当前引擎注册表取一次策略快照（M12.2-WP2 #1027）：workflow
        # 装载/热重载后下一次请求即生效，不读启动快照。
        private def hook_policy_for(name : String) : ::Sebas::Admin::HTTP::HookPolicy?
          workflow = hook_workflow(name)
          return unless workflow
          security = workflow.trigger.security
          if security
            ::Sebas::Admin::HTTP::HookPolicy.new(
              security.mode, security.effective_timestamp_tolerance_seconds, true)
          else
            ::Sebas::Admin::HTTP::HookPolicy.new(
              "none", ::Sebas::Orchestration::DSL::DEFAULT_TIMESTAMP_TOLERANCE_SECONDS, false)
          end
        end

        # hmac 验签（M12.2-WP2 #1027）：每次读 vault 当前值（HookSecretStore#current
        # → reload!+get 锁内串行）；读取异常/缺失 fail-closed 归 secret_unavailable；
        # 时间窗使用本次请求的策略快照容差。
        private def verify_hook_hmac(name : String, policy : ::Sebas::Admin::HTTP::HookPolicy,
                                     timestamp : String, signature : String, body : String) : ::Sebas::Admin::HTTP::HookAuthOutcome
          secret =
            begin
              ::Sebas::Platform::Keys::HookSecretStore.new(@vault).current(name)
            rescue
              nil
            end
          result = ::Sebas::Platform::Keys::HookHmac.verify(
            secret, timestamp, signature, body, policy.timestamp_tolerance_seconds, ::Time.utc.to_unix)
          ::Sebas::Admin::HTTP::HookAuthOutcome.new(result.ok?, result.reason)
        end

        # 审计载体（契约 §4.6）：只含 hook/reason/status，不含请求体/签名/
        # 时间戳原值/凭据/Authorization；控制字符替换防日志注入。
        private def audit_hook_rejection(name : String, reason : String, status : Int32) : Nil
          safe_hook = name.gsub(/[\x00-\x1f\x7f]/, "?")
          Log.warn { "audit: hook ingress rejected hook=#{safe_hook} reason=#{reason} status=#{status}" }
        end

        private def after_workflow_reload : Nil
          sync_hook_observability
          warn_hook_exposure
        end

        private def hook_descriptors : Array(::Sebas::Admin::HTTP::HookDescriptor)
          seen = Set(String).new
          descriptors = [] of ::Sebas::Admin::HTTP::HookDescriptor
          @engine.workflows.values.each do |workflow|
            trigger = workflow.trigger
            next unless trigger.type == "webhook"
            hook = trigger.source
            next if hook.empty? || seen.includes?(hook)
            seen << hook
            security = trigger.security
            mode = security ? security.mode : "none"
            rate_limit = if security
                           ::Sebas::Admin::HTTP::HookRateLimit.new(security.rate_limit.rps, security.rate_limit.burst)
                         end
            descriptors << ::Sebas::Admin::HTTP::HookDescriptor.new(hook, mode, rate_limit)
          end
          descriptors.sort_by(&.hook)
        end

        private def exposed_hook_names : Array(String)
          names = [] of String
          @engine.workflows.values.each do |workflow|
            trigger = workflow.trigger
            next unless trigger.type == "webhook"
            security = trigger.security
            next if security && security.mode != "none"
            hook = trigger.source
            next if hook.empty?
            names << hook unless names.includes?(hook)
          end
          names.sort
        end

        private def hook_security_declared?(name : String) : Bool
          workflow = hook_workflow(name)
          !workflow.try(&.trigger.security).nil?
        end

        # 事件出口接线（M6.5-WP2 #265）：把 store / approvals 的 sink 统一编码成
        # Admin::IPC 事件行（`event.<kind>` + ts + payload），投给 EventTap 的
        # 订阅者（TUI 侧 `events.subscribe` / caps `tui.subscribe`）。
        # 各 sink 只在各自锁外调用本闭包，因此这里不引入跨组件锁序。
        def wire_event_sinks : Nil
          @store.on_transcript_appended = ->(kind : String, payload : Hash(String, JSON::Any)) do
            @ipc.tap.publish(::Sebas::Admin::IPC.event_line(kind, payload))
          end
          @approvals.on_event = ->(kind : String, payload : Hash(String, JSON::Any)) do
            @ipc.tap.publish(::Sebas::Admin::IPC.event_line(kind, payload))
          end
          # workflow.started（概览画布触发器脉冲）：每次真实 run 启动恰一帧；
          # 载荷平铺（workflow/event_id/session），与 transcript.appended 同层。
          @engine.on_run_started = ->(workflow_id : String, event_id : String, session : String) do
            @ipc.tap.publish(::Sebas::Admin::IPC.event_line("workflow.started", {
              "workflow" => JSON::Any.new(workflow_id),
              "event_id" => JSON::Any.new(event_id),
              "session"  => JSON::Any.new(session),
            } of String => JSON::Any))
          end
        end

        # hook 会话键（M9.6-WP3 #738，契约 §5–§6）：五段形状
        # `agent:<owner>:hooks:webhook:<name>` 不变；派生规则单点在 RunSession.hook。
        def self.hook_session_key(name : String, agent : String? = nil,
                                  default_agent : String = "main", force_default : Bool = false) : String
          ::Sebas::Orchestration::RunSession.hook(name, agent, default_agent, force_default)
        end

        private def hook_session_key(name : String, agent : String? = nil,
                                     default_agent : String = "main", force_default : Bool = false) : String
          GatewayHooks.hook_session_key(name, agent, default_agent, force_default)
        end

        # /hooks/<name> 提交（任务书范围①③）：查 workflow（未知 fail-closed
        # 404）→ Idempotency-Key 派生 event_id（缺省服务端一次接收 ID，不宣称
        # 跨重试去重）→ hook 会话持久 admit → 202 + event_id/batch_id 快速
        # 返回（事务与容量检查在回调时间预算内）；容量满 429 可重试明确错误。
        private def handle_hook_submission(name : String, payload : String,
                                           idempotency_key : String?) : HookReceipt
          return HookReceipt.new(503, %({"error": "not_ready"})) unless @admission_open.get
          return HookReceipt.new(404, %({"error": "unknown hook"})) unless @triggers.webhook?(name)
          key = idempotency_key.try(&.strip).presence || "recv-#{::Random::Secure.hex(8)}"
          event_id = "webhook:#{name}:#{key}"
          workflow = hook_workflow(name)
          config = @config
          session_key = hook_session_key(name, workflow.try(&.agent), config.default_agent_id, config.solo?)
          snapshot = Sessions::Scheduling::Policy.resolve_workflow(workflow.try(&.batch))
          envelope = Sessions::Scheduling::InputEnvelope.new(
            event_id, session_key, "webhook", "hooks", 0, ::Time.utc.to_rfc3339, nil,
            Bus::InboundMessage.new(event_id, "hooks", "webhook", name, payload).to_json,
            snapshot
          )
          receipt = scheduling.admit(envelope)
          # touch 失败不改 admission 结果（事件已受理；仅元数据缺失）
          if receipt.status == "accepted"
            @hook_metrics.try(&.increment(name, "accepted"))
            begin
              agent = workflow ? ::Sebas::Orchestration::RunSession.agent_id(workflow, config) : config.default_agent_id
              @lifecycle_store.touch(session_key, agent, "user")
            rescue ex
              Log.warn(exception: ex) { "hooks lifecycle touch failed (event=#{event_id})" }
            end
          elsif receipt.status == "duplicate"
            @hook_metrics.try(&.increment(name, "duplicate"))
          end
          Log.info { "hook admitted (hook=#{name} event=#{event_id} status=#{receipt.status} batch=#{receipt.batch_id})" }
          case receipt.status
          when "accepted", "duplicate"
            HookReceipt.new(202, {event_id: event_id, batch_id: receipt.batch_id,
                                  status: receipt.status}.to_json)
          else
            # 容量满：可重试明确错误（fail-closed 不排队）
            @hook_metrics.try(&.increment(name, "capacity_exceeded"))
            audit_hook_rejection(name, "capacity_exceeded", 429) if hook_security_declared?(name)
            HookReceipt.new(429, {event_id: event_id, error: "capacity exceeded",
                                  retryable: true}.to_json)
          end
        end

        # hooks 会话批次执行（run_batch_job 分流，任务书范围④）：确定性
        # workflow 默认逐事件一 run；显式 batch 配置合成一个 run——payload
        # 记录 batch_id 与全部 event IDs（batch→run→events 完整审计）。
        # 返回失败 event_ids（batch_done 收敛口径与聊天路径一致）。
        # ameba:disable Metrics/CyclomaticComplexity — 批量执行直译（预算拆/等终态/逐事件降级）
        private def run_hooks_batch(session_key : String, batch_id : String,
                                    inputs : Array(::Sebas::Platform::Store::Store::SessionInputRow)) : Array(String)
          name = session_key.split(":", 5)[4]? || ""
          workflow = hook_workflow(name)
          failed = [] of String
          unless workflow
            Log.error { "hooks batch without workflow (hook=#{name} batch=#{batch_id})" }
            return inputs.map(&.event_id)
          end
          if workflow.batch # 显式批量：一个 run 收整批
            event_ids = inputs.map(&.event_id)
            head = event_ids.first
            started = @engine.start(workflow, head, batch_id, event_ids, ctx_session: session_key) != nil
            run_ok = false
            if started
              # 等待 run 终态再收敛批次（同会话同时只允许一个活动批次——
              # engine.start spawn 即返回，提前 batch_done 会并行派发下一批，
              # CodeRabbit aD5o）；上限 30 分钟，超时保守判失败不伪报成功
              run_id = "run:#{workflow.id}:#{head}"
              deadline = Time.instant + 30.minutes
              loop do
                status = begin
                  @store.task(run_id).status
                rescue
                  nil
                end
                run_ok = status == "done"
                break if ["done", "failed"].includes?(status) || Time.instant > deadline
                sleep 200.milliseconds
              end
            end
            event_ids.each do |eid|
              @store.record_intent(eid, "message", inputs.find(&.event_id.==(eid)).try(&.payload) || "")
              @store.finish_intent(eid, run_ok ? "done" : "failed")
              failed << eid unless run_ok
            end
            return failed
          end
          # 默认逐事件：一事件一 run（run_id 含 event_id，record_intent 幂等防重跑）
          inputs.each do |input|
            msg = message_from_payload(input.payload)
            @store.record_intent(msg.event_id, "message", input.payload)
            ok = @triggers.fire_webhook(name, msg.content, msg.event_id, ctx_session: session_key)
            @store.finish_intent(msg.event_id, ok ? "done" : "failed")
            failed << msg.event_id unless ok
            Log.info { "hook event fired (hook=#{name} event=#{msg.event_id} ok=#{ok})" }
          end
          failed
        end

        private def hook_workflow(name : String) : ::Sebas::Orchestration::DSL::Workflow?
          @engine.workflows.values.find do |workflow|
            workflow.trigger.type == "webhook" && workflow.trigger.source == name
          end
        end
      end
    end
  end
end
