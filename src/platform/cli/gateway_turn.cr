require "../../agents/runtime"
require "../../providers/tool_call_parser"
require "../../sessions/scheduling/steer"
require "../../plugins/hook_bus"
require "../../tools/executor"
require "../../agents/self_config_view"

module Sebas
  module Platform
    module CLI
      # ReAct 工具循环装配（自 gateway.cr 拆出以守住 400 行约定）：
      # 经由 GatewayDispatch 传递包含进 Gateway；依赖注入在 GatewayDispatch#build_tool_face。
      module GatewayTurn
        Log             = Sebas::Log.for("gateway")
        MAX_TOOL_ROUNDS = 8

        # 闲置封口后台作业（M4x-TopicSeg-WP2 #540）：run 启动 / shutdown 停止
        @idle_sealer : Sessions::Compaction::IdleSealer?

        # ReAct 工具循环 + busy steer：循环本体在 AgentRuntime；本方法负责依赖
        # 组装与 turn 生命周期（lease 注册 → runtime.run → 注销并转 queued 尾批）。
        private def agent_turn(agent_name : String, agent : Config::AgentConfig,
                               session_key : String, task_id : String? = nil,
                               event_id : String = "", collab_hops : Int64? = nil) : String
          # 每 turn 取配置快照纪律（§11.2④）：M0 单配置整根即快照；M1 起 Atomic(Config).get
          # 名册与生效工具面共用本 turn 起始的 Gateway @config 快照（M12.4-WP3 #1050）。
          config_snapshot = @config
          context_config = Config::CURRENT.get
          window = agent.memory.try(&.window) || 50
          # 工具面单点装配（M9.3-WP1 #714）：依赖注入在 GatewayDispatch#build_tool_face。
          face = build_tool_face(agent_name, agent, config_snapshot)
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

          turn_id = "turn:#{event_id}"
          bind_self_config_tool(face, agent_name, agent, config_snapshot, turn_id)
          bundle = build_host_prompt_bundle(agent_name, agent, session_key, registry,
            face.front_desk?, context_config)
          setup = build_context_turn(agent_name, agent, session_key, registry,
            face.front_desk?, context_config, window, turn_id, provider.model, bundle)
          if setup.initial.ok?
            trigger = apply_turn_boundary_token_trigger(agent_name, agent, session_key,
              context_config, setup.initial.messages)
            if trigger.changed
              setup = rebuild_context_turn(setup, agent_name, session_key, context_config, bundle)
              if trigger.sealed_ok && setup.initial.ok? &&
                 Sessions::Compaction::TokenTrigger.over_threshold?(
                   setup.initial.messages, trigger.settings, trigger.calibration, agent.model)
                estimate = Sessions::Compaction::TokenEstimate.estimate_messages(setup.initial.messages)
                Log.warn do
                  "token trigger: prefix still over threshold after seal (session=#{session_key} " \
                  "estimate=#{estimate} threshold=#{trigger.settings.token_threshold_tokens})"
                end
              end
            end
          end
          messages = setup.initial.ok? ? setup.initial.messages : [] of Providers::Message

          # steer drain 回调（M4.5-WP4）：固定顺序「工具结果落库 → drain →
          # 下一次模型调用」的轮边界唯一注入点
          drain = ->(session : String, tid : String, generation : Int64) do
            @steer_center.drain(session, tid, generation)
          end
          # /stop 标记查询（M6.5-WP3 #266）：轮边界读取，标记由 handle_stop_command
          # 经 TurnRegistry.request_stop 写入（协作式中断，不取消在途工具）
          stop_check = ->(session : String, tid : String) do
            @steer_registry.stop_requested?(session, tid)
          end
          runtime = Agents::AgentRuntime.new(@store, @approvals, drain, stop_check)
          runtime.context_runtime = setup.runtime
          runtime.initial_context = setup.initial
          attach_usage_calibration(runtime, messages, agent.model)
          inject_runtime_hooks(runtime, hook_bus) # agent/llm 域 hook（M3-WP5 #17，turn 级 Budget）
          update_turn_started
          lease = @steer_registry.register(session_key, turn_id)
          turn_ctx = Agents::TurnContext.new(session_key, lease.turn_id, lease.generation)
          reply = begin
            runtime.run(session_key, turn_ctx, provider, executor, messages, task_id, event_id, collab_hops)
          ensure
            @steer_registry.unregister(session_key, turn_id)
            update_turn_finished
            begin
              @steer_center.flush_to_queue(session_key, turn_id) # queued outbox，扫描器接管派发
            rescue ex
              Log.error(exception: ex) { "steer flush failed (turn=#{turn_id})" }
            end
          end
          after_turn_skill_review(session_key, agent_name, agent); after_turn_history(session_key, agent_name, reply) # #446 / #958：异步、失败不改变本轮
          reply
        end

        # M12.9-WP2 #1165：每 turn 把 config.view_self 绑定到当前已认证 agent
        # 身份与 turn 起始配置快照；被 tools.allow/前台裁剪时工具不在生效面，
        # 无需绑定。目标 agent 不从工具入参推导。
        private def bind_self_config_tool(face : Tools::Face, agent_name : String,
                                          agent : Config::AgentConfig,
                                          config_snapshot : Config::Config,
                                          turn_id : String) : Nil
          tool = face.effective.find(Tools::ConfigViewSelfTool::NAME).as?(Tools::ConfigViewSelfTool)
          return unless tool

          resolution = ::Sebas::Agents::IdentityPrompt.resolution_for(config_snapshot, agent)
          visible_skills = @skills_root.nil? ? nil : skills_library.visible(agent.skills)
          secret_status = ::Sebas::Agents::ProviderSecretStatus.status(@vault, resolution.name)
          builder = -> do
            ::Sebas::Agents::SelfConfigView.project(
              config_snapshot, agent_name,
              resolution: resolution,
              face: face,
              skills_visible: visible_skills,
              provider_secret_status: secret_status)
          end
          tool.bind_turn(agent_name, turn_id, builder)
        end
      end
    end
  end
end
