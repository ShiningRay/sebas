require "./dsl/dsl"
require "../platform/config/schema"

# run 归属会话派生（M9.6-WP2 #737，契约 workflow-exec-agent.md §4/§5；solo 扩展见 spec §3/§7）。
# M11.7-WP1 (#993) 抽出为纯函数：Engine#ctx_session_for 与无人值守 run 终态
# 封口的适用判定共用同一口径，避免两处各写一份派生规则。
module Sebas
  module Orchestration
    module RunSession
      DEFAULT_AGENT = ::Sebas::Platform::Config::DEFAULT_AGENT_ID
      DEFAULT       = "agent:#{DEFAULT_AGENT}:engine:orchestration"

      extend self

      # 无配置快照的纯派生：显式 workflow.agent（去空白非空）优先，否则 default_agent（缺省 main）。
      def for(workflow : DSL::Workflow, default_agent : String = DEFAULT_AGENT) : String
        session_key_for(workflow, agent_id(workflow, default_agent))
      end

      # 带配置快照的派生：solo 强制归唯一 agent（即使热切换前注册的旧 workflow 对象仍带别的 agent）；
      # 非 solo 沿用 workflow.agent > main。
      def for(workflow : DSL::Workflow, config : ::Sebas::Platform::Config::Config) : String
        session_key_for(workflow, agent_id(workflow, config))
      end

      # 归属会话键单点（M13.2-WP1 #1274，契约 workflow-agent-turn.md §4.2）：含 agent.turn
      # 的 workflow 按 workflow 派生专属会话 `agent:<owner>:engine:workflow:<wf_id>`——回合
      # 写入、串行锁键与 M11.7 终态封口共用这一会话；纯工具 workflow 保持
      # `agent:<owner>:engine:orchestration` 逐字不变。
      private def session_key_for(workflow : DSL::Workflow, owner : String) : String
        if workflow.actions.any? { |action| action.tool == "agent.turn" }
          "agent:#{owner}:engine:workflow:#{workflow.id}"
        else
          "agent:#{owner}:engine:orchestration"
        end
      end

      def agent_id(workflow : DSL::Workflow, default_agent : String = DEFAULT_AGENT) : String
        explicit = clean(workflow.agent)
        return explicit if explicit
        clean(default_agent) || DEFAULT_AGENT
      end

      def agent_id(workflow : DSL::Workflow, config : ::Sebas::Platform::Config::Config) : String
        return config.solo_agent_id || DEFAULT_AGENT if config.solo?
        agent_id(workflow, DEFAULT_AGENT)
      end

      # webhook 归属会话键：五段形状 `agent:<owner>:hooks:webhook:<name>`。
      # force_default=true（solo）强制 default_agent；否则 agent（去空白非空）> default_agent > main。
      def hook(name : String, agent : String? = nil, default_agent : String = DEFAULT_AGENT,
               force_default : Bool = false) : String
        owner = if force_default
                  clean(default_agent) || DEFAULT_AGENT
                else
                  clean(agent) || clean(default_agent) || DEFAULT_AGENT
                end
        "agent:#{owner}:hooks:webhook:#{name}"
      end

      # solo 下把 `agent:<owner>:...` 会话键的 agent 段锁到唯一 agent，保留账号/渠道/peer 或 engine 后缀；
      # 非 solo（或非法单 agent 快照、非 agent: 前缀键）原样返回，不改写。
      def lock_owner(session : String, config : ::Sebas::Platform::Config::Config) : String
        return session unless config.solo?
        solo_id = config.solo_agent_id || return session
        parts = session.split(":")
        return session if parts.size < 2 || parts[0] != "agent"
        parts[1] = solo_id
        parts.join(":")
      end

      private def clean(value : String?) : String?
        stripped = value.try(&.strip)
        stripped unless stripped.nil? || stripped.empty?
      end
    end
  end
end
