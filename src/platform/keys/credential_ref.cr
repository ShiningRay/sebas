require "./vault"

# 渠道凭据引用（M4x-Setup-WP4 #560）：YAML 里不写渠道秘密，只写
# `keyring:<channel>/<account>/<name>` 指针，运行时经 vault 取真值。
#
# 三条硬口径：
# - **严格解析**：三段必须齐全且与所属账号一致，写错渠道/账号立刻报错，
#   不做「猜一个近似的 key」这种静默降级（猜错会把 A 账号的密码发给 B 账号）。
# - **按账号上下文校验**：`check!` 的 channel_type/account_id 来自账号本身，
#   引用指到别处即配置错误。
# - **缺值 fail-closed**：vault 里没有条目、条目为空、或当前没有 vault 可用，
#   都抛错而不是用空串继续（空串会让适配器在运行期半死不活）。
module Sebas
  module Platform
    module Keys
      class CredentialRefError < ::Exception; end

      struct CredentialRef
        PREFIX = "keyring:"

        getter channel_type : String
        getter account_id : String
        getter name : String

        def initialize(@channel_type : String, @account_id : String, @name : String)
        end

        def to_s(io : IO) : Nil
          io << PREFIX << channel_type << '/' << account_id << '/' << name
        end

        def self.parse(raw : String) : CredentialRef
          unless raw.starts_with?(PREFIX)
            raise CredentialRefError.new("凭据引用必须以 #{PREFIX} 开头（got '#{raw}'）")
          end
          parts = raw[PREFIX.size..].split('/')
          unless parts.size == 3
            raise CredentialRefError.new("凭据引用形如 #{PREFIX}<channel>/<account>/<name>（got '#{raw}'）")
          end
          parts.each do |part|
            if part.empty?
              raise CredentialRefError.new("凭据引用的三段都不能为空（got '#{raw}'）")
            end
          end
          CredentialRef.new(parts[0], parts[1], parts[2])
        end

        # 账号上下文校验：引用必须指向**当前账号自己**的条目。
        def check!(channel_type : String, account_id : String, label : String) : CredentialRef
          if @channel_type != channel_type
            raise CredentialRefError.new("#{label} 指向渠道 '#{@channel_type}'，但账号属于 '#{channel_type}'")
          end
          if @account_id != account_id
            raise CredentialRefError.new("#{label} 指向账号 '#{@account_id}'，但账号 id 是 '#{account_id}'")
          end
          self
        end

        def resolve(vault : Vault?) : String
          if vault.nil?
            raise CredentialRefError.new("#{self} 需要 vault 才能取值，但当前没有可用的 vault")
          end
          value = vault.get(@channel_type, @account_id, @name)
          if value.nil? || value.strip.empty?
            raise CredentialRefError.new("#{self} 在 vault 中没有可用的条目")
          end
          value
        end

        # 把 refs 解析后覆盖到 credentials 上（就地写入调用方持有的 hash）。
        # refs 为空是常态（明文配置仍合法），此时原样返回。
        def self.merge!(credentials : Hash(String, String),
                        refs : Hash(String, String),
                        channel_type : String,
                        account_id : String,
                        label : String,
                        vault : Vault?) : Nil
          return if refs.empty?
          refs.keys.sort!.each do |name|
            raw = refs[name]
            label_for = "#{label}.credential_refs.#{name}"
            ref = parse(raw).check!(channel_type, account_id, label_for)
            credentials[name] = ref.resolve(vault)
          end
        end
      end
    end
  end
end
