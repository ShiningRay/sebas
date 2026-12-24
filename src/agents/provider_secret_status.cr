# frozen_string_literal: true

require "../platform/keys/vault"

# provider 密钥状态共享原语（M12.9-WP1 #1164，契约 agent-config-self-view.md §4.4）：
# 管理面 `ProvidersView` 与 Agent 侧 `SelfConfigView` 共用同一判定，只回答
# `configured|missing`，不返回值、不落日志、错误细节不外泄。vault 未装配或
# 读取异常一律按 `missing`（fail-closed，与 ProvidersView 既有口径一致）。
module Sebas
  module Agents
    module ProviderSecretStatus
      CONFIGURED = "configured"
      MISSING    = "missing"

      def self.status(vault : ::Sebas::Platform::Keys::Vault?, provider_name : String) : String
        return MISSING if vault.nil?

        secret = vault.get("provider", provider_name, "api_key")
        secret && !secret.empty? ? CONFIGURED : MISSING
      rescue ::Sebas::Platform::Keys::VaultError
        MISSING
      end

      def self.normalize(value : String?) : String
        value == CONFIGURED ? CONFIGURED : MISSING
      end
    end
  end
end
