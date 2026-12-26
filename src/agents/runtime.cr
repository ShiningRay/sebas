require "json"
require "../log"
require "../platform/store/store"
require "../plugins/hook_bus"
require "../providers/providers"
require "../providers/resilience"
require "./request_metrics"
require "../providers/tool_call_parser"
require "../tools/registry"
require "../tools/executor"
require "./context/turn_runtime"
require "./context/agent_execution"

module Sebas
  module Agents
    # turn 循环上下文（M4.5-WP4/#6）：turn 身份三元组 + 当前轮次。
    record TurnContext, session_key : String, turn_id : String, generation : Int64, round : Int32 = 0

    # AgentRuntime（M4.5-WP4/#6）：从 Gateway#agent_turn 抽出的 provider/tool
    # 循环运行时。顺序固定：模型响应 → 工具调用 → 工具结果落库 → drain steer
    # → 下一次模型调用——steer 不取消运行中的工具、不篡改参数，只在轮边界
    # 以 user 消息注入（M4.3-WP1 ReAct 循环语义保持不变）。
    class AgentRuntime
      Log = ::Sebas::Log.for("agents.runtime")

      MAX_TOOL_ROUNDS = 8

      # /stop 终答文本（M6.5-WP3 #266）：网关按此前缀把 turn 任务落 stopped
      STOPPED_TEXT = "(turn stopped: /stop)"

      # steer drain 回调（session_key, turn_id, generation → 注入文本列表）；
      # nil = steer 未装配（无注入，行为与 WP4 之前一致）。
      alias SteerDrain = Proc(String, String, Int64, Array(String))

      # /stop 查询回调（M6.5-WP3 #266）：(session_key, turn_id → 已请求停止)；
      # nil = 未装配（不检查，行为与 WP3 之前一致）。
      alias StopCheck = Proc(String, String, Bool)

      # usage 校准出口（M11.6-WP3 #982，契约 compaction-token-trigger.md §4.4）：
      # (session_key, round, model, usage)。只读指标；回调异常只 warn，不影响 turn。
      alias UsageCallback = Proc(String, Int32, String, ::Sebas::Providers::Usage, Nil)

      # hook 门面（M3-WP5，#17）：agent×2 + llm×4 注入；缺省 disabled 零开销
      property hook_bus : ::Sebas::Plugins::HookBus = ::Sebas::Plugins::HookBus.disabled
      include AgentContextExecution

      # WP3 每轮 ContextBuilder 运行时（gateway 装配；nil 保持直接调用/既有测试路径）。
      property context_runtime : ::Sebas::Context::TurnRuntime? = nil
      property initial_context : ::Sebas::Context::BuiltRound? = nil

      # LLM 请求指标发射器（M7.5-WP2 #452，契约 §7）：nil = 未装配。
      # 装配后每次 provider 调用走流式事件（拿得到 TTFT 与 usage）。
      property metrics_sink : RequestMetrics::Sink? = nil

      # usage 校准出口（#982）：装配 on_usage 或 metrics_sink 任一时请求走流式路径
      # （拿得到 usage）；两者都未装配时保持非流式 complete（行为与 #452 之前一致）。
      property on_usage : UsageCallback? = nil

      # request_id 的序号：同一 turn 内多次调用（含工具轮与上限轮）必须互不相同。
      @request_seq : Int64 = 0_i64

      # 最近一次 on_usage 回调对应的请求是否经备用模型接棒（0 = 主模型/未切换）。
      # 网关据此与成功模型名一并过滤校准样本（M11.6-WP3 #982，契约 §4.4）。
      getter last_usage_fallback_count : Int32 = 0

      # /stop 标记读取（M6.5-WP3 #266）：协作式中断——只在轮边界生效，
      # 不取消运行中的工具、不篡改参数（与 steer 同一边界纪律）
      getter stop_check : StopCheck?

      def initialize(@store : ::Sebas::Platform::Store::Store,
                     @approvals : ::Sebas::Orchestration::Approvals::Center?,
                     @steer_drain : SteerDrain? = nil,
                     @stop_check : StopCheck? = nil)
      end

      # 执行一个 turn 的多轮循环，返回终答文本。调用方（Gateway#agent_turn）
      # 负责：history 重建、工具面衰减/装配、provider 获取、system 文本组装、
      # turn 注册/注销与 turn 结束 flush。
      def run(session_key : String, turn : TurnContext,
              provider : Providers::Provider, executor : Tools::Executor,
              messages : Array(Providers::Message), task_id : String?, event_id : String,
              collab_hops : Int64? = nil) : String
        # agent.turn.before（M3-WP5，#17 §12.11 gate）：可拒绝整个 turn
        verdict = hook_bus.gate("agent.turn.before", hook_context(session_key),
          JSON.parse(%({"agent_id": #{agent_id_of(session_key).to_json}, "session_key": #{session_key.to_json}})),
          idempotency_key: "turn:#{turn.turn_id}")
        if verdict.denied
          Log.warn { "agent turn denied: #{verdict.code}: #{verdict.reason}" }
          return "(turn denied: #{verdict.reason})"
        end
        started = Time.instant
        Log.debug { "agent turn start (session=#{session_key} agent=#{agent_id_of(session_key)} turn=#{turn.turn_id})" }
        text = if ctx = @context_runtime
                 run_rounds_context(session_key, turn, provider, executor, task_id, event_id, collab_hops, ctx)
               else
                 run_rounds(session_key, turn, provider, executor, messages, task_id, event_id, collab_hops)
               end
        if ctx = @context_runtime
          if ctx.fallback_used?
            notice = ctx.fallback_notice
            if !notice.empty? && !text.starts_with?(::Sebas::Context::TurnRuntime.failure_prefix) &&
               text != STOPPED_TEXT && !text.includes?(notice)
              text = "#{text}\n\n#{notice}"
            end
          end
        end
        elapsed_ms = (Time.instant - started).total_milliseconds.to_i64
        status = turn_status(text)
        Log.debug { "agent turn end (session=#{session_key} status=#{status} duration_ms=#{elapsed_ms})" }
        # agent.turn.after（observe）：含成功/失败/中断，不再次启动隐式 turn
        after = JSON.parse(JSON.build do |json|
          json.object do
            json.field "agent_id", agent_id_of(session_key)
            json.field "status", status
            json.field "duration_ms", elapsed_ms
          end
        end)
        hook_bus.observe("agent.turn.after", hook_context(session_key), after)
        text
      end

      private def run_rounds(session_key : String, turn : TurnContext,
                             provider : Providers::Provider, executor : Tools::Executor,
                             messages : Array(Providers::Message), task_id : String?, event_id : String,
                             collab_hops : Int64? = nil) : String
        # 主对话路径副作用台账（M8.4-WP2 #497 契约 §7/§9）：此前 round_ctx 传
        # nil，L3 工具的审批凭证无处落账。台账按 turn 累积，每次工具执行后写回
        # 任务 effects 列（与 fork 成员同口径，_store.update_task_effects_）。
        ledger = Tools::EffectsLedger.new
        (1..MAX_TOOL_ROUNDS).each do |round|
          # /stop 边界一（M6.5-WP3 #266）：provider 调用前——已标记停止则不再
          # 发起新的模型请求，直接收口（在途工具调用不受影响）
          return finish_stopped(task_id, round) if stop_requested?(session_key, turn)
          completion = llm_request(session_key, turn, provider, messages, round)
          # 上游把原生 tool call 丢弃后只回一条普通文本；不能把它当终答或
          # 直接失败，把“未执行”的失败回注给模型，让它在下一次补全里改答。
          next if feedback_tool_unavailable(completion, session_key, messages, task_id, round)
          if failure = completion_failure(completion, session_key, round)
            return failure
          end
          # llm.response.transform（§12.11 transform）：可替换文本；宿主再次
          # 解析与校验（ToolCallParser/终答即解析路径不变）
          call = Providers::ToolCallParser.parse(completion.text)
          return finish_round(task_id, round, completion.text) if call.nil?

          # 工具调用轮：执行（衰减面）→ 结果持久化 + 回注 → drain steer →
          # checkpoint → 下一轮。每次调用独立幂等标识：入站事件 + 轮次。
          messages += [Providers::Message.new("assistant", completion.text)]
          # 对话上下文人工在场（unattended=false）：L3 审批走 pending 等人
          # 工，approvals 装配使 fork 的 L3 门可达（M4.2-WP3 fail-closed）。
          round_ctx = Tools::ToolContext.new(session_key, "", "#{event_id}:r#{round}", @store,
            ledger, @approvals, false, "deny", collab_hops, auto_deliver_final_reply: true)
          # /stop 边界二（M6.5-WP3 #266）：工具启动前——已标记停止则不再启动
          # 尚未执行的工具（在途调用不受影响），落一条 cancelled 结果供审计
          if stop_requested?(session_key, turn)
            @store.append_transcript(session_key, "tool", "#{call.tool}: cancelled (turn stopped)")
            return finish_stopped(task_id, round)
          end
          result = executor.run(call.tool, call.args, round_ctx)
          persist_turn_effects(task_id, ledger)
          outcome = result.ok? ? result.output : "error: #{result.error}"
          Log.info { "react round #{round}: #{call.tool} -> #{result.ok? ? "ok" : "failed"}" }
          # 工具结果持久化到 transcript（role=tool）——checkpoint 语义 =
          # 「本轮结果已落库」，崩溃重放经 history 重建消息上下文
          @store.append_transcript(session_key, "tool", "#{call.tool}: #{outcome}")
          messages << Providers::Message.new("user", "tool result (#{call.tool}): #{outcome}")
          # drain steer（WP4）：工具结果落库后、下一次模型调用前——轮边界
          # 唯一注入点；注入文本按接收顺序追加为 user 消息
          (@steer_drain.try(&.call(session_key, turn.turn_id, turn.generation)) || [] of String).each do |text|
            messages << Providers::Message.new("user", text)
          end
          @store.checkpoint(task_id, round) if task_id
          # /stop 边界三（M6.5-WP3 #266）：工具轮结束——下一轮 provider 调用
          # 之前收口（边界一会在循环头再确认一次）
          return finish_stopped(task_id, round) if stop_requested?(session_key, turn)
        end
        # 轮数上限：不再解析工具调用，要求模型给终答
        final = llm_request(session_key, turn, provider, messages + [Providers::Message.new("user",
          "tool round limit (#{MAX_TOOL_ROUNDS}) reached; give your final answer now without tool calls.")], MAX_TOOL_ROUNDS)
        completion_failure(final, session_key, MAX_TOOL_ROUNDS) || final.text
      end

      # llm.request 域三 hook（§12.11）：before（gate+transform——system_append
      # 追加受控 context，model/provider 由宿主固定）、after（observe usage）、
      # error（observe 重试序号）。model/provider/凭据/endpoint 不暴露给插件。
      private def llm_request(session_key : String, turn : TurnContext, provider : Providers::Provider,
                              messages : Array(Providers::Message), attempt : Int32,
                              context_mode : Bool = false) : Providers::Completion
        request_payload = JSON.parse(%({"provider": #{provider.class.name.split("::").last.to_json}, "model": #{provider.model.to_json}, "message_count": #{messages.size}, "system_append": ""}))
        verdict = hook_bus.gate("llm.request.before", hook_context(session_key), request_payload)
        if verdict.denied
          return Providers::Completion.error("llm hook denied: #{verdict.reason}")
        end
        append_text = verdict.payload.try(&.as_h?).try(&.[]?("system_append")).try(&.as_s?)
        effective = messages
        if append_text && !append_text.empty?
          if context_mode
            raise ::Sebas::Context::ContractError.new(::Sebas::Context::ERROR_AUTHORITY_VIOLATION,
              ::Sebas::Context::TurnRuntime::REQUEST_CONFLICT_MESSAGE)
          end
          effective = [Providers::Message.new("system", append_text)] + messages
        end
        Log.debug { "llm request (session=#{session_key} round=#{attempt} provider=#{provider.class.name.split("::").last} model=#{provider.model} messages=#{effective.size})" }
        Log.debug { "llm messages (session=#{session_key} round=#{attempt}): #{::Sebas.debug_messages(effective.map { |message| {message.role, message.content} })}" }
        completion, elapsed_ms, metrics = complete_provider(
          session_key, turn, provider, effective, attempt)
        if completion.ok?
          Log.debug { "llm response (session=#{session_key} round=#{attempt} provider=#{provider.class.name.split("::").last} model=#{provider.model} duration_ms=#{elapsed_ms}): #{::Sebas.debug_text(completion.text)}" }
        else
          Log.debug { "llm error (session=#{session_key} round=#{attempt} provider=#{provider.class.name.split("::").last} model=#{provider.model} duration_ms=#{elapsed_ms}): #{completion.error}" }
        end
        if completion.ok?
          after = JSON.parse(JSON.build do |json|
            json.object do
              json.field "provider", provider.class.name.split("::").last
              json.field "model", provider.model
              json.field "duration_ms", elapsed_ms
              # 真实归一化 usage（#452）：没装配指标或 provider 未报 usage 时留空对象。
              json.field "usage", (metrics.try(&.usage_json) || JSON.parse("{}"))
            end
          end)
          hook_bus.observe("llm.request.after", hook_context(session_key), after)
          text = completion.text
          tv = hook_bus.transform("llm.response.transform", hook_context(session_key),
            JSON.parse(%({"provider": #{provider.class.name.split("::").last.to_json}, "model": #{provider.model.to_json}, "text": #{text.to_json}})))
          return Providers::Completion.error("llm hook denied: #{tv.reason}") if tv.denied
          replaced = tv.payload.try(&.as_h?).try(&.[]?("text")).try(&.as_s?)
          replaced ? Providers::Completion.new(replaced, nil) : completion
        else
          err = JSON.parse(JSON.build do |json|
            json.object do
              json.field "provider", provider.class.name.split("::").last
              json.field "attempt", attempt
              json.field "error_code", (completion.error || "error")[0, 64]
            end
          end)
          hook_bus.observe("llm.request.error", hook_context(session_key), err)
          completion
        end
      end

      # 单次请求的指标跟踪器（#452）：未装配 sink 时返回 nil，调用方退回非流式路径。
      private def build_metrics_tracker(session_key : String, turn : TurnContext,
                                        provider : Providers::Provider,
                                        messages : Array(Providers::Message),
                                        round : Int32, sink : RequestMetrics::Sink?) : RequestMetrics::Tracker?
        return unless sink
        @request_seq += 1
        RequestMetrics::Tracker.new(
          request_id: "#{turn.turn_id}:r#{round}:#{@request_seq}",
          session_key: session_key,
          turn_id: turn.turn_id,
          round: round,
          provider: provider.class.name.split("::").last,
          model: provider.model,
          sink: sink,
        ).tap(&.start(messages.size))
      end

      # provider 调用分流（#982）：装配 on_usage 或 metrics_sink 任一时走流式 consume_stream，
      # 两者都未装配时保持非流式 complete；成功且 usage 到达时通知 on_usage。
      private def complete_provider(session_key : String, turn : TurnContext,
                                    provider : Providers::Provider,
                                    effective : Array(Providers::Message),
                                    attempt : Int32) : Tuple(Providers::Completion, Int64, RequestMetrics::Tracker?)
        started = Time.instant
        metrics = build_metrics_tracker(session_key, turn, provider, effective, attempt, @metrics_sink)
        # 仅装配 on_usage 时 tracker 用空 sink：只为拿 usage，不产生 TUI 指标事件。
        usage_sink = @on_usage ? ->(_name : String, _payload : ::JSON::Any) { nil } : nil
        tracker = metrics || build_metrics_tracker(session_key, turn, provider, effective, attempt, usage_sink)
        completion = tracker ? consume_stream(provider, effective, tracker) : provider.complete(effective)
        notify_usage(session_key, attempt, tracker) if completion.ok?
        elapsed_ms = (Time.instant - started).total_milliseconds.to_i64
        {completion, elapsed_ms, metrics}
      end

      # usage 出口（#982）：只读、异常只 warn 不影响 turn；usage 缺失/请求失败不回调。
      private def notify_usage(session_key : String, round : Int32,
                               tracker : RequestMetrics::Tracker?) : Nil
        active = tracker || return
        callback = @on_usage || return
        usage = active.usage || return
        @last_usage_fallback_count = active.fallback_count
        callback.call(session_key, round, active.model, usage)
      rescue ex : ::Exception
        Log.warn(exception: ex) { "usage callback failed (session=#{session_key} round=#{round})" }
      end

      # 流式消费：事件只喂给跟踪器（进度节流与 TTFT 都在那里），文本仍由跟踪器
      # 累积成 Completion——工具循环看到的与原先 complete 的返回值同形。
      private def consume_stream(provider : Providers::Provider,
                                 messages : Array(Providers::Message),
                                 tracker : RequestMetrics::Tracker) : Providers::Completion
        provider.stream(messages) { |event| tracker.observe(event) }
        # attempt 归属（§6.6）：必须在 finish 之前回填，否则 completed 事件已带着 0 发出。
        if resilient = provider.as?(Providers::ResilientProvider)
          if report = resilient.last_report
            tracker.attach_report(report)
          end
        end
        tracker.finish
        tracker.completion
      rescue ex : ::Exception
        # provider 直接抛异常（没走事件通道）：记失败、不留 usage，turn 不因此炸掉。
        Log.warn(exception: ex) { "provider stream failed" }
        tracker.fail_with("provider_exception", "provider stream failed: #{ex.message}")
        tracker.finish
        Providers::Completion.error(tracker.error_message || "provider stream failed")
      end

      private def hook_context(session_key : String) : JSON::Any
        JSON.parse(%({"session_key": #{session_key.to_json}}))
      end

      private def agent_id_of(session_key : String) : String
        session_key.split(":")[1]? || ""
      end

      # provider 失败/上游“请求会话外工具”文本的终答拦截：nil = 可继续按正常文本
      # 处理（工具循环或终答路径）。上游把该提示当普通 content 返回时不是最终回答，
      # 转为中文失败提示，避免原文透传且 turn 被记成 success。
      private def completion_failure(completion : Providers::Completion, session_key : String, round : Int32) : String?
        unless completion.ok?
          Log.error { "provider error: #{completion.error}" }
          return provider_error_reply(completion.error, session_key)
        end
        return unless Providers::ErrorText.tool_unavailable_content?(completion.text)
        Log.warn { "provider content requested an unavailable tool; converted to failure (session=#{session_key} round=#{round})" }
        Providers::ErrorText.tool_unavailable_reply
      end

      # Provider 失败的用户可见回复：模型不存在等可诊断错误用中文提示；
      # 其它错误保持既有 (provider error: ...) 形态（turn_status / e2e 靠此前缀识别）。
      private def provider_error_reply(error : String?, session_key : String) : String
        reason = error.to_s
        Providers::ErrorText.user_reply(reason, agent_id_of(session_key)) || "(provider error: #{reason})"
      end

      # 终答轮收尾：checkpoint（终答轮也计入 phase）+ 返回终答
      # 台账写回（M8.4-WP2 #497）：无 task_id 的临时轮次不落账（没有可挂的审计
      # 载体）；有 task_id 时整份覆盖，值是本 turn 累积的 full ledger。
      private def persist_turn_effects(task_id : String?, ledger : Tools::EffectsLedger) : Nil
        return unless task_id
        return if ledger.entries.empty?
        @store.update_task_effects(task_id, ledger.entries.map(&.to_json_object).to_json)
      end

      private def finish_round(task_id : String?, round : Int32, text : String) : String
        @store.checkpoint(task_id, round) if task_id
        text
      end

      # /stop 收口（M6.5-WP3 #266）：记录已完成的轮次后返回统一终答文本
      private def finish_stopped(task_id : String?, round : Int32) : String
        @store.checkpoint(task_id, round) if task_id
        Log.info { "turn stopped by /stop (round=#{round})" }
        STOPPED_TEXT
      end

      # 停止标记查询（回调未装配 = 未停止）
      private def stop_requested?(session_key : String, turn : TurnContext) : Bool
        @stop_check.try(&.call(session_key, turn.turn_id)) || false
      end

      # agent.turn.after 的状态口径（M6.5-WP3 #266 增 stopped）
      private def turn_status(text : String) : String
        return "stopped" if text == STOPPED_TEXT
        return "error" if Providers::ErrorText.provider_failure_reply?(text) ||
                          text.starts_with?("(turn denied") ||
                          text.starts_with?(::Sebas::Context::TurnRuntime.failure_prefix)
        "success"
      end

      # 上游把原生 tool call 丢弃后只回一条普通文本：把“未执行”的失败回注
      # 给模型并返回 true，由 round 循环 next 再请求一次补全。
      private def feedback_tool_unavailable(completion : Providers::Completion,
                                            session_key : String,
                                            messages : Array(Providers::Message),
                                            task_id : String?, round : Int32) : Bool
        return false unless completion.ok? && Providers::ErrorText.tool_unavailable_content?(completion.text)
        Log.warn { "provider content requested an unavailable tool; fed back to model (session=#{session_key} round=#{round})" }
        messages << Providers::Message.new("assistant", completion.text)
        messages << Providers::Message.new("user", Providers::ErrorText.tool_unavailable_feedback)
        @store.append_transcript(session_key, "tool",
          "unavailable tool: model attempted a tool not offered in this session; not executed")
        @store.checkpoint(task_id, round) if task_id
        true
      end
    end
  end
end
