# e2e 配置加载（M6.9-WP1 #533）
#
# 与 `e2e/bin/run`（Ruby）读同一份 YAML、同一套规则：默认全 `enabled: false`、
# 凭据只写环境变量名、`allow_write` 需落在 e2e/test 作用域内。
# 用例（M6.9-WP3）从这里取配置，避免各用例自己解析 YAML 而口径漂移。
require "yaml"
require "json"

module E2E
  class ConfigError < Exception
  end

  class Config
    # 配置键（microsoft）→ 用例 tag（graph），见提案 §5
    TAGS = {"caldav" => "caldav", "google" => "google", "microsoft" => "graph"}

    # 写用例时作用域必须含这些字样之一
    SCOPE_MARKERS = ["e2e", "test"]

    # provider 的写作用域字段
    SCOPE_FIELDS = {"caldav" => "collection_path", "google" => "calendar_id", "microsoft" => "mailbox"}

    # 有些服务端的集合路径是不透明 id（iCloud 是 UUID），路径里不含 e2e/test 可言；
    # 这类 provider 允许用 collection_name（日历显示名）声明测试作用域，用例会把它与
    # 远端返回的 displayname 逐字核对，避免它变成免费通行证。口径与 bin/run 一致。
    SCOPE_NAME_FIELDS = {"caldav" => "collection_name"}

    getter path : String
    getter providers : Hash(String, Provider)
    getter max_api_calls : Int32
    getter max_runtime_seconds : Int32

    def self.load(path : String) : Config
      raise ConfigError.new("配置文件不存在：#{path}") unless ::File.file?(path)

      raw = begin
        ::YAML.parse(::File.read(path, encoding: "UTF-8"))
      rescue ex : ::YAML::ParseException
        raise ConfigError.new("配置文件不是合法 YAML：#{path}（#{ex.message}）")
      end

      new(path, raw)
    end

    def initialize(@path : String, raw : ::YAML::Any)
      mapping = raw.as_h? || raise ConfigError.new("配置文件顶层必须是映射：#{@path}")
      @providers = {} of String => Provider
      TAGS.each do |key, tag|
        section = mapping[key]?
        @providers[tag] = Provider.from(tag, key, section)
      end
      limits = mapping["limits"]?.try(&.as_h?)
      @max_api_calls = limits.try(&.["max_api_calls"]?.try(&.as_i)) || 300
      @max_runtime_seconds = limits.try(&.["max_runtime_seconds"]?.try(&.as_i)) || 300
    end

    # 接受 tag（`graph`）与配置键（`microsoft`）两种写法，与 `bin/run --provider` 同口径。
    # 用例里 `require_ready!("microsoft")` 与 `require_ready!("graph")` 必须等价——否则
    # 「配置里叫 microsoft、用例里叫 graph」会让一条本来能跑的用例直接报「未知 tag」。
    def [](tag : String) : Provider
      resolved = TAGS[tag]? || tag
      @providers[resolved]? ||
        raise ConfigError.new("未知 provider tag：#{tag}（可选 #{TAGS.values.join(", ")}，或配置键 #{TAGS.keys.join(", ")}）")
    end

    def enabled_tags : Array(String)
      TAGS.values.select { |tag| @providers[tag].enabled? }
    end

    def all_disabled? : Bool
      enabled_tags.empty?
    end

    # 启用 provider 的凭据缺口（空数组表示齐备）。只报变量名，不打印值。
    def credential_gaps : Array(String)
      gaps = [] of String
      enabled_tags.each do |tag|
        provider = self[tag]
        provider.credential_envs.each do |env_name|
          gaps << "#{provider.key}.#{env_name} 指向的环境变量 #{provider.env_value_name(env_name)} 未设置" if provider.credential(env_name).empty?
        end
      end
      gaps
    end

    # 写作用域越界：allow_write 为真但目标不含 e2e/test。
    def scope_violations : Array(String)
      violations = [] of String
      enabled_tags.each do |tag|
        provider = self[tag]
        next unless provider.allow_write?
        next if provider.in_test_scope?

        field = SCOPE_FIELDS[provider.key]
        violations << "#{provider.key}.allow_write=true 但 #{field}=#{provider.scope_value.inspect} 不含 e2e/test 字样"
      end
      violations
    end
  end

  # 单个 provider 的配置视图。凭据值只在内存里通过 `credential` 取，不写日志。
  class Provider
    getter tag : String
    getter key : String
    getter? enabled : Bool
    getter? allow_write : Bool
    getter values : Hash(String, String)
    getter credential_envs : Array(String)

    def self.from(tag : String, key : String, section : ::YAML::Any?) : Provider
      unless section
        return new(tag, key, false, false, {} of String => String)
      end

      mapping = section.as_h? || raise ConfigError.new("#{key} 必须是映射（见 e2e/config.example.yaml）")
      enabled_any = mapping["enabled"]?
      raise ConfigError.new("#{key}.enabled 缺失") unless enabled_any
      # 注意：`as_bool? || raise` 会把合法的 `false` 也抛掉（`false || x` 求值 x），
      # 所以必须先判 nil、再取布尔值；模板里三个 provider 都显式写着 `enabled: false`。
      enabled = enabled_any.as_bool?
      raise ConfigError.new("#{key}.enabled 必须是 true/false") if enabled.nil?

      # 与 bin/run:159 同口径：写了 allow_write 就必须是布尔，别让「写成字符串」
      # 在 Crystal 侧被静默当成 false、在 Ruby 侧却报错（两侧行为要一致）。
      allow_write_any = mapping["allow_write"]?
      allow_write =
        if allow_write_any
          parsed = allow_write_any.as_bool?
          raise ConfigError.new("#{key}.allow_write 必须是 true/false") if parsed.nil?

          parsed
        else
          false
        end
      values = {} of String => String
      mapping.each do |field, value|
        name = field.as_s
        next if name == "enabled" || name == "allow_write"

        values[name] = value.as_s? || value.to_s
      end

      # `access_token_env` 是「直连 access token」快速通道：**它指向的变量真的设了**才算选了这条路，
      # 否则仍按 OAuth 三件套算（模板默认就写着这个名字，只看名字会把路线 B 的缺口报错）。
      all_env_names = values.keys.select(&.ends_with?("_env"))
      direct_name = values["access_token_env"]?.to_s.strip
      direct_set = !direct_name.empty? && !ENV[direct_name]?.to_s.strip.empty?
      env_names =
        if direct_set
          ["access_token_env"]
        else
          all_env_names.reject { |name| name == "access_token_env" }
        end
      new(tag, key, enabled, allow_write, values, env_names)
    end

    def initialize(@tag : String, @key : String, @enabled : Bool, @allow_write : Bool,
                   @values : Hash(String, String), @credential_envs : Array(String) = [] of String)
    end

    def enabled? : Bool
      @enabled
    end

    def allow_write? : Bool
      @allow_write
    end

    def [](field : String) : String
      @values[field]? || raise ConfigError.new("#{@key}.#{field} 缺失")
    end

    def []?(field : String) : String?
      @values[field]?
    end

    # 取凭据值（从环境变量读，不落盘）。
    def credential(env_field : String) : String
      name = env_value_name(env_field)
      return "" if name.empty?

      ::ENV[name]? || ""
    end

    # `client_id_env` → 它指向的环境变量名（值是配置里写的那个字符串）。
    def env_value_name(env_field : String) : String
      @values[env_field]?.to_s
    end

    def scope_value : String
      @values[E2E::Config::SCOPE_FIELDS[@key]]?.to_s
    end

    def scope_name_value : String
      field = E2E::Config::SCOPE_NAME_FIELDS[@key]?
      field ? @values[field]?.to_s : ""
    end

    def in_test_scope? : Bool
      [scope_value, scope_name_value].any? do |value|
        downcased = value.downcase
        E2E::Config::SCOPE_MARKERS.any? { |marker| downcased.includes?(marker) }
      end
    end

    # 写段的自证：配置声明了作用域还不够，**真正要写的那个集合**（路径 + displayname）自己也得
    # 落在测试作用域里，否则「配置写 A、远端解析成 B」时就会把事件写进 B。
    # 返回 nil 表示可以写；返回字符串表示拒绝写入的理由（调用方抛 ConfigError）。
    def write_target_violation(collection_id : String, collection_name : String) : String?
      return if !allow_write?

      haystack = "#{collection_id}/#{collection_name}".downcase
      return if E2E::Config::SCOPE_MARKERS.any? { |marker| haystack.includes?(marker) }

      "caldav.allow_write=true 但解析出的集合 #{collection_id}#{collection_name} 不在测试作用域里：" \
      "拒绝写入（作用域必须由真实集合证明，不能只靠配置声明）"
    end

    # 用例在写之前调这个：allow_write 未开或作用域不合格都直接拒绝启动。
    def assert_writable! : Nil
      raise ConfigError.new("#{@key}.allow_write=false：该 provider 的写用例必须显式开启") unless @allow_write
      return if in_test_scope?

      raise ConfigError.new("#{@key} 的写作用域 #{scope_value.inspect} 不含 e2e/test，拒绝写入")
    end
  end
end
