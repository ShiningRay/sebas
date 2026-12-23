require "./dsl/dsl"
require "./run_session"
require "../sessions/compaction/settings"

# 无人值守 run 终态封口的适用判定（M11.7-WP1 #993，契约
# compaction-run-terminal-seal.md §4.1）。纯函数：不读 Config::CURRENT、不做 IO；
# run 起始登记（WP2）与终态封口（WP3）共用这一处判定，全部条件满足才适用。
module Sebas
  module Orchestration
    module RunEndCompaction
      # 无人值守触发闭集（§4.1 条件 3）。当前 DSL 的 trigger.type 闭集与它一致，
      # 写出闭集是为了将来「对话发起的 run」默认落在判定之外。
      UNATTENDED_TRIGGERS = %w[cron event webhook account]

      # hook 会话键形状：`agent:<owner>:hooks:webhook:<name>`（§4.1 条件 4）。
      HOOK_SESSION_KEY = /\Aagent:[^:]+:hooks:webhook:[^:]+\z/

      extend self

      # 是否适用：workflow 未关闭、该 agent 的 compaction 未整体关闭、触发类型属
      # 无人值守闭集、ctx_session 是内部归属会话或 hook 会话键。
      def applicable?(workflow : DSL::Workflow, ctx_session : String,
                      config : ::Sebas::Platform::Config::Config) : Bool
        return false unless seal_enabled?(workflow)
        return false unless UNATTENDED_TRIGGERS.includes?(workflow.trigger.type)
        return false unless ::Sebas::Sessions::Compaction::Settings.resolve(config, agent_id(workflow)).enabled
        internal_session?(workflow, ctx_session)
      end

      # workflow 级关闭开关（§4.6）：缺省（无 compaction 块）为真。
      def seal_enabled?(workflow : DSL::Workflow) : Bool
        workflow.compaction.try(&.seal_on_run_end) != false
      end

      # agent 口径（§4.2）：workflow 的 agent 去空白，空则 main。
      def agent_id(workflow : DSL::Workflow) : String
        agent = workflow.agent.try(&.strip)
        return "main" if agent.nil? || agent.empty?
        agent
      end

      # 内部会话（§4.1 条件 4）：等于 ctx_session_for(workflow)，或 hook 会话键形状。
      def internal_session?(workflow : DSL::Workflow, ctx_session : String) : Bool
        ctx_session == RunSession.for(workflow) || HOOK_SESSION_KEY.matches?(ctx_session)
      end
    end
  end
end
