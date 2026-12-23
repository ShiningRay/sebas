require "./dsl/dsl"

# run 归属会话派生（M9.6-WP2 #737，契约 workflow-exec-agent.md §6）。
# M11.7-WP1 (#993) 抽出为纯函数：Engine#ctx_session_for 与无人值守 run 终态
# 封口的适用判定共用同一口径，避免两处各写一份派生规则。
module Sebas
  module Orchestration
    module RunSession
      DEFAULT = "agent:main:engine:orchestration"

      extend self

      # 配置了 agent 的 workflow 落 `agent:<agent>:engine:orchestration`，
      # 未配置（或去空白后为空）走主账号。
      def for(workflow : DSL::Workflow) : String
        agent = workflow.agent.try(&.strip)
        return DEFAULT if agent.nil? || agent.empty?
        "agent:#{agent}:engine:orchestration"
      end
    end
  end
end
