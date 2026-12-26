require "../../agents/runtime"
require "../../providers/tool_call_parser"
require "../../sessions/scheduling/steer"
require "../../plugins/hook_bus"
require "../../tools/executor"

module Sebas
  module Platform
    module CLI
      # ReAct 工具循环装配（自 gateway.cr 拆出以守住 400 行约定）：
      # 经由 GatewayDispatch 传递包含进 Gateway；依赖注入在 GatewayDispatch#build_tool_face。
      module GatewayTurn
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
          history = turn_history(session_key, agent.memory.try(&.window) || 50, agent_name)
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

          # 工具协议 + 技能索引（M4.3-WP1 / M7.4-WP3 #446）：组装见 turn_system_prompt。
          messages = token_trigger_messages(agent_name, agent, session_key, registry, face.front_desk?,
            config_snapshot, history, agent.memory.try(&.window) || 50)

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
      end
    end
  end
end
