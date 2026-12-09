require "json"

# 渠道账号答案（M4x-Setup-WP4，#560）。
#
# 契约：proposal `interactive-setup.md` §3.2（按渠道子表单）、§2（答案文件
# 不含秘密）、`05-multi-account.md` §5.8（凭据引用 `keyring:<channel>/<account>/<name>`）。
#
# 一条 `ChannelAccount` 只携带**非秘密**字段与一个内存态秘密：
# - `fields` 直接落进 `channels.<channel>.accounts[].<field>`；
# - `secret` 只进 vault，YAML 里只留下 `credential_refs[secret_name]`。
module Sebas
  module Platform
    module Setup
      # 渠道种类是闭集：多一类就得多一条联调口径，不能靠字符串自由发挥。
      CHANNEL_KINDS = %w[email wecom lark]

      # 每个渠道允许的**非秘密**字段与秘密字段名（写进 credential_refs 的名字）。
      CHANNEL_FIELDS = {
        "email" => %w[address imap_host imap_port smtp_host smtp_port user],
        "wecom" => %w[mode app_callback corpid agentid],
        "lark"  => %w[receive platform app_id],
      }

      CHANNEL_SECRET_NAMES = {
        "email" => "password",
        "wecom" => "aibot_secret",
        "lark"  => "app_secret",
      }

      # 账号答案项：秘密字段单独存放，`to_json` 永不含它。
      struct ChannelAccount
        getter channel : String
        getter id : String
        getter fields : Hash(String, String)
        getter credential : Secret?

        def initialize(@channel : String, @id : String,
                       @fields : Hash(String, String) = {} of String => String,
                       @credential : Secret? = nil)
          unless CHANNEL_KINDS.includes?(@channel)
            raise AnswerError.new(["channel must be one of #{CHANNEL_KINDS.join("/")} (got #{@channel})"])
          end
          unless @id.matches?(Answers::ID_PATTERN)
            raise AnswerError.new(["channel account id must match #{Answers::ID_PATTERN} (got #{@id})"])
          end
          unless (allowed = CHANNEL_FIELDS[@channel]?) && @fields.keys.all? { |key| allowed.includes?(key) }
            raise AnswerError.new(["unknown field for #{@channel} account #{@id}: #{@fields.keys.join(",")}"])
          end
        end

        # 秘密在 YAML 里只以引用形式出现（#560 第一条硬约束）。
        def secret_name : String
          CHANNEL_SECRET_NAMES[@channel]
        end

        def credential_ref : String
          "keyring:#{@channel}/#{@id}/#{secret_name}"
        end

        def with_credential(value : String) : ChannelAccount
          ChannelAccount.new(channel: @channel, id: @id, fields: @fields, credential: Secret.new(value))
        end

        def ==(other : self) : Bool
          @channel == other.channel && @id == other.id && @fields == other.fields &&
            @credential == other.credential
        end

        def hash(hasher)
          {@channel, @id, @fields, @credential}.hash(hasher)
        end

        def inspect(io : IO) : Nil
          keys = @fields.keys
          keys.sort!
          io << "#<Setup::ChannelAccount #{@channel}/#{@id} fields=#{keys.join(",")} " \
                "credential=#{@credential ? "[REDACTED]" : "none"}>"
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
          end
        end

        def self.parse(node : JSON::Any) : ChannelAccount
          hash = node.as_h? || raise AnswerError.new(["channel account must be a JSON object"])
          problem_keys = hash.keys - ["channel", "id", "fields"]
          unless problem_keys.empty?
            raise AnswerError.new(["channel account has unsupported keys: #{problem_keys.join(", ")}"])
          end
          channel = hash["channel"]?.try(&.as_s?)
          id = hash["id"]?.try(&.as_s?)
          raise AnswerError.new(["channel account.channel is required"]) if channel.nil?
          raise AnswerError.new(["channel account.id is required"]) if id.nil?

          fields = {} of String => String
          if raw = hash["fields"]?
            table = raw.as_h? || raise AnswerError.new(["channel account.fields must be an object"])
            table.each do |key, value|
              text = value.as_s? || raise AnswerError.new(["channel account.fields.#{key} must be a string"])
              fields[key] = text
            end
          end
          new(channel: channel, id: id, fields: fields)
        end
      end
    end
  end
end
