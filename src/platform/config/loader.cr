require "yaml"
require "../../log"
require "../../providers/providers" # validate_providers 查规格表（缺省 base_url 回退合法性）
require "./schema"
require "../keys/credential_ref"
require "./duration"
require "../../sessions/scheduling/policy"
require "../bus/conversation_target"
require "./agent_manifest_parser"
require "./mcp_client_validation"
require "../../mcp/auth/client_token_ref"
require "../../plugins/context_extensions"

# 配置加载链（M0-WP2）：读盘 → expand_env → YAML → validate! 失败即拒启
# （复用 autobot loader.cr:152-166 现链思想，design.md §11.2②；校验器为独立纯函数便于 M1-WP8 热更新先验后换复用）
module Sebas
  module Platform
    module Config
      alias Scheduling = ::Sebas::Sessions::Scheduling

      class ConfigError < ::Exception; end

      # 校验失败：聚合全部可读错误行（先验后换时逐行回报）
      class ValidationError < ConfigError
        getter errors : Array(String)

        def initialize(@errors)
          super("config validation failed:\n" + @errors.map { |e| "  - #{e}" }.join("\n"))
        end
      end

      module Loader
        extend self
        Log = ::Sebas::Log.for("config.loader")
        # 缺省 Agent（2026-12-22）：`agents` 缺失或为空对象时补 main，而不是拒启。
        # 只在内存补全，不写回 YAML。provider 取已声明 providers 中的 deepseek 或
        # 名字序第一；模型取规格表默认模型 / extra_models 首项。无 providers 时
        # 用 legacy `<provider>/<model>` 形态，不虚构 provider 声明。
        DEFAULT_AGENT_ID       = ::Sebas::Platform::Config::DEFAULT_AGENT_ID
        DEFAULT_AGENT_PROVIDER = "deepseek"
        DEFAULT_AGENT_MODEL    = "deepseek-chat"

        # config_dir：实际配置文件目录（sebas-home.md §2.2）——相对 persona_file 的
        # 校验基准。nil 保留既有 cwd 相对语义（纯内容入口/既有测试）。
        def load(path : String | Path, config_dir : Path? = nil) : Config
          path = Path[path]
          raise ConfigError.new("config file not found: #{path}") unless File.exists?(path)
          raw = File.read(path)
          from_content(raw, config_dir || path.parent)
        rescue ex : YAML::ParseException
          # YAML::ParseException 消息自带行号列号（验收：坏 YAML 报错含行号）
          raise ConfigError.new("invalid YAML in #{path}: #{ex.message}")
        end

        # 纯函数入口（热更新管线复用）：内容 → typed Config → validate
        # env_lookup：可选的环境查询（热更新用「真实 ENV + 候选 .env」解析，
        # 不提前写进程 ENV）；缺省读进程 ENV。
        def from_content(raw : String, config_dir : Path? = nil,
                         env_lookup : Proc(String, String?)? = nil) : Config
          expanded, missing = expand_env_vars_with_missing(raw, env_lookup)
          # identity 与 mcp.servers 的未知键/类型/枚举在原始 YAML 阶段校验
          # （YAML::Serializable 默认忽略未知键，且类型错误会丢路径）；校验失败
          # 在解析 typed Config 前拒绝，热更新保持旧配置。
          raw_errors = [] of String
          root = YAML.parse(expanded)
          validate_identity_raw(root, raw_errors)
          validate_mcp_client_raw(root, raw_errors)
          InboundRawConfigValidation.validate_raw(root, raw_errors)
          NoticesConfigValidation.validate_raw(root, raw_errors)
          UpdateConfigValidation.validate_raw(root, raw_errors) # M13-WP1 #1141：update 块未知键/类型/区间/时间格式
          validate_context_raw(root, raw_errors)                # M12.7-WP1 #1154：context 块未知键/类型/语法
          raise ValidationError.new(raw_errors) unless raw_errors.empty?
          config = Config.from_yaml(expanded)
          errors = [] of String
          # agents.d 装载（M11.2-WP2 #937）：与主配置同目录，目录不存在视为空。
          merge_agents_d(config, config_dir, errors)
          apply_default_agent(config)
          config.agents.each_key do |id|
            config.agent_origins[id] = "config" unless config.agent_origins.has_key?(id)
          end
          prepare_mcp_client_cwds(config, config_dir)
          errors.concat(validate(config, config_dir))
          # 日历写目标与只读连接器（M7 #645 / §9.13）：声明即要求完整；整段留空也必须无害
          begin
            config.calendar.validate_projection!
            config.calendar.validate_connectors!
          rescue ex : ValidationError
            errors.concat(ex.errors)
          end
          # 未展开的占位符守卫（2026-12-06）：缺环境变量时原样保留是既有语义，
          # 但把 `${LLM_API_KEY}` 当密钥发出去只会得到 401，且会被 vault 迁移
          # 永久存成密文。这里 fail-closed 并在错误里点名变量，值不打印。
          # 只看 YAML 解析后的值：注释里的 `${ENV}` 示例不应拦截启动（实测
          # examples/config.example.yaml 的注释就触发过误报）。
          missing = missing.select { |key| unresolved_value_in?(expanded, key) }
          unless missing.empty?
            errors << "unresolved environment reference(s): #{missing.join(", ")} " \
                      "(set them in the process environment or in the .env file; placeholder values are never sent to providers)"
          end
          raise ValidationError.new(errors) unless errors.empty?
          # 旧配置迁移指引（#214：不静默失败——加载可用，但逐条告知新形状）
          migration_hints(config).each { |hint| Log.warn { "migration hint: #{hint}" } }
          config
        rescue ex : YAML::ParseException
          raise ConfigError.new("invalid YAML: #{ex.message}")
        end

        # 该键是否真的残留在配置**值**里（而非只出现在 YAML 注释）。解析成 AST
        # 后遍历标量：注释不进 AST，天然排除；`$VAR` 带词边界，避免 `$FOO`
        # 误命中 `$FOOBAR`。只在 missing 非空时调用，正常启动无额外开销。
        private def unresolved_value_in?(yaml : String, key : String) : Bool
          pattern = /\$\{#{key}\}|\$#{key}(?![A-Z0-9_])/
          contains_reference?(YAML.parse(yaml), pattern)
        end

        private def contains_reference?(node : YAML::Any, pattern : Regex) : Bool
          case value = node.raw
          when String
            value.matches?(pattern)
          when Array
            node.as_a.any? { |item| contains_reference?(item, pattern) }
          when Hash
            node.as_h.any? { |k, v| contains_reference?(k, pattern) || contains_reference?(v, pattern) }
          else
            false
          end
        end

        # 环境变量展开：${VAR} 与 $VAR（autobot loader.cr:152-166 同款）
        def expand_env_vars(content : String) : String
          expand_env_vars_with_missing(content).first
        end

        # 与 expand_env_vars 同一规则，另返回「查不到值、按原文保留」的键名。
        # 键名按出现顺序去重；不返回值（密钥不进报错与日志）。
        def expand_env_vars_with_missing(content : String,
                                         env_lookup : Proc(String, String?)? = nil) : {String, Array(String)}
          missing = [] of String
          lookup = ->(key : String) do
            value = env_lookup ? env_lookup.call(key) : ENV[key]?
            missing << key if value.nil?
            value
          end
          expand_braced = content.gsub(/\$\{([A-Z_][A-Z0-9_]*)\}/) do |whole, match|
            lookup.call(match[1]) || whole
          end
          expanded = expand_braced.gsub(/\$([A-Z_][A-Z0-9_]*)/) do |whole, match|
            lookup.call(match[1]) || whole
          end
          {expanded, missing.uniq}
        end

        # 校验器（纯函数）：返回错误列表，空数组=合法。
        # M1-WP8 热更新「先验后换」复用本函数，不在此处 raise（拒启由 from_content 负责）。
        # 会话输入调度策略校验（session-input-scheduling.md §3.4；先验后换复用）
        # config_dir：相对 persona_file 的校验基准（nil = cwd，既有语义）
        private def validate_session_policies(config : Config, errors : Array(String)) : Nil
          agents_policies = {} of String => Scheduling::SessionPolicyConfig?
          config.agents.each { |name, agent| agents_policies[name] = agent.session }
          errors.concat(Scheduling::Policy.validate_config_errors(config.gateway.session, agents_policies))
        end

        # 话题段压缩配置校验（M4x-TopicSeg-WP2 #540，契约 §7.1）：字段可空（逐字段
        # 继承），只在显式给值时校验——idle_after 必须是正时长串（30m/2h/90s），
        # min_tokens / prefix_segments 必须为正整数。
        private def validate_compaction(config : Config, errors : Array(String)) : Nil
          check = ->(tag : String, compaction : CompactionConfig) do
            if idle = compaction.idle
              if raw = idle.idle_after
                span = Duration.parse(raw)
                unless span && span > ::Time::Span.zero
                  errors << "#{tag}.compaction.idle.idle_after 必须是正时长串（如 30m/2h/90s）：#{raw.inspect}"
                end
              end
              if tokens = idle.min_tokens
                errors << "#{tag}.compaction.idle.min_tokens 必须是正整数：#{tokens}" unless tokens.positive?
              end
            end
            if segments = compaction.prefix_segments
              errors << "#{tag}.compaction.prefix_segments 必须是正整数：#{segments}" unless segments.positive?
            end
            if token = compaction.token
              validate_compaction_token(tag, token, errors)
            end
          end
          if gateway = config.gateway.compaction
            check.call("gateway", gateway)
          end
          config.agents.each do |name, agent|
            if compaction = agent.compaction
              check.call("agents.#{name}", compaction)
            end
          end
        end

        # 动态封口 token 配置（M11.6-WP1 #980，契约 §4.6）：
        # ratio ∈ (0,1)；窗口/阈值为正整数；models 键非空。
        private def validate_compaction_token(tag : String, token : CompactionTokenConfig,
                                              errors : Array(String)) : Nil
          if ratio = token.ratio
            numeric = ratio.is_a?(Int64) ? ratio.to_f64 : ratio
            unless numeric > 0.0 && numeric < 1.0
              errors << "#{tag}.compaction.token.ratio 必须是 (0, 1) 内的数：#{ratio}"
            end
          end
          if window = token.context_window
            errors << "#{tag}.compaction.token.context_window 必须是正整数：#{window}" unless window.positive?
          end
          if threshold = token.threshold_tokens
            errors << "#{tag}.compaction.token.threshold_tokens 必须是正整数：#{threshold}" unless threshold.positive?
          end
          if models = token.models
            validate_compaction_token_models(tag, models, errors)
          end
        end

        private def validate_compaction_token_models(tag : String,
                                                     models : Hash(String, CompactionTokenModelConfig),
                                                     errors : Array(String)) : Nil
          models.each do |model, model_config|
            errors << "#{tag}.compaction.token.models 键不能为空" if model.strip.empty?
            if window = model_config.context_window
              errors << "#{tag}.compaction.token.models.#{model}.context_window 必须是正整数：#{window}" unless window.positive?
            end
            if threshold = model_config.threshold_tokens
              errors << "#{tag}.compaction.token.models.#{model}.threshold_tokens 必须是正整数：#{threshold}" unless threshold.positive?
            end
          end
        end

        # 记忆配置校验（M11.3-WP1 #956，契约 §4.7）：gateway.memory 与
        # agents.<id>.memory 同构校验；字段可空（逐字段继承），只在显式给值时
        # 校验——inject 预算 >= 0（0 = 不设限），consolidate.window /
        # history.max_lines / entry_chars 为正整数，idle_after 为正时长串。
        # 既有 memory.window（turn 历史尾部条数）不在此增补校验范围内，语义不变。
        private def validate_memory(config : Config, errors : Array(String)) : Nil
          if gateway_memory = config.gateway.memory
            validate_memory_entry("gateway", gateway_memory, errors)
          end
          config.agents.each do |name, agent|
            if memory = agent.memory
              validate_memory_entry("agents.#{name}", memory, errors)
            end
          end
        end

        private def validate_memory_entry(tag : String, memory : MemoryConfig,
                                          errors : Array(String)) : Nil
          if inject = memory.inject
            validate_memory_inject(tag, inject, errors)
          end
          if consolidate = memory.consolidate
            validate_memory_consolidate(tag, consolidate, errors)
          end
          if history = memory.history
            validate_memory_history(tag, history, errors)
          end
        end

        private def validate_memory_inject(tag : String, inject : MemoryInjectConfig,
                                           errors : Array(String)) : Nil
          validate_memory_budget("#{tag}.memory.inject.soul", inject.soul, errors)
          validate_memory_budget("#{tag}.memory.inject.memory", inject.memory, errors)
          validate_memory_budget("#{tag}.memory.inject.user", inject.user, errors)
        end

        private def validate_memory_budget(path : String, value : Int32?,
                                           errors : Array(String)) : Nil
          return if value.nil?
          if value < 0
            errors << "#{path} 必须是 >= 0 的整数（0 = 不设限）：#{value}"
          end
        end

        private def validate_memory_consolidate(tag : String, consolidate : MemoryConsolidateConfig,
                                                errors : Array(String)) : Nil
          if window = consolidate.window
            unless window.positive?
              errors << "#{tag}.memory.consolidate.window 必须是正整数：#{window}"
            end
          end
          if raw = consolidate.idle_after
            span = Duration.parse(raw)
            unless span && span > ::Time::Span.zero
              errors << "#{tag}.memory.consolidate.idle_after 必须是正时长串（如 30m/2h/90s）：#{raw.inspect}"
            end
          end
        end

        private def validate_memory_history(tag : String, history : MemoryHistoryConfig,
                                            errors : Array(String)) : Nil
          if max_lines = history.max_lines
            errors << "#{tag}.memory.history.max_lines 必须是正整数：#{max_lines}" unless max_lines.positive?
          end
          if entry_chars = history.entry_chars
            errors << "#{tag}.memory.history.entry_chars 必须是正整数：#{entry_chars}" unless entry_chars.positive?
          end
        end

        # 身份块配置校验（M11.8-WP1 #1215，契约 agent-identity-prompt.md §5.1/§5.2）：
        # typed 层校验 time 枚举；未知键/非布尔/非 mapping 在 from_content 的原始
        # YAML 阶段校验（见 validate_identity_raw），避免 YAML::Serializable 静默忽略。
        private def validate_identity(config : Config, errors : Array(String)) : Nil
          validate_identity_entry("identity", config.identity, errors)
          config.agents.each do |name, agent|
            validate_identity_entry("agents.#{name}.identity", agent.identity, errors)
          end
        end

        private def validate_identity_entry(tag : String, identity : IdentityConfig?,
                                            errors : Array(String)) : Nil
          return unless identity
          inject = identity.inject
          return unless inject
          if inject.raw_time == true
            errors << "#{tag}.inject.time must be date, timestamp, or off"
          end
          if time = inject.time
            unless IDENTITY_TIME_MODES.includes?(time)
              errors << "#{tag}.inject.time must be date, timestamp, or off"
            end
          end
        end

        private def validate_identity_raw(root : YAML::Any, errors : Array(String)) : Nil
          hash = root.as_h?
          return unless hash
          if node = hash["identity"]?
            validate_identity_raw_block(node, "identity", errors)
          end
          if agents_node = hash["agents"]?
            if agents = agents_node.as_h?
              agents.each do |key, value|
                name = key.as_s? || key.to_s
                next unless agent_hash = value.as_h?
                if node = agent_hash["identity"]?
                  validate_identity_raw_block(node, "agents.#{name}.identity", errors)
                end
              end
            end
          end
        end

        private def validate_identity_raw_block(node : YAML::Any, path : String,
                                                errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = node.as_h?
          unless hash
            errors << "#{path} must be a mapping"
            return
          end
          hash.each do |key, value|
            name = key.as_s? || key.to_s
            if name == "inject"
              validate_identity_raw_inject(value, "#{path}.inject", errors)
            else
              errors << "#{path}.#{name} unknown key"
            end
          end
        end

        private def validate_identity_raw_inject(node : YAML::Any, path : String,
                                                 errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = node.as_h?
          unless hash
            errors << "#{path} must be a mapping"
            return
          end
          hash.each do |key, value|
            name = key.as_s? || key.to_s
            case name
            when "enabled"
              unless value.raw.is_a?(Bool)
                errors << "#{path}.enabled must be a boolean"
              end
            when "time"
              validate_identity_raw_time(value, "#{path}.time", errors)
            else
              errors << "#{path}.#{name} unknown key"
            end
          end
        end

        private def validate_identity_raw_time(value : YAML::Any, path : String,
                                               errors : Array(String)) : Nil
          raw = value.raw
          valid = case raw
                  when Bool   then raw == false # YAML 1.1: off → false
                  when String then IDENTITY_TIME_MODES.includes?(raw)
                  else             false
                  end
          return if valid
          errors << "#{path} must be date, timestamp, or off"
        end

        # 上下文管理配置原始 YAML 校验（M12.7-WP1 #1154，契约 §5.1）：
        # YAML::Serializable 忽略未知键，故在 typed 解析前校验未知键、类型与
        # builtin|plugin:<id> / fail_closed|builtin 枚举；失败即拒载并保留旧配置。
        private def validate_context_raw(root : YAML::Any, errors : Array(String)) : Nil
          hash = root.as_h?
          return unless hash
          if node = hash["context"]?
            validate_context_raw_block(node, "context", errors)
          end
          if agents_node = hash["agents"]?
            if agents = agents_node.as_h?
              agents.each do |key, value|
                name = key.as_s? || key.to_s
                next unless agent_hash = value.as_h?
                if node = agent_hash["context"]?
                  validate_context_raw_block(node, "agents.#{name}.context", errors)
                end
              end
            end
          end
        end

        private def validate_context_raw_block(node : YAML::Any, path : String,
                                               errors : Array(String)) : Nil
          return if node.raw.nil?
          hash = node.as_h?
          unless hash
            errors << "#{path} must be a mapping"
            return
          end
          hash.each do |key, value|
            name = key.as_s? || key.to_s
            case name
            when "builder", "compactor"
              validate_context_raw_selection(value, "#{path}.#{name}", errors)
            when "on_error"
              raw = value.raw
              unless raw.is_a?(String) && ["fail_closed", "builtin"].includes?(raw)
                errors << "#{path}.on_error must be fail_closed or builtin"
              end
            when "budget_tokens"
              raw = value.raw
              if raw.is_a?(Int64)
                if raw < 0 || raw > Int32::MAX
                  errors << "#{path}.budget_tokens must be a non-negative 32-bit integer (got #{raw})"
                end
              else
                errors << "#{path}.budget_tokens must be a non-negative 32-bit integer"
              end
            else
              errors << "#{path}.#{name} unknown key"
            end
          end
        end

        private def validate_context_raw_selection(value : YAML::Any, path : String,
                                                   errors : Array(String)) : Nil
          raw = value.raw
          unless raw.is_a?(String)
            errors << "#{path} must be a string (builtin or plugin:<id>)"
            return
          end
          value_str = raw
          return if value_str == "builtin"
          if value_str.starts_with?("plugin:")
            id = value_str["plugin:".size..]
            unless /\A[a-z][a-z0-9-]{0,63}\z/.matches?(id)
              errors << "#{path} must be builtin or plugin:<id> with a valid plugin id (got '#{value_str}')"
            end
          else
            errors << "#{path} must be builtin or plugin:<id> (got '#{value_str}')"
          end
        end

        def validate(config : Config, config_dir : Path? = nil) : Array(String)
          errors = [] of String
          validate_providers(config, errors)
          validate_agents(config, config_dir, errors)
          validate_channels(config, errors)
          validate_weixin_bot_ids(config, errors)
          validate_qqbot_app_ids(config, errors)       # M10.2-WP5 #879：同 app_id 唯一
          validate_dingtalk_client_ids(config, errors) # M10.3-WP1 #887：同 client_id 唯一
          validate_mode(config, errors)
          validate_bindings(config, errors)
          validate_gateway(config, errors)
          validate_plugins(config, errors)
          validate_context(config, config_dir, errors) # M12.7-WP1 #1154：插件选择/能力/provides fail-closed
          errors.concat(config.web.validate)           # M7.6-WP1 #481：值对象自带校验，默认关闭不豁免
          validate_session_policies(config, errors)
          validate_compaction(config, errors)
          validate_memory(config, errors)
          validate_identity(config, errors)
          validate_command(config, errors)
          validate_approval(config, errors)
          validate_mcp(config, errors)
          validate_mcp_client(config, config_dir, errors)
          InboundRawConfigValidation.validate(config.inbound_raw, errors)
          NoticesConfigValidation.validate(config.notices, errors)
          if update = config.update
            UpdateConfigValidation.validate(update, errors) # M13-WP1 #1141
          end
          # agents.d 条目的校验错误统一带来源 agents.d/<file>#<id>.<field>
          # （M11.2-WP2 #937）：解析器错误已带来源，这里改写下层校验器按
          # agents.<id> 生成的路径；主配置条目保持原路径不变。
          rewrite_agents_d_errors(config, errors)
          errors
        end

        # 上下文管理 typed 校验（M12.7-WP1 #1154）：枚举/预算与已安装/开发插件选择。
        # 未配置任何 plugin:<id> 时不触盘插件状态，旧配置（无 context 块）零行为变化。
        private def validate_context(config : Config, config_dir : Path?,
                                     errors : Array(String)) : Nil
          need_catalog = context_needs_catalog?(config.context) ||
                         config.agents.any? { |_name, agent| context_needs_catalog?(agent.context) }
          catalog = need_catalog ? context_plugin_catalog(config, config_dir) : nil
          if ctx = config.context
            validate_context_entry("context", ctx, catalog, errors)
          end
          config.agents.each do |name, agent|
            if ctx = agent.context
              validate_context_entry("agents.#{name}.context", ctx, catalog, errors)
            end
          end
        end

        private def context_needs_catalog?(ctx : ContextConfig?) : Bool
          return false unless ctx
          [ctx.builder, ctx.compactor].any? do |value|
            value && value.starts_with?("plugin:")
          end
        end

        private def context_plugin_catalog(config : Config, config_dir : Path?) : Plugins::ContextExtensions::Catalog
          base = config_dir || Path[Dir.current]
          data_dir : Path? = nil
          if raw = config.gateway.data_dir
            data_dir = Path[raw].expand(base: base)
          elsif config_dir
            data_dir = config_dir / "data"
          end
          plugins_dir : Path? = nil
          if raw = config.plugins.dir
            plugins_dir = Path[raw].expand(base: base)
          end
          Plugins::ContextExtensions::Catalog.load(data_dir, plugins_dir)
        end

        private def validate_context_entry(path : String, ctx : ContextConfig,
                                           catalog : Plugins::ContextExtensions::Catalog?,
                                           errors : Array(String)) : Nil
          if builder = ctx.builder
            validate_context_selection(path, "builder", builder, catalog, errors)
          end
          if compactor = ctx.compactor
            validate_context_selection(path, "compactor", compactor, catalog, errors)
          end
          if on_error = ctx.on_error
            unless ["fail_closed", "builtin"].includes?(on_error)
              errors << "#{path}.on_error must be fail_closed or builtin (got '#{on_error}')"
            end
          end
          if budget = ctx.budget_tokens
            if budget < 0
              errors << "#{path}.budget_tokens must be a non-negative 32-bit integer (got #{budget})"
            end
          end
        end

        private def validate_context_selection(path : String, slot : String, value : String,
                                               catalog : Plugins::ContextExtensions::Catalog?,
                                               errors : Array(String)) : Nil
          unless catalog
            begin
              Plugins::ContextExtensions.plugin_id_for(slot, value)
            rescue ex : Plugins::ContextExtensions::SelectionError
              errors << "#{path}.#{slot}: #{ex.code}: #{ex.message}"
            end
            return
          end
          begin
            Plugins::ContextExtensions.resolve_selection(catalog, slot, value)
          rescue ex : Plugins::ContextExtensions::SelectionError
            errors << "#{path}.#{slot}: #{ex.code}: #{ex.message}"
          end
        end

        # agents.d/ 合并（M11.2-WP2 #937，契约 agent-manifest-format.md §4.3）：
        # 主配置同目录、按文件名排序、一个 YAML 文件一份 AMF、文件名即 id；
        # 主配置同名节点整节点覆盖（不字段合并）；重复 id 属配置错误。
        # 目录不存在视为空；子目录与非 YAML 文件忽略。
        private def merge_agents_d(config : Config, config_dir : Path?, errors : Array(String)) : Nil
          return unless config_dir
          dir = config_dir / "agents.d"
          return unless Dir.exists?(dir)
          files = Dir.children(dir).select { |name| File.file?(dir / name) && agents_d_file?(name) }.sort!
          return if files.empty?

          # model 省略时的运行期兜底：main 的 model（若无 main 则取默认 main 的目标）。
          # 模板继承在导入/模板路径解析，装载层只负责配置真相。
          fallback_model = config.agents["main"]?.try(&.model) || default_agent_target(config)[1]
          seen = Set(String).new
          files.each do |file|
            source = "agents.d/#{file}"
            ext = File.extname(file)
            filename_id = file[0, file.size - ext.size]
            begin
              manifest = AgentManifestParser.parse(
                File.read(dir / file),
                source: source,
                filename_id: filename_id,
                strictness: AgentManifest::Strictness::Import,
                fallback_model: fallback_model
              )
            rescue ex : AgentManifestError
              errors.concat(ex.errors)
              next
            rescue ex : File::Error
              errors << "#{source}#<unknown>.file: cannot read: #{ex.message}"
              next
            end

            id = manifest.id
            unless seen.add?(id)
              errors << "#{source}##{id}.id duplicates an earlier agent id in agents.d"
              next
            end
            if config.agents.has_key?(id)
              Log.info { "agents.d entry '#{source}' overridden by main config agents.#{id}" }
              config.agent_origins[id] = "config"
              next
            end
            begin
              config.agents[id] = manifest.to_agent_config(fallback_model)
            rescue ex : AgentManifestError
              errors.concat(ex.errors)
              next
            end
            config.agent_origins[id] = "agents.d"
            config.agent_sources[id] = source
          end
        end

        private def agents_d_file?(name : String) : Bool
          ext = File.extname(name).downcase
          ext == ".yml" || ext == ".yaml"
        end

        private def rewrite_agents_d_errors(config : Config, errors : Array(String)) : Nil
          config.agent_sources.each do |id, source|
            from = "agents.#{id}"
            to = "#{source}##{id}"
            errors.map! do |line|
              line.gsub("#{from}.", "#{to}.").gsub("#{from}:", "#{to}:")
            end
          end
        end

        # 命令执行配置（M8.4-WP1 #496）：默认关闭；打开即要求 workspace_root 与合法 shell.kind。
        private def validate_command(config : Config, errors : Array(String)) : Nil
          command = config.command
          errors << "command.max_output_bytes 必须为正数" unless command.max_output_bytes.positive?
          errors << "command.timeout_ms 必须为正数" unless command.timeout_ms.positive?
          errors << "command.max_timeout_ms 必须不小于 timeout_ms" unless command.max_timeout_ms >= command.timeout_ms
          errors << "command.max_concurrent 必须为正数" unless command.max_concurrent.positive?
          if command.shell.enabled?
            unless ["auto", "bash", "sh", "pwsh", "powershell", "cmd"].includes?(command.shell.kind)
              errors << "command.shell.kind 非法：#{command.shell.kind}"
            end
          end
          return unless command.enabled?

          errors << "command.enabled 为 true 但未声明 workspace_root" if command.workspace_root.nil?
        end

        # MCP 服务端挂载（M8.3-WP5）：enabled 时路径、鉴权与暴露清单必须齐全，
        # 缺项 fail-closed——不让「开关打开但不可用」的配置通过加载期。
        private def validate_mcp(config : Config, errors : Array(String)) : Nil
          server = config.mcp.server
          return unless server.enabled?

          unless server.transport == "streamable-http"
            errors << "mcp.server.transport 仅支持 streamable-http（got #{server.transport}）"
          end
          validate_mcp_path(server, errors)
          validate_mcp_auth(server, errors)
          expose = server.expose
          if expose.tools.empty? && expose.resources.empty? && expose.prompts.empty?
            errors << "mcp.server.expose 至少声明 tools/resources/prompts 之一"
          end
        end

        private def validate_mcp_path(server : McpServerConfig, errors : Array(String)) : Nil
          path = server.http_path
          errors << "mcp.server.http_path 必须以 / 开头" unless path.starts_with?("/")
          errors << "mcp.server.http_path 不能为 /" if path == "/"
          errors << "mcp.server.http_path 不能以 / 结尾" if path.size > 1 && path.ends_with?("/")
        end

        private def validate_mcp_auth(server : McpServerConfig, errors : Array(String)) : Nil
          errors << "mcp.server.auth.mode 仅支持 token（got #{server.auth.mode}）" unless server.auth.mode == "token"
          ref = server.auth.token_ref
          errors << "mcp.server.auth.token_ref 必须声明 vault 引用" if ref.nil? || ref.strip.empty?
        end

        # M12-WP1 #1016：Client 侧 mcp.servers 原始 YAML 校验（未知键/类型/必填/
        # 静态 URL 与 token_ref 形状）；不访问网络，失败在 typed Config 解析前拒绝。
        private def validate_mcp_client_raw(root : YAML::Any, errors : Array(String)) : Nil
          root_hash = root.as_h?
          return unless root_hash
          mcp_node = root_hash["mcp"]?
          return unless mcp_node
          mcp_hash = mcp_node.as_h?
          return unless mcp_hash
          mcp_hash.each_key do |key_node|
            name = key_node.as_s?
            unless name && %w[server servers].includes?(name)
              errors << "mcp.#{name || key_node.to_s} unknown key"
            end
          end
          servers_node = mcp_hash["servers"]?
          return unless servers_node
          servers_hash = servers_node.as_h?
          unless servers_hash
            errors << "mcp.servers must be a mapping"
            return
          end
          servers_hash.each do |key_node, value_node|
            id = key_node.as_s?
            unless id
              errors << "mcp.servers 的 server_id 必须是字符串"
              next
            end
            path = "mcp.servers.#{id}"
            unless ::Sebas::Mcp::Bridge::Naming.valid?(id)
              errors << "#{path}.id 非法：server_id 需为 ASCII 字母/数字开头，后续仅字母/数字/_/-，最长 128 字节"
            end
            hash = value_node.as_h?
            unless hash
              errors << "#{path} must be a mapping"
              next
            end
            validate_mcp_client_server_raw(id, path, hash, errors)
          end
        end

        private def validate_mcp_client_server_raw(id : String, path : String,
                                                   hash : Hash(YAML::Any, YAML::Any),
                                                   errors : Array(String)) : Nil
          known_transport = validate_mcp_client_transport_raw(path, hash, errors)
          allowed = mcp_client_allowed_fields(known_transport)
          hash.each do |k_node, v_node|
            validate_mcp_client_entry_key_raw(id, path, known_transport, allowed, k_node, v_node, errors)
          end
          validate_mcp_client_required_raw(path, known_transport, hash, errors)
        end

        private def validate_mcp_client_transport_raw(path : String, hash : Hash(YAML::Any, YAML::Any),
                                                      errors : Array(String)) : String?
          t_node = hash["transport"]?
          unless t_node
            errors << "#{path}.transport is required"
            return
          end
          t = t_node.as_s?
          unless t
            errors << "#{path}.transport must be a string"
            return
          end
          unless McpClientValidation::TRANSPORTS.includes?(t)
            errors << "#{path}.transport 仅支持 stdio 或 streamable-http（got #{t.inspect}）"
            return
          end
          t
        end

        private def mcp_client_allowed_fields(known_transport : String?) : Array(String)
          case known_transport
          when "stdio"           then McpClientValidation::STDIO_FIELDS
          when "streamable-http" then McpClientValidation::HTTP_FIELDS
          else                        McpClientValidation::ALL_FIELDS
          end
        end

        private def validate_mcp_client_entry_key_raw(id : String, path : String,
                                                      known_transport : String?, allowed : Array(String),
                                                      k_node : YAML::Any, v_node : YAML::Any,
                                                      errors : Array(String)) : Nil
          name = k_node.as_s?
          unless name
            errors << "#{path} 字段名必须是字符串"
            return
          end
          if !McpClientValidation::ALL_FIELDS.includes?(name)
            errors << "#{path}.#{name} unknown key"
          elsif !allowed.includes?(name)
            errors << "#{path}.#{name} unknown key for transport #{known_transport.inspect}"
          else
            validate_mcp_client_field_raw(id, path, name, v_node, errors)
          end
        end

        private def validate_mcp_client_required_raw(path : String, known_transport : String?,
                                                     hash : Hash(YAML::Any, YAML::Any),
                                                     errors : Array(String)) : Nil
          if known_transport == "stdio" && !hash.has_key?("command")
            errors << "#{path}.command is required"
          elsif known_transport == "streamable-http" && !hash.has_key?("url")
            errors << "#{path}.url is required"
          end
        end

        private def validate_mcp_client_field_raw(id : String, path : String, name : String,
                                                  node : YAML::Any, errors : Array(String)) : Nil
          case name
          when "transport"
            # 已在 server 层校验
          when "enabled"
            validate_mcp_client_bool_raw(path, node, errors)
          when "timeout_ms", "idle_timeout_ms", "max_concurrent_calls", "max_response_bytes"
            validate_mcp_client_budget_raw(path, name, node, errors)
          when "tool_policy"
            validate_mcp_client_tool_policy_raw(path, node, errors)
          when "command"
            validate_mcp_client_command_raw(path, node, errors)
          when "args"
            validate_mcp_client_args_raw(path, node, errors)
          when "cwd"
            validate_mcp_client_cwd_raw(path, node, errors)
          when "env"
            validate_mcp_client_env_raw(path, node, errors)
          when "url"
            validate_mcp_client_url_raw(path, node, errors)
          when "auth"
            validate_mcp_client_auth_raw(id, path, node, errors)
          end
        end

        private def validate_mcp_client_bool_raw(path : String, node : YAML::Any,
                                                 errors : Array(String)) : Nil
          errors << "#{path}.enabled must be a boolean" unless node.raw.is_a?(Bool)
        end

        private def validate_mcp_client_budget_raw(path : String, name : String,
                                                   node : YAML::Any, errors : Array(String)) : Nil
          value = node.raw
          unless value.is_a?(Int64)
            errors << "#{path}.#{name} must be a positive integer"
            return
          end
          errors << "#{path}.#{name} 必须为正整数（got #{value}）" unless value > 0
        end

        private def validate_mcp_client_tool_policy_raw(path : String, node : YAML::Any,
                                                        errors : Array(String)) : Nil
          value = node.as_s?
          unless value
            errors << "#{path}.tool_policy must be a string"
            return
          end
          unless McpClientValidation::TOOL_POLICIES.includes?(value)
            errors << "#{path}.tool_policy 仅支持 default-deny（got #{value.inspect}）"
          end
        end

        private def validate_mcp_client_command_raw(path : String, node : YAML::Any,
                                                    errors : Array(String)) : Nil
          value = node.as_s?
          unless value
            errors << "#{path}.command must be a string"
            return
          end
          if value.strip.empty?
            errors << "#{path}.command 不能为空"
          elsif value.includes?('\0')
            errors << "#{path}.command 不能包含 NUL"
          end
        end

        private def validate_mcp_client_args_raw(path : String, node : YAML::Any,
                                                 errors : Array(String)) : Nil
          array = node.as_a?
          unless array
            errors << "#{path}.args must be an array of strings"
            return
          end
          array.each_with_index do |item, index|
            value = item.as_s?
            if value
              errors << "#{path}.args[#{index}] 不能包含 NUL" if value.includes?('\0')
            else
              errors << "#{path}.args[#{index}] must be a string"
            end
          end
        end

        private def validate_mcp_client_cwd_raw(path : String, node : YAML::Any,
                                                errors : Array(String)) : Nil
          value = node.as_s?
          unless value
            errors << "#{path}.cwd must be a string"
            return
          end
          if value.strip.empty?
            errors << "#{path}.cwd 不能为空"
          elsif value.includes?('\0')
            errors << "#{path}.cwd 不能包含 NUL"
          end
        end

        private def validate_mcp_client_url_raw(path : String, node : YAML::Any,
                                                errors : Array(String)) : Nil
          value = node.as_s?
          unless value
            errors << "#{path}.url must be a string"
            return
          end
          if msg = McpClientValidation.url_error(value)
            errors << "#{path}.url #{msg}"
          end
        end

        private def validate_mcp_client_env_raw(path : String, node : YAML::Any,
                                                errors : Array(String)) : Nil
          hash = node.as_h?
          unless hash
            errors << "#{path}.env must be a mapping of strings"
            return
          end
          hash.each do |k_node, v_node|
            key = k_node.as_s?
            unless key
              errors << "#{path}.env 的键必须是字符串"
              next
            end
            unless McpClientValidation::STDIO_ENV_WHITELIST.includes?(key)
              errors << "#{path}.env.#{key} 不在 stdio 环境白名单内（不允许继承或注入秘密环境变量）"
              next
            end
            value = v_node.as_s?
            unless value
              errors << "#{path}.env.#{key} must be a string"
              next
            end
            errors << "#{path}.env.#{key} 不能包含 NUL" if value.includes?('\0')
          end
        end

        private def validate_mcp_client_auth_raw(id : String, path : String,
                                                 node : YAML::Any, errors : Array(String)) : Nil
          hash = node.as_h?
          unless hash
            errors << "#{path}.auth must be a mapping"
            return
          end
          auth_path = "#{path}.auth"
          hash.each do |k_node, v_node|
            validate_mcp_client_auth_field_raw(id, auth_path, k_node, v_node, errors)
          end
          errors << "#{auth_path}.client_id is required" unless hash.has_key?("client_id")
          errors << "#{auth_path}.token_ref is required" unless hash.has_key?("token_ref")
        end

        private def validate_mcp_client_auth_field_raw(id : String, auth_path : String,
                                                       k_node : YAML::Any, v_node : YAML::Any,
                                                       errors : Array(String)) : Nil
          name = k_node.as_s?
          unless name
            errors << "#{auth_path} 字段名必须是字符串"
            return
          end
          unless McpClientValidation::AUTH_FIELDS.includes?(name)
            errors << "#{auth_path}.#{name} unknown key"
            return
          end
          case name
          when "mode"
            validate_mcp_client_auth_mode_raw(auth_path, v_node, errors)
          when "client_id"
            validate_mcp_client_auth_client_id_raw(auth_path, v_node, errors)
          when "scopes"
            validate_mcp_client_scopes_raw(auth_path, v_node, errors)
          when "token_ref"
            validate_mcp_client_auth_token_ref_raw(id, auth_path, v_node, errors)
          end
        end

        private def validate_mcp_client_auth_mode_raw(auth_path : String, node : YAML::Any,
                                                      errors : Array(String)) : Nil
          value = node.as_s?
          unless value
            errors << "#{auth_path}.mode must be a string"
            return
          end
          errors << "#{auth_path}.mode 仅支持 oauth（got #{value.inspect}）" unless value == "oauth"
        end

        private def validate_mcp_client_auth_client_id_raw(auth_path : String, node : YAML::Any,
                                                           errors : Array(String)) : Nil
          value = node.as_s?
          unless value
            errors << "#{auth_path}.client_id must be a string"
            return
          end
          errors << "#{auth_path}.client_id 不能为空" if value.strip.empty?
        end

        private def validate_mcp_client_auth_token_ref_raw(id : String, auth_path : String,
                                                           node : YAML::Any,
                                                           errors : Array(String)) : Nil
          value = node.as_s?
          unless value
            errors << "#{auth_path}.token_ref must be a string"
            return
          end
          if value.strip.empty?
            errors << "#{auth_path}.token_ref 不能为空"
          elsif msg = ::Sebas::Mcp::Auth::ClientTokenRef.validate(value, id)
            errors << "#{auth_path}.token_ref #{msg}"
          end
        end

        private def validate_mcp_client_scopes_raw(auth_path : String, node : YAML::Any,
                                                   errors : Array(String)) : Nil
          array = node.as_a?
          unless array
            errors << "#{auth_path}.scopes must be an array of strings"
            return
          end
          array.each_with_index do |item, index|
            if value = item.as_s?
              errors << "#{auth_path}.scopes[#{index}] 不能为空" if value.strip.empty?
            else
              errors << "#{auth_path}.scopes[#{index}] must be a string"
            end
          end
        end

        private def prepare_mcp_client_cwds(config : Config, config_dir : Path?) : Nil
          base = config_dir || Path[Dir.current]
          config.mcp.servers.each_value do |server|
            next unless server.transport == "stdio"
            raw = server.cwd
            next if raw.nil? || raw.strip.empty? || raw.includes?('\0')
            resolved = Path[raw].expand(base)
            server.cwd = resolved.to_s if Dir.exists?(resolved)
          end
        end

        private def validate_mcp_client(config : Config, config_dir : Path?,
                                        errors : Array(String)) : Nil
          config.mcp.servers.each do |id, server|
            path = "mcp.servers.#{id}"
            unless ::Sebas::Mcp::Bridge::Naming.valid?(id)
              errors << "#{path}.id 非法：server_id 需为 ASCII 字母/数字开头，后续仅字母/数字/_/-，最长 128 字节"
            end
            transport = server.transport
            known = McpClientValidation::TRANSPORTS.includes?(transport)
            unless known
              errors << "#{path}.transport 仅支持 stdio 或 streamable-http（got #{transport.inspect}）"
            end
            validate_mcp_client_budgets(path, server, errors)
            next unless known
            if transport == "stdio"
              errors << "#{path}.url unknown key for transport \"stdio\"" unless server.url.nil?
              errors << "#{path}.auth unknown key for transport \"stdio\"" unless server.auth.nil?
              validate_mcp_client_stdio(path, server, config_dir, errors)
            else
              errors << "#{path}.command unknown key for transport \"streamable-http\"" unless server.command.nil?
              errors << "#{path}.args unknown key for transport \"streamable-http\"" unless server.args.empty?
              errors << "#{path}.cwd unknown key for transport \"streamable-http\"" unless server.cwd.nil?
              errors << "#{path}.env unknown key for transport \"streamable-http\"" unless server.env.empty?
              if server.idle_timeout_ms != 300_000_i64
                errors << "#{path}.idle_timeout_ms unknown key for transport \"streamable-http\""
              end
              validate_mcp_client_http(path, server, id, errors)
            end
          end
        end

        private def validate_mcp_client_budgets(path : String, server : McpClientServerConfig,
                                                errors : Array(String)) : Nil
          unless server.tool_policy == "default-deny"
            errors << "#{path}.tool_policy 仅支持 default-deny（got #{server.tool_policy.inspect}）"
          end
          [{"timeout_ms", server.timeout_ms},
           {"idle_timeout_ms", server.idle_timeout_ms},
           {"max_concurrent_calls", server.max_concurrent_calls},
           {"max_response_bytes", server.max_response_bytes}].each do |name, value|
            errors << "#{path}.#{name} 必须为正整数（got #{value}）" unless value > 0
          end
        end

        private def validate_mcp_client_stdio(path : String, server : McpClientServerConfig,
                                              config_dir : Path?, errors : Array(String)) : Nil
          command = server.command
          if command.nil?
            errors << "#{path}.command is required"
          elsif command.strip.empty?
            errors << "#{path}.command 不能为空"
          elsif command.includes?('\0')
            errors << "#{path}.command 不能包含 NUL"
          end
          server.args.each_with_index do |arg, index|
            errors << "#{path}.args[#{index}] 不能包含 NUL" if arg.includes?('\0')
          end
          if raw_cwd = server.cwd
            if raw_cwd.strip.empty?
              errors << "#{path}.cwd 不能为空"
            elsif raw_cwd.includes?('\0')
              errors << "#{path}.cwd 不能包含 NUL"
            else
              resolved = Path[raw_cwd].expand(config_dir || Path[Dir.current])
              unless Dir.exists?(resolved)
                errors << "#{path}.cwd 不存在或不是目录：#{raw_cwd}"
              end
            end
          end
          server.env.each do |key, value|
            unless McpClientValidation::STDIO_ENV_WHITELIST.includes?(key)
              errors << "#{path}.env.#{key} 不在 stdio 环境白名单内（不允许继承或注入秘密环境变量）"
            end
            errors << "#{path}.env.#{key} 不能包含 NUL" if value.includes?('\0')
          end
        end

        private def validate_mcp_client_http(path : String, server : McpClientServerConfig,
                                             id : String, errors : Array(String)) : Nil
          url = server.url
          if url.nil?
            errors << "#{path}.url is required"
          elsif msg = McpClientValidation.url_error(url)
            errors << "#{path}.url #{msg}"
          end
          auth = server.auth
          return unless auth
          auth_path = "#{path}.auth"
          errors << "#{auth_path}.mode 仅支持 oauth（got #{auth.mode.inspect}）" unless auth.mode == "oauth"
          client_id = auth.client_id
          if client_id.nil?
            errors << "#{auth_path}.client_id is required"
          elsif client_id.strip.empty?
            errors << "#{auth_path}.client_id 不能为空"
          end
          auth.scopes.each_with_index do |scope, index|
            errors << "#{auth_path}.scopes[#{index}] 不能为空" if scope.strip.empty?
          end
          ref = auth.token_ref
          if ref.nil?
            errors << "#{auth_path}.token_ref is required"
          elsif ref.strip.empty?
            errors << "#{auth_path}.token_ref 不能为空"
          elsif msg = ::Sebas::Mcp::Auth::ClientTokenRef.validate(ref, id)
            errors << "#{auth_path}.token_ref #{msg}"
          end
        end

        # 审批配置（M8.4-WP1 #496）：manual | smart | off；"deny" 不再是合法值。
        private def validate_approval(config : Config, errors : Array(String)) : Nil
          approval = config.approval
          unless ["manual", "smart", "off"].includes?(approval.mode)
            errors << "approval.mode 非法：#{approval.mode}（仅 manual | smart | off）"
          end
          errors << "approval.timeout_seconds 必须为正数" unless approval.timeout_seconds.positive?
        end

        # 插件面配置校验（M3-WP4，#16）：dir/interpreter 非空、dir 无控制
        # 字符（路径卫生）；缺省（dir 未设）= 插件面关闭，合法。
        private def validate_plugins(config : Config, errors : Array(String)) : Nil
          if dir = config.plugins.dir
            errors << "plugins.dir must not be empty" if dir.strip.empty?
            errors << "plugins.dir must not contain control characters" if dir.matches?(/[[:cntrl:]]/)
          end
          if interpreter = config.plugins.interpreter
            errors << "plugins.interpreter must not be empty" if interpreter.strip.empty?
          end
          # OS 配额（M3-WP5 review）：非法值启动期报错——不让带非法配置的
          # 插件面以「无资源限制」形态装配（fail-closed）
          if mb = config.plugins.memory_mb
            errors << "plugins.memory_mb must be positive (got #{mb})" unless mb > 0
          end
          if sec = config.plugins.cpu_seconds
            errors << "plugins.cpu_seconds must be positive (got #{sec})" unless sec > 0
          end
        end

        # provider 层校验（#214）：protocol 枚举、base_url 可解析（缺省时须规格表
        # 兜底——否则装配期 ProviderResolveError 逃逸 reload 救援、留下半新半旧
        # 状态，先验后换必须在 CURRENT.set 与密钥迁移前拒掉，CodeRabbit）、
        # agent.provider 悬空引用、provider 与 provider_ref 双写冲突
        private def validate_providers(config : Config, errors : Array(String)) : Nil
          config.providers.each do |name, pcfg|
            unless {"openai-compatible", "anthropic"}.includes?(pcfg.protocol)
              errors << "providers.#{name}.protocol must be openai-compatible or anthropic (got '#{pcfg.protocol}')"
            end
            base = pcfg.base_url
            if base.nil? || base.strip.empty?
              unless Providers.spec_for(name)
                errors << "providers.#{name}: base_url missing and '#{name}' is not a known vendor (set providers.#{name}.base_url)"
              end
            end
          end
          config.agents.each do |name, agent|
            next unless pref = agent.provider
            unless config.providers.has_key?(pref)
              errors << "agents.#{name}.provider '#{pref}' references an undefined providers entry"
            end
            if legacy = agent.provider_ref
              unless legacy == pref
                errors << "agents.#{name}: provider ('#{pref}') and provider_ref ('#{legacy}') disagree; remove provider_ref"
              end
            end
          end
        end

        # 旧配置迁移指引（#214 纯函数）：旧形状合法可用（过渡支持），但逐条
        # 给出可读迁移路径；新形状配置返回空数组。loader 加载时经 Log.warn 输出。
        def migration_hints(config : Config) : Array(String)
          hints = [] of String
          config.agents.each do |name, agent|
            unless agent.provider
              if legacy = agent.provider_ref
                hints << "agents.#{name}.provider_ref is deprecated: define providers.#{legacy} { api_key, base_url, protocol } and set agents.#{name}.provider: #{legacy}"
              elsif agent.model.includes?("/") && (inferred = agent.model.split("/").first?) && !inferred.strip.empty?
                hints << "agents.#{name}.model '#{agent.model}' encodes the vendor as a prefix (legacy): define providers.#{inferred} { api_key, base_url, protocol } and set agents.#{name}.provider: #{inferred} with a bare model name"
              end
            end
            if agent.api_key
              hints << "agents.#{name}.api_key is deprecated: move it to providers.<name>.api_key (one key shared by all referencing agents; migrated to vault at gateway start)"
            end
          end
          hints
        end

        # category 词法（2026-12-16 Maintainer 裁决放开）：Unicode 字母/数字开头，
        # 之后 Unicode 字母/数字/连字符（中文分类名合法）。tags 仍保持小写 ASCII
        # 词法（命令标识语义）。\A\z 严格锚定整串（PCRE2 的 $ 允许末尾换行前
        # 匹配，YAML block scalar 带尾换行的值会漏过 $）。常量放模块级供 spec 对齐。
        AGENT_CATEGORY_PATTERN = /\A[\p{L}\p{N}][\p{L}\p{N}-]*\z/

        private def agent_category_valid?(value : String) : Bool
          (1..64).covers?(value.size) && value.matches?(AGENT_CATEGORY_PATTERN)
        end

        # persona_file 校验基准：绝对路径原样；相对路径以配置目录为基准；
        # 无配置目录上下文（纯内容入口）回落进程 cwd（既有测试语义）。
        private def persona_base(pf : String, config_dir : Path?) : Path
          p = Path[pf]
          if p.absolute? || config_dir.nil?
            p
          else
            Path[config_dir, p]
          end
        end

        private def validate_agent_resilience(config : Config, name : String, agent : AgentConfig,
                                              errors : Array(String)) : Nil
          retry_cfg = agent.retry
          unless (1..10).covers?(retry_cfg.max_attempts)
            errors << "agents.#{name}.retry.max_attempts must be 1..10 (got #{retry_cfg.max_attempts})"
          end
          unless (0..60_000).covers?(retry_cfg.initial_delay_ms)
            errors << "agents.#{name}.retry.initial_delay_ms must be 0..60000 (got #{retry_cfg.initial_delay_ms})"
          end
          unless (1..60_000).covers?(retry_cfg.max_delay_ms)
            errors << "agents.#{name}.retry.max_delay_ms must be 1..60000 (got #{retry_cfg.max_delay_ms})"
          end
          if retry_cfg.initial_delay_ms > retry_cfg.max_delay_ms
            errors << "agents.#{name}.retry.initial_delay_ms must not exceed max_delay_ms"
          end
        end

        private def validate_agent_fallbacks(config : Config, name : String, agent : AgentConfig,
                                             errors : Array(String)) : Nil
          primary_name = agent.provider || agent.provider_ref
          primary_ref = primary_name ? "#{primary_name}/#{agent.model}" : agent.model
          seen_models = Set(String).new
          seen_models.add(primary_ref)
          agent.fallbacks.each_with_index do |fallback, i|
            tag = "agents.#{name}.fallbacks[#{i}]"
            errors << "#{tag}.model must not be empty" if fallback.model.strip.empty?
            provider_name = fallback.provider || primary_name
            ref = provider_name ? "#{provider_name}/#{fallback.model}" : fallback.model
            errors << "#{tag} duplicates the primary or an earlier fallback" unless seen_models.add?(ref)
            if (explicit = fallback.provider) && !config.providers.has_key?(explicit)
              errors << "#{tag}.provider '#{explicit}' references an undefined providers entry"
            end
          end
        end

        private def validate_agents(config : Config, config_dir : Path?, errors : Array(String)) : Nil
          config.agents.each do |name, agent|
            errors << "agents.#{name}.model must not be empty" if agent.model.strip.empty?
            validate_agent_resilience(config, name, agent, errors)
            validate_agent_fallbacks(config, name, agent, errors)
            # persona_file 悬空引用校验（M4.4-WP1：悬空引用报错可读）——
            # 相对路径基于实际配置文件目录解析（M5.0-WP3 sebas-home.md §2.2：
            # 校验与（未来）运行期读取共用同一基准）；nil config_dir = cwd（既有语义）
            if pf = agent.persona_file
              base = persona_base(pf, config_dir)
              errors << "agents.#{name}.persona_file not found: #{pf} (resolved: #{base})" unless File.exists?(base)
            end
            (agent.skills || [] of String).each do |skill|
              errors << "agents.#{name}.skills entry must not be empty" if skill.strip.empty?
            end
            # category/tags（M4x-WP1，#147）：词法 + 长度校验；tags 内重复报错
            # 不静默去重（重复=配置歧义，先验后换阶段必须显式拒绝）
            if category = agent.category
              unless agent_category_valid?(category)
                errors << "agents.#{name}.category must be lowercase [a-z0-9][a-z0-9-]* of 1..64 chars (got '#{category}')"
              end
            end
            validate_avatar(name, agent, errors)
            seen_tags = Set(String).new
            agent.tags.each_with_index do |tag, i|
              unless agent_category_valid?(tag)
                errors << "agents.#{name}.tags[#{i}] must be lowercase [a-z0-9][a-z0-9-]* of 1..64 chars (got '#{tag}')"
              end
              errors << "agents.#{name}.tags[#{i}] '#{tag}' duplicates an earlier tag" unless seen_tags.add?(tag)
            end
          end
        end

        # agents 为空（缺键或显式 `agents: {}`）时生成默认 main。显式声明了任一 agent
        # 就不补——避免覆盖用户的最小配置；生成结果不落盘，热更新重读时按新配置重算。
        private def apply_default_agent(config : Config) : Nil
          return unless config.agents.empty?

          provider, model = default_agent_target(config)
          payload = {} of String => String
          payload["model"] = model
          payload["provider"] = provider if provider
          config.agents[DEFAULT_AGENT_ID] = AgentConfig.from_yaml(payload.to_yaml)
          Log.warn do
            "no agents defined; generated default agent '#{DEFAULT_AGENT_ID}' " \
            "(provider=#{provider || "none"}, model=#{model}) in memory; " \
            "add agents.#{DEFAULT_AGENT_ID} to config.yaml to customize it"
          end
        end

        private def default_agent_target(config : Config) : {String?, String}
          names = config.providers.keys.sort!
          return {nil, "#{DEFAULT_AGENT_PROVIDER}/#{DEFAULT_AGENT_MODEL}"} if names.empty?

          provider = names.includes?(DEFAULT_AGENT_PROVIDER) ? DEFAULT_AGENT_PROVIDER : names.first
          pcfg = config.providers[provider]
          model = Providers.default_model(provider)
          model ||= pcfg.extra_models.find { |candidate| !candidate.strip.empty? }
          model ||= DEFAULT_AGENT_MODEL
          {provider, model}
        end

        # avatar（M9.1-WP3 #679）：只判形态，不校验可达性（提案 §6.2）。
        # 形态分类与 agents.list 的 avatar_kind 共用 Config::Avatar 单点。
        private def validate_avatar(name : String, agent : AgentConfig, errors : Array(String)) : Nil
          avatar = agent.avatar
          return if avatar.nil?
          return unless reason = ::Sebas::Platform::Config::Avatar.error?(avatar)
          errors << "agents.#{name}.avatar #{reason}"
        end

        private def validate_channels(config : Config, errors : Array(String)) : Nil
          {% for ct in CHANNEL_TYPES %}
            channel = config.channels.{{ ct.id }}.try(&.accounts) || [] of {{ ct.camelcase.id }}Account
            seen = Set(String).new
            channel.each_with_index do |account, i|
              tag = "channels.{{ ct.id }}.accounts[#{i}]"
              errors << "#{tag}.id must not be empty" if account.id.strip.empty?
              errors << "#{tag}.id '#{account.id}' duplicates an earlier account id" unless seen.add?(account.id)
              if name = account.display_name
                errors << "#{tag}.display_name must not be empty when set" if name.strip.empty?
                errors << "#{tag}.display_name must be at most 80 characters" if name.size > 80
              end
              validate_credential_refs("{{ ct.id }}", account.id, account.credential_refs, tag, errors)
              validate_{{ ct.id }}_account(account, tag, errors)
            end
          {% end %}
          # manager bot（M10.2-WP6 #880）：配置期静态校验（token_ref/owner_user_id
          # 必填、指针不得与账号重复）；getMe 网络校验在探测期 ManagerProbe。
          config.channels.telegram.try do |telegram_channel|
            if manager = telegram_channel.manager_bot
              validate_telegram_manager_bot(manager, telegram_channel.accounts, "channels.telegram.manager_bot", errors)
            end
          end
        end

        # 渠道凭据引用校验（M4x-Setup-WP4 #560）：格式、三段齐全、且必须指向
        # **当前账号自己**的条目——指到别的渠道/账号是配置错误，直接拒绝。
        private def validate_credential_refs(channel_type : String, account_id : String,
                                             refs : Hash(String, String), tag : String,
                                             errors : Array(String)) : Nil
          refs.keys.sort!.each do |name|
            label = "#{tag}.credential_refs.#{name}"
            errors << "#{label} name must not be empty" if name.strip.empty?
            begin
              ::Sebas::Platform::Keys::CredentialRef.parse(refs[name])
                .check!(channel_type, account_id, label)
            rescue ex : ::Sebas::Platform::Keys::CredentialRefError
              errors << "#{label} is invalid: #{ex.message}"
            end
          end
        end

        # 必填凭据可以来自明文 `credentials`，也可以来自 `credential_refs`；
        # 两者都缺才算缺（引用是否真的能取到值由 gateway 装配时 fail-closed 检查）。
        private def credential?(credentials : Hash(String, String), refs : Hash(String, String),
                                name : String) : Bool
          if plain = credentials[name]?
            return true unless plain.strip.empty?
          end
          raw = refs[name]?
          !raw.nil? && !raw.strip.empty?
        end

        # 必填凭据组校验（M8.8-WP1 #846）：组内名字任选其一即齐备，判定单源在
        # AccountBase#required_credential_groups（gateway 装配 skip 与 enable 校验
        # 共用同一份）。allow_missing_credentials 的显式账号跳过本检查（Q4，
        # accounts-admin-write.md §4.2）——结构校验（platform/callback_path 等）
        # 不在本方法，不受该字段豁免。
        private def validate_required_credentials(account : ::Sebas::Platform::Config::AccountBase,
                                                  credentials : Hash(String, String), tag : String,
                                                  errors : Array(String), suffix : String = "") : Nil
          return if account.allow_missing_credentials?
          account.required_credential_groups.each do |group|
            next if group.any? { |name| credential?(credentials, account.credential_refs, name) }
            errors << "#{tag}.credentials.#{group.join(" or ")} is required#{suffix}"
          end
        end

        private def validate_email_account(account : EmailAccount, tag : String, errors : Array(String)) : Nil
          if account.receive == "gmail-api"
            # 该路线零实现（§5.4）：放行只会让配置者以为已切换成功，故直接拒载。
            errors << "#{tag}.receive: Gmail API 路线未实现，请用 imap-idle（见 docs/design/spec/05-multi-account.md §5.4）"
          elsif account.receive != "imap-idle"
            errors << "#{tag}.receive must be imap-idle (got '#{account.receive}')"
          end
          if account.receive == "imap-idle"
            errors << "#{tag}.platform (IMAP host) is required for imap-idle" if account.platform.nil? || account.platform.try(&.strip.empty?)
            validate_required_credentials(account, account.credentials, tag, errors, " for imap-idle")
          end
          if smtp = account.smtp
            errors << "#{tag}.smtp.tls must be implicit, starttls or none (got '#{smtp.tls}')" unless {"implicit", "starttls", "none"}.includes?(smtp.tls)
            errors << "#{tag}.smtp.port must be 1..65535" unless (1..65535).covers?(smtp.port)
          end
        end

        private def validate_wecom_account(account : WecomAccount, tag : String, errors : Array(String)) : Nil
          errors << "#{tag}.mode must be aibot-longconn or app-callback (got '#{account.mode}')" unless {"aibot-longconn", "app-callback"}.includes?(account.mode)
          if account.mode == "aibot-longconn"
            # M8.7-WP3 #822：扫码新写路径落 bot_id；只写 corpid 的旧配置零改动兼容，
            # 组内二选一皆缺才报错。
            validate_required_credentials(account, account.credentials, tag, errors)
          else
            errors << "#{tag}.callback_path is required for app-callback" if account.callback_path.nil?
            # agentid 出站必填；secret 供 gettoken 换 access_token（M8.1-WP2 #232
            # 接线后 send 才真正可用，缺 secret 在装配期 fail-loud 而非运行期静默）。
            validate_required_credentials(account, account.credentials, tag, errors, " for app-callback")
          end
          errors << "#{tag}.api_base_url must not be empty when set" if account.api_base_url.try(&.strip.empty?)
        end

        private def validate_lark_account(account : LarkAccount, tag : String, errors : Array(String)) : Nil
          errors << "#{tag}.platform must not be empty (feishu.cn or larksuite.com)" if account.platform.strip.empty?
          errors << "#{tag}.receive must be ws-longconn or webhook (got '#{account.receive}')" unless {"ws-longconn", "webhook"}.includes?(account.receive)
          validate_required_credentials(account, account.credentials, tag, errors)
        end

        # Telegram（M10.2-WP6 #880，契约 §3）：bot_token 三形态任一即齐备——
        # credential_refs > credentials > 旧直接字段；全缺时拒绝（显式
        # allow_missing_credentials 账号豁免，与其它渠道同口径）。不走通用
        # validate_required_credentials——其判定只看 credentials/refs 两形态，
        # 会把只写旧 bot_token 直接字段的合法旧配置误判为缺。token_ref 仅
        # deprecated 兼容，不猜映射、不参与齐备判定（齐备单源与装配闸
        # TelegramAccount#credential_present? 同口径）。
        private def validate_telegram_account(account : TelegramAccount, tag : String, errors : Array(String)) : Nil
          unless account.allow_missing_credentials?
            has_token = credential?(account.credentials, account.credential_refs, "bot_token") ||
                        !account.bot_token.strip.empty?
            errors << "#{tag}.credentials.bot_token is required (credentials / credential_refs / legacy bot_token 任一)" unless has_token
          end
          errors << "#{tag}.api_base_url must not be empty when set" if account.api_base_url.try(&.strip.empty?)
          errors << "#{tag}.token_ref must not be empty when set" if account.token_ref.try(&.strip.empty?)
        end

        # manager bot 配置校验（M10.2-WP6 #880，契约 §3/§6.5）：token_ref 与
        # owner_user_id 必填；manager 指针不得与任何账号的 bot_token 指针或
        # deprecated token_ref 相同（同一 token 双用 = getManagedBotToken 与
        # 收发互相污染）。getMe can_manage_bots 的网络校验在探测期
        # （Channels::Telegram::ManagerProbe），配置期只做静态部分。
        private def validate_telegram_manager_bot(manager : TelegramManagerBot,
                                                  accounts : Array(TelegramAccount),
                                                  tag : String, errors : Array(String)) : Nil
          errors << "#{tag}.token_ref must not be empty" if manager.token_ref.strip.empty?
          errors << "#{tag}.owner_user_id is required (must be a positive integer)" if manager.owner_user_id.nil? || manager.owner_user_id.try(&.<=(0))
          accounts.each_with_index do |account, i|
            clash = account.credential_refs["bot_token"]? == manager.token_ref ||
                    account.token_ref == manager.token_ref
            if clash && !manager.token_ref.strip.empty?
              errors << "#{tag}.token_ref must not be the same credential as accounts[#{i}] (manager token 不得同时作为普通账号)"
            end
          end
        end

        # Slack（M8.1-WP1 #235）：双 token 命名凭据集——app_token 与 bot_token
        # 都必须可从 credentials 明文字典或 credential_refs 取得（引用能否取到值
        # 由 gateway 装配时 fail-closed 检查）；不接受单 token 字段。
        private def validate_slack_account(account : SlackAccount, tag : String, errors : Array(String)) : Nil
          validate_required_credentials(account, account.credentials, tag, errors)
        end

        # TUI 本地渠道（M6.5-WP4 #267）：无凭据、无网络，除通用 id 校验外没有
        # 额外字段；保留本方法是因为 validate_channels 的宏按渠道名生成调用。
        private def validate_tui_account(account : TuiAccount, tag : String, errors : Array(String)) : Nil
        end

        # 微信（M10.2-WP3 #877，契约 §3）：bot_type 固定 3；bot_id 非秘密身份
        # 必填（跨账号唯一在 validate_weixin_bot_ids）；api_base_url 显式配置时
        # 主机必须在白名单内且为 HTTPS；bot_token 是必需秘密（credential_refs）。
        private def validate_weixin_account(account : WeixinAccount, tag : String, errors : Array(String)) : Nil
          errors << "#{tag}.bot_type must be 3 (got #{account.bot_type})" unless account.bot_type == 3
          errors << "#{tag}.bot_id must not be empty" if account.bot_id.strip.empty?
          if base = account.api_base_url.presence
            uri = URI.parse(base)
            host = uri.host || ""
            if uri.scheme != "https" || !::Sebas::Platform::Config::WEIXIN_ALLOWED_API_HOSTS.includes?(host)
              errors << "#{tag}.api_base_url '#{base}' is not allowed (must be https://#{::Sebas::Platform::Config::WEIXIN_ALLOWED_API_HOSTS.join(" / ")})"
            end
          else
            errors << "#{tag}.api_base_url must not be empty"
          end
          unless account.credential_refs.has_key?("bot_token")
            errors << "#{tag}.credential_refs.bot_token is required (bot_token 为必需秘密，只走 vault)"
          end
        end

        # QQ（M10.2-WP5 #879，契约 §3）：app_id 非秘密身份必填（跨账号唯一在
        # validate_qqbot_app_ids）；api_base_url 白名单 HTTPS；app_id/app_secret
        # 为必需凭据走 credential_refs。
        private def validate_qqbot_account(account : QqbotAccount, tag : String, errors : Array(String)) : Nil
          errors << "#{tag}.app_id must not be empty" if account.app_id.strip.empty?
          if base = account.api_base_url.presence
            uri = URI.parse(base)
            host = uri.host || ""
            if uri.scheme != "https" || !::Sebas::Platform::Config::QQBOT_ALLOWED_API_HOSTS.includes?(host)
              errors << "#{tag}.api_base_url '#{base}' is not allowed (must be https://#{::Sebas::Platform::Config::QQBOT_ALLOWED_API_HOSTS.join(" / ")})"
            end
          else
            errors << "#{tag}.api_base_url must not be empty"
          end
          %w[app_id app_secret].each do |name|
            unless account.credential_refs.has_key?(name)
              errors << "#{tag}.credential_refs.#{name} is required (QQ 凭据只走 vault)"
            end
          end
        end

        # 钉钉（M10.3-WP1 #887，dingtalk-channel-onboarding.md §5）：仅 Stream，无
        # receive/mode 字段；client_id 为非秘密身份字段（跨账号唯一，见
        # validate_dingtalk_client_ids）；client_id/client_secret 的凭据真值只走
        # credential_refs，两键缺任一即拒绝。
        private def validate_dingtalk_account(account : DingtalkAccount, tag : String, errors : Array(String)) : Nil
          errors << "#{tag}.client_id must not be empty" if account.client_id.strip.empty?
          %w[client_id client_secret].each do |name|
            unless account.credential_refs.has_key?(name)
              errors << "#{tag}.credential_refs.#{name} is required (钉钉凭据只走 vault)"
            end
          end
        end

        # 同一 app_id 只允许一个账号（契约 §3「避免多连接互踢」）。
        private def validate_qqbot_app_ids(config : Config, errors : Array(String)) : Nil
          seen = Set(String).new
          channel = config.channels.qqbot.try(&.accounts) || [] of QqbotAccount
          channel.each_with_index do |account, i|
            app_id = account.app_id.strip
            next if app_id.empty?
            unless seen.add?(app_id)
              errors << "channels.qqbot.accounts[#{i}].app_id '#{app_id}' duplicates an earlier qqbot account"
            end
          end
        end

        # 同一 ilink bot_id 只允许一个账号（契约 §3「避免多连接互踢」）。
        private def validate_weixin_bot_ids(config : Config, errors : Array(String)) : Nil
          seen = Set(String).new
          channel = config.channels.weixin.try(&.accounts) || [] of WeixinAccount
          channel.each_with_index do |account, i|
            bot_id = account.bot_id.strip
            next if bot_id.empty?
            unless seen.add?(bot_id)
              errors << "channels.weixin.accounts[#{i}].bot_id '#{bot_id}' duplicates an earlier weixin account"
            end
          end
        end

        # 同一 client_id 只允许一个账号（契约 §5「避免多连接互踢、消息被分摊」）。
        # Loader 不解析 vault，故比较账号上的非秘密 client_id 身份字段；真实
        # client_id 同时作为凭据引用保存在 vault，Landing 写入两处同一值。
        private def validate_dingtalk_client_ids(config : Config, errors : Array(String)) : Nil
          seen = Set(String).new
          channel = config.channels.dingtalk.try(&.accounts) || [] of DingtalkAccount
          channel.each_with_index do |account, i|
            client_id = account.client_id.strip
            next if client_id.empty?
            unless seen.add?(client_id)
              errors << "channels.dingtalk.accounts[#{i}].client_id '#{client_id}' duplicates an earlier dingtalk account"
            end
          end
        end

        private def validate_mode(config : Config, errors : Array(String)) : Nil
          unless MODES.includes?(config.mode)
            errors << "mode must be multi or solo (got '#{config.mode}')"
            return
          end
          return unless config.solo?
          return if config.agents.size == 1

          ids = config.agents.keys.sort!
          errors << "mode: solo requires exactly one agent (configured #{config.agents.size}: #{ids.join(", ")})"
        end

        private def validate_bindings(config : Config, errors : Array(String)) : Nil
          solo_agent = config.solo_agent_id
          config.bindings.each_with_index do |binding, i|
            tag = "bindings[#{i}]"
            errors << "#{tag}.channel '#{binding.channel}' is not a known channel (#{CHANNEL_TYPES.join("/")})" unless CHANNEL_TYPES.includes?(binding.channel)
            if config.solo? && solo_agent && binding.agent != solo_agent
              errors << "#{tag}.agent '#{binding.agent}' must target solo agent '#{solo_agent}' in solo mode"
            elsif !config.agents.has_key?(binding.agent)
              errors << "#{tag}.agent '#{binding.agent}' references an undefined agent"
            end
            next unless CHANNEL_TYPES.includes?(binding.channel)
            account = binding.account
            next if account.nil? || account == "*"
            unless config.channels.account_ids(binding.channel).includes?(account)
              errors << "#{tag}.account '#{account}' does not exist in channel '#{binding.channel}'"
            end
          end
          # solo 已由用户显式选择把群聊与私聊统一交给同一 agent，不再适用群绑定独占限制。
          validate_group_binding_exclusivity(config.bindings, errors) unless config.solo?
        end

        # 群聊显式 Binding 独占 Agent：同一 Agent 不能再被任何其他 Binding 指向，
        # 包括第二个群绑定、通配绑定或私聊 peer。只有群聊显式绑定受此约束，
        # 私聊 / 本地显式 peer 仍可共用 Agent。
        private def validate_group_binding_exclusivity(bindings : Array(BindingConfig), errors : Array(String)) : Nil
          bindings.each_with_index do |binding, i|
            peer = binding.peer || "*"
            next unless ::Sebas::Platform::Bus::ConversationTarget.classify(binding.channel, peer) == "group"
            bindings.each_with_index do |other, j|
              next if i == j || other.agent != binding.agent
              next if j < i && ::Sebas::Platform::Bus::ConversationTarget.classify(other.channel, other.peer || "*") == "group"
              errors << "bindings[#{i}] (#{binding.channel}/#{peer} -> #{binding.agent}) conflicts with bindings[#{j}] (#{other.channel}/#{other.peer || "*"} -> #{other.agent}): a group explicit binding must be the agent's only binding"
            end
          end
        end

        private def validate_gateway(config : Config, errors : Array(String)) : Nil
          if http = config.gateway.http
            # 0 = 由系统分配空闲端口（测试与并行实例用；listen 后回写实际端口）
            errors << "gateway.http.port must be 0..65535" unless (0..65535).covers?(http.port)
            errors << "gateway.http.auth must be token, password or tailscale (got '#{http.auth}')" unless {"token", "password", "tailscale"}.includes?(http.auth)
            validate_http_token(http, errors)
          end
          errors << "gateway.ipc.mode must be auto, unix, tcp or off (got '#{config.gateway.ipc.mode}')" unless {"auto", "unix", "tcp", "off"}.includes?(config.gateway.ipc.mode)
          # 0 = 系统分配空闲端口（同 http.port）：spec 并行跑、同机起多个 gateway 时用
          errors << "gateway.ipc.port must be 0..65535" unless (0..65535).covers?(config.gateway.ipc.port)
          # agent 间协作防环上限（#185 WP1 §8.1）：0/负数会让所有投递被拒，先验后换即拦
          max_hops = config.gateway.collaboration.max_hops
          errors << "gateway.collaboration.max_hops must be >= 1 (got #{max_hops})" unless max_hops >= 1
          # 提升命令白名单（M8.6-WP3 #655）：条目须为 channel:account:peer 三段，
          # 各段非空且允许 `*`；格式非法时加载期拒绝并保留旧配置（fail-closed）
          config.gateway.commands.elevated_allow_from.each do |entry|
            parts = entry.split(':', 3)
            next if parts.size == 3 && parts.all? { |part| !part.empty? }
            errors << "gateway.commands.elevated_allow_from 条目非法：#{entry}（须为 channel:account:peer，各段允许 *）"
          end
        end

        # HTTP 管理 token：空白值无意义；首尾空白/控制字符会让 Bearer 头永不匹配或非法，均先验拒启且不回显值
        private def validate_http_token(http : HttpConfig, errors : Array(String)) : Nil
          token = http.token
          return if token.nil?
          if token.strip.empty?
            errors << "gateway.http.token must not be empty or whitespace (omit it to use SEBAS_HTTP_TOKEN)"
          elsif token != token.strip || token.chars.any?(&.control?)
            errors << "gateway.http.token must not have leading/trailing whitespace or control characters"
          end
        end
      end
    end
  end
end
