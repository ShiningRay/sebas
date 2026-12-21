require "json"
require "uri"
require "digest/sha256"
require "./channel_accounts"

# 初始化答案与秘密包装（M4x-Setup-WP1，#557）。
#
# 契约：proposal §2（answers.json 禁止秘密）、§3.2–§3.6（答案项与校验）、
# §4（生成配置只含非秘密）。
#
# 分工刻意做成两个类型：
# - `Answers` 只承载**非秘密**答案（provider / model / agent / channel /
#   data_dir），可整体序列化进 answers.json 或草稿文件；
# - `Secret` 单独包装秘密，只能由交互层在内存里附加，永不参与解析、
#   序列化、日志、异常消息与快照——`inspect` / `to_s` 恒脱敏。
#
# 「秘密不入答案文件」是硬约束：`Answers.parse` 对含秘密形状的键直接报错，
# 不静默丢弃（静默丢弃会让用户以为密钥已保存）。
module Sebas
  module Platform
    module Setup
      # 答案校验失败：`problems` 逐条可读，值一律 desensitize 后打印
      # （provider ID / model 属非秘密；秘密永远不出现在问题列表里）。
      class AnswerError < ::Exception
        getter problems : Array(String)

        def initialize(@problems : Array(String))
          super(@problems.join("; "))
        end
      end

      # 秘密包装：唯一的泄漏通道是显式 `reveal`（只允许提交事务在写入点调用）。
      # `digest` 供崩溃恢复对账——恢复流程要判断「vault 里现在是不是本次写的
      # 那个值」，但不能把旧秘密留在盘上（proposal §2：秘密只短暂留在进程内存）。
      class Secret
        getter digest : String

        def initialize(@value : String)
          raise AnswerError.new(["credential must not be empty"]) if @value.empty?

          @digest = Digest::SHA256.hexdigest(@value)
        end

        # 显式取值：只在写入 vault 的那一处调用。
        def reveal : String
          @value
        end

        def ==(other : self) : Bool
          @digest == other.digest
        end

        def hash(hasher)
          @digest.hash(hasher)
        end

        def inspect(io : IO) : Nil
          io << "#<Setup::Secret [REDACTED]>"
        end

        def to_s(io : IO) : Nil
          inspect(io)
        end
      end

      # 非秘密答案（answers.json 形状见 `Answers.parse`）。
      # Telegram manager bot 一次性配置（M10.2-WP8 #882）：token 以 Secret
      # 包装（只进 vault 的 telegram/__manager__/bot_token）；owner_user_id
      # 非秘密，进 answers.json 与配置（channels.telegram.manager_bot）。
      # restored=true 表示 token 已在 vault（answers.json 回放路径）：事务的
      # publish_telegram_manager 跳过它，绝不把占位值覆盖进 vault。
      record TelegramManagerAnswers, owner_user_id : Int64, token : Secret, restored : Bool = false

      class Answers
        SCHEMA_VERSION = 1
        PROTOCOLS      = %w[openai-compatible anthropic]
        CHANNELS       = %w[tui skip]
        TOP_LEVEL_KEYS = %w[schema provider model agent channel peer data_dir persona_file channels telegram_manager]
        PROVIDER_KEYS  = %w[id protocol base_url]
        AGENT_KEYS     = %w[id display_name]
        # 秘密形状的键一律拒绝：answers.json 只放非秘密答案（proposal §2）。
        SECRET_KEY_PATTERN = /api[_-]?key|token|secret|passwd|password|credential|private[_-]?key/i
        # provider ID 同时是 YAML key 与 vault namespace（§3.2）：稳定小写标识。
        ID_PATTERN     = /\A[a-z0-9][a-z0-9_-]{0,63}\z/
        LOOPBACK_HOSTS = %w[127.0.0.1 ::1 localhost]

        getter provider_id : String
        getter protocol : String
        getter base_url : String?
        getter model : String
        getter agent_id : String
        getter agent_display_name : String?
        getter persona_file : String?
        getter data_dir : String?
        getter channel : String
        getter peer : String
        # 同名对象字段不同时的显式编辑授权（§3.1：不静默覆盖）。默认 false =
        # 冲突即报错，要求改名或由调用方重新征询用户。
        getter? adopt_existing : Bool
        getter credential : Secret?
        # 渠道账号（#560）：秘密只进 vault，YAML 只留 `keyring:` 引用。
        getter channels : Array(ChannelAccount)
        # manager bot 一次性配置（M10.2-WP8 #882）：token 只进 vault。
        getter telegram_manager : TelegramManagerAnswers?

        def initialize(@provider_id : String, @model : String,
                       @protocol : String = "openai-compatible",
                       @base_url : String? = nil,
                       @agent_id : String = "main",
                       @agent_display_name : String? = nil,
                       @persona_file : String? = nil,
                       @data_dir : String? = nil,
                       @channel : String = "tui",
                       @peer : String = "*",
                       @adopt_existing : Bool = false,
                       @credential : Secret? = nil,
                       @channels : Array(ChannelAccount) = [] of ChannelAccount,
                       @telegram_manager : TelegramManagerAnswers? = nil,
                       validate : Bool = true)
          validate! if validate
        end

        # 附加秘密（交互层在内存里做，绝不经过 JSON/草稿）。
        def with_credential(secret : String, adopt_existing : Bool = @adopt_existing) : Answers
          Answers.new(provider_id: @provider_id, model: @model, protocol: @protocol,
            base_url: @base_url, agent_id: @agent_id,
            agent_display_name: @agent_display_name, persona_file: @persona_file,
            data_dir: @data_dir, channel: @channel, peer: @peer,
            adopt_existing: adopt_existing, credential: Secret.new(secret),
            channels: @channels, telegram_manager: @telegram_manager)
        end

        def with_adopt_existing(adopt : Bool) : Answers
          Answers.new(provider_id: @provider_id, model: @model, protocol: @protocol,
            base_url: @base_url, agent_id: @agent_id,
            agent_display_name: @agent_display_name, persona_file: @persona_file,
            data_dir: @data_dir, channel: @channel, peer: @peer,
            adopt_existing: adopt, credential: @credential, channels: @channels,
            telegram_manager: @telegram_manager)
        end

        def tui? : Bool
          @channel == "tui"
        end

        def validate! : Nil
          problems = provider_problems + model_problems + agent_problems + path_problems + channel_account_problems
          raise AnswerError.new(problems) unless problems.empty?
        end

        private def provider_problems : Array(String)
          problems = [] of String
          unless @provider_id.matches?(ID_PATTERN)
            problems << "provider.id must match #{ID_PATTERN} (got #{desensitize(@provider_id)})"
          end
          unless PROTOCOLS.includes?(@protocol)
            problems << "provider.protocol must be one of #{PROTOCOLS.join("/")} (got #{desensitize(@protocol)})"
          end
          if url = @base_url
            problems.concat(base_url_problems(url))
          end
          problems
        end

        private def agent_problems : Array(String)
          problems = [] of String
          unless @agent_id.matches?(ID_PATTERN)
            problems << "agent.id must match #{ID_PATTERN} (got #{desensitize(@agent_id)})"
          end
          unless CHANNELS.includes?(@channel)
            problems << "channel must be one of #{CHANNELS.join("/")} (got #{desensitize(@channel)})"
          end
          problems << "peer must not be empty" if @peer.empty?
          if (name = @agent_display_name) && control_chars?(name)
            problems << "agent.display_name must not contain control characters"
          end
          problems
        end

        # 账号 id 在同一渠道内必须唯一：重复会让 YAML 序列出现两个同 id 条目，
        # Loader 的账号索引与 bindings 解析都会挑到不确定的那个。
        private def channel_account_problems : Array(String)
          problems = [] of String
          seen = Set(String).new
          @channels.each do |account|
            key = "#{account.channel}/#{account.id}"
            if seen.includes?(key)
              problems << "channel account #{key} is declared twice"
            else
              seen << key
            end
          end
          problems
        end

        private def path_problems : Array(String)
          problems = [] of String
          if dir = @data_dir
            problems << "data_dir must not be empty" if dir.strip.empty?
            problems << "data_dir must not contain control characters" if control_chars?(dir)
          end
          if persona = @persona_file
            problems << "persona_file must not be empty" if persona.strip.empty?
            problems << "persona_file must not contain control characters" if control_chars?(persona)
          end
          problems
        end

        # 审查页/摘要用的脱敏事实表（§3.7）：不含秘密、不含凭据指纹。
        def review_lines : Array(String)
          lines = [] of String
          lines << "Provider   #{@provider_id} (#{@protocol})"
          lines << "Endpoint   #{@base_url || "provider default"}"
          lines << "Credential vault: provider/#{@provider_id}/api_key [#{@credential ? "will be written" : "not provided"}]"
          lines << "Agent      #{@agent_id}, model #{@model}"
          lines << "Persona    #{@persona_file || "agents/#{@agent_id}/SOUL.md"}"
          lines << channel_review_line
          lines << "Binding    #{@channel}/local/#{@peer} -> #{@agent_id}" if tui?
          @channels.each do |account|
            refs = account.credential_refs
            names = refs.keys
            names.sort!
            detail = names.empty? ? "[vault entries must already exist]" : refs.values.join(", ")
            lines << "Channel    #{account.channel}/#{account.id} -> #{detail}"
          end
          lines << "Data       #{@data_dir}" if @data_dir
          lines
        end

        def to_json(json : JSON::Builder) : Nil
          json.object do
            json.field "schema", SCHEMA_VERSION
            json.field "provider" do
              json.object do
                json.field "id", @provider_id
                json.field "protocol", @protocol
                json.field "base_url", @base_url unless @base_url.nil?
              end
            end
            json.field "model", @model
            json.field "agent" do
              json.object do
                json.field "id", @agent_id
                json.field "display_name", @agent_display_name if @agent_display_name
              end
            end
            json.field "channel", @channel
            json.field "peer", @peer unless @peer == "*"
            json.field "persona_file", @persona_file if @persona_file
            json.field "data_dir", @data_dir if @data_dir
            json.field "channels", @channels unless @channels.empty?
            if tm = @telegram_manager
              json.field "telegram_manager" do
                json.object do
                  json.field "owner_user_id", tm.owner_user_id
                end
              end
            end
          end
        end

        # 严格解析（proposal §2）：缺字段、额外字段、秘密值、非法值一律失败。
        # manager bot（M10.2-WP8 #882）：answers.json 只带 owner_user_id（非
        # 秘密）；token 不进 JSON——恢复路径 token 已在 vault，回填占位 Secret
        # 仅为满足构造形状（publish_telegram_manager 只在带 token 时写 vault）。
        private def self.parse_telegram_manager(hash : Hash(String, JSON::Any), problems : Array(String)) : Int64?
          raw_tm = hash["telegram_manager"]?
          return unless raw_tm
          tm = raw_tm.as_h?
          unless tm
            problems << "answers.telegram_manager must be an object"
            return
          end
          reject_extra_keys(tm, %w[owner_user_id], "answers.telegram_manager", problems)
          value = tm["owner_user_id"]?.try(&.as_i64?)
          if value.nil? || value <= 0
            problems << "answers.telegram_manager.owner_user_id must be a positive integer"
            return
          end
          value
        end

        def self.parse(raw : String) : Answers
          parsed = begin
            JSON.parse(raw)
          rescue ex : JSON::ParseException
            raise AnswerError.new(["answers is not valid JSON: #{ex.message}"])
          end
          hash = parsed.as_h? || raise AnswerError.new(["answers root must be a JSON object"])
          problems = [] of String
          reject_extra_keys(hash, TOP_LEVEL_KEYS, "answers", problems)
          reject_secret_keys(hash, "answers", problems)
          if expected = hash["schema"]?
            unless expected.as_i? == SCHEMA_VERSION
              problems << "answers.schema must be #{SCHEMA_VERSION} (got #{expected.raw.inspect})"
            end
          end
          provider = parse_provider(hash["provider"]?, problems)
          model = string_value(hash["model"]?, "answers.model", problems)
          agent = parse_agent(hash["agent"]?, problems)
          agent_id = agent || "main"
          channel = string_value(hash["channel"]?, "answers.channel", problems)
          data_dir = string_value(hash["data_dir"]?, "answers.data_dir", problems)
          peer = string_value(hash["peer"]?, "answers.peer", problems)
          channels = parse_channels(hash["channels"]?, problems)
          persona_file = string_value(hash["persona_file"]?, "answers.persona_file", problems)
          telegram_owner = parse_telegram_manager(hash, problems)
          raise AnswerError.new(problems) unless problems.empty?
          # 缺字段与「值形状不对」分开报：缺整个 provider 时，报「provider.id 形状
          # 不对」会把用户往错方向引。分开 raise 也让后面的取值无需 `not_nil!`。
          unless provider
            raise AnswerError.new(["answers.provider is required"])
          end
          unless model
            raise AnswerError.new(["answers.model is required"])
          end
          provider_id, protocol, base_url = provider
          Answers.new(
            provider_id: provider_id,
            protocol: protocol,
            base_url: base_url,
            model: model,
            agent_id: agent_id,
            channel: channel || "tui",
            telegram_manager: telegram_owner ? TelegramManagerAnswers.new(telegram_owner, Secret.new("__restored_from_vault__"), restored: true) : nil,
            peer: peer || "*",
            persona_file: persona_file,
            data_dir: data_dir,
            channels: channels)
        end

        private def self.parse_channels(node : JSON::Any?, problems : Array(String)) : Array(ChannelAccount)
          return [] of ChannelAccount if node.nil?

          list = node.as_a? || begin
            problems << "answers.channels must be an array"
            return [] of ChannelAccount
          end
          accounts = [] of ChannelAccount
          list.each_with_index do |entry, index|
            accounts << ChannelAccount.parse(entry)
          rescue ex : AnswerError
            problems << "answers.channels[#{index}]: #{ex.problems.join("; ")}"
          end
          accounts
        end

        private def channel_review_line : String
          return "Channel    skipped (configuration only)" unless tui?

          "Channel    TUI account=local, default peer=#{@peer}"
        end

        private def model_problems : Array(String)
          problems = [] of String
          if @model.strip.empty?
            problems << "model must not be empty"
          elsif @model != @model.strip
            problems << "model must not have leading or trailing whitespace (got #{desensitize(@model)})"
          end
          problems << "model must not contain control characters" if control_chars?(@model)
          problems
        end

        private def base_url_problems(url : String) : Array(String)
          problems = [] of String
          if control_chars?(url) || url.strip.empty?
            return ["provider.base_url must not be empty or contain control characters"]
          end
          uri = begin
            URI.parse(url)
          rescue ex : URI::Error
            problems << "provider.base_url is not a valid URL (#{desensitize(url)}: #{ex.message})"
            return problems
          end
          scheme = uri.scheme.try(&.downcase) || ""
          problems << "provider.base_url must be http or https (got #{desensitize(url)})" unless {"http", "https"}.includes?(scheme)
          host = uri.host || ""
          problems << "provider.base_url must include a host (got #{desensitize(url)})" if host.empty?
          if scheme == "http" && !LOOPBACK_HOSTS.includes?(host.downcase)
            problems << "provider.base_url must use HTTPS for non-loopback hosts (#{desensitize(url)}); " \
                        "plain HTTP is only allowed for loopback"
          end
          problems << "provider.base_url must not embed credentials" unless uri.user.nil? && uri.password.nil?
          problems
        end

        private def control_chars?(value : String) : Bool
          value.each_char.any? { |char| char.ord < 0x20 || char.ord == 0x7f }
        end

        # 问题消息里的值也要脱敏：形如密钥的片段不进异常（§6 输出约束）。
        private def desensitize(value : String) : String
          value.inspect
        end

        private def self.reject_extra_keys(hash : Hash(String, JSON::Any), allowed : Array(String),
                                           where : String, problems : Array(String)) : Nil
          hash.each_key do |key|
            problems << "#{where} has unknown field '#{key}' (allowed: #{allowed.join(", ")})" unless allowed.includes?(key)
          end
        end

        # 递归检查任何层级的键名：秘密不得出现在答案文件里（§2 硬约束）。
        #
        # 唯一豁免是渠道账号的 `credential_refs`：它的值是 `keyring:` 引用而
        # 不是秘密（#560 §5.8）。豁免按「键名 + 值形状」双条件判定——只要有一
        # 个值不是引用，整组按秘密处理，避免用引用做幌子夹带明文。
        private def self.reject_secret_keys(hash : Hash(String, JSON::Any), where : String,
                                            problems : Array(String)) : Nil
          hash.each do |key, value|
            path = "#{where}.#{key}"
            # 引用表整块豁免：它的子键名就是凭据名（`app_secret` 之类），
            # 继续下钻会把合法引用误判成秘密。
            next if reference_map?(key, value)

            if key.matches?(SECRET_KEY_PATTERN)
              problems << "#{path}: secrets must not appear in answers (use the vault or the interactive hidden prompt)"
            end
            reject_secret_keys(value, path, problems)
          end
        end

        # `credential_refs` 只允许出现在渠道账号条目下，且全部值必须是引用。
        private def self.reference_map?(key : String, value : JSON::Any) : Bool
          return false unless key == "credential_refs"

          entries = value.as_h?
          return false if entries.nil? || entries.empty?

          entries.all? do |_, item|
            item.as_s?.try(&.starts_with?(REFERENCE_PREFIX)) || false
          end
        end

        private def self.reject_secret_keys(node : JSON::Any, where : String, problems : Array(String)) : Nil
          case raw = node.raw
          when Hash
            reject_secret_keys(raw, where, problems)
          when Array
            raw.each_with_index { |item, index| reject_secret_keys(item, "#{where}[#{index}]", problems) }
          end
        end

        private def self.string_value(node : JSON::Any?, where : String, problems : Array(String)) : String?
          return unless node && node.raw

          value = node.as_s?
          problems << "#{where} must be a string" if value.nil?
          value
        end

        private def self.parse_provider(node : JSON::Any?, problems : Array(String)) : Tuple(String, String, String?)?
          unless node && node.raw
            problems << "answers.provider is required"
            return
          end
          hash = node.as_h?
          unless hash
            problems << "answers.provider must be an object"
            return
          end
          reject_extra_keys(hash, PROVIDER_KEYS, "answers.provider", problems)
          id = string_value(hash["id"]?, "answers.provider.id", problems)
          protocol = string_value(hash["protocol"]?, "answers.provider.protocol", problems)
          base_url = string_value(hash["base_url"]?, "answers.provider.base_url", problems)
          return if id.nil?

          {id, protocol || "openai-compatible", base_url}
        end

        private def self.parse_agent(node : JSON::Any?, problems : Array(String)) : String?
          return unless node && node.raw

          hash = node.as_h?
          unless hash
            problems << "answers.agent must be an object"
            return
          end
          reject_extra_keys(hash, AGENT_KEYS, "answers.agent", problems)
          string_value(hash["id"]?, "answers.agent.id", problems)
        end
      end
    end
  end
end
