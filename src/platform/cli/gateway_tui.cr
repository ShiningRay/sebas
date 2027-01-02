require "json"
require "./gateway_dispatch"
require "./tui_bindings"
require "../../channels/tui/bridge"
require "../../agents/agent_admin"
require "../../log"

module Sebas
  module Platform
    module CLI
      # TUI 本地渠道接线（M6.5-WP4 #267；提案 tui-conversational-console.md §2/§3）。
      #
      # 三件事都在这里：
      # 1. 管理面命令 `tui.input` / `tui.submissions.get` / `sessions.ensure`
      #    的处理体（IPC 只做认证与帧编解码，校验与幂等落库在本模块）；
      # 2. 入站 admission：bus 消费端按提交记录里冻结的 session_key 走，
      #    不按热换后的 binding 重新路由（提案 §3.1）；
      # 3. 出站：TuiChannelAdapter 的 `message.send` → `tui.output` 帧。
      #
      # 幂等三件套的落点：tui_submissions(event_id 主键 + (peer, client_submission_id)
      # 唯一) 冻结 event_id/session_key/peer/content；session_inputs.event_id 唯一
      # 约束在调度面二次去重。
      module GatewayTui
        # agent 写命令装配（#429 · tui-agent-view.md §4.2/§4.3）：agents.create /
        # agents.update 的配置写路径与 agents 目录共用 registry 根；无配置路径
        # （嵌入式 / 未传 --config）时保持未装配，命令返回可读的「未装配」错误而
        # 不是静默失败。放在 TUI 接线里是因为左栏 Agents 视图是它的消费者。
        private def wire_agent_admin : Nil
          registry = @agent_registry
          return if registry.nil?
          return if @config_path.empty?
          @ipc.agent_admin = Agents::AgentAdmin.new(registry, @store, @config_path, @template_library, &->trigger_reload)
        end

        Log = Sebas::Log.for("gateway.tui")

        TUI_CHANNEL          = "tui"
        TUI_ACCOUNT          = "local"
        DEFAULT_TUI_PEER     = "operator"
        TUI_SESSION_SEGMENTS = 5

        # 管理面三个命令的统一入口（返回 payload；失败抛 StoreError 由 IPC 转 error_response）
        def handle_tui_command(type : String, payload : ::JSON::Any) : ::JSON::Any
          case type
          when "tui.input"
            tui_input(payload)
          when "tui.submissions.get"
            tui_submission_lookup(payload)
          when "sessions.ensure"
            sessions_ensure(payload)
          else
            raise ::Sebas::Platform::Store::StoreError.new("unknown tui command: #{type}")
          end
        end

        # tui.input（提案 §3.1）：先校验目标会话与实时 binding，再幂等落库并入 bus。
        # 校验失败不创建 intent、不入 bus。
        private def tui_input(payload : ::JSON::Any) : ::JSON::Any
          raise ::Sebas::Platform::Store::StoreError.new("gateway_not_ready") unless @admission_open.get
          client_submission_id = required_field(payload, "client_submission_id")
          content = required_field(payload, "content")
          session_key = required_field(payload, "session_key")
          peer = payload.as_h?.try(&.["peer"]?).try(&.as_s?) || DEFAULT_TUI_PEER
          parts = tui_session_parts(session_key)
          raise ::Sebas::Platform::Store::StoreError.new("tui.input requires the selected tui session") if parts.nil? || parts[1] != peer
          agent = parts[0]
          # 零 binding 默认化（#571）：agent 属于当前配置即可受理；显式 binding
          # 存在时仍须一致（热换期间防误投）。判定只在 TuiBindings 一处实现。
          unless TuiBindings.accepts?(@config, peer, agent)
            raise ::Sebas::Platform::Store::StoreError.new("tui.input requires the selected tui session")
          end

          event_id = "tui:#{peer}:#{client_submission_id}"
          created = @store.create_tui_submission(peer, client_submission_id, session_key, content, event_id)
          submission = @store.tui_submission(event_id)
          raise ::Sebas::Platform::Store::StoreError.new("tui input submission lost after insert") unless submission
          unless created
            # 同键重发：正文必须一致，且绝不二次入 bus（提案 §3.1）
            if submission.content != content
              raise ::Sebas::Platform::Store::StoreError.new("client_submission_conflict")
            end
            return tui_submission_payload(submission)
          end
          @bus.publish(tui_target(peer, client_submission_id).to_inbound(event_id: event_id, content: content))
          Log.debug { "tui input accepted (event=#{event_id} session=#{session_key})" }
          tui_submission_payload(submission)
        end

        # tui.submissions.get：ok_response 丢失后按 client_submission_id 找回
        private def tui_submission_lookup(payload : ::JSON::Any) : ::JSON::Any
          client_submission_id = required_field(payload, "client_submission_id")
          peer = payload.as_h?.try(&.["peer"]?).try(&.as_s?) || DEFAULT_TUI_PEER
          submission = @store.tui_submission(peer, client_submission_id)
          raise ::Sebas::Platform::Store::StoreError.new("tui submission not found") unless submission
          tui_submission_payload(submission)
        end

        # sessions.ensure（提案 §2）：校验四段一致后只预登记会话行——
        # 不写 transcript、不建 intent、不触发 turn。
        private def sessions_ensure(payload : ::JSON::Any) : ::JSON::Any
          session_key = required_field(payload, "session_key")
          parts = tui_session_parts(session_key)
          raise ::Sebas::Platform::Store::StoreError.new("sessions.ensure requires a tui session") if parts.nil?
          agent = parts[0]
          peer = parts[1]
          unless TuiBindings.accepts?(@config, peer, agent)
            raise ::Sebas::Platform::Store::StoreError.new("sessions.ensure requires a tui session")
          end
          raise ::Sebas::Platform::Store::StoreError.new("session is archived") if @lifecycle_store.archived?(session_key)
          @lifecycle_store.touch(session_key, agent, "user")
          ::JSON::Any.new({
            "session_key" => ::JSON::Any.new(session_key),
            "status"      => ::JSON::Any.new("active"),
          } of String => ::JSON::Any)
        end

        # 入站 admission（bus 消费端调用）：session_key 取冻结值，不重新路由。
        private def schedule_tui_input(event : Bus::InboundMessage) : Nil
          submission = @store.tui_submission(event.event_id)
          unless submission
            Log.warn { "tui input without submission record, dropped (event=#{event.event_id})" }
            return
          end
          session_key = submission.session_key
          # 记录损坏（session_key 不合规）时不能安全重放：原子转 recovery_required
          # 并发 rejected 终态（提案 §3.1），不再尝试路由。
          if tui_session_parts(session_key).nil?
            mark_recovery_required(submission, "malformed_session_key")
            return
          end
          agent_name = session_key.split(":")[1]? || ""
          agent = @config.agents[agent_name]?
          unless agent
            transition_and_publish(submission, "rejected", "unknown_agent")
            return
          end
          # 命令识别先于 admission（M8.6-WP1 #653，A1 缺口修复）：TUI 活跃 turn
          # 期间的 /stop 必须在此短路，否则会排在在途批次之后、turn 结束后才
          # 回 no active turn。命中命令的提交记录落 handled 终态（不进批次）。
          if dispatch_chat_command(event, session_key, record_intent: true)
            transition_and_publish(submission, "handled", "command")
            return
          end
          snapshot = Sessions::Scheduling::Policy.resolve_session(@config.gateway.session, agent.session)
          env = Sessions::Scheduling::InputEnvelope.new(
            event.event_id, session_key, TUI_CHANNEL, submission.peer, 0,
            ::Time.utc.to_rfc3339, nil, event.to_json, snapshot
          )
          receipt = scheduling.admit(env)
          status = case receipt.status
                   when "accepted"  then "admitted"
                   when "duplicate" then "duplicate"
                   else                  "rejected"
                   end
          transition_and_publish(submission, status, status == "admitted" ? nil : receipt.status)
          return unless status == "admitted"
          begin
            @lifecycle_store.touch(session_key, agent_name, "user")
          rescue ex
            Log.warn(exception: ex) { "lifecycle touch failed (event=#{event.event_id})" }
          end
        end

        # 启动重放（提案 §3.1）：扫描发生在 bus 消费启动之前；投递放在独立 fiber，
        # 避免 pending 多于 bus 容量时把启动线程堵在 publish 上（消费协程一开就会排空）。
        # session_inputs.event_id 唯一约束负责二次去重（表现为 duplicate 终态）。
        private def replay_pending_tui_submissions : Nil
          pending = @store.pending_tui_submissions
          return if pending.empty?
          Log.info { "replaying #{pending.size} pending tui submission(s)" }
          spawn do
            pending.each do |submission|
              if tui_session_parts(submission.session_key).nil?
                mark_recovery_required(submission, "malformed_session_key")
                next
              end
              begin
                @bus.publish(tui_target(submission.peer, submission.client_submission_id).to_inbound(
                  event_id: submission.event_id, content: submission.content))
              rescue ex
                Log.warn(exception: ex) { "tui replay publish failed (event=#{submission.event_id})" }
                mark_recovery_required(submission, "replay_publish_failed")
              end
            end
          end
        rescue ex
          Log.warn(exception: ex) { "tui pending replay skipped" }
        end

        private def tui_target(peer : String, submission_id : String) : Bus::ConversationTarget
          Bus::ConversationTarget.new(
            channel_type: TUI_CHANNEL,
            account_id: TUI_ACCOUNT,
            conversation_type: "local",
            conversation_id: peer,
            message_id: submission_id,
          )
        end

        # 无法安全重放的记录：原子转 recovery_required，并按契约发 rejected 终态。
        private def mark_recovery_required(submission : ::Sebas::Platform::Store::TuiSubmission,
                                           detail : String) : Nil
          @store.transition_tui_submission(submission.event_id, "recovery_required", detail)
          @ipc.tap.publish(::Sebas::Admin::IPC.event_line("tui.admission", {
            "event_id"             => ::JSON::Any.new(submission.event_id),
            "client_submission_id" => ::JSON::Any.new(submission.client_submission_id),
            "session_key"          => ::JSON::Any.new(submission.session_key),
            "status"               => ::JSON::Any.new("rejected"),
            "reason"               => ::JSON::Any.new("recovery_required"),
          } of String => ::JSON::Any))
        rescue ex
          Log.warn(exception: ex) { "tui submission cannot be marked recovery_required (event=#{submission.event_id})" }
        end

        # 装配 TUI 适配器（spawn_adapters / apply_config 共用）。#571 起默认装配：
        # 本地渠道无网络、无凭据，不声明 `channels.tui` 也注册适配器，缺省 agent
        # 由 TuiBindings 解析；显式 `channels.tui` 声明仍合法且行为不变。
        private def register_tui_adapter(config : Config::Config = @config) : Nil
          adapter = Channels::Tui::TuiChannelAdapter.new(TUI_ACCOUNT,
            ->(peer : String, content : String, event_id : String?) {
              @ipc.tap.publish(::Sebas::Admin::IPC.event_line("tui.output", {
                "peer"     => ::JSON::Any.new(peer),
                "content"  => ::JSON::Any.new(content),
                "event_id" => ::JSON::Any.new(event_id),
              } of String => ::JSON::Any))
            })
          @channels.register(adapter)
        end

        # 热更新：账号增删覆盖 tui（与 telegram 同型——适配器状态全在配置里）
        # 热更新：账号增删覆盖 tui（与其它渠道同型——适配器状态全在配置里）。
        # #571 默认装配：显式账号被删光也保留缺省 local 适配器（本地渠道恒可用），
        # register 按 (channel, account) 覆盖，重复调用幂等。
        private def reapply_tui_accounts(config : Config::Config = @config) : Nil
          old_ids = @config.channels.tui.try(&.accounts.map(&.id)) || [] of String
          new_ids = config.channels.tui.try(&.accounts.map(&.id)) || [] of String
          (old_ids - new_ids).each do |removed|
            @channels.remove(TUI_CHANNEL, removed)
          end
          register_tui_adapter(config)
        end

        private def transition_and_publish(submission : ::Sebas::Platform::Store::TuiSubmission,
                                           status : String, reason : String?) : Nil
          @store.transition_tui_submission(submission.event_id, status, reason)
          @ipc.tap.publish(::Sebas::Admin::IPC.event_line("tui.admission", {
            "event_id"             => ::JSON::Any.new(submission.event_id),
            "client_submission_id" => ::JSON::Any.new(submission.client_submission_id),
            "session_key"          => ::JSON::Any.new(submission.session_key),
            "status"               => ::JSON::Any.new(status),
            "reason"               => reason.nil? ? ::JSON::Any.new(nil) : ::JSON::Any.new(reason),
          } of String => ::JSON::Any))
        end

        private def tui_submission_payload(submission : ::Sebas::Platform::Store::TuiSubmission) : ::JSON::Any
          ::JSON::Any.new({
            "event_id"             => ::JSON::Any.new(submission.event_id),
            "client_submission_id" => ::JSON::Any.new(submission.client_submission_id),
            "session_key"          => ::JSON::Any.new(submission.session_key),
            "status"               => ::JSON::Any.new(submission.status),
            "reason"               => submission.reason.nil? ? ::JSON::Any.new(nil) : ::JSON::Any.new(submission.reason),
          } of String => ::JSON::Any)
        end

        # 会话键解析：只认 `agent:<agent>:local:tui:<peer>` 五段（提案 §2 固定
        # account_id=local、channel_type=tui）；返回 {agent, peer}，不合规返回 nil。
        private def tui_session_parts(session_key : String) : Tuple(String, String)?
          parts = session_key.split(":")
          return unless parts.size == TUI_SESSION_SEGMENTS
          return unless parts[0] == "agent" && parts[2] == TUI_ACCOUNT && parts[3] == TUI_CHANNEL
          return if parts[1].empty? || parts[4].empty?
          {parts[1], parts[4]}
        end

        private def required_field(payload : ::JSON::Any, name : String) : String
          value = payload.as_h?.try(&.[name]?).try(&.as_s?)
          raise ::Sebas::Platform::Store::StoreError.new("#{name} is required") if value.nil? || value.empty?
          value
        end
      end
    end
  end
end
