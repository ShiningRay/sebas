# Gateway 调度适配与批次执行（#163，自 gateway.cr 拆分）：
# schedule_input（admission 前置解析）/ run_batch_job（池内批次执行体）/
# message_from_payload（批次输入反序列化）/ consume_bus（总线消费接线）/
# handle_fork_command（IPC fork 触发面，#49 迁入——同为入站触发接线）。
# 本 module 由 Gateway include，方法直接访问宿主的 @store/@scheduling/@rules/
# @config 实例变量——拆分只改代码组织，不改行为（issue #163 验收②）。
require "../../agents/skills/library"
require "../config/paths" # HomeResolver：技能库根与应用根同源解析（契约 §4.1）

module Sebas
  module Platform
    module CLI
      module GatewayDispatch
        # 技能库根目录覆盖（M7.4-WP1，#447）。默认 nil → 名为 `<data_dir>/skills`
        # 的入口（见 skills_library）；cli 装配时用 `use_default_skills_root`
        # 换成契约根 `<SEBAS_HOME>/skills/`；spec 用临时目录覆盖，不读真实技能库。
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

        private def message_from_payload(payload : String) : Bus::InboundMessage
          data = JSON.parse(payload)
          Bus::InboundMessage.new(
            data["event_id"].as_s, data["channel_type"].as_s,
            data["account_id"].as_s, data["peer"].as_s, data["content"].as_s,
            data["message_id"]?.try(&.as_s?) # M3-WP7：渠道消息定位 ID 随回放保真
          )
        end

        # 前台 admission（M4.3-WP3）：复用 Scheduler.admit 同一事务路径——
        # 会话键用前台专用前缀（匿名/临时包装），agent 固定前台配置。
        private def admit_to_front_desk(event : Bus::InboundMessage) : Nil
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
          # TUI（M6.5-WP4 #267）：session_key 取提交记录里的冻结值，绝不按热换
          # 后的 binding 重新路由（提案 §3.1）——校验在 tui.input 入 bus 前已完成。
          if event.channel_type == "tui"
            schedule_tui_input(event)
            return
          end
          agent_name = Routing::Table.resolve(@rules, event.channel_type, event.account_id, event.peer)
          unless agent_name
            # 前台接待（M4.3-WP3 §1.1）：配置了前台 agent 时，无 binding 消息
            # 改投前台（匿名/临时会话包装，Session 藏而不删）；原 fail-closed
            # 审计保留——无前台配置时行为与 M0 一致（丢弃 + 审计）。
            if @config.agents[::Sebas::Agents::Reception::FRONT_DESK_AGENT]?
              Log.info { "reception: inbound without binding routed to front desk (channel=#{event.channel_type} peer=#{event.peer} event=#{event.event_id})" }
              admit_to_front_desk(event)
              return
            end
            Log.warn { "audit: inbound dropped without matching binding (channel=#{event.channel_type} account=#{event.account_id} peer=#{event.peer} event=#{event.event_id})" }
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
          # 显式 /steer 短路（M4.5-WP4）：绕过批次排序直达 steer 中心——
          # 活跃 turn 在途时可 pending 注入（走批次会被在途批次卡到 turn 结束
          # 之后，永远 no_active_turn，CodeRabbit PRRT_kwDOVzNPQM67PQMr）
          if event.content.starts_with?("/steer ")
            handle_steer_command(event, session_key, record_intent: true)
            return
          end
          # 控制命令短路（M6.5-WP3 #266）：/stop 与 /flush 必须在 admission 前
          # 处理——否则 /flush 会把自身 admit 进它要 seal 的 collecting 桶，
          # /stop 也会排在在途批次之后（永远晚于它想中止的 turn）
          if control_command?(event.content)
            handle_control_commands(event, session_key, record_intent: true)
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
            Log.info { "admitted (session=#{session_key} event=#{event.event_id} batch=#{receipt.batch_id} position=#{receipt.queue_position})" }
          when "duplicate"
            Log.debug { "duplicate admission (session=#{session_key} event=#{event.event_id})" }
          else
            Log.warn { "admission rejected (session=#{session_key} event=#{event.event_id})" }
          end
        end

        private def consume_bus : Nil
          spawn(name: "sebas-bus-consumer") do
            loop do
              event = @bus.receive?
              break if event.nil?
              case event
              when Bus::InboundMessage
                begin
                  schedule_input(event)
                rescue ex
                  # 单事件 admission 异常（瞬时 SQLite 故障等）不得停摆总线消费：
                  # fail-closed 丢弃并留错（契约 §6），后续事件继续处理
                  Log.error(exception: ex) { "admission failed, event dropped fail-closed (event=#{event.event_id})" }
                end
              when Bus::AccountEvent
                @ipc.tap.publish(Admin::IPC.event_line("account.#{event.kind}", {
                  "account_id" => JSON::Any.new(event.account_id),
                }))
              end
            end
          end
          Log.info { "bus consumer started" }
        end

        # IPC fork 命令处理（M4.1-WP5）：payload 字段 task/count/mode/deadline/
        # window；路由到当前装配的 ForkManager/Executor，join 回写由 Expectations
        # + JoinWriter 在终态判定后落父会话（默认父会话 = 命令指定或 "agent:main:internal:main:fork-cli"）。
        def handle_fork_command(payload : JSON::Any) : JSON::Any # payload = frame.data 包裹为 JSON::Any.new(hash)
          data = payload.as_h? || {} of String => JSON::Any
          input, parent_session = parse_fork_input(data)
          main_agent = @config.agents["main"]?
          raise ::Sebas::Platform::Store::StoreError.new("fork 命令缺 main agent 配置") if main_agent.nil?
          parent_allow = main_agent.tools.try(&.allow) || ["*"]
          executor = Orchestration::Fork::Executor.new(@store, Orchestration::Fork::Expectations.new(@store),
            -> { @providers.for_agent("main") { @provider_factory.call(main_agent, nil) } },
            approvals: @approvals, lifecycle: @lifecycle_store)
          results = executor.run(
            "cli-fork", parent_session, "main", "", fork_skills_text(main_agent, input.role), input,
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
          parent_session = data["parent_session"]?.try(&.as_s?) || "agent:main:internal:main:fork-cli"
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

        # 技能库根解析（契约 §4.1）：`<SEBAS_HOME>/skills/`。复用 CLI 同一个纯函数
        # `HomeResolver`，不另写一套路径猜测（`~` 展开、相对值按启动 CWD 绝对化、
        # 未设置回落 `~/.sebas`）。
        #
        # 解析失败返回 nil（= 没有技能库），**不**退回别的目录：技能库是可选内容，
        # 不能因为它把 gateway 拖死；但「退到第二处」会让运维无法从现象反推配置
        # （同一个 `SEBAS_HOME` 写错，有的机器空、有的机器还能读到旧库）。空库可解释，
        # 第二事实源不可解释。失败留 WARN，便于发现「技能没生效」。
        private def resolve_skills_root : Path?
          home = ::Sebas::Platform::Config::HomeResolver.resolve_home(
            ENV["SEBAS_HOME"]?,
            ::Sebas::Platform::Config::HomeResolver.platform_home_dir,
            Path[Dir.current])
          ::Sebas::Agents::Skills.root(home)
        rescue ex : ::Sebas::Platform::Config::ConfigError
          Log.warn { "skills library disabled: cannot resolve SEBAS_HOME (#{ex.message})" }
          nil
        end

        # 技能库实例（M7.4-WP1 #447）：根已在构造期解析（resolve_skills_root）。
        private def skills_library : ::Sebas::Agents::Skills::Library
          case root = @skills_root
          when Path then ::Sebas::Agents::Skills::Library.new(root)
          else           ::Sebas::Agents::Skills::Library.unavailable
          end
        end

        # 显式技能库根（cli 装配点传 PathContext#home；spec 传临时目录）。
        # 这是**覆盖**入口：默认根已由 Gateway#resolve_skills_root 按契约解析，
        # 只有需要绕开 SEBAS_HOME（测试、或未来按 profile 分库）时才调用。
        def use_default_skills_root(home : String | Path) : Nil
          @skills_root = ::Sebas::Agents::Skills.root(home)
        end

        # 主 turn 的技能注入文本：Agent allowlist（AgentConfig.skills）生效。
        # 只注入本 Agent 允许的集合；allowlist 里写了库里没有的名字时 WARN
        # （配置笔误不该静默成「这个 agent 没有技能」）。
        private def agent_skills_text(agent_name : String, agent : Config::AgentConfig) : String
          text = skills_library.render(agent.skills)
          warn_missing_skills(agent_name, agent.skills)
          text
        end

        # turn 的 system prompt 组装（M4.3-WP1 工具协议 + M7.4-WP1 技能面）：
        # 技能正文在前、工具协议在后——技能是知识面、工具是能力面，模型先读
        # 「怎么做」再读「能用什么」。前台会话最后追加转介建议（M4.3-WP3）。
        private def turn_system_prompt(registry : Tools::Registry, agent_name : String,
                                       agent : Config::AgentConfig, front_desk : Bool) : String
          skills_text = agent_skills_text(agent_name, agent)
          system_text = tool_protocol_prompt(registry)
          system_text = skills_text + "\n\n" + system_text unless skills_text.empty?
          system_text += "\n\n" + ::Sebas::Agents::Reception.referral_prompt if front_desk
          system_text
        end

        # fork 分身的技能注入文本：Agent allowlist + role 过滤（契约 §4.3：
        # fork role 只得到通用技能与匹配角色技能）。
        private def fork_skills_text(agent : Config::AgentConfig, role : String?) : String
          skills_library.render(agent.skills, role: role)
        end

        private def warn_missing_skills(agent_name : String, allowlist : Array(String)?) : Nil
          return if allowlist.nil? || allowlist.empty?
          available = skills_library.skills.map(&.name).to_set
          (allowlist.reject { |name| available.includes?(name) }).each do |name|
            Log.warn { "agents.#{agent_name}.skills references unknown skill '#{name}'" }
          end
        end

        private def spawn_adapters : Nil
          if email = @config.channels.email
            email.accounts.each do |account|
              adapter = Channels::Email::EmailChannelAdapter.new(account, @bus)
              @channels.register(adapter)
              @supervisor.register(adapter)
            end
          end
          # Telegram（M3-WP8）：每账号一条 long-poll fiber；恢复扫描在 LongPoll.run 内
          if telegram = @config.channels.telegram
            telegram.accounts.each { |account| register_telegram_adapter(account) }
          end
          # TUI（M6.5-WP4 #267）：本地渠道，无收信 fiber；账号固定 local。
          # 配置里声明 channels.tui 才装配（与其它渠道同构），零 binding 时
          # register_tui_adapter 会明确报错并给配置示例。
          if tui = @config.channels.tui
            tui.accounts.each { |_account| register_tui_adapter }
          end
          # wecom/lark 渠道 M1-WP4/5 落位（§13 channels/）
        end

        # Telegram 装配（spawn_adapters 与 apply_config 热换共用）：adapter 注册 +
        # 监督体登记。适配器持有 store（轮询状态持久化）；api_base_url 反代由
        # TelegramAccount 携带（缺省官方 api.telegram.org）。
        private def register_telegram_adapter(account : Config::TelegramAccount) : Nil
          adapter = Channels::Telegram::TelegramChannelAdapter.new(account, @bus, @store)
          @store.ensure_telegram_account(account.id)
          @channels.register(adapter)
          @supervisor.register(adapter)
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

        # 衰减工具面（M4.3-WP1）：agent.tools.allow 白名单过滤（"*" 现状
        # 口径 = 全量）——白名单外工具从注册表移除，工具面即生效面。
        # 协作工具（#185 WP1）：messenger 未接线则不注册（工具不可见），
        # 注册后与默认工具面同受白名单裁剪。
        private def attenuated_registry(agent : Config::AgentConfig) : Tools::Registry
          registry = Tools.default_registry(@channels)
          Orchestration::Collaboration.register_tool_face(registry, @collaboration_messenger)
          registry.restrict_to(agent.tools.try(&.allow) || ["*"])
          registry
        end

        # 工具协议提示（M4.3-WP1）：可用工具清单 + fenced JSON 调用格式——
        # 模型据此发起工具调用（新会话无工具知识则循环永不触发）。
        # 前台默认档（M4.3-WP3）：只读工具面——移除全部非只读工具
        # （写副作用/网络写/不可逆均不出前台）
        private def restrict_registry_to_read_only(registry : Tools::Registry) : Nil
          registry.names.reject { |name| ::Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?(name) }.each do |name|
            registry.unregister(name)
          end
        end

        private def tool_protocol_prompt(registry : Tools::Registry) : String
          String.build do |io|
            io << "You can call tools. Available tools:\n"
            io << registry.describe << "\n\n"
            io << "To call a tool, respond with exactly one fenced JSON block:\n"
            io << "```json\n{\"tool\": \"<name>\", \"args\": {<parameters>}}\n```\n"
            io << "The tool result will be provided in the next message. Respond without such a block to give your final answer. Note: string values must not contain ``` sequences."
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
              message = Bus::InboundMessage.new(
                data["event_id"].as_s, data["channel_type"].as_s,
                data["account_id"].as_s, data["peer"].as_s, data["content"].as_s,
                data["message_id"]?.try(&.as_s?) # M3-WP7：渠道消息定位 ID 随回放保真
              )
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
