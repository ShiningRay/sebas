# Gateway 调度适配与批次执行（#163，自 gateway.cr 拆分）：
# schedule_input（admission 前置解析）/ run_batch_job（池内批次执行体）/
# message_from_payload（批次输入反序列化）/ consume_bus（总线消费接线）/
# consume_bus（已迁 GatewayFork：IPC fork 触发面见 gateway_fork.cr，#632）。
# 本 module 由 Gateway include，方法直接访问宿主的 @store/@scheduling/@rules/
# @config 实例变量——拆分只改代码组织，不改行为（issue #163 验收②）。
#
# 技能库装配（M7.4-WP1 #447）在 GatewaySkills（gateway_skills.cr）：本文件只调
# turn_system_prompt / fork_skills_text，保持 400 行体量纪律。
require "./gateway_skills"
require "./gateway_fork"         # fork 命令面（#632 拆分）
require "./gateway_workflow_run" # workflows.run 装配面（体量纪律拆分）
require "./gateway_turn"
require "./gateway_web_face"               # web 工具面装配（M7.6-WP4 #484）
require "../../tools/command/command_tool" # 命令工具面（M8.4-WP3 #498）
require "./gateway_inbound_raw"

module Sebas
  module Platform
    module CLI
      module GatewayDispatch
        # fork 命令面（#632 自本 module 拆出）：经传递包含进 Gateway，gateway.cr
        # 因此不必再加一行 include（该文件已顶在 400 行上限）。
        include GatewayFork
        include GatewayWorkflowRun # workflows.run 装配面（转递包含，gateway.cr 已顶在 400 行）
        include GatewayTurn
        include GatewayInboundRaw

        # turn 任务获取：重放时上次 send 失败留下的 turn 行已在库（fail_task＋
        # intent 保持 dispatched 的重试设计），复用原行并置回 running；再 INSERT
        # 同 id 必撞 UNIQUE 约束崩掉重放（2026-12-18 真机实证，同协作路径
        # CodeRabbit 复用口径）。新消息照常建行。
        private def turn_task(message : Bus::InboundMessage, replay : Bool) : ::Sebas::Platform::Store::TaskRow
          task_id = "turn:#{message.event_id}"
          @store.create_task(task_id, "turn", payload: message.to_json) unless replay && @store.task_status?(task_id)
          @store.task(task_id)
        end

        # 技能库根目录覆盖（M7.4-WP1，#447）：默认 nil = 由 GatewaySkills 的
        # resolve_skills_root 按契约解析 `<SEBAS_HOME>/skills/`；显式赋值只用于
        # 测试或绕开 SEBAS_HOME（见 use_default_skills_root）。
        property skills_root : Path? = nil
        # 词法作用域提示：module 内 Log 按定义处解析，看不到 Gateway 类的
        # Log 常量——须显式声明同源 logger，保迁移后 admission/批次/消费日志
        # 仍挂 sebas.gateway 来源（CodeRabbit PRRT_kwDOVzNPQM66vjmM）。
        Log = Sebas::Log.for("gateway")

        # 池内执行：payload 为批次派发 JSON（{batch_id, session_key}）。成员 turn 逐条
        # 执行（queue 模式单成员），全部落库后按 intent 终态收敛批次并派发下一批。
        # 派发权威在 scheduler（每会话同时在途 ≤1），本方法只做执行与完成回调。
        # turn 在 admission 时确定的会话下执行（admitted_session 传入，不重解析路由）：
        # binding 热换不影响在途批次的会话归属，保序与序列化按 admitted session 成立。
        private def run_batch_job(job : Agents::Job) : Nil
          data = JSON.parse(job.payload)
          batch_id = data["batch_id"].as_s
          session_key = data["session_key"].as_s
          failed = [] of String
          if @store.session_batch(batch_id).nil?
            Log.error { "dispatch references missing batch #{batch_id} (session=#{session_key})" }
          elsif session_key.split(":")[2]? == "hooks" # channel 段（五段键第 3 段）
            # webhook 会话批次（M4.5-WP5）：hook 事件不走聊天链（无 binding），
            # 分流到 workflow 执行（逐事件或显式批量合成 run）
            failed = run_hooks_batch(session_key, batch_id, @store.batch_inputs(batch_id))
          elsif session_key.split(":")[3]? == "collaboration" # channel_type 段（五段键第 4 段）
            # 协作会话批次（#186 方案 B）：内部消息显式分支——收方 turn 在协作
            # 会话键下执行，不走 binding 路由与渠道发送
            failed = run_collaboration_batch(session_key, batch_id)
          else
            @store.batch_inputs(batch_id).each do |input|
              process_message(message_from_payload(input.payload), admitted_session: session_key)
              failed << input.event_id if @store.intent_status(input.event_id) != "done"
            end
          end
          scheduling.batch_done(session_key, batch_id, failed)
        rescue ex : JSON::ParseException
          Log.error(exception: ex) { "batch job payload unparsable (payload=#{job.payload[0, 120]})" }
        rescue ex : ::Exception
          # 执行体崩溃不炸 worker：批次 fail-closed 改判 failed（成员 intent 保持
          # dispatched，重启重放兜底），调度继续推进
          Log.error(exception: ex) { "batch job crashed (payload=#{job.payload[0, 120]})" }
          parsed = JSON.parse(job.payload)
          scheduling.batch_crashed(parsed["session_key"].as_s, parsed["batch_id"].as_s)
        end

        # 批次输入反序列化：整记录 from_json（而非逐字段手取）——message_id /
        # team_id / ts / source 等尾置可选字段随调度载荷全程保真；手取会静默
        # 丢掉后来追加的字段（M3-WP7 的 message_id 曾靠逐个补取才保住）。
        # 旧 payload 缺可选键按 nil 读出，行为不变。
        private def message_from_payload(payload : String) : Bus::InboundMessage
          Bus::InboundMessage.from_json(payload)
        end

        # 前台 admission（M4.3-WP3）：复用 Scheduler.admit 同一事务路径——
        # 会话键用前台专用前缀（匿名/临时包装），agent 固定前台配置。
        private def admit_to_front_desk(event : Bus::InboundMessage) : Nil
          event = Bus::InboundSanitize.message(event)
          agent_name = ::Sebas::Agents::Reception::FRONT_DESK_AGENT
          agent = @config.agents[agent_name]?
          return unless agent # 理论不可达（调用方已判）
          session_key = ::Sebas::Agents::Reception.session_key_for(
            event.channel_type, event.account_id, event.peer
          )
          snapshot = Sessions::Scheduling::Policy.resolve_session(@config.gateway.session, agent.session)
          envelope = Sessions::Scheduling::InputEnvelope.new(
            event.event_id, session_key, event.channel_type, event.peer, 0,
            ::Time.utc.to_rfc3339, nil, event.to_json, snapshot
          )
          receipt = scheduling.admit(envelope)
          index_inbound_raw(event, session_key) if receipt.status == "accepted"
          record_admission_rejected_drop(event, session_key) if receipt.status == "rejected"
          begin
            @lifecycle_store.touch(session_key, agent_name, "user") if receipt.status == "accepted"
          rescue ex
            # touch 失败不改 admission 结果（事件已受理可派发；仅元数据缺失）
            Log.warn(exception: ex) { "reception lifecycle touch failed (event=#{event.event_id})" }
          end
          Log.info { "reception admitted (session=#{session_key} event=#{event.event_id} status=#{receipt.status})" } if receipt.status == "accepted"
        end

        # admission 前置解析（契约 §4.2：Router 在 admission 前完成 agent/session 解析；
        # 无 binding 仍 fail-closed 丢弃并审计，不能先占队列）→ Scheduler.admit，
        # SQLite 事务成功才接受；重复投递幂等；容量超限拒绝并计数。
        private def schedule_input(event : Bus::InboundMessage) : Nil
          event = Bus::InboundSanitize.message(event)
          # TUI（M6.5-WP4 #267）：session_key 取提交记录里的冻结值，绝不按热换
          # 后的 binding 重新路由（提案 §3.1）——校验在 tui.input 入 bus 前已完成。
          if event.channel_type == "tui"
            schedule_tui_input(event)
            return
          end
          conversation_type = Bus::ConversationTarget.from_message(event).conversation_type
          # solo 直接返回唯一 agent（显式覆盖群聊与 owner-only 无绑定闸）；非 solo 走原 Binding 表。
          agent_name = Routing::Table.resolve(@config, @rules, event.channel_type, event.account_id, event.peer, conversation_type)
          Log.debug { "route (event=#{event.event_id} channel=#{event.channel_type} account=#{event.account_id} peer=#{event.peer} conversation_type=#{conversation_type}): agent=#{agent_name || "none"}" }
          unless agent_name
            # owner-only 渠道闸（M10.2-WP2 #876，契约 §5.4/§6.4）：无 Binding
            # 的 weixin / qqbot 外部消息只能审计丢弃——不进前台接待 fallback，
            # 不借匿名会话绕过 owner-only（扫码 allowlist 未配好时前台放水）。
            if ::Sebas::Agents::Reception.no_fallback_channel?(event.channel_type)
              Log.warn { "audit: owner-only channel inbound dropped without binding (channel=#{event.channel_type} account=#{event.account_id} peer=#{event.peer} conversation_type=#{conversation_type} event=#{event.event_id})" }
              return
            end
            # 前台接待（M4.3-WP3 §1.1）：配置了前台 agent 时，无 binding 消息
            # 改投前台（匿名/临时会话包装，Session 藏而不删）；原 fail-closed
            # 审计保留——无前台配置时行为与 M0 一致（丢弃 + 审计）。
            if @config.agents[::Sebas::Agents::Reception::FRONT_DESK_AGENT]?
              Log.info { "reception: inbound without binding routed to front desk (channel=#{event.channel_type} peer=#{event.peer} conversation_type=#{conversation_type} event=#{event.event_id})" }
              admit_to_front_desk(event)
              return
            end
            Log.warn { "audit: inbound dropped without matching binding (channel=#{event.channel_type} account=#{event.account_id} peer=#{event.peer} conversation_type=#{conversation_type} event=#{event.event_id})" }
            record_no_binding_drop(event)
            return
          end
          # admission 决策取 @config（apply_config 热换的权威快照）：agent 与
          # gateway.session 同源，避免 CURRENT 未随热更新时策略与 agent 定义分叉
          agent = @config.agents[agent_name]?
          unless agent
            Log.error { "audit: binding targets unknown agent #{agent_name} (event=#{event.event_id})" }
            return
          end
          session_key = Agents.session_key(agent_name, event.account_id, event.channel_type, event.peer)
          # 统一命令入口（M8.6-WP1 #653，A1）：/steer、/stop、/flush、/help 与
          # 未知命令都在 admission 前处理——/flush 不会把自身 admit 进它要 seal
          # 的 collecting 桶，/stop 不排在在途批次之后。
          if dispatch_chat_command(event, session_key, record_intent: true)
            return
          end
          snapshot = Sessions::Scheduling::Policy.resolve_session(@config.gateway.session, agent.session)
          env = Sessions::Scheduling::InputEnvelope.new(
            event.event_id, session_key, event.channel_type, event.peer, 0,
            ::Time.utc.to_rfc3339, nil, event.to_json, snapshot
          )
          receipt = scheduling.admit(env)
          begin
            @lifecycle_store.touch(session_key, agent_name, "user") if receipt.status == "accepted"
          rescue ex
            # touch 失败不改 admission 结果（同上）
            Log.warn(exception: ex) { "lifecycle touch failed (event=#{event.event_id})" }
          end
          case receipt.status
          when "accepted"
            index_inbound_raw(event, session_key)
            Log.info { "admitted (session=#{session_key} event=#{event.event_id} batch=#{receipt.batch_id} position=#{receipt.queue_position})" }
          when "duplicate"
            Log.debug { "duplicate admission (session=#{session_key} event=#{event.event_id})" }
          else
            Log.warn { "admission rejected (session=#{session_key} event=#{event.event_id})" }
            record_admission_rejected_drop(event, session_key)
          end
        end

        private def consume_bus : Nil
          spawn(name: "sebas-bus-consumer") do
            loop do
              event = @bus.receive?
              break if event.nil?
              case event
              when Bus::InboundMessage
                record_channel_event(event.channel_type, event.account_id) # #143 健康「最近 event」
                begin
                  schedule_input(event)
                rescue ex
                  # 单事件 admission 异常（瞬时 SQLite 故障等）不得停摆总线消费：
                  # fail-closed 丢弃并留错（契约 §6），后续事件继续处理
                  Log.error(exception: ex) { "admission failed, event dropped fail-closed (event=#{event.event_id})" }
                end
                begin
                  @triggers.dispatch_event(event) # event 触发内联（#952）：总线单消费者，触发与聊天路由并存
                rescue ex
                  Log.error(exception: ex) { "event trigger dispatch failed, continue (event=#{event.event_id})" }
                end
              when Bus::AccountEvent
                @ipc.tap.publish(Admin::IPC.event_line("account.#{event.kind}", {
                  "account_id" => JSON::Any.new(event.account_id),
                }))
                begin
                  @triggers.dispatch_event(event) # account 触发内联（#952，同上）
                rescue ex
                  Log.error(exception: ex) { "account trigger dispatch failed, continue (event=#{event.event_id})" }
                end
              end
            end
          end
          Log.info { "bus consumer started" }
        end

        private def spawn_adapters : Nil
          if email = @config.channels.email
            email.accounts.each do |account|
              # Q4（M8.8-WP1 #846）：显式缺凭据账号不装配（accounts.create 落盘
              # 即此形态）；凭据补齐并经 enable/rotate 重建后才注册。
              next unless account.credentials_complete?
              adapter = Channels::Email::EmailChannelAdapter.new(account, @bus,
                inbound_raw: @config.inbound_raw, store: @store, data_dir: @data_dir)
              @channels.register(adapter)
              @supervisor.register(adapter)
            end
          end
          # Telegram（M3-WP8）：每账号一条 long-poll fiber；恢复扫描在 LongPoll.run 内
          # Q4（M8.8-WP1 #846；M10.2-WP6 #880 凭据三形态）：enabled=false 或缺
          # bot_token 的显式账号不装配（allow_missing_credentials 落盘即后者）。
          if telegram = @config.channels.telegram
            telegram.accounts.each { |account| register_telegram_adapter(account) if account.enabled? && account.credentials_complete? }
          end
          # TUI（M6.5-WP4 #267；M7.3-WP0 #571 默认装配）：本地渠道，无收信 fiber，
          # 账号固定 local。默认装配不增加暴露面（无网络、无凭据），显式声明
          # channels.tui 仍合法；缺省 agent 由 TuiBindings 解析，不再要求 binding。
          register_tui_adapter
          # 企微/飞书（M4x-Setup-前置B #561）：按账号形态分派；runtime 不支持的
          # 形态显式拒绝并给出可操作提示，不静默跳过（见 gateway_messengers.cr）
          spawn_messenger_channels
        end

        # Telegram 装配（spawn_adapters 与 apply_config 热换共用）：adapter 注册 +
        # 监督体登记。适配器持有 store（轮询状态持久化）；api_base_url 反代由
        # TelegramAccount 携带（缺省官方 api.telegram.org）。
        private def register_telegram_adapter(account : Config::TelegramAccount, start : Bool = false) : Nil
          return unless account.enabled? && account.credentials_complete?
          adapter = Channels::Telegram::TelegramChannelAdapter.new(account, @bus, @store)
          @store.ensure_telegram_account(account.id)
          @channels.register(adapter)
          # start（M10.2-WP2 #876，契约 §7）：热新增显式启动；boot 路径由
          # start_all 统一启动，适配器 start 自守卫（@running.swap）幂等
          @supervisor.register(adapter) == :parked || (start && @supervisor.start_account(adapter))
        end

        # 协作 messenger 装配（#185 WP1）：max_hops 取自 gateway.collaboration。
        # 装配异常不阻断启动——message_agent 隐去（宁缺不可见，不留半接线）。
        # 投递接线（#186 方案 B）：deliver 回调把内部消息送入独立 admission 分支
        # （admit_collaboration）；duplicate 视同受理（同 delivery_id 只消费一次）。
        private def build_collaboration_messenger : ::Sebas::Orchestration::Collaboration::Messenger?
          messenger = ::Sebas::Orchestration::Collaboration::Messenger.new(@agent_registry, @store,
            max_hops: @config.gateway.collaboration.max_hops)
          messenger.deliver = ->(delivery : ::Sebas::Orchestration::Collaboration::Delivery) {
            receipt = admit_collaboration(delivery)
            receipt.status == "accepted" || receipt.status == "duplicate"
          }
          messenger
        rescue ex : ::Exception
          Log.warn(exception: ex) { "collaboration messenger assembly failed; message_agent tool hidden" }
          nil
        end

        # 终答轮收尾：checkpoint（终答轮也计入 phase）+ 返回终答
        private def finish_round(task_id : String?, round : Int32, text : String) : String
          @store.checkpoint(task_id, round) if task_id
          text
        end

        # 工具面单点装配（M9.3-WP1 #714）：`Tools::Face#build` 管顺序与差集，
        # 依赖注入在本方法落地——web 缓存持有者 @web_face 跨 turn 复用、
        # fork 面的 provider 工厂/审批都在 Gateway 手里；front-desk 收窄在 Face 内最后一道。
        private def build_tool_face(agent_name : String, agent : Config::AgentConfig) : Tools::Face
          front_desk = agent_name == ::Sebas::Agents::Reception::FRONT_DESK_AGENT
          mcp_provider = ->(reserved : Set(String)) do
            runtime = @mcp_runtime
            runtime ? runtime.projected_tools(reserved) : [] of Tools::Tool
          end
          face = Tools::Face.build(@channels, @collaboration_messenger, agent, front_desk,
            config: @config, skills_root: @skills_root, web_face: @web_face,
            fork_registrar: ->(registry : Tools::Registry) do
              register_dialog_fork_tool(registry, agent_name, agent)
              nil
            end,
            extra_reserved_names: @plugin_tool_names,
            mcp_tools_provider: mcp_provider)
          @web_face = face.web_face
          face
        end

        # 工具协议提示（M4.3-WP1）：可用工具清单 + fenced JSON 调用格式——
        # 模型据此发起工具调用（新会话无工具知识则循环永不触发）。
        private def tool_protocol_prompt(registry : Tools::Registry) : String
          String.build do |io|
            io << "You can call tools. Available tools:\n"
            io << registry.describe << "\n\n"
            io << "To call a tool, respond with exactly one fenced JSON block:\n"
            io << "```json\n{\"tool\": \"<name>\", \"args\": {<parameters>}}\n```\n"
            io << "The tool result will be provided in the next message. Respond without such a block to give your final answer. Note: string values must not contain ``` sequences.\n"
            io << "Your final answer is delivered automatically to the current conversation (its channel/account/peer source is shown in the message). " \
                  "Do not call message.send to reply to the current conversation; use message.send only for a different peer or account.\n\n"
            io << "Only the tools listed above exist in this session. Do not claim, request, or attempt to call any tool that is not listed " \
                  "(for example, there is no shell/bash/terminal unless it is listed above). When asked about your capabilities, answer strictly from this list. " \
                  "Never use native tool/function calling; use only the fenced JSON protocol described here. " \
                  "If you need a capability that is not listed, say so instead of attempting to call it."
          end
        end

        private def build_rules(config : Config::Config) : Array(Routing::BindingRule)
          config.bindings.map do |b|
            Routing::BindingRule.new(b.channel, b.account || "*", b.peer || "*", b.agent)
          end
        end

        # 重放未完成 intents（崩溃恢复入口，M0-WP8 演练；#49 迁入 dispatch——
        # 与 schedule_input 同为入站消息接线）
        def replay_unfinished : Nil
          @store.unfinished_intents.each do |intent|
            next unless intent.kind == "message"
            begin
              data = JSON.parse(intent.payload)
              if data["channel_type"]?.try(&.as_s?) == "collaboration"
                # 协作投递重放（#186 方案 B）：收方 turn 续跑（intent 三明治防重）
                delivery = ::Sebas::Orchestration::Collaboration::Delivery.from_payload(intent.payload)
                admitted = @store.session_input_session_key(intent.id) || delivery.session_key
                Log.info { "replaying collaboration intent #{intent.id} (#{intent.status})" }
                process_collaboration_input(delivery, admitted, replay: true)
                next
              end
              # 整记录反序列化（同 message_from_payload）：可选字段随重放保真
              message = Bus::InboundMessage.from_json(intent.payload)
              Log.info { "replaying unfinished intent #{intent.id} (#{intent.status})" }
              # admission 会话归属回查（#176）：有 envelope 行即按 admission 时
              # session_key 重放（binding 热换不影响归属）；无行（M0 直连 intent）
              # 回落 binding 解析
              admitted = @store.session_input_session_key(intent.id)
              process_message(message, replay: true, admitted_session: admitted)
            rescue ex : ::Exception
              Log.error(exception: ex) { "intent replay failed (#{intent.id})" }
            end
          end
        end
      end
    end
  end
end
