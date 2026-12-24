require "json"
require "../../routing/binding"
require "../config/loader"
require "../config/reload"
require "../keys/vault"
require "../keys/win_credential_manager"
require "../supervisor/supervisor"
require "./gateway_secrets"
require "./gateway_mcp_face"
require "./gateway_channel_credentials"
require "./gateway_telegram"
require "./gateway_messengers"
require "./topic_prefix"
require "../../channels/email/adapter"
require "../../admin/http/server"
require "../bus/bus"
require "../store/store"
require "../../agents/pool"
require "../../agents/agents"
require "../../agents/reception/reception"
require "../../sessions/lifecycle/lifecycle"
require "../../sessions/compaction/compactor"
require "../../sessions/compaction/llm_compactor"
require "../../sessions/compaction/idle_sealer"
require "./gateway_topic"
require "./gateway_accounts_admin"
require "../../channels/registry"
require "../../providers/providers"
require "../../providers/pool"
require "../../providers/fake_provider"
require "../../providers/tool_call_parser"
require "../../sessions/scheduling/scheduler"
require "../../sessions/scheduling/registry"
require "../../sessions/scheduling/recovery"
require "../../sessions/scheduling/steer"
require "../../agents/runtime"
require "./gateway_dispatch"
require "./gateway_memory"
require "./gateway_steer"
require "./gateway_control"
require "./gateway_commands"
require "./gateway_tui"
require "./gateway_hooks"
require "./gateway_reload"
require "./gateway_plugins"
require "./gateway_scheduling_admin"
require "./gateway_admin_faces"
require "./gateway_collaboration"
require "../../tools/executor"
require "../../tools/face"
require "../../orchestration/approvals/approvals"
require "../../orchestration/fork/fork_manager"
require "../../orchestration/fork/expectations"
require "../../tools/fork_tool"
require "../../orchestration/fork/executor"
require "../../orchestration/fork/capability"
require "../../orchestration/fork/join_writer"
require "../../orchestration/fork/snapshot_builder"
require "../../orchestration/engine"
require "../../orchestration/triggers/triggers"
require "../../orchestration/collaboration/collaboration"
require "../../admin/ipc/server"
require "../../log"

# Gateway（M0-WP8 装配）：单常驻进程组装全链路——
# config → store(recover!) → 调度恢复 → bus → 渠道适配器 → 调度权威 → agent 池 → 工具执行器 → IPC 管理面。
# 消息处理 = 效应三明治：intent 落库 → task+checkpoint → provider turn → 发信（幂等键）→ 落库。
# 调度链路（WP2）：Adapter → Router（admission 前解析）→ Scheduler.admit（SQLite 事务成功才接受）
# → queue seal → SessionWorker dispatch → 完成回调收敛批次（session-input-scheduling.md §7）。
module Sebas
  module Platform
    module CLI
      class Gateway
        include GatewayDispatch
        include GatewayWebFace
        include GatewaySkills      # 技能库装配（M7.4-WP1 #447）
        include GatewaySkillReview # 后台技能沉淀 review（#446）
        include GatewayMemory      # HISTORY 追加与每日笔记索引（#958）
        include GatewayTelegram
        include GatewayMessengers # 企微/飞书装配（M4x-Setup-前置B #561）
        include GatewaySteer
        include GatewayControl
        include GatewayCommands
        include GatewayTui
        include GatewayHooks
        include GatewaySchedulingAdmin
        include GatewaySecrets
        include GatewayChannelCredentials # 渠道凭据引用解析（M4x-Setup-WP4 #560）
        include GatewayCollaboration
        include GatewayReload
        include GatewayPlugins
        include GatewayTopic
        include GatewayAccountsAdmin # 账号管理面（M8.2-WP1 #143）
        Log = Sebas::Log.for("gateway")
        getter config : Config::Config
        getter store : Store::Store
        getter bus : Bus::Bus
        getter pool : Agents::Pool
        getter channels : Channels::Registry
        getter providers : Providers::Pool
        getter ipc : Admin::IPC::Server
        getter rules : Array(Routing::BindingRule)
        getter supervisor : Supervisor::Supervisor
        getter reload_manager : Config::ReloadManager?
        getter http : Admin::HTTP::Server
        getter scheduling : Sessions::Scheduling::Registry
        # orchestration/agents 装配面（M4.1-WP1，Q4：全线前置首包）。
        getter agent_registry : ::Sebas::Agents::AgentRegistry
        getter approvals : ::Sebas::Orchestration::Approvals::Center
        getter fork_manager : ::Sebas::Orchestration::Fork::ForkManager
        getter join_writer : ::Sebas::Orchestration::Fork::JoinWriter
        getter steer_registry : Sessions::Scheduling::TurnRegistry
        getter engine : Orchestration::Engine
        getter triggers : Orchestration::TriggerManager
        @steer_dispatch_ready = Atomic(Bool).new(false) # 恢复重放完成后才允许派发（QWvO）
        getter steer_center : Sessions::Scheduling::SteerCenter
        # 协作 messenger（#185 WP1）：装配失败保持 nil——message_agent 不入工具面
        @collaboration_messenger : ::Sebas::Orchestration::Collaboration::Messenger? = nil
        # 池内批次执行体（run_batch_job）：装配完成后回填——断开 initialize 静态图里
        # pool handler ↔ scheduling registry 的循环引用
        @batch_job_handler : Proc(Agents::Job, Nil)? = nil
        @stopping_scan = Atomic(Bool).new(false)

        def initialize(@config : Config::Config, data_dir : String | Path, config_path : String = "",
                       resilient_providers : Bool = false, env_file : String? = nil,
                       env_overlay : Config::Env::Overlay? = nil,
                       &original_factory : Config::AgentConfig, String? -> Providers::Provider)
          @config_path = config_path
          @data_dir = Path[data_dir]
          @skills_root = resolve_skills_root # 技能库根（M7.4-WP1 #447）：见 GatewayDispatch#resolve_skills_root
          @store = Store::Store.new(@data_dir / "sebas.db")
          @lifecycle_store = Sessions::Lifecycle::Store.new(@store, @data_dir)
          @vault = Keys::EncryptedFileVault.open(@data_dir / "secrets.vault", platform_keyring)
          # #223：清掉历史占位符密钥（loader 已拒启，旧密文仍在）
          purge_placeholder_secrets
          migrate_secrets(@config) # secrets 收敛 + 渠道凭据引用解析（§5.3、#560）
          @provider_factory = wire_secret_factory(original_factory, resilient_providers)
          @bus = Bus::Bus.new
          @channels = Channels::Registry.new
          @providers = Providers::Pool.new
          @tools_registry = Tools.default_registry(@channels)
          @executor = Tools::Executor.new(@tools_registry, @channels)
          wire_plugins(@config)            # 插件面装配（M3-WP4）：先于 pool/agent 工具面构建
          wire_hook_faces; wire_compaction # hook 门面+归档压缩接线（M3-WP5 #17）
          @rules = build_rules(config)
          @pool = build_pool
          @scheduling = Sessions::Scheduling::Registry.new(@store)
          scheduling.dispatch_handler = ->(session_key : String, payload : String) { @pool.enqueue(session_key, payload) }
          @batch_job_handler = ->(job : Agents::Job) { run_batch_job(job) }
          # debounce seal 扫描定时器（#5 WP3）
          spawn(name: "sebas-schedule-seal-scanner") do
            loop do
              sleep 100.milliseconds
              break if @stopping_scan.get
              begin
                @scheduling.seal_due
              rescue ex
                # 单次扫描异常（瞬时 SQLite 故障等）不停摆扫描协程：
                # idle/max_wait 桶仍需后续 tick 收口（CodeRabbit）
                Log.error(exception: ex) { "seal scan failed, next tick continues" }
              end
            end
          end
          # busy steer 中心（M4.5-WP4）：100ms 协程粒度（同 seal 扫描）
          @steer_registry = Sessions::Scheduling::TurnRegistry.new
          @steer_center = Sessions::Scheduling::SteerCenter.new(@store, @steer_registry,
            ->(session : String) { steering_policy(session) })
          spawn_steer_scanners # 过期扫描 + outbox 派发（M4.5-WP6 抽出）
          Config::CURRENT.set(config)
          @supervisor = Supervisor::Supervisor.new(@bus)
          @reload_manager = Config::ReloadManager.new(config_path, env_file: env_file, env_overlay: env_overlay) { |config| apply_config(config) }
          # Approvals::Center 生产装配（M4.2-WP3）：先于 IPC 构造——IPC
          # approvals.approve/deny/pending 命令直接引用；规则链（hardline >
          # off > 无人值守 deny > memo > 超时 deny > 等待人工）现成。
          @approvals = Orchestration::Approvals::Center.new(@store)
          # IPC host 固定回环（#153 复审）：不继承 http.bind——bind: 0.0.0.0
          # 会撞 IPC 回环白名单令 gateway 启动失败；IPC 明文 TCP 只应本机可达。
          @ipc = Admin::IPC::Server.new(@store, @data_dir,
            host: "127.0.0.1",
            port: @config.gateway.ipc.port, &->trigger_reload)
          @ipc.approvals_center = @approvals
          @ipc.mcp_executor = @executor
          @ipc.fork_handler = ->(payload : JSON::Any) { handle_fork_command(payload) }; @ipc.mcp_tool_lister = -> { @tools_registry.names }
          wire_steer_handler
          http_cfg = @config.gateway.http
          @http = Admin::HTTP::Server.new(@channels, @ipc.tap,
            http_cfg.try(&.bind) || "127.0.0.1", http_cfg.try(&.port) || 18790,
            http_cfg.try(&.auth) || "token", ENV["SEBAS_HTTP_TOKEN"]?,
            lifecycle: @lifecycle_store,
            &->trigger_reload)
          wire_admin_faces # 承诺与提醒 / 受控投影管理面（M5.3-WP2 #74、M7.1-WP2 #89）
          GatewayMcpFace.mount(@http, @config.mcp.server, @tools_registry, @store, @vault, @executor)
          @store.recover!
          Sessions::Scheduling::Recovery.recover_stale(@store)
          @steer_center.recover_unconfirmed
          @agent_registry = Agents::AgentRegistry.new(@data_dir / "agents"); @template_library = Agents::TemplateLibrary.new(@data_dir / "templates", @data_dir / "agents"); start_memory_notes # M10.5-WP2 #917；#958 启动回填 + 每日笔记 watch
          # agent 间消息装配（#185 WP1）：registry/store 就绪后接线，工具面由
          # `Tools::Face#build` 按 agent.tools.allow 统一裁剪（#714）
          @collaboration_messenger = build_collaboration_messenger
          fork_factory = -> do # workflow 触发子系统（M4.5-WP5/WP6，装载在 hooks）
 cfg = Config::CURRENT.get.agents["main"]?
          raise Store::StoreError.new("engine fork factory: no main agent") unless cfg
          @provider_factory.call(cfg, nil)           end
          # ledger 装配（M5.1-WP4：每次评估与动作同账本，§7.4 全记入口径）
          @engine = Orchestration::Engine.new(@store, @executor, "engine", Orchestration::Ledger.new(@store), fork_factory,
            lifecycle: @lifecycle_store)                 # M6.7-WP1b #505：DSL fork 也写 fork_child 会话行
          @engine.hook_bus = @hook_bus                   # task 域 hook 注入（M3-WP5，#17）
          dispatcher = wire_recovery_dispatcher(@engine) # 恢复派发器（M10-WP3 #831，gateway_hooks.cr）
          @triggers = Orchestration::TriggerManager.new(@engine, @bus, recovery: dispatcher)
          load_workflows(@engine)
          wire_workflows_list                                                                                                                          # M9.2-WP3 #710：runs.cancel 命令面在 hooks 内一并装配
          @ipc.lifecycle_store = @lifecycle_store; @ipc.template_registry = @agent_registry                                                            # 管理面注入（M4.4-WP4）
          @ipc.template_library = @template_library; @ipc.tui_handler = ->(type : String, payload : ::JSON::Any) { handle_tui_command(type, payload) } # TUI 本地渠道（M6.5-WP4 #267）
          @http.lifecycle = @lifecycle_store; @http.templates = @agent_registry; @http.steer_center = @steer_center; @http.template_library = @template_library
          wire_hook_handler; wire_scheduling_admin; wire_agent_admin # #429 agent 写命令装配
          wire_accounts_service                                      # #846 账号命令服务（IPC 与 HTTP 经 Commands 共用一份语义）
          wire_event_sinks                                           # M6.5-WP2 #265：transcript.appended / approval.* 事件出口
          @fork_manager = Orchestration::Fork::ForkManager.new(@store, @agent_registry, @providers, @approvals)
          @join_writer = Orchestration::Fork::JoinWriter.new(@store) # fork/join 装配
          spawn_adapters
        end

        def run : Nil
          @ipc.listen
          @http.listen
          @supervisor.start_all
          replay_unfinished               # 崩溃恢复重放先于调度启动（同会话不出现双 turn）
          @engine.resume_interrupted      # 中断 workflow run 续跑（aD57；需 workflows 注册表已载）
          scheduling.recover_dispatch     # 持久待发批次重派（§5.2：sealed/queued 重新入队）
          confirm_telegram_after_recovery # M3-WP8：replay 后统一补确认 telegram dispatched（窗口 C）
          @steer_dispatch_ready.set(true) # 恢复完成后启用 queued steer 派发（QWvO）
          fire_gateway_start              # gateway.start hook（M3-WP5，#17）
          # TUI pending 重放必须先于 bus 消费（M6.5-WP4 #267）：先按创建顺序把
          # 崩溃前未终态的提交重投进 bus，再由 session_inputs.event_id 唯一约束去重
          replay_pending_tui_submissions
          @triggers.start; consume_bus                                                                                # cron 扫描循环（#952 此前无调用点）+ 总线消费（event/account 触发内联 dispatch_event）
          @idle_sealer.try(&.start); start_calendar_sync; @memory_consolidator.try(&.start); start_transcript_indexer # M4x-TopicSeg-WP2 #540 闲置封口扫描；只读镜像同步循环；#959 巩固扫描；#972 会话全文索引
          if @config_path.empty?
            Log.info { "gateway running (data_dir=#{@data_dir}; config reload disabled: no config path)" }
          else
            manager = @reload_manager
            return unless manager
            manager.start_watching
            Log.info { "gateway running (data_dir=#{@data_dir})" }
          end
        end

        def shutdown : Nil
          fire_gateway_stop; @stopping_scan.set(true) # gateway.stop hook（M3-WP5 #17）+ 扫描协程先退（CodeRabbit）
          @reload_manager.try(&.stop_watching)
          @http.close
          @supervisor.stop_all
          scheduling.shutdown                                                                                     # 停止派发；collecting 批保守封存（§5.2 shutdown 口径）
          @triggers.stop                                                                                          # cron 扫描循环先停（#952）：≤1s 后退出，不与下方 store.close 竞争
          @idle_sealer.try(&.stop); stop_calendar_sync; @memory_consolidator.try(&.stop); stop_transcript_indexer # M4x-TopicSeg-WP2 #540 退出前停扫；镜像同步在途轮跑完即退；#959 停巩固；#972 停索引
          @pool.shutdown; stop_memory_notes
          @bus.close
          @ipc.close
          @store.close
        end

        # 处理一条入站消息（效应三明治 + 幂等三件套；spec 可直接调用）。
        # admitted_session：批次派发路径传入 admission 时确定的会话键——路由不再
        # 重解析（binding 热换不改在途批次归属），turn 在被调度的会话下执行。
        def process_message(message : Bus::InboundMessage, replay : Bool = false, admitted_session : String? = nil) : Nil
          # 重放（崩溃恢复）跳过 intent 排重：已存在 intent 继续 dispatch（send 幂等键防重复投递）
          intent_new = replay || @store.record_intent(message.event_id, "message", message.to_json)
          confirm_telegram_consumer(message) # M3-WP8 §4.2：消费者确认（含已有 intent 分支，防永卡 dispatched=false）
          return unless intent_new
          @store.finish_intent(message.event_id, "dispatched")
          # message.received（M3-WP5，#17 §12.11）：渠道验真/鉴权/**去重**并解析
          # 完成后、路由前 observe（M3-WP5 review：持久去重拒绝的重复投递不再
          # 进 hook 派发路径；只读，失败不阻断接收——HookBus 异步隔离）
          observe_message_received(message) # message.received hook（M3-WP5 #17）
          if admitted_session
            # 调度派发路径：agent_id 取自五段键 agent 段（Agents.session_key 格式），
            # 会话与序列化归属即 admission 时的路由结果
            agent_name = admitted_session.split(":")[1]? || ""
            session_key = admitted_session
          else
            # Binding 路由（M1-WP1）：most-specific 解析；无匹配 fail-closed 丢弃+审计
            conversation_type = Bus::ConversationTarget.from_message(message).conversation_type
            resolved = Routing::Table.resolve(@rules, message.channel_type, message.account_id, message.peer, conversation_type)
            unless resolved
              Log.warn { "audit: inbound dropped without matching binding (channel=#{message.channel_type} account=#{message.account_id} peer=#{message.peer} conversation_type=#{conversation_type} event=#{message.event_id})" }
              @store.finish_intent(message.event_id, "failed")
              return
            end
            agent_name = resolved
            session_key = Agents.session_key(agent_name, message.account_id, message.channel_type, message.peer)
          end
          agent = Config::CURRENT.get.agents[agent_name]?
          unless agent
            Log.error { "audit: binding targets unknown agent #{agent_name}" }
            @store.finish_intent(message.event_id, "failed")
            return
          end
          # 对话命令先于归档写闸：命令自身的拒绝路径会回显式错误（如归档拒绝），
          # 不能让 reject_archived_write 静默吞掉；只读 /help、/status 照常放行。
          return if handle_command_message(message, session_key)
          # 归档会话写拒绝（M4.4-WP3：归档可查不可写）；A4 只读命令放行
          return if reject_archived_write(message, session_key)
          @store.append_transcript(session_key, "user", message.content, source: Bus::MessageSource.of(message))

          task = turn_task(message, replay) # 重放复用 turn 行（见 gateway_dispatch）
          reply = agent_turn(agent_name, agent, session_key, task_id: task.id, event_id: message.event_id)
          stopped = reply == ::Sebas::Agents::AgentRuntime::STOPPED_TEXT

          send_args = JSON.parse({channel: message.channel_type, account: message.account_id, peer: message.peer, content: reply}.to_json) # 回复显式带来源账号（M10.2-WP2 #876）：缺 account 会取同渠道首个 adapter 串号
          send_result = @executor.run("message.send", send_args,
            Tools::ToolContext.new(session_key, message.account_id, message.event_id, @store))

          if send_result.ok?
            @store.append_transcript(session_key, "agent", reply)
            if stopped
              # /stop 生效的 turn 落 stopped 终态（区别于 done/failed，审计可辨）
              @store.stop_task(task.id, reply)
            else
              @store.complete_task(task.id, reply)
            end
            @store.finish_intent(message.event_id, "done")
          else
            @store.fail_task(task.id, send_result.error)
            # intent 保持 dispatched：重启重放时 send 幂等键防重复投递
          end
        rescue ex : ::Exception
          Log.error(exception: ex) { "message processing failed (event=#{message.event_id})" }
        end

        MAX_TOOL_ROUNDS = 8

        # 闲置封口后台作业（M4x-TopicSeg-WP2 #540）：run 启动 / shutdown 停止
        @idle_sealer : Sessions::Compaction::IdleSealer?

        # ReAct 工具循环 + busy steer：循环本体在 AgentRuntime；本方法负责依赖
        # 组装与 turn 生命周期（lease 注册 → runtime.run → 注销并转 queued 尾批）。
        private def agent_turn(agent_name : String, agent : Config::AgentConfig,
                               session_key : String, task_id : String? = nil,
                               event_id : String = "", collab_hops : Int64? = nil) : String
          # 每 turn 取配置快照纪律（§11.2④）：M0 单配置整根即快照；M1 起 Atomic(Config).get
          history = turn_history(session_key, agent.memory.try(&.window) || 50, agent_name)
          # 工具面单点装配（M9.3-WP1 #714）：依赖注入在 GatewayDispatch#build_tool_face。
          face = build_tool_face(agent_name, agent)
          registry = face.effective
          # 每 turn 共享 Budget（M3-WP5 review，§12.11 预算按 turn 划界）：
          # agent/llm、tool、message 三域 hook 派发绑定同一预算实例，turn 级
          # 累计上限生效；turn 结束随局部变量丢弃
          turn_budget = ::Sebas::Plugins::HookDispatcher::Budget.new
          hook_bus = ::Sebas::Plugins::HookBus.new(@hook_bus.dispatcher,
            budget_factory: -> { turn_budget })
          if send_tool = registry.find("message.send").as?(Tools::MessageSendTool)
            send_tool.hook_bus = hook_bus # 消息域注入（per-turn 实例，M3-WP5 #17）
          end
          executor = Tools::Executor.new(registry, @channels, hook_bus) # 工具域注入（M3-WP5 #17）
          provider = @providers.for_agent(agent_name) { @provider_factory.call(agent, nil) }

          # 工具协议 + 技能索引（M4.3-WP1 / M7.4-WP3 #446）：组装见 turn_system_prompt。
          messages = token_trigger_messages(agent_name, agent, session_key, registry, face.front_desk?,
            history, agent.memory.try(&.window) || 50)

          # steer drain 回调（M4.5-WP4）：固定顺序「工具结果落库 → drain →
          # 下一次模型调用」的轮边界唯一注入点
          drain = ->(session : String, turn_id : String, generation : Int64) do
            @steer_center.drain(session, turn_id, generation)
          end
          # /stop 标记查询（M6.5-WP3 #266）：轮边界读取，标记由 handle_stop_command
          # 经 TurnRegistry.request_stop 写入（协作式中断，不取消在途工具）
          stop_check = ->(session : String, turn_id : String) do
            @steer_registry.stop_requested?(session, turn_id)
          end
          runtime = Agents::AgentRuntime.new(@store, @approvals, drain, stop_check)
          attach_usage_calibration(runtime, messages, agent.model)
          inject_runtime_hooks(runtime, hook_bus) # agent/llm 域 hook（M3-WP5 #17，turn 级 Budget）
          turn_id = "turn:#{event_id}"
          lease = @steer_registry.register(session_key, turn_id)
          turn_ctx = Agents::TurnContext.new(session_key, lease.turn_id, lease.generation)
          reply = begin
            runtime.run(session_key, turn_ctx, provider, executor, messages, task_id, event_id, collab_hops)
          ensure
            @steer_registry.unregister(session_key, turn_id)
            begin
              @steer_center.flush_to_queue(session_key, turn_id) # queued outbox，扫描器接管派发
            rescue ex
              Log.error(exception: ex) { "steer flush failed (turn=#{turn_id})" }
            end
          end
          after_turn_skill_review(session_key, agent_name, agent); after_turn_history(session_key, agent_name, reply) # #446 / #958：异步、失败不改变本轮
          reply
        end

        private def build_pool : Agents::Pool
          Agents::Pool.new(8, 16) do |job|
            handler = @batch_job_handler
            handler.call(job) unless handler.nil? # 装配完成前无 job 进入（dispatch 未接线）
          end
        end
      end
    end
  end
end
