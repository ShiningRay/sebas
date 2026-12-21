require "json"
require "./answers"

# 外部渠道账号的答案项（M4x-Setup-WP4，#560 §5.8）。
#
# 契约：`calendar-adapter-contract` 之外由 #560 卡面给出——渠道凭据只以
# `keyring:<channel>/<account>/<name>` 引用进入 YAML，明文秘密只在内存与 vault
# 之间移动（proposal §2 的硬约束在渠道层同样成立）。
#
# 与 `Config` 的关系：字段名必须与 `src/platform/config/schema.cr` 对齐，否则
# `seba setup` 生成的东西自己过不了 `Loader` 校验——这条由 spec 钉住。
module Sebas
  module Platform
    module Setup
      # 渠道种类是闭集：多一类就得多一条联调口径，不能靠字符串自由发挥。
      # Slack（M8.2-WP1 #143）与 email/wecom/lark 同路：双 token 都是命名凭据集，
      # 走 credential_refs；telegram 不在此列（bot_token 是直接字段，另走 M3 轨）。
      CHANNEL_KINDS = %w[email wecom lark slack weixin qqbot telegram dingtalk]
      # 向导展示名（渠道枚举与展示文案一处维护）。
      CHANNEL_LABELS = {
        "email"    => "邮箱（email）",
        "wecom"    => "企业微信（wecom）",
        "lark"     => "飞书（lark）",
        "slack"    => "Slack（slack）",
        "weixin"   => "微信（weixin）",
        "qqbot"    => "QQ（qqbot）",
        "telegram" => "Telegram（telegram）",
        "dingtalk" => "钉钉（dingtalk）",
      }
      # 每个渠道允许的**非秘密**字段（直接写成账号上的标量）。
      CHANNEL_FIELDS = {
        "email" => %w[platform receive],
        "wecom" => %w[mode callback_path],
        "lark"  => %w[platform receive],
        "slack" => %w[api_base_url],
        # weixin（M10.2-WP3 #877）：bot_id 为 ilink 身份、api_base_url 为
        # confirmed.baseurl（白名单见 Config::WEIXIN_ALLOWED_API_HOSTS）。
        "weixin" => %w[bot_id api_base_url],
        "qqbot"  => %w[api_base_url],
        # telegram（M10.2-WP8 #882）：bot_username 为可选非秘密身份；
        # api_base_url 仅供反代/测试（缺省官方 api.telegram.org）。
        "telegram" => %w[bot_username api_base_url],
        "dingtalk" => %w[],
      }
      # 渠道**全部已知**的凭据名（全部经 `credential_refs` 指向 vault，不写明文）。
      # 这是「允许出现」的闭集，不等于「必填」——wecom 按 `mode` 分流的必填集
      # 在 `MODE_CREDENTIALS`（#818：两种形态的凭据名互不通用，用并集当白名单，
      # 具体要哪几项由 `required_credentials` 决定）。
      CHANNEL_CREDENTIALS = {
        "email"    => %w[user password],
        "wecom"    => %w[corpid agentid token aes_key secret aibot_secret bot_id],
        "lark"     => %w[app_id app_secret],
        "slack"    => %w[app_token bot_token],
        "weixin"   => %w[bot_token],
        "qqbot"    => %w[app_id app_secret],
        "dingtalk" => %w[client_id client_secret],
        "telegram" => %w[bot_token],
      }
      # 形态相关的必填凭据名（#818）。`Loader#validate_wecom_account` 是权威：
      # app-callback 要 corpid/agentid/token/aes_key/secret（secret 供 gettoken），
      # aibot-longconn 只要 corpid/aibot_secret。表不覆盖的形态回落到渠道全集。
      MODE_CREDENTIALS = {
        {"wecom", "app-callback"}   => %w[corpid agentid token aes_key secret],
        {"wecom", "aibot-longconn"} => %w[corpid aibot_secret],
      }
      # 形态相关的必填非秘密字段（#818）：aibot 形态没有回调地址，问
      # `callback_path` 只会写出一项 Loader 不认、用户也不需要的东西。
      MODE_FIELDS = {
        {"wecom", "aibot-longconn"} => %w[mode],
      }
      # 字段默认值：与 schema 的默认保持一致，免得向导自造语义。
      CHANNEL_DEFAULTS = {
        {"email", "receive"} => "imap-idle",
        {"wecom", "mode"}    => "app-callback",
        {"lark", "receive"}  => "webhook",
        {"lark", "platform"} => "feishu.cn",
      }

      # 某账号形态下的必填凭据名。`fields` 缺 `mode` 时按 `CHANNEL_DEFAULTS` 取默认，
      # 与向导「回车用默认值」的行为一致。
      def self.required_credentials(channel : String,
                                    fields : Hash(String, String) = {} of String => String) : Array(String)
        mode = effective_mode(channel, fields)
        unless mode.nil?
          names = MODE_CREDENTIALS[{channel, mode}]?
          return names if names
        end
        CHANNEL_CREDENTIALS[channel]
      end

      # 某账号形态下的必填非秘密字段（同上口径）。
      def self.required_fields(channel : String,
                               fields : Hash(String, String) = {} of String => String) : Array(String)
        mode = effective_mode(channel, fields)
        unless mode.nil?
          names = MODE_FIELDS[{channel, mode}]?
          return names if names
        end
        CHANNEL_FIELDS[channel]
      end

      # 形态解析的单点：已填的 `mode` 优先，否则取渠道默认（没有默认则无形态）。
      def self.effective_mode(channel : String, fields : Hash(String, String)) : String?
        fields["mode"]? || CHANNEL_DEFAULTS[{channel, "mode"}]?
      end

      # 引用前缀：渠道凭据在 YAML/answers 里只以 `keyring:<channel>/<id>/<name>`
      # 出现。带前缀的字符串不是秘密，可以安全落盘——`Answers.parse` 据此
      # 放行 `credential_refs`，而任何别的「像秘密的键」仍被拒。
      REFERENCE_PREFIX = "keyring:"

      # 账号答案项：秘密字段单独存放，`to_json` 永不含它们。
      struct ChannelAccount
        getter channel : String
        getter id : String
        getter fields : Hash(String, String)
        getter secrets : Hash(String, Secret)
        # 从 answers.json 还原的凭据引用（不含秘密）。与 `@secrets` 二选一：
        # 交互路径有秘密、非交互路径只有引用，二者都不落明文。
        getter refs : Hash(String, String)

        def initialize(@channel : String, @id : String,
                       @fields : Hash(String, String) = {} of String => String,
                       @secrets : Hash(String, Secret) = {} of String => Secret,
                       @refs : Hash(String, String) = {} of String => String)
          unless CHANNEL_KINDS.includes?(@channel)
            raise AnswerError.new(["channel must be one of #{CHANNEL_KINDS.join(", ")} (got '#{@channel}')"])
          end
          unless @id.matches?(Answers::ID_PATTERN)
            raise AnswerError.new(["channel account id must be a stable lowercase identifier (got '#{@id}')"])
          end
          allowed = CHANNEL_FIELDS[@channel]
          unless @fields.keys.all? { |key| allowed.includes?(key) }
            raise AnswerError.new(["unknown #{@channel} account field(s): #{(@fields.keys - allowed).join(", ")}"])
          end
          known = CHANNEL_CREDENTIALS[@channel]
          unless @secrets.keys.all? { |key| known.includes?(key) }
            raise AnswerError.new(["unknown #{@channel} credential(s): #{(@secrets.keys - known).join(", ")}"])
          end
          unless @refs.keys.all? { |key| known.includes?(key) }
            raise AnswerError.new(["unknown #{@channel} credential reference(s): #{(@refs.keys - known).join(", ")}"])
          end
          @refs.each do |name, value|
            next if value.starts_with?(REFERENCE_PREFIX)
            raise AnswerError.new(["#{@channel}:#{@id} credential_refs.#{name} must be a " \
                                   "#{REFERENCE_PREFIX}<channel>/<account>/<name> reference"])
          end
        end

        # 从 answers.json 的一个条目还原（秘密不参与解析，只有引用）。
        def self.parse(node : JSON::Any) : ChannelAccount
          object = node.as_h? || raise AnswerError.new(["channel account must be an object"])
          channel = object["channel"]?.try(&.as_s?) || ""
          id = object["id"]?.try(&.as_s?) || ""
          fields = {} of String => String
          if raw = object["fields"]?
            raw.as_h?.try do |hash|
              hash.each { |key, value| fields[key.to_s] = value.as_s? || "" }
            end
          end
          refs = {} of String => String
          if raw = object["credential_refs"]?
            raw.as_h?.try do |hash|
              hash.each { |key, value| refs[key.to_s] = value.as_s? || "" }
            end
          end
          ChannelAccount.new(channel, id, fields, refs: refs)
        end

        # 缺哪些必填项。**不参与 `Answers#validate!`**：凭据可以已经存在于
        #  vault（非交互路径只带引用），缺项由事务在写入点按需回读判定；
        # 这里只在向导/摘要里提示用户还差什么。
        def missing : Array(String)
          problems = [] of String
          required_fields.each do |field|
            next if CHANNEL_DEFAULTS.has_key?({@channel, field})
            problems << "#{@channel}:#{@id}.#{field} is required" if @fields[field]?.try(&.strip).to_s.empty?
          end
          required_credentials.each do |name|
            next if @secrets.has_key?(name) || @refs.has_key?(name)
            # aibot 形态的机器人标识二选一：#822 新写路径用 bot_id，旧路径用 corpid。
            if @channel == "wecom" && name == "corpid" &&
               (@secrets.has_key?("bot_id") || @refs.has_key?("bot_id"))
              next
            end
            problems << "#{@channel}:#{@id}.credential_refs.#{name} is required"
          end
          problems
        end

        # 本账号形态下必填的凭据名（wecom 按 `mode` 分流，#818）。
        def required_credentials : Array(String)
          Sebas::Platform::Setup.required_credentials(@channel, @fields)
        end

        # 本账号形态下必填的非秘密字段（同上口径）。
        def required_fields : Array(String)
          Sebas::Platform::Setup.required_fields(@channel, @fields)
        end

        def credential_ref(name : String) : String
          "keyring:#{@channel}/#{@id}/#{name}"
        end

        # 已填的凭据引用（只列**已提供**的，不做形态裁剪）：这里若按形态过滤，
        # 换 mode 时会静默丢掉用户已存的引用——序列化保持「给什么写什么」，
        # 「该有哪些」由 `missing` 判定。
        def credential_refs : Hash(String, String)
          refs = {} of String => String
          CHANNEL_CREDENTIALS[@channel].each do |name|
            if @secrets.has_key?(name)
              refs[name] = credential_ref(name)
            elsif stored = @refs[name]?
              refs[name] = stored
            end
          end
          refs
        end

        def with_credential(name : String, value : String) : ChannelAccount
          secrets = @secrets.dup
          secrets[name] = Secret.new(value)
          # 引用要一起带上：`Answers.parse` 出来的账号可能有 refs，补一个秘密
          # 不能把其余引用抹掉。
          ChannelAccount.new(@channel, @id, @fields, secrets, @refs)
        end

        def to_json(json : JSON::Builder) : Nil
          json.object do
            json.field "channel", @channel
            json.field "id", @id
            json.field "fields" do
              json.object do
                keys = @fields.keys
                keys.sort!
                keys.each { |key| json.field key, @fields[key] }
              end
            end
            json.field "credential_refs" do
              json.object do
                refs = credential_refs
                keys = refs.keys
                keys.sort!
                keys.each { |key| json.field key, refs[key] }
              end
            end
          end
        end

        def inspect(io : IO) : Nil
          names = @secrets.keys
          names.sort!
          io << "#<Setup::ChannelAccount #{@channel}/#{@id} secrets=#{names.join(",")} [REDACTED]>"
        end
      end
    end
  end
end
