require "json"
require "set"
require "../platform/config/schema"
require "../platform/config/reload"
require "../agents/reception/reception"
require "../orchestration/collaboration/collaboration"
require "./registry"
require "./executor"
require "./web/face"
require "./web/web_fetch_tool"
require "./command/command_tool"

# 工具面装配单点（M9.3-WP1 #714，契约 capability-admin-view.md §3.5）。
#
# 把 gateway per-turn 的装配序列抽成一个函数：
# 基础面 + 技能面 + 协作面 + web 面 + 命令面 + fork 面 → allow 裁剪 → 前台档只读裁剪。
# 顺序本身就是契约：先注册全部面，再统一 `restrict_to(allow)`，最后前台档收窄——
# 反过来「白名单没放行也能看见」，或前台档漏裁一个写工具。
#
# 每一步裁掉的工具都记成 `ExcludedEntry{name, source, reason}`：`tools.list`（WP2）
# 用它解释「为什么这个工具不在」，而不是只给一个光秃秃的有效集合。
module Sebas
  module Tools
    # 差集条目：一个「存在于工具面某来源、但本 turn 不可用」的工具。
    #
    # reason 词表固定四种（契约 §3.5，词表外的值不允许出现）：
    # - `tools.allow`：被 agent 白名单裁掉（`tools.allow` 不含它）
    # - `not_assembled`：来源未装配（能力关闭、协作未接线、fork 未装）
    # - `plugin_disabled`：plugin 来源的工具而插件能力不可用
    # - `front_desk_narrowed`：前台档只读收窄（只留 `session.read`）
    class ExcludedEntry
      getter name : String
      getter source : String
      getter reason : String

      def initialize(@name : String, @source : String, @reason : String)
      end

      def to_h : Hash(String, String)
        {"name" => name, "source" => source, "reason" => reason}
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "name", name
          json.field "source", source
          json.field "reason", reason
        end
      end
    end

    # 装配结果：本 turn 生效的工具面 + 被裁掉的差集。
    class Face
      # 来源（`source` 字段取值）
      SOURCE_BASE          = "base"
      SOURCE_SKILLS        = "skills"
      SOURCE_COLLABORATION = "collaboration"
      SOURCE_WEB           = "web"
      SOURCE_COMMAND       = "command"
      SOURCE_FORK          = "fork"
      SOURCE_PLUGIN        = "plugin"
      SOURCE_MCP           = "mcp"
      SOURCE_CONFIG        = "config"

      # 原因（`reason` 字段取值，词表固定）
      REASON_ALLOW               = "tools.allow"
      REASON_NOT_ASSEMBLED       = "not_assembled"
      REASON_PLUGIN_DISABLED     = "plugin_disabled"
      REASON_FRONT_DESK_NARROWED = "front_desk_narrowed"

      REASONS = [REASON_ALLOW, REASON_NOT_ASSEMBLED, REASON_PLUGIN_DISABLED, REASON_FRONT_DESK_NARROWED]

      # 各来源的工具名（用于未装配差集与来源判定；新增工具须同步这里）
      WEB_TOOLS           = %w[web.fetch web.search]
      COMMAND_TOOLS       = %w[command.exec]
      SKILLS_TOOLS        = %w[skills.list skills.view skills.manage]
      COLLABORATION_TOOLS = %w[message_agent]
      FORK_TOOLS          = %w[fork]
      CONFIG_TOOLS        = %w[config.view_self]

      getter effective : Registry
      getter excluded : Array(ExcludedEntry)
      # 本 turn 用的 web 缓存持有者：装配方存回去，下一 turn 复用（配置变才重建）
      getter web_face : Web::Face?
      # 前台档收窄是否生效（调用方据此决定 system prompt 措辞）
      getter? front_desk : Bool

      def initialize(@effective : Registry, @excluded : Array(ExcludedEntry),
                     @web_face : Web::Face? = nil, @front_desk : Bool = false)
      end

      def names : Array(String)
        effective.names
      end

      # 一次装配（顺序即契约）。返回结果自带 web 缓存持有者，调用方负责存回。
      # `agent` 只提供 `tools.allow` 口径；须指定别的 allow（管理面全集差集）时
      # 用 `build_with_allow`。
      def self.build(channels : ::Sebas::Channels::Registry,
                     collaboration : ::Sebas::Orchestration::Collaboration::Messenger?,
                     agent : ::Sebas::Platform::Config::AgentConfig,
                     front_desk : Bool,
                     *,
                     config : ::Sebas::Platform::Config::Config = ::Sebas::Platform::Config::CURRENT.get,
                     skills_root : String? | Path? = nil,
                     web_face : Web::Face? = nil,
                     fork_registrar : Proc(Registry, Nil)? = nil,
                     mcp_tools_provider : Proc(Set(String), Array(Tool))? = nil,
                     extra_reserved_names : Array(String) = [] of String) : Face
        build_with_allow(channels, collaboration, agent.tools.try(&.allow) || ["*"], front_desk,
          config: config, skills_root: skills_root, web_face: web_face, fork_registrar: fork_registrar,
          mcp_tools_provider: mcp_tools_provider, extra_reserved_names: extra_reserved_names)
      end

      # 装配单点的 allow 显式版（M9.3-WP2 #715）：管理面要「全集（allow=["*"]）对
      # 生效面」的双 registry 差集，而 `restrict_to` 是不可逆删除、不记清单，
      # 只能按同一顺序重建两次再相减——这里开放 allow 就是为了两次重建同源。
      def self.build_with_allow(channels : ::Sebas::Channels::Registry,
                                collaboration : ::Sebas::Orchestration::Collaboration::Messenger?,
                                allow : Array(String),
                                front_desk : Bool,
                                *,
                                config : ::Sebas::Platform::Config::Config = ::Sebas::Platform::Config::CURRENT.get,
                                skills_root : String? | Path? = nil,
                                web_face : Web::Face? = nil,
                                fork_registrar : Proc(Registry, Nil)? = nil,
                                mcp_tools_provider : Proc(Set(String), Array(Tool))? = nil,
                                extra_reserved_names : Array(String) = [] of String) : Face
        # 1) 基础面 + 技能面。基础面自带一次 skills 注册（nil 根），这里用真实根
        #    重注册——`register` 覆盖同名，不会出现两套。
        registry = Tools.default_registry(channels, config.inbound_raw)
        Tools.register_skills_tools(registry, skills_root)

        # 2) 协作面：messenger 为 nil 时该方法返回 false（未接线，不注册）。
        collaboration_registered = ::Sebas::Orchestration::Collaboration.register_tool_face(registry, collaboration)

        # 3) web 面：缓存跨 turn 复用，配置变才重建。
        face = web_face || Web::Face.new(config.web)
        search_cache, fetch_cache = face.refresh(config.web)
        Tools::Web.register_web_tools(registry, config.web, search_cache, fetch_cache)

        # 4) 命令面：`command.enabled` 才注册（未开 = 工具面里没有该工具）。
        Tools::Command.register_tool(registry, config.command)

        # 5) fork 面：由装配方注入（provider 工厂/审批在网关手里）。
        fork_registrar.try(&.call(registry))

        # 5.5) MCP 面（M12-WP2 #1017）：从当前 generation 目录快照投影；先与
        # 内置/插件/额外保留名查冲突（provider 负责逐条隐藏并记发现错误），
        # 再统一走 allow 裁剪。MCP 不进入共享默认 registry，也不因 "*" 默认放行。
        if provider = mcp_tools_provider
          reserved = registry.names.to_set
          extra_reserved_names.each { |name| reserved.add(name) }
          provider.call(reserved).each do |tool|
            next if registry.find(tool.name)
            registry.register(tool)
          end
        end

        # 6) allow 裁剪：先记全量，裁完再记有效集——差集就是白名单裁掉的。
        before_allow = registry.names
        if allow.includes?("*")
          # default-deny：既有 "*" 只维持非 MCP 工具的语义；MCP 工具必须按
          # 完整名称显式列入 allow 才保留（即使 allow 同时含 "*"）。
          effective_allow = before_allow.reject(&.starts_with?("mcp.")) +
                            allow.select(&.starts_with?("mcp."))
          registry.restrict_to(effective_allow)
        else
          registry.restrict_to(allow)
        end
        after_allow = registry.names

        # 7) 前台档只读收窄（最后一道：白名单已裁过的集合再收窄）。
        narrowed = [] of String
        if front_desk
          narrowed = registry.names.reject { |name| ::Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?(name) }
          registry.restrict_to(::Sebas::Agents::Reception::READ_ONLY_TOOLS)
        end

        excluded = [] of ExcludedEntry

        (before_allow - after_allow).each do |name|
          excluded << ExcludedEntry.new(name, source_of(name), reason_for(name, REASON_ALLOW))
        end
        narrowed.each do |name|
          excluded << ExcludedEntry.new(name, source_of(name), REASON_FRONT_DESK_NARROWED)
        end

        # 8) 未装配来源：能力关闭 / 未接线 / 未注入，逐来源列出其工具名。
        unless collaboration_registered
          COLLABORATION_TOOLS.each do |name|
            excluded << ExcludedEntry.new(name, SOURCE_COLLABORATION, REASON_NOT_ASSEMBLED)
          end
        end
        WEB_TOOLS.each do |name|
          enabled = name == "web.fetch" ? config.web.fetch.enabled? : config.web.search.enabled?
          excluded << ExcludedEntry.new(name, SOURCE_WEB, REASON_NOT_ASSEMBLED) unless enabled
        end
        COMMAND_TOOLS.each do |name|
          excluded << ExcludedEntry.new(name, SOURCE_COMMAND, REASON_NOT_ASSEMBLED) unless config.command.enabled?
        end
        unless fork_registrar
          FORK_TOOLS.each do |name|
            excluded << ExcludedEntry.new(name, SOURCE_FORK, REASON_NOT_ASSEMBLED)
          end
        end

        # 同名同因去重（例如来源未装配又列进 allow 的情形），并稳定排序
        excluded = excluded.uniq { |entry| {entry.name, entry.reason} }
        excluded.sort_by! { |entry| {entry.name, entry.reason} }

        Face.new(registry, excluded, face, front_desk)
      end

      # 工具名 → 来源。plugin 命名空间优先判定（`plugin.<id>.<action>`）。
      def self.source_of(name : String) : String
        case name
        when .starts_with?("plugin.")  then SOURCE_PLUGIN
        when .starts_with?("mcp.")     then SOURCE_MCP
        when .starts_with?("skills.")  then SOURCE_SKILLS
        when .starts_with?("web.")     then SOURCE_WEB
        when .starts_with?("message.") then SOURCE_BASE
        when "agents.list"             then SOURCE_BASE
        when "config.view_self"        then SOURCE_CONFIG
        when "message_agent"           then SOURCE_COLLABORATION
        when "command.exec"            then SOURCE_COMMAND
        when "fork"                    then SOURCE_FORK
        else                                SOURCE_BASE
        end
      end

      # 白名单裁掉时给原因：plugin 来源的工具按插件能力不可用解释，
      # 其余一律 `tools.allow`（契约词表只允许这四种）。
      private def self.reason_for(name : String, fallback : String) : String
        name.starts_with?("plugin.") ? REASON_PLUGIN_DISABLED : fallback
      end
    end
  end
end
