# 对话层命令统一入口（M8.6-WP1 #653，Proposal chat-slash-commands A1/A3/A5）。
#
# 入口约束：命令识别只在此处分发——`schedule_input`（TUI 分支内、admission 前）
# 与批次派发兜底路径都调 `dispatch_chat_command`；handler 专用判定（/steer
# 前缀、/stop 整词）仅在注册表命中后使用，不再作为第一判定。
require "./command_registry"
require "./gateway_control"
require "./gateway_steer"

module Sebas
  module Platform
    module CLI
      # 命令分发与回执（include mixin，实例变量由宿主 Gateway 提供）。
      module GatewayCommands
        Log = Sebas::Log.for("gateway.commands")

        # 命令判定用文本：email 入站先剥离引用块与签名（#656，只影响判定）。
        private def command_dispatch_content(message : Bus::InboundMessage) : String
          return message.content unless message.channel_type == "email"
          CommandRegistry.strip_email_quote_junk(message.content)
        end

        # 统一命令入口：返回 true = 已按命令处理（调用方直接返回，不进批次）。
        private def dispatch_chat_command(message : Bus::InboundMessage, session_key : String,
                                          record_intent : Bool = false) : Bool
          # 总开关（#655 §6）：false 时全部命令按普通聊天文本处理（回到现状）。
          return false unless @config.gateway.commands.enabled?

          # email 引用剥离（#656）：引用块里的 `/stop` 是引用内容而非指令；剥离只影响
          # 判定，入会话正文保持原样（message.content 不改）。
          lookup = CommandRegistry.parse(command_dispatch_content(message))
          case lookup.kind
          when CommandRegistry::Kind::NotACommand
            false
          when CommandRegistry::Kind::Unknown
            # A3：符合文法但未注册——显式回执，不进批次、不送 LLM、不写 transcript。
            reply_unknown_command(message, session_key, lookup.name, record_intent)
            true
          when CommandRegistry::Kind::Invalid
            # 已注册命令的参数/形式非法：立即回错误回执，不进批次、不送 LLM、不写 transcript。
            reply_command_error(message, session_key,
              lookup.error || "error: invalid command（可用 /help 查看）", record_intent)
            true
          else
            spec = lookup.spec
            return false unless spec
            handled = begin
              run_command_handler(message, session_key, spec, lookup.args, record_intent)
            rescue ex
              Log.error(exception: ex) { "command /#{spec.name} failed (event=#{message.event_id} session=#{session_key})" }
              reply_command_error(message, session_key,
                "error: /#{spec.name} failed: #{ex.message}", record_intent, status: "failed")
              true
            end
            # 注册表命中后绝不能静默落回聊天/LLM：handler 漏接时回显式错误。
            unless handled
              reply_command_error(message, session_key,
                "error: /#{spec.name} could not be executed（可用 /help 查看）", record_intent,
                status: "failed")
              return true
            end
            true
          end
        end

        # 命令分发表：spec 名 → handler（注册表为唯一事实源，此处只做路由）。
        private def run_command_handler(message : Bus::InboundMessage, session_key : String,
                                        spec : CommandRegistry::Spec, args : String,
                                        record_intent : Bool) : Bool
          case spec.name
          when "help"    then handle_help_command(message, session_key, record_intent)
          when "status"  then handle_status_command(message, session_key, record_intent)
          when "new"     then handle_new_command(message, session_key, record_intent)
          when "stop"    then handle_stop_command(message, session_key, record_intent, matched: true)
          when "flush"   then handle_flush_command(message, session_key, record_intent, matched: true)
          when "steer"   then handle_steer_command(message, session_key, record_intent, args)
          when "approve" then handle_approval_command(message, session_key, "approve", args, record_intent)
          when "deny"    then handle_approval_command(message, session_key, "deny", args, record_intent)
          when "fork"    then handle_fork_slash_command(message, session_key, args, record_intent)
          else                false
          end
        end

        # 归档会话写拒绝（M4.4-WP3：归档可查不可写）；A4 只读命令（/help、/status）
        # 放行。命中拒绝返回 true（调用方直接 return）。
        private def reject_archived_write(message : Bus::InboundMessage, session_key : String) : Bool
          return false unless @lifecycle_store.archived?(session_key)
          return false if CommandRegistry.parse(command_dispatch_content(message)).spec.try(&.read_only?)
          Log.warn { "audit: write rejected for archived session #{session_key} (event=#{message.event_id})" }
          @store.finish_intent(message.event_id, "failed")
          true
        end

        # /help：由注册表渲染（与 commands.list 同源，A6）。
        private def handle_help_command(message : Bus::InboundMessage, session_key : String,
                                        record_intent : Bool = false) : Bool
          return true unless begin_control_intent(message, record_intent)
          receipt = CommandRegistry.help_text(message.channel_type)
          reply_control_receipt(message, session_key, receipt)
          @store.finish_intent(message.event_id, "done") if record_intent
          Log.info { "help command (event=#{message.event_id} session=#{session_key})" }
          true
        end

        # /status（A7）：只读聚合当前会话状态。单条多行纯文本；不写 transcript
        # （归档会话上也可用），不触发调度副作用。字段口径与 §6：lifecycle、
        # batch_mode/steer、在途 turn 与 stop 标记、pending 队列负载、queued steer。
        private def handle_status_command(message : Bus::InboundMessage, session_key : String,
                                          record_intent : Bool = false) : Bool
          return true unless begin_control_intent(message, record_intent)
          reply_control_receipt(message, session_key, status_receipt(session_key))
          @store.finish_intent(message.event_id, "done") if record_intent
          Log.info { "status command (event=#{message.event_id} session=#{session_key} result=ok)" }
          true
        end

        # 状态聚合：全部字段取自既有状态源，不缓存、不写库（A7 可核对）。
        private def status_receipt(session_key : String) : String
          lifecycle_status = (@lifecycle_store.get(session_key).try(&.status)) || "unknown"
          snapshot = status_policy_snapshot(session_key)
          lease = @steer_registry.lease(session_key)
          turn = lease ? lease.turn_id : "none"
          stop = if lease
                   @steer_registry.stop_requested?(session_key, lease.turn_id) ? "yes" : "no"
                 else
                   "n/a"
                 end
          load = @scheduling.pending_load(session_key)
          batches = load["batches"].as_i64? || 0_i64
          bytes = load["bytes"].as_i64? || 0_i64
          in_flight = @scheduling.in_flight_batch(session_key) || "none"
          queued = @store.session_steers(session_key, "queued").size
          [
            "status session=#{session_key}",
            "lifecycle=#{lifecycle_status}",
            "batch_mode=#{snapshot.batch_mode} steer=#{snapshot.steer_enabled? ? "on" : "off"}",
            "turn=#{turn} stop_requested=#{stop}",
            "pending_batches=#{batches} pending_bytes=#{bytes} in_flight=#{in_flight}",
            "queued_steers=#{queued}",
          ].join('\n')
        end

        # 与 admission 同源的策略解析（gateway 默认 + agent 会话覆盖）。
        private def status_policy_snapshot(session_key : String)
          parts = session_key.split(':', 5)
          agent = parts.size > 1 ? @config.agents[parts[1]]? : nil
          Sessions::Scheduling::Policy.resolve_session(@config.gateway.session, agent.try(&.session))
        end

        # /new（M8.6-WP4 #656）：封存当前话题段并开启新话题。摘要走与闲置封口
        # 同一套 runner/compactor（锚点口径一致）；空段直接封口不花 LLM；有
        # collecting 桶先隐式 /flush 再封段；活跃 turn / fork / 归档均拒绝。
        private def handle_new_command(message : Bus::InboundMessage, session_key : String,
                                       record_intent : Bool = false) : Bool
          return true unless begin_control_intent(message, record_intent)
          return true if reject_control_on_archived(message, session_key, "new")

          if reason = new_command_rejection(session_key)
            reply_control_receipt(message, session_key, reason)
            @store.finish_intent(message.event_id, "failed") if record_intent
            Log.info { "new rejected (event=#{message.event_id} session=#{session_key} reason=#{reason})" }
            return true
          end

          # 收集态没有生命：/new 的最终决定权威，先封存桶再封段，防桶内消息跨段。
          @scheduling.flush_current_bucket(session_key, message.peer, message.channel_type)

          if open = @store.open_topic_segment(session_key)
            seal_for_new_command(message, session_key, open, record_intent)
          else
            reply_control_receipt(message, session_key, "new: no open topic segment")
            @store.finish_intent(message.event_id, "done") if record_intent
          end
          true
        end

        # 会话态拒绝原因（nil = 可执行）：fork 只读；活跃 turn 提示先 /stop。
        private def new_command_rejection(session_key : String) : String?
          if @lifecycle_store.get(session_key).try(&.kind) == "fork_child"
            return "new rejected: fork sessions are read-only"
          end
          if lease = @steer_registry.lease(session_key)
            return "new rejected: turn in flight (turn=#{lease.turn_id}); send /stop first"
          end
          nil
        end

        # 封段 + 回执：锚点取封口前最后一行的快照尾；压缩失败与锚点越界显式失败，
        # 不静默封错段。
        private def seal_for_new_command(message : Bus::InboundMessage, session_key : String,
                                         open : ::Sebas::Platform::Store::TopicSegment,
                                         record_intent : Bool) : Nil
          anchor = @store.last_transcript_id(session_key) || (open.first_transcript_id - 1)
          transcript = @store.transcripts(session_key, open.first_transcript_id - 1).map(&.content)
          result = seal_new_segment(session_key, anchor, transcript)
          if result
            reply_control_receipt(message, session_key, "sealed segment #{result.sealed.segment_id}")
            Log.info { "new command sealed segment #{result.sealed.segment_id} (event=#{message.event_id} session=#{session_key})" }
            @store.finish_intent(message.event_id, "done") if record_intent
          else
            reply_control_receipt(message, session_key, "new: no open topic segment")
            @store.finish_intent(message.event_id, "done") if record_intent
          end
        rescue ex : ::Exception
          Log.error(exception: ex) { "new: seal failed (session=#{session_key})" }
          reply_control_receipt(message, session_key, "new failed: seal error (#{ex.message})")
          @store.finish_intent(message.event_id, "failed") if record_intent
        end

        # 摘要压缩仅对非空段生效；压缩器未装配（测试/降级）按 §12.11 只封段。
        private def seal_new_segment(session_key : String, anchor : Int64,
                                     transcript : Array(String)) : ::Sebas::Platform::Store::TopicSegmentSeal?
          return @lifecycle_store.seal_segment(session_key, anchor) if transcript.empty?
          sealer = @idle_sealer
          return @lifecycle_store.seal_segment(session_key, anchor) unless sealer

          sealed = nil.as(::Sebas::Platform::Store::TopicSegmentSeal?)
          sealer.runner.run(sealer.compactor, session_key, transcript) do |result|
            sealed = @lifecycle_store.seal_segment(session_key, anchor,
              ::Sebas::Platform::Store::TopicSegmentSummary.new(result.summary, result.summary_tokens))
          end
          sealed
        end

        # A3 未知命令回执：单行、纯文本；不写 transcript。记录 intent 仅为
        # 重投去重与审计（重复投递只收口，不重复回执）。
        private def reply_unknown_command(message : Bus::InboundMessage, session_key : String,
                                          name : String, record_intent : Bool) : Nil
          return unless begin_control_intent(message, record_intent)
          receipt = "unknown command: /#{name}（可用 /help 查看）"
          send_receipt(message, session_key, receipt)
          @store.finish_intent(message.event_id, "done") if record_intent
          Log.info { "audit: unknown command /#{name} (event=#{message.event_id} session=#{session_key})" }
        end

        # 非法命令/执行失败回执：单行纯文本，立即经 message.send 返回；不写
        # transcript（错误控制行不进入后续 turn 上下文）。intent 幂等收口。
        private def reply_command_error(message : Bus::InboundMessage, session_key : String,
                                        receipt : String, record_intent : Bool,
                                        status : String = "done") : Nil
          return unless begin_control_intent(message, record_intent)
          send_receipt(message, session_key, receipt)
          @store.finish_intent(message.event_id, status) if record_intent
          Log.info { "audit: command error receipt (event=#{message.event_id} session=#{session_key} receipt=#{receipt})" }
        end

        # /approve、/deny（M8.6-WP3 #655，A4/A5）：提升命令，先过白名单
        # （fail-closed，空 = 全拒）；未授权显式回执并记审计，不产生审批副作用。
        # 回执只声明「已受理」事实（approved/denied/拒绝原因），不改审批语义。
        private def handle_approval_command(message : Bus::InboundMessage, session_key : String,
                                            command : String, args : String,
                                            record_intent : Bool = false) : Bool
          return true unless begin_control_intent(message, record_intent)
          return true if reject_control_on_archived(message, session_key, command)

          receipt = approval_receipt(message, command, args)
          reply_control_receipt(message, session_key, receipt)
          @store.finish_intent(message.event_id, "done") if record_intent
          Log.info { "audit: #{command} command (event=#{message.event_id} session=#{session_key} result=#{receipt})" }
          true
        end

        # 回执判定顺序：授权 → 参数 → 目标状态（未知/已决/过期/deny-only）→ 决策。
        # 过期与已决分开解释：过期由 center 收口（decide 移除 pending 并广播
        # expired），已决指 memo 已存在（重复投递 / 另一入口先决）。
        private def approval_receipt(message : Bus::InboundMessage, command : String,
                                     args : String) : String
          id = args.strip
          return "usage: /#{command} <id>" if id.empty?

          identity = approval_identity(message)
          allowlist = @config.gateway.commands.elevated_allow_from
          unless CommandRegistry.elevated_allowed?(allowlist, message.channel_type,
                   message.account_id, message.peer)
            Log.warn { "audit: #{command} not authorized (event=#{message.event_id} peer=#{identity})" }
            return "not authorized: /#{command} requires gateway.commands.elevated_allow_from"
          end

          request = @approvals.pending_requests.find { |pending| pending.id == id }
          if request.nil?
            memo = @store.memo_get("decision:#{id}")
            return "unknown approval id: #{id}" unless memo
            # 超时路径也写 memo（timeout deny，fail-closed）：语义是过期而非「已决」
            return memo.starts_with?("timeout deny") ? "expired: #{id} (no decision applied)" : "already decided: #{id}"
          end

          if request.deadline <= Orchestration::Approvals.now
            # 收口 center 侧 pending（decide 对过期决策不写 memo，等待侧仍 deny）
            command == "approve" ? @approvals.approve(id, identity) : @approvals.deny(id, identity)
            return "expired: #{id} (no decision applied)"
          end

          if command == "approve"
            return "approval refused: summary truncated, deny only (#{id})" if request.deny_only
            @approvals.approve(id, identity) ? "approved #{id}" : "already decided: #{id}"
          else
            @approvals.deny(id, identity) ? "denied #{id}" : "already decided: #{id}"
          end
        end

        # by 记为渠道身份（A4）：channel:account:peer，例如 email:main:boss@example.com。
        private def approval_identity(message : Bus::InboundMessage) : String
          "#{message.channel_type}:#{message.account_id}:#{message.peer}"
        end

        # 只发回执、不写 transcript 的发送路径（未知命令专用）。
        private def send_receipt(message : Bus::InboundMessage, session_key : String,
                                 receipt : String) : Nil
          # 回复显式带来源账号（M10.2-WP2 #876）：缺 account 取同渠道首个 adapter 会串号
          send_args = JSON.parse({channel: message.channel_type, account: message.account_id,
                                  peer: message.peer, content: receipt}.to_json)
          result = @executor.run("message.send", send_args,
            Tools::ToolContext.new(session_key, message.account_id, message.event_id, @store))
          Log.warn { "command receipt send failed (event=#{message.event_id}): #{result.error}" } unless result.ok?
        rescue ex
          Log.warn(exception: ex) { "command receipt send failed (event=#{message.event_id})" }
        end
      end
    end
  end
end
