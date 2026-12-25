require "json"
require "./result"
require "../../tools/face"
require "../../tools/view_projection"
require "../../platform/config/schema"
require "../../agents/reception/reception"

# 工具面只读视图（M9.3-WP2 #715，契约 capability-admin-view.md §3.2）。
#
# `tools.list` 报的是 turn 期真值，不是配置白名单：同一 `Tools::Face.build`
# 装两次——全集（`allow=["*"]`、不收窄）与生效面（该 agent 的 allow + front-desk
# 收窄）——差集就是「被 allow 裁掉 / 被前台档收窄」的部分，`Face#excluded` 给出
# 词表口径（`tools.allow` / `not_assembled` / `plugin_disabled` /
# `front_desk_narrowed`）。`Registry#restrict_to` 是不可逆删除且不记清单，
# 不能拿它反推，只能这样重建。
#
# 管理面与 agent 侧是两个边界：本视图不过 Executor、不写 usage、不受 allow 影响
# 自己的可见性；只读命令匿名可调（与 `agents.list` / `runs.list` 一致）。
module Sebas
  module Admin
    module Service
      class ToolsView
        # 缺省 agent 约定：非 solo 取 main，solo 取唯一 agent（Config#default_agent_id）；
        # 省略 `agent` 时按本次 config 快照解析，并在回执里明写所选 agent。
        MAIN_AGENT = ::Sebas::Platform::Config::DEFAULT_AGENT_ID

        def initialize(@channels : ::Sebas::Channels::Registry,
                       @collaboration : ::Sebas::Orchestration::Collaboration::Messenger?,
                       @skills_root : String? | Path? = nil,
                       @config_provider : (-> ::Sebas::Platform::Config::Config) = -> { ::Sebas::Platform::Config::CURRENT.get })
        end

        def list(params : Hash(String, JSON::Any)) : Result
          config = @config_provider.call
          agent_id = resolve_agent_id(params, config)
          return agent_id if agent_id.is_a?(Result)
          agent = config.agents[agent_id]?
          return Result.failure("not_found: agent #{agent_id}", 404) if agent.nil?

          allow_raw = agent.tools.try(&.allow) || ["*"]
          front_desk = agent_id == ::Sebas::Agents::Reception::FRONT_DESK_AGENT
          # 全集只用于差集对照：allow=["*"] 且不收窄，来源装配与生效面同源。
          full = ::Sebas::Tools::Face.build_with_allow(@channels, @collaboration, ["*"], false,
            config: config, skills_root: @skills_root)
          effective = ::Sebas::Tools::Face.build_with_allow(@channels, @collaboration, allow_raw, front_desk,
            config: config, skills_root: @skills_root)

          tools = ::Sebas::Tools::ViewProjection.tools_payload(effective, full)
          excluded = ::Sebas::Tools::ViewProjection.excluded_payload(effective)

          Result.ok({
            "agent"    => JSON::Any.new(agent_id),
            "allow"    => JSON::Any.new(::Sebas::Tools::ViewProjection.allow_payload(allow_raw)),
            "tools"    => JSON::Any.new(tools),
            "excluded" => JSON::Any.new(excluded),
          })
        end

        # `agent` 省略取 config.default_agent_id；给了必须是字符串。返回 `Result` 表示已失败。
        private def resolve_agent_id(params : Hash(String, JSON::Any),
                                     config : ::Sebas::Platform::Config::Config) : String | Result
          value = params["agent"]?
          return config.default_agent_id if value.nil? || value.raw.nil?
          id = value.as_s?
          return Result.invalid("agent must be a string") if id.nil?
          return Result.invalid("agent must be a non-empty string") if id.strip.empty?
          id
        end
      end
    end
  end
end
