# Gateway 的 IPC fork 触发面与 payload 解析（#49 迁入，#632 自 gateway_dispatch.cr 拆分）。
#
# 与 GatewayDispatch 同形：本 module 由 Gateway include，方法直接访问宿主的
# @store/@config/@providers/@approvals/@lifecycle_store 实例变量——拆分只改代码
# 组织，不改行为（#632 体量纪律：gateway_dispatch.cr 等效屏幕行超 400）。

module Sebas
  module Platform
    module CLI
      module GatewayFork
        # IPC fork 命令处理（M4.1-WP5）：payload 字段 task/count/mode/deadline/
        # window；路由到当前装配的 ForkManager/Executor，join 回写由 Expectations
        # + JoinWriter 在终态判定后落父会话（默认父会话 = 命令指定或 "agent:main:internal:main:fork-cli"）。
        # 斜杠 /fork 解析（M10.6-WP1 #987，契约 §2.2 参数闭集）：本包只回
        # usage / 未知参数回执，不派发（派发与准入/会话态闸归 WP2）。
        FORK_MODES = ["all", "any", "allSettled"]

        # 纯函数解析单点（无实例状态，便于单测）：返回 {args, error} 二元组——
        # args nil 表示解析失败（无参 → usage；未知 flag/非法值 → 闭集回执文案）。
        module ForkSlash
          record SlashForkArgs, task : String, count : Int32, mode : String,
            deadline : Int32, role : String

          USAGE = "usage: /fork <task> [--count N] [--mode all|any|allSettled] [--deadline 秒] [--role R]"

          private class State
            property count = 1, mode = "allSettled", deadline = 3600, role = ""
          end

          def self.parse(args : String) : Tuple(SlashForkArgs?, String?)
            parts = args.strip.split(/\s+/).reject(&.empty?)
            return {nil, USAGE} if parts.empty? # 无参 → usage
            return {nil, USAGE} if parts.first == "--help"
            task = parts.shift
            state = State.new
            until parts.empty?
              err = apply_flag(parts.shift, parts.shift? || "", state)
              return {nil, err} if err
            end
            {SlashForkArgs.new(task, state.count, state.mode, state.deadline, state.role), nil}
          end

          # 单 flag 校验与赋值：返回 nil 成功、非 nil 为单行回执文案。
          private def self.apply_flag(flag : String, value : String, state : State) : String?
            case flag
            when "--count"
              state.count = positive(value) || return positive_error("--count", value)
            when "--mode"
              return mode_error(value) unless MODES.includes?(value)
              state.mode = value
            when "--deadline"
              state.deadline = positive(value) || return positive_error("--deadline", value)
            when "--role"
              return "未知参数或非法值: --role（须带角色名）" if value.empty?
              state.role = value
            else
              return unknown_error(flag)
            end
            nil
          end

          MODES = ["all", "any", "allSettled"]

          private def self.positive(value : String) : Int32?
            n = value.to_i?
            n if n && n > 0
          end

          private def self.positive_error(label : String, value : String) : String
            "未知参数或非法值: #{label} #{value.inspect}（#{label} 须为正整数；合法闭集: --count N --mode all|any|allSettled --deadline 秒 --role R）"
          end

          private def self.mode_error(value : String) : String
            "未知参数或非法值: --mode #{value.inspect}（合法闭集: --mode all|any|allSettled）"
          end

          private def self.unknown_error(flag : String) : String
            hint = flag == "--parent" ? "（--parent 不提供：父会话即当前会话）" : "（合法闭集: --count N --mode all|any|allSettled --deadline 秒 --role R）"
            "未知参数: #{flag}#{hint}"
          end
        end

        # 解析失败回 nil 并置 @fork_slash_error（单行回执文案）。
        def parse_fork_slash_args(args : String) : ForkSlash::SlashForkArgs?
          result, error = ForkSlash.parse(args)
          @fork_slash_error = error
          result
        end

        getter fork_slash_error : String?

        # 斜杠 /fork handler 全链（M10.6-WP2 #988，契约 §2.3–§2.6）：判定顺序
        # 固定 归档 → 授权 → 参数 → 会话态 → 受理。授权走 elevated_allow_from
        # （空 = 全拒，fail-closed）；fork_child 会话与在途 turn 拒绝、不排队；
        # 受理三步：取号 → 回执并收口 intent → spawn 独立 fiber 派发（不阻塞
        # 总线，直发豁免 approvals.request）；fiber 内派发异常补发失败回执。
        # 判定闸（归档/授权/参数/会话态）：通过返回 nil；不通过返回单行回执文案。
        private def fork_slash_gate(message : Bus::InboundMessage, session_key : String,
                                    args : String) : String?
          # ① 归档会话拒绝（写命令）
          return "fork rejected: session is archived" if @lifecycle_store.archived?(session_key)
          # ② 授权（elevated 同 /approve 白名单闸；空 = 全拒）
          allowlist = @config.gateway.commands.elevated_allow_from
          unless CommandRegistry.elevated_allowed?(allowlist, message.channel_type,
                   message.account_id, message.peer)
            Log.warn { "audit: fork not authorized (event=#{message.event_id} session=#{session_key})" }
            return "not authorized: /fork requires gateway.commands.elevated_allow_from"
          end
          # ③ 参数闭集（WP1 解析单点）
          parsed = parse_fork_slash_args(args)
          return @fork_slash_error || ForkSlash::USAGE if parsed.nil?
          # ④ 会话态闸：fork_child 拒绝；父会话在途 turn 拒绝、不排队
          return "fork rejected: /fork is not available in a fork_child session" if @lifecycle_store.get(session_key).try(&.kind) == "fork_child"
          return "fork rejected: a turn is in flight in this session (try again after it settles)" if @steer_registry.lease(session_key)
          nil
        end

        def handle_fork_slash_command(message : Bus::InboundMessage, session_key : String,
                                      args : String, record_intent : Bool = false) : Bool
          return false unless begin_control_intent(message, record_intent)
          # 判定顺序固定（契约 §2.6）：归档 → 授权 → 参数 → 会话态 → 受理
          if receipt = fork_slash_gate(message, session_key, args)
            send_receipt(message, session_key, receipt)
            @store.finish_intent(message.event_id, "done") if record_intent
            return true
          end
          # gate 已确保参数合法；非 nil 断言失败即产品缺陷，显式失败优于静默
          parsed = parse_fork_slash_args(args)
          raise "fork gate passed but parse returned nil" unless parsed
          # 受理三步：取号 → 回执并收口 intent → spawn 派发
          fork_id = Orchestration::Fork::Executor.fork_id_generate
          input = Orchestration::Fork::SnapshotBuilder::Input.new(task: parsed.task, count: parsed.count,
            window: nil, include: nil, tools: nil,
            role: parsed.role.empty? ? nil : parsed.role, mode: parsed.mode,
            deadline: parsed.deadline)
          send_receipt(message, session_key,
            "fork accepted: #{fork_id} members=#{parsed.count} mode=#{parsed.mode} deadline=#{parsed.deadline}s parent=#{session_key}")
          @store.finish_intent(message.event_id, "done") if record_intent
          Log.info { "audit: fork slash accepted (fork_id=#{fork_id} event=#{message.event_id} session=#{session_key})" }
          spawn dispatch_slash_fork(fork_id, session_key, input, message)
          true
        end

        # 独立 fiber 派发（契约 §2.6 第 3 步）：与管理命令同一条执行路径，
        # parent_task_id 记 slash-fork 区分来源；agent 与技能文本取 main 配置；
        # 直发豁免 approvals.request（分身内工具回路的 unattended deny 不变）。
        private def dispatch_slash_fork(fork_id : String, session_key : String,
                                        input : Orchestration::Fork::SnapshotBuilder::Input,
                                        message : Bus::InboundMessage) : Nil
          fork_agent_id = @config.default_agent_id
          fork_agent = @config.agents[fork_agent_id]?
          if fork_agent.nil?
            Log.error { "fork failed: #{fork_id} (#{fork_agent_id} agent missing)" }
            send_receipt(message, session_key, "fork failed: #{fork_id} (#{fork_agent_id} agent missing)")
            return
          end
          # provider 预构建在派发同步段：factory 注入异常进 rescue 链，
          # 失败回执可达（成员 fiber 内的异常由 Executor 吞为成员 failed）。
          provider = @providers.for_agent(fork_agent_id) { @provider_factory.call(fork_agent, nil) }
          parent_allow = fork_agent.tools.try(&.allow) || ["*"]
          executor = Orchestration::Fork::Executor.new(@store, Orchestration::Fork::Expectations.new(@store),
            -> { provider },
            approvals: @approvals, lifecycle: @lifecycle_store)
          executor.run(
            "slash-fork", session_key, fork_agent_id, "", fork_skills_text(fork_agent, input.role), input,
            parent_allow, fork_id
          )
          Log.info { "fork slash dispatched (fork_id=#{fork_id})" }
        rescue ex
          Log.error(exception: ex) { "fork failed: #{fork_id}" }
          send_receipt(message, session_key, "fork failed: #{fork_id} (#{ex.message})")
        end

        def handle_fork_command(payload : JSON::Any) : JSON::Any # payload = frame.data 包裹为 JSON::Any.new(hash)
          data = payload.as_h? || {} of String => JSON::Any
          input, parent_session = parse_fork_input(data)
          fork_agent_id = @config.default_agent_id
          fork_agent = @config.agents[fork_agent_id]?
          raise ::Sebas::Platform::Store::StoreError.new("fork 命令缺 #{fork_agent_id} agent 配置") if fork_agent.nil?
          parent_allow = fork_agent.tools.try(&.allow) || ["*"]
          executor = Orchestration::Fork::Executor.new(@store, Orchestration::Fork::Expectations.new(@store),
            -> { @providers.for_agent(fork_agent_id) { @provider_factory.call(fork_agent, nil) } },
            approvals: @approvals, lifecycle: @lifecycle_store)
          results = executor.run(
            "cli-fork", parent_session, fork_agent_id, "", fork_skills_text(fork_agent, input.role), input,
            parent_allow
          )
          grant = executor.last_grant
          JSON.parse({
            "fork_id" => results.first?.try(&.task_id.split(":")[0...2].join(":")).to_s,
            # 数组直接入对象，仅外层序列化一次——嵌套 to_json 会让客户端
            # 拿到双重编码的字符串（CodeRabbit PRRT_kwDOVzNPQM662088）。
            "tools_effective" => (grant.try(&.effective) || [] of String),
            "tools_removed"   => (grant.try(&.removed) || [] of String),
            "members"         => results.map { |result| {"task_id" => result.task_id, "state" => result.state}.to_json },
          }.to_json)
        end

        # payload 字段解析（task/count/mode/deadline/window/role/tools）→
        # SnapshotBuilder::Input；独立成方法控 handle_fork_command 圈复杂度。
        private def parse_fork_input(data : Hash(String, JSON::Any)) : Tuple(Orchestration::Fork::SnapshotBuilder::Input, String)
          task = data["task"]?.try(&.as_s?) || ""
          raise ::Sebas::Platform::Store::StoreError.new("fork 命令缺 task") if task.empty?
          # 区分缺失与类型错误（CodeRabbit）：缺失用默认 1；存在但非整数
          # （字符串/浮点）拒绝，不被默认值吞掉。
          count = if raw_count = data["count"]?
                    raw_count.as_i? ||
                      raise ::Sebas::Platform::Store::StoreError.new(
                        "count 必须为整数，实际：#{raw_count}")
                  else
                    1
                  end
          raise ::Sebas::Platform::Store::StoreError.new("count 必须为正整数，实际：#{count}") if count <= 0
          max_concurrent = ::Sebas::Orchestration::Fork::Executor::DEFAULT_MAX_CONCURRENT
          raise ::Sebas::Platform::Store::StoreError.new(
            "count #{count} 超过分身并发闸 #{max_concurrent}（超限整体拒绝，不排队）") if count > max_concurrent
          mode = data["mode"]?.try(&.as_s?) || "allSettled"
          deadline = data["deadline"]?.try(&.as_i?) || 3600
          parent_session = data["parent_session"]?.try(&.as_s?) || "agent:#{@config.default_agent_id}:internal:main:fork-cli"
          # 工具声明（M4.2-WP1 §5.2）：缺失 = 默认只读档；类型错（非字符串数组）
          # 整体拒绝，不被默认值吞掉。
          tools = parse_fork_string_list(data, "tools")
          # 工作区文件清单（M4.2-WP2 §2.2 L1）：fork 开始对这些文件记指纹，
          # join 回写对比冲突。缺失 = 无指纹快照（只读 fork 不需要）。
          files = parse_fork_string_list(data, "files")
          input = Orchestration::Fork::SnapshotBuilder::Input.new(
            task: task, count: count, window: data["window"]?.try(&.as_i?),
            include: nil, tools: tools, role: data["role"]?.try(&.as_s?),
            mode: mode, deadline: deadline, files: files
          )
          {input, parent_session}
        end

        # 可选字符串数组字段解析：缺失返回 nil；存在但非字符串数组整体拒绝
        # （与 count 同款「区分缺失与类型错误」口径）。
        private def parse_fork_string_list(data : Hash(String, JSON::Any), field : String) : Array(String)?
          raw = data[field]? || return
          unless raw.as_a?.try(&.all?(&.as_s?))
            raise ::Sebas::Platform::Store::StoreError.new(
              "#{field} 必须为字符串数组，实际：#{raw}")
          end
          raw.as_a.map(&.as_s)
        end

        # 对话流内自然 fork（M4.3-WP2 §6.1）：fork 工具进父 agent ReAct 面
        # （经衰减/并发闸/一级限制/L3 审批四重闸）；分身面不注册（一级限制）。
        private def register_dialog_fork_tool(registry : Tools::Registry,
                                              agent_name : String, agent : Config::AgentConfig) : Nil
          main_agent = @config.agents[agent_name]?
          return unless main_agent
          registry.register(Tools::ForkTool.new(@store,
            Orchestration::Fork::Expectations.new(@store),
            -> { @providers.for_agent(agent_name) { @provider_factory.call(agent, nil) } },
            @approvals, agent_name,
            main_agent.tools.try(&.allow) || ["*"], @lifecycle_store))
        end
      end
    end
  end
end
