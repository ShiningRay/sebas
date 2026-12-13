require "json"
require "./result"
require "../../tools/face"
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
        # 主 agent 约定（与 dopl 的 `config.agents["main"]` 一致）：省略 `agent`
        # 时取它，并在回执里明写所选 agent。
        MAIN_AGENT = "main"

        def initialize(@channels : ::Sebas::Channels::Registry,
                       @collaboration : ::Sebas::Orchestration::Collaboration::Messenger?,
                       @skills_root : String? | Path? = nil,
                       @config_provider : (-> ::Sebas::Platform::Config::Config) = -> { ::Sebas::Platform::Config::CURRENT.get })
        end

        def list(params : Hash(String, JSON::Any)) : Result
          config = @config_provider.call
          agent_id = resolve_agent_id(params)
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

          excluded_by = effective.excluded.each_with_object({} of String => String) do |entry, memo|
            memo[entry.name] ||= entry.reason
          end
          included_names = effective.effective.names.to_set
          names = (full.effective.names + included_names.to_a).uniq.sort!

          tools = names.map do |name|
            tool = effective.effective.find(name) || full.effective.find(name)
            entry = {
              "name"        => JSON::Any.new(name),
              "source"      => JSON::Any.new(contract_source(::Sebas::Tools::Face.source_of(name))),
              "side_effect" => JSON::Any.new(wire_side_effect(tool.try(&.side_effect))),
              "risk"        => JSON::Any.new(tool.try(&.risk).try(&.to_s.downcase) || "low"),
              "included"    => JSON::Any.new(included_names.includes?(name)),
            } of String => JSON::Any
            entry["excluded_by"] = JSON::Any.new(excluded_by[name]) if excluded_by[name]?
            entry
          end

          excluded = effective.excluded.map do |entry|
            {
              "name"   => JSON::Any.new(entry.name),
              "source" => JSON::Any.new(contract_source(entry.source)),
              "reason" => JSON::Any.new(entry.reason),
            } of String => JSON::Any
          end

          Result.ok({
            "agent" => JSON::Any.new(agent_id),
            "allow" => JSON::Any.new({
              "raw"        => JSON::Any.new(allow_raw.map { |item| JSON::Any.new(item) }),
              "normalized" => normalized_allow(allow_raw),
            } of String => JSON::Any),
            "tools"    => JSON::Any.new(tools.map { |item| JSON::Any.new(item) }),
            "excluded" => JSON::Any.new(excluded.map { |item| JSON::Any.new(item) }),
          })
        end

        # `agent` 省略取主 agent；给了必须是字符串。返回 `Result` 表示已失败。
        private def resolve_agent_id(params : Hash(String, JSON::Any)) : String | Result
          value = params["agent"]?
          return MAIN_AGENT if value.nil? || value.raw.nil?
          id = value.as_s?
          return Result.invalid("agent must be a string") if id.nil?
          return Result.invalid("agent must be a non-empty string") if id.strip.empty?
          id
        end

        # allow 归一化（契约 §3.2）：`nil` 与 `["*"]` 统一为 `"*"`，空数组为 `[]`，
        # 精确名单原样。这是唯一会把生效面清空的取值，必须与 turn 期口径一致。
        private def normalized_allow(allow : Array(String)) : JSON::Any
          return JSON::Any.new("*") if allow.includes?("*")
          JSON::Any.new(allow.map { |item| JSON::Any.new(item) })
        end

        # 工具面来源 → 契约词（§3.1：builtin / skills / assembly / web / dialog_fork）。
        # `Face.source_of` 给的是装配来源（base / collaboration / command / fork…），
        # 管理面按契约收口：装配期注册的协作/命令面统一叫 assembly，fork 面单独
        # 叫 dialog_fork（与 dopl 的 `register_dialog_fork_tool` 同名）。
        private def contract_source(source : String) : String
          case source
          when ::Sebas::Tools::Face::SOURCE_SKILLS        then "skills"
          when ::Sebas::Tools::Face::SOURCE_WEB           then "web"
          when ::Sebas::Tools::Face::SOURCE_PLUGIN        then "plugin"
          when ::Sebas::Tools::Face::SOURCE_FORK          then "dialog_fork"
          when ::Sebas::Tools::Face::SOURCE_COLLABORATION then "assembly"
          when ::Sebas::Tools::Face::SOURCE_COMMAND       then "assembly"
          else                                                 "builtin"
          end
        end

        # 副作用四级 → 线上词（契约示例 `read_only` / `network_read` 一类）
        private def wire_side_effect(effect : ::Sebas::Tools::SideEffect?) : String
          case effect
          when ::Sebas::Tools::SideEffect::ReadOnly     then "read_only"
          when ::Sebas::Tools::SideEffect::FileWrite    then "file_write"
          when ::Sebas::Tools::SideEffect::NetWrite     then "net_write"
          when ::Sebas::Tools::SideEffect::Irreversible then "irreversible"
          else                                               "read_only"
          end
        end
      end
    end
  end
end
