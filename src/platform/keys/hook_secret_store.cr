require "./vault"

# per-hook webhook secret 的 vault 存取助手（M12.2-WP1 #1026，契约
# webhook-ingress-security.md §4.2）：固定命名空间 `hooks/<name>/secret`。
# `<name>` 取 workflow trigger.source 原文（允许 `/`；vault 键是扁平字符串，
# 不做路径解析）。secret 不进配置/日志/回执；缺失 secret 不阻止 workflow
# 装载，由 WP2 运行期 fail-closed 处理。
module Sebas
  module Platform
    module Keys
      class HookSecretStore
        CHANNEL = "hooks"
        FIELD   = "secret"

        getter vault : Vault

        def initialize(@vault : Vault)
        end

        # 命名空间键：hooks/<name>/secret（`name` 原样保留，含 `/` 也不拆分）。
        def key(hook : String) : String
          @vault.namespaced_key(CHANNEL, hook, FIELD)
        end

        def self.key_for(hook : String) : String
          "#{CHANNEL}/#{hook}/#{FIELD}"
        end

        def get(hook : String) : String?
          validate_name!(hook)
          @vault.get(CHANNEL, hook, FIELD)
        end

        # 每次 HMAC 验签读取 vault 当前 secret（reload! 后 get，锁内串行；
        # 不使用启动时内存快照）。缺失/读取失败由调用方 fail-closed 为 401。
        def current(hook : String) : String?
          validate_name!(hook)
          @vault.current(CHANNEL, hook, FIELD)
        end

        def exists?(hook : String) : Bool
          !get(hook).nil?
        end

        def set(hook : String, secret : String) : Nil
          validate_name!(hook)
          validate_secret!(secret)
          @vault.set(CHANNEL, hook, FIELD, secret)
        end

        def delete(hook : String) : Nil
          validate_name!(hook)
          @vault.delete(CHANNEL, hook, FIELD)
        end

        # 轮换：要求条目存在，原子覆盖为新值，旧值立即失效（无宽限窗）。
        def rotate(hook : String, secret : String) : Nil
          validate_name!(hook)
          validate_secret!(secret)
          raise VaultError.new("hook secret 不存在：#{hook}") unless exists?(hook)
          @vault.set(CHANNEL, hook, FIELD, secret)
        end

        def self.validate_name!(hook : String) : Nil
          if hook.empty? || hook.strip.empty? ||
             hook.each_char.any? { |character| character.ord < 0x20 || character.ord == 0x7f }
            raise VaultError.new("hook name 非法")
          end
        end

        def self.validate_secret!(secret : String) : Nil
          if secret.empty? || secret.strip.empty?
            raise VaultError.new("hook secret 不能为空")
          end
        end

        private def validate_name!(hook : String) : Nil
          HookSecretStore.validate_name!(hook)
        end

        private def validate_secret!(secret : String) : Nil
          HookSecretStore.validate_secret!(secret)
        end
      end
    end
  end
end
