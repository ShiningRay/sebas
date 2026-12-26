require "json"
require "../../agents/agent_roster"
require "../../agents/context/builtin_builder"
require "../../agents/context/contract"
require "../../agents/context/settings"
require "../../agents/context/token_budget"
require "../../agents/context/turn_runtime"
require "../../agents/memory/injection"
require "../../agents/memory/settings"
require "../../agents/reception/reception"
require "../../sessions/compaction/settings"
require "../../sessions/context_history"
require "../config/reload"

# 每轮上下文接线与请求变换边界（M12.7-WP3 #1156，契约 §7）：
# - 从 turn 起始配置/插件版本快照组装宿主强制段、话题段历史与记忆只读视图；
# - 每轮（首轮与 ReAct 迭代）经 Context::TurnRuntime 调用 ContextBuilder，
#   把输出转成 Provider 实际 messages（宿主强制段合并回既有 system 形态）；
# - Gateway 可注入 context_builder_resolver（WP5 插件派发 seam；缺省 plugin:<id>
#   视为 contract_unavailable，由 on_error 决定 fail-closed 或 builtin 回退）；
# - 不把逻辑堆进 400 行体量闸文件 gateway_dispatch.cr。
module Sebas
  module Platform
    module CLI
      module GatewayContext
        record HostPromptBundle,
          segments : Array(::Sebas::Context::MandatorySegment),
          memory_entries : Array(::Sebas::Context::MemoryEntryView)

        record ContextTurnSetup,
          runtime : ::Sebas::Context::TurnRuntime,
          initial : ::Sebas::Context::BuiltRound

        # WP5 插件派发 seam；测试可注入以实现捕获/失败/版本快照验证。
        property context_builder_resolver : Proc(String, ::Sebas::Context::BuilderSnapshot)? = nil

        private def build_host_prompt_bundle(agent_name : String, agent : Config::AgentConfig,
                                             session_key : String, registry : Tools::Registry,
                                             front_desk : Bool,
                                             config : Config::Config) : HostPromptBundle
          segments = [] of ::Sebas::Context::MandatorySegment
          memory_entries = [] of ::Sebas::Context::MemoryEntryView
          identity_text = identity_injection_text(agent_name, agent, session_key, config)
          unless identity_text.empty?
            segments << mandatory_segment("identity", identity_text, "host:identity")
          end
          inject = ::Sebas::Agents::Memory::Settings.resolve(config, agent_name).inject
          if inject.enabled
            sections = ::Sebas::Agents::Memory::Injection.sections_for_agent(
              @agent_registry.root / agent_name, inject)
            sections.each do |section|
              segments << mandatory_segment(section.kind, section.content, "host:#{section.kind}")
              memory_entries << ::Sebas::Context::MemoryEntryView.new(
                "memory:#{section.kind}", section.kind, section.content, source: "layer")
            end
          end
          skills_text = agent_skills_text(agent_name, agent, session_key)
          unless skills_text.empty?
            segments << mandatory_segment("system", skills_text, "host:skills")
          end
          tool_parts = tool_protocol_parts(registry)
          segments << mandatory_segment("system", tool_parts[:system], "host:tool_system")
          segments << mandatory_segment("approval", tool_parts[:approval], "host:tool_approval")
          segments << mandatory_segment("security", tool_parts[:security], "host:tool_security")
          if registry.find("agents.list")
            roster_text = ::Sebas::Agents::AgentRoster.prompt(config.agents)
            unless roster_text.empty?
              segments << mandatory_segment("system", roster_text, "host:roster")
            end
          end
          if front_desk
            segments << mandatory_segment("system",
              ::Sebas::Agents::Reception.referral_prompt, "host:referral")
          end
          drops_text = inbound_drops_prompt(session_key)
          unless drops_text.empty?
            segments << mandatory_segment("system", drops_text, "host:drops")
          end
          HostPromptBundle.new(segments, memory_entries)
        end

        private def mandatory_segment(kind : String, content : String,
                                      message_id : String) : ::Sebas::Context::MandatorySegment
          ::Sebas::Context::MandatorySegment.new(kind, content, "system", message_id)
        end

        private def load_topic_history(session_key : String, agent_name : String,
                                       config : Config::Config) : ::Sebas::Sessions::ContextHistory::TopicHistory
          kind = @lifecycle_store.get(session_key).try(&.kind) || "user"
          prefix = Sessions::Compaction::Settings.resolve(config, agent_name).prefix_segments
          ::Sebas::Sessions::ContextHistory.load_topic(@store, session_key, kind, prefix)
        end

        private def build_mandatory_segments(host_segments : Array(::Sebas::Context::MandatorySegment),
                                             topic : ::Sebas::Sessions::ContextHistory::TopicHistory) \
           : Array(::Sebas::Context::MandatorySegment)
            segments = host_segments.dup
            if summary = topic.summary_segment
              segments << summary
            end
            segments
          end

        private def current_user_input(session_key : String) : String
          rows = @store.transcripts(session_key)
          rows.reverse_each do |row|
            return row.content if row.role == "user"
          end
          ""
        end

        private def context_scope(session_key : String, agent_name : String,
                                  turn_id : String) : ::Sebas::Context::TrustedScope
          parts = session_key.split(":")
          account = parts.size > 2 ? parts[2] : nil
          ::Sebas::Context::TrustedScope.new(session_key, agent_name,
            account_id: account, turn_id: turn_id)
        end

        private def resolve_builder_snapshot(config : Config::Config, agent_name : String,
                                             window : Int32) : ::Sebas::Context::BuilderSnapshot
          settings = ::Sebas::Context::Settings.resolve(config, agent_name)
          if settings.builtin_builder?
            builder = ::Sebas::Context::BuiltinContextBuilder.new(window: window)
            return ::Sebas::Context::BuilderSnapshot.builtin(builder)
          end
          plugin_id = settings.builder_plugin_id
          unless plugin_id
            return ::Sebas::Context::BuilderSnapshot.unavailable("invalid",
              "invalid context builder selection")
          end
          resolver = @context_builder_resolver
          unless resolver
            return ::Sebas::Context::BuilderSnapshot.unavailable(plugin_id)
          end
          begin
            resolver.call(plugin_id)
          rescue
            ::Sebas::Context::BuilderSnapshot.unavailable(plugin_id,
              "context builder resolver failed")
          end
        end

        private def build_context_turn(agent_name : String, agent : Config::AgentConfig,
                                       session_key : String, registry : Tools::Registry,
                                       front_desk : Bool, config : Config::Config,
                                       window : Int32, turn_id : String,
                                       provider_model : String,
                                       bundle : HostPromptBundle? = nil) : ContextTurnSetup
          settings = ::Sebas::Context::Settings.resolve(config, agent_name)
          snapshot = resolve_builder_snapshot(config, agent_name, window)
          host_bundle = bundle || build_host_prompt_bundle(
            agent_name, agent, session_key, registry, front_desk, config)
          topic = load_topic_history(session_key, agent_name, config)
          mandatory = build_mandatory_segments(host_bundle.segments, topic)
          scope = context_scope(session_key, agent_name, turn_id)
          model = ::Sebas::Context::ModelContext.new(
            provider: agent.provider || agent.provider_ref, model: provider_model)
          memory = ::Sebas::Context::MemoryView.new(host_bundle.memory_entries)
          budget = ::Sebas::Context::TokenBudget.new(max_tokens: settings.budget_tokens)
          input = current_user_input(session_key)
          runtime = ::Sebas::Context::TurnRuntime.new(scope, settings, snapshot,
            mandatory, host_bundle.segments, topic.view, memory, model, budget, window, input)
          initial = runtime.build_round([] of ::Sebas::Context::ContextMessage, 1)
          ContextTurnSetup.new(runtime, initial)
        end

        private def rebuild_context_turn(setup : ContextTurnSetup,
                                         agent_name : String, session_key : String,
                                         config : Config::Config,
                                         bundle : HostPromptBundle) : ContextTurnSetup
          topic = load_topic_history(session_key, agent_name, config)
          mandatory = build_mandatory_segments(bundle.segments, topic)
          runtime = setup.runtime.with_topic_context(topic.view, mandatory)
          initial = runtime.build_round([] of ::Sebas::Context::ContextMessage, 1)
          ContextTurnSetup.new(runtime, initial)
        end
      end
    end
  end
end
