require "json"
require "yaml"
require "./result"
require "../../platform/config/schema"
require "../../platform/config/reload"
require "../../platform/keys/vault"
require "../../log"

# 渠道账号创建写管线（accounts.create）：管理面添加渠道账号的第一条路径，
# 本期只开 email 渠道（其余渠道的字段/凭据白名单未接，显式拒绝不猜）。
#
# 与 providers / bindings 写命令同一份「reload 先验后换 + 原子落盘」通道：
# 追加 `channels.<type>.accounts[]` 条目后 `reload_from_content` 热换配置，
# gateway on_apply 对新增账号差量装配并启动适配器（gateway_reload），落盘即生效。
#
# 凭据口径（#560 硬约束）：秘密只进 vault——`user` / `password` 写
# `keyring:email/<account_id>/<name>` 引用进 YAML，明文只在内存与 vault 之间
# 移动。vault 必须可用（fail-closed），写盘前先落 vault（reload 装配适配器时
# 要解析引用）；写盘失败回删 vault 条目（尽力而为，残留只记日志）。
#
# 校验对齐 `Setup::ChannelAccount`：id 形态、email 必填 platform 与
# user/password 双凭据；重复账号 409。校验失败不落盘、不动进程内配置。
module Sebas
  module Admin
    module Service
      class AccountsWriter
        class Rejected < ::Exception
          getter errors : Array(String)

          def initialize(@errors : Array(String))
            super(@errors.join("; "))
          end
        end

        class WriteFailure < ::Exception; end

        alias Reload = ::Sebas::Platform::Config::ReloadResult

        ID_RE          = /\A[a-z0-9][a-z0-9_-]{0,63}\z/
        CHANNEL        = "email"
        EMAIL_REF_BASE = "keyring:email"

        def initialize(@config_path : Path,
                       @reload : Proc(String, Reload),
                       @channels : Proc(::Sebas::Platform::Config::Channels),
                       @vault : ::Sebas::Platform::Keys::Vault?)
        end

        # accounts.create {channel, account_id, platform, user, password}。
        def create(params : JSON::Any) : Result
          channel = required(params, "channel")
          id = required(params, "account_id")
          platform = required(params, "platform")
          user = required(params, "user")
          password = required(params, "password")

          raise ArgumentError.new("channel not supported yet: #{channel} (only email)") unless channel == CHANNEL
          raise ArgumentError.new("account_id must match #{ID_RE} (got '#{id}')") unless id.matches?(ID_RE)
          raise ArgumentError.new("user must be an email address") unless user.includes?("@")

          channels = @channels.call
          existing = channels.email.try(&.accounts) || [] of ::Sebas::Platform::Config::EmailAccount
          if existing.any?(&.id.==(id))
            return Result.failure("account already exists: #{CHANNEL}/#{id}", 409)
          end

          vault = @vault
          return Result.invalid("vault unavailable: credentials cannot be stored") if vault.nil?

          store_credential(vault, id, "user", user)
          store_credential(vault, id, "password", password)

          raw = read_config
          doc = parse_document(raw)
          accounts = ensure_email_accounts(doc)
          refs = {
            YAML::Any.new("user")     => YAML::Any.new(credential_ref(id, "user")),
            YAML::Any.new("password") => YAML::Any.new(credential_ref(id, "password")),
          } of YAML::Any => YAML::Any
          entry = {} of String => YAML::Any
          entry["id"] = YAML::Any.new(id)
          entry["platform"] = YAML::Any.new(platform)
          entry["credential_refs"] = YAML::Any.new(refs)
          accounts << YAML::Any.new(entry.to_h { |k, v| {YAML::Any.new(k), v} })

          # 落盘失败（reload 拒绝 / 写盘异常）：配置不动，刚写的 vault 条目
          # 成孤儿，尽力回删（cleanup 自吞错误只记日志）。
          begin
            reloaded = commit(raw, doc.to_yaml)
          rescue ex
            cleanup_credential(vault, id, "user")
            cleanup_credential(vault, id, "password")
            raise ex
          end

          Result.ok({
            "channel"          => JSON::Any.new(CHANNEL),
            "account_id"       => JSON::Any.new(id),
            "address"          => JSON::Any.new(user),
            "applied"          => JSON::Any.new(true),
            "restart_required" => JSON::Any.new(reloaded.restart_required.map { |item| JSON::Any.new(item) }),
            "degraded"         => JSON::Any.new(reloaded.degraded.map { |item| JSON::Any.new(item) }),
          })
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        rescue ex : ::Sebas::Platform::Keys::VaultError
          Result.failure("internal: vault error (#{ex.message})")
        end

        # ---- 凭据 ----

        private def store_credential(vault : ::Sebas::Platform::Keys::Vault, id : String, name : String, secret : String) : Nil
          vault.set(CHANNEL, id, name, secret)
        rescue ex : ::Sebas::Platform::Keys::VaultError
          # 首条成功第二条失败：残留首条会成孤儿条目，尽力清一次。
          cleanup_credential(vault, id, "user") if name == "password"
          raise ex
        end

        private def cleanup_credential(vault : ::Sebas::Platform::Keys::Vault, id : String, name : String) : Nil
          vault.delete(CHANNEL, id, name)
        rescue ex
          Log.warn { "accounts writer: vault cleanup failed (#{CHANNEL}/#{id}/#{name}): #{ex.message}" }
        end

        private def credential_ref(id : String, name : String) : String
          "#{EMAIL_REF_BASE}/#{id}/#{name}"
        end

        # ---- 入参 ----

        private def required(params : JSON::Any, key : String) : String
          value = params[key]?.try(&.as_s?)
          raise ArgumentError.new("#{key} is required") unless value
          value = value.strip
          raise ArgumentError.new("#{key} is required") if value.empty?
          value
        end

        # ---- YAML 与落盘 ----

        private def read_config : String
          File.read(@config_path)
        rescue ex : ::File::Error
          raise WriteFailure.new("cannot read #{@config_path}: #{ex.message}")
        end

        private def parse_document(raw : String) : YAML::Any
          doc = YAML.parse(raw)
          raise WriteFailure.new("#{@config_path} root is not a YAML mapping") unless doc.as_h?
          doc
        rescue ex : YAML::ParseException
          raise WriteFailure.new("#{@config_path} is not valid YAML: #{ex.message}")
        end

        # channels.email.accounts 段逐层补建：根无 channels / email 容器缺失 /
        # accounts 非列表（坏配置）分别报 internal，不猜。
        private def ensure_email_accounts(doc : YAML::Any) : Array(YAML::Any)
          root = doc.as_h
          channels = ensure_mapping(root, "channels", "channels")
          email = ensure_mapping(channels, CHANNEL, "channels.#{CHANNEL}")
          accounts_node = email[YAML::Any.new("accounts")]?
          if accounts_node.nil?
            created = YAML.parse("[]")
            email[YAML::Any.new("accounts")] = created
            return created.as_a
          end
          array = accounts_node.as_a?
          raise WriteFailure.new("channels.#{CHANNEL}.accounts is not a YAML list") unless array
          array
        end

        private def ensure_mapping(parent : Hash(YAML::Any, YAML::Any), key : String, label : String) : Hash(YAML::Any, YAML::Any)
          node = parent[YAML::Any.new(key)]?
          if node.nil?
            created = YAML.parse("{}")
            parent[YAML::Any.new(key)] = created
            return created.as_h
          end
          mapping = node.as_h?
          raise WriteFailure.new("#{label} is not a YAML mapping") unless mapping
          mapping
        end

        # 先验后换 + 原子落盘；写失败把配置引用拉回旧文本并报 internal。
        # 返回 reload 回执（含 restart_required / degraded）供回执透出。
        private def commit(old : String, candidate : String) : Reload
          reloaded = @reload.call(candidate)
          unless reloaded.accepted
            raise Rejected.new(reloaded.errors.empty? ? ["config reload rejected"] : reloaded.errors)
          end

          dir = @config_path.parent
          Dir.mkdir_p(dir)
          tmp = dir / ".#{@config_path.basename}.tmp"
          begin
            File.open(tmp, "w") do |file|
              file.print(candidate)
              file.flush
              file.fsync
            end
            File.rename(tmp, @config_path)
          rescue ex
            begin
              @reload.call(old)
            rescue ex
              Log.error { "accounts writer rollback failed: #{ex.message}" }
            end
            raise WriteFailure.new("failed to write #{@config_path}: #{ex.message}")
          end
          reloaded
        end
      end
    end
  end
end
