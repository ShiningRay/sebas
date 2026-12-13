require "json"
require "../../platform/config/schema"
require "../../platform/keys/vault"
require "../../providers/providers"
require "./result"

# providers 域只读视图（M9.4-WP1 #720，契约 provider-admin.md §3）。
#
# 只读两命令：`providers.list` / `providers.get {name}`。
# - 配置侧：注入的 providers 哈希（生产取 `Config::CURRENT.providers`，热更新
#   后立即可见）；不读 YAML 原文，也不改 resolve 语义。
# - 密钥侧：只问 vault「有没有」，回 `configured|missing`。**密钥值不出本类**，
#   不落日志、不进错误消息，错误只带 provider 名。
#
# `base_url_source` 两态：显式配置非空 → `config`；显式缺省/空白而规格表有条目
# → `spec_table`。两者皆无时 base_url 为 null、来源记 `config`（无值可来源），
# resolve 在那种配置上会 fail-closed——视图不替它猜。
module Sebas
  module Admin
    module Service
      class ProvidersView
        def initialize(@providers : Proc(Hash(String, ::Sebas::Platform::Config::ProviderConfig)),
                       @vault : ::Sebas::Platform::Keys::Vault?)
        end

        # 列表：按 name 字典序，形状与单条一致；不回显任何密钥值。
        def list(params : Hash(String, JSON::Any)) : Result
          providers = @providers.call
          entries = providers.keys.sort!.map do |name|
            JSON::Any.new(entry(name, providers[name]))
          end
          Result.ok({"providers" => JSON::Any.new(entries)})
        end

        # 单条：未知 name → 404 not_found；空名 → 400。
        def get(params : Hash(String, JSON::Any)) : Result
          name = params["name"]?.try(&.as_s?)
          return Result.invalid("name is required") if name.nil?
          return Result.invalid("name must be a non-empty string") if name.strip.empty?

          cfg = @providers.call[name]?
          return Result.failure("not_found: provider #{name}", 404) unless cfg
          Result.ok(entry(name, cfg))
        end

        private def entry(name : String, cfg : ::Sebas::Platform::Config::ProviderConfig) : Hash(String, JSON::Any)
          spec = ::Sebas::Providers.spec_for(name)
          configured = configured_base_url(cfg)
          base_url = configured || spec.try(&.base_url)
          {
            "name"                => JSON::Any.new(name),
            "protocol"            => JSON::Any.new(cfg.protocol),
            "base_url"            => JSON::Any.new(base_url),
            "base_url_source"     => JSON::Any.new(base_url_source(configured, spec)),
            "allow_insecure_http" => JSON::Any.new(cfg.allow_insecure_http?),
            "api_key"             => JSON::Any.new({
              "status" => JSON::Any.new(api_key_status(name)),
            } of String => JSON::Any),
          }
        end

        private def configured_base_url(cfg : ::Sebas::Platform::Config::ProviderConfig) : String?
          value = cfg.base_url
          value && !value.strip.empty? ? value : nil
        end

        private def base_url_source(configured : String?, spec : ::Sebas::Providers::Spec?) : String
          return "config" if configured
          spec ? "spec_table" : "config"
        end

        # 只回答有无。vault 未装配按 missing（fail-closed，不猜「应该有」）；
        # 读取异常同样归 missing，错误细节不外泄（可能含密钥上下文）。
        private def api_key_status(name : String) : String
          vault = @vault
          return "missing" if vault.nil?

          secret = vault.get("provider", name, "api_key")
          secret && !secret.empty? ? "configured" : "missing"
        rescue ::Sebas::Platform::Keys::VaultError
          "missing"
        end
      end
    end
  end
end
