require "json"
require "../../platform/config/schema"
require "../../platform/keys/vault"
require "../../providers/providers"
require "../../providers/models"
require "./result"

# models.list / models.refresh（M9.5-WP2 #727，契约 models-admin.md §3/§5）：
# 按 provider 拉取远端模型清单，进程内缓存（TTL 600s，键含 base_url），
# `models.refresh` 恒拉取并覆盖（成功才覆盖）。
#
# - 失败显式回 `unsupported` / `unauthorized` / `unreachable`，不以空清单冒充；
# - 密钥只用于请求头，不进载荷、错误消息与日志；
# - provider 不存在（配置与规格表均无）→ `not_found`，不触发出站。
module Sebas
  module Admin
    module Service
      class ModelsView
        # 解析结果：拉取所需四要素；provider 名只用于错误消息与缓存键。
        private record Target, base_url : String, format : String, api_key : String?,
          allow_insecure_http : Bool

        def initialize(@providers : Proc(Hash(String, ::Sebas::Platform::Config::ProviderConfig)),
                       @vault : ::Sebas::Platform::Keys::Vault?,
                       @cache = ::Sebas::Providers::Models::Cache.new)
        end

        getter cache : ::Sebas::Providers::Models::Cache

        # `models.list {provider}`：命中缓存回 `cached:true`；未命中执行拉取并写入缓存。
        def list(params : Hash(String, JSON::Any)) : Result
          name = provider_name(params)
          return name if name.is_a?(Result)
          target = resolve(name)
          return target if target.is_a?(Result)

          now = Time.utc
          if entry = @cache.lookup(name, target.base_url, now)
            return Result.ok(payload(name, target.base_url, entry.models, entry.fetched_at, true))
          end
          fetch(name, target, now)
        end

        # 软校验（models-admin.md §6）：缓存命中且端点可解析时回该 provider 的
        # 模型 id 列表；未命中或不可解析回 nil——不拉取、不阻断，由调用方决定是否告警。
        def cached_model_ids(name : String) : Array(String)?
          cfg = @providers.call[name]?
          spec = ::Sebas::Providers.spec_for(name)
          base = configured_base_url(cfg) || spec.try(&.base_url)
          return if base.nil? || base.strip.empty?
          @cache.lookup(name, base, Time.utc).try(&.models.map(&.id))
        end

        # `models.refresh {provider}`：恒拉取并覆盖缓存；失败保留旧缓存不动。
        def refresh(params : Hash(String, JSON::Any)) : Result
          name = provider_name(params)
          return name if name.is_a?(Result)
          target = resolve(name)
          return target if target.is_a?(Result)
          fetch(name, target, Time.utc)
        end

        private def fetch(name : String, target : Target, now : Time) : Result
          result = ::Sebas::Providers::Models.fetch?(
            target.base_url, target.format, target.api_key, target.allow_insecure_http)
          case result
          when ::Sebas::Providers::Models::Failure
            Result.failure("#{result.code}: #{result.message}", status_for(result.code))
          when ::Sebas::Providers::Models::Ok
            entry = @cache.store(name, target.base_url, result.models, now)
            Result.ok(payload(name, target.base_url, entry.models, entry.fetched_at, false))
          else
            raise "unreachable"
          end
        end

        # 契约 §3 错误码 → HTTP 状态：不存在 404、凭据被拒 401、其余上游不可用 502。
        private def status_for(code : String) : Int32
          case code
          when "not_found"    then 404
          when "unauthorized" then 401
          else                     502
          end
        end

        # 载荷形状（契约 §3）：{provider, base_url, fetched_at, cached,
        # models:[{id, owned_by?, enabled}]}
        # 展示层合并手动条目（models.add / models.remove / models.enable 写入面）：
        # 全集 = 远端拉取 ∪ extra ∪ hidden（hidden 条目也返回，enabled:false 供
        # 滑块灰显——禁用条目留在清单里才滑得回来）；排序保持远端序 + extra 追加。
        private def payload(name : String, base_url : String,
                            models : Array(::Sebas::Providers::Models::Entry),
                            fetched_at : Time, cached : Bool) : Hash(String, JSON::Any)
          cfg = @providers.call[name]?
          extra = cfg.try(&.extra_models) || [] of String
          hidden = cfg.try(&.hidden_models) || [] of String
          all_ids = (models.map(&.id) + extra + hidden).uniq
          by_id = models.to_h { |entry| {entry.id, entry} }
          entries = all_ids.map do |id|
            JSON::Any.new({
              "id"       => JSON::Any.new(id),
              "owned_by" => JSON::Any.new(by_id[id]?.try(&.owned_by) || "manual"),
              "enabled"  => JSON::Any.new(!hidden.includes?(id)),
            } of String => JSON::Any)
          end
          {
            "provider"   => JSON::Any.new(name),
            "base_url"   => JSON::Any.new(base_url),
            "fetched_at" => JSON::Any.new(fetched_at.to_rfc3339),
            "cached"     => JSON::Any.new(cached),
            "models"     => JSON::Any.new(entries),
          }
        end

        # 解析 provider：配置侧与规格表都无 → not_found；base_url/协议缺失按上游不可用
        # （契约错误码表无配置类条目，不静默拉取到空端点）。
        private def resolve(name : String) : Target | Result
          cfg = @providers.call[name]?
          spec = ::Sebas::Providers.spec_for(name)
          return Result.failure("not_found: provider #{name}", 404) if cfg.nil? && spec.nil?

          base = configured_base_url(cfg) || spec.try(&.base_url)
          if base.nil? || base.strip.empty?
            return Result.failure("unreachable: provider #{name} has no base_url configured", 502)
          end
          format = cfg ? ::Sebas::Providers::PROTOCOL_FORMATS[cfg.protocol]? : spec.try(&.format)
          if format.nil?
            return Result.failure("unsupported: provider #{name} has no models fetch implementation", 502)
          end
          Target.new(base, format, api_key(name), allow_insecure(cfg, spec))
        end

        private def configured_base_url(cfg : ::Sebas::Platform::Config::ProviderConfig?) : String?
          value = cfg.try(&.base_url)
          value && !value.strip.empty? ? value : nil
        end

        private def allow_insecure(cfg : ::Sebas::Platform::Config::ProviderConfig?,
                                   spec : ::Sebas::Providers::Spec?) : Bool
          cfg.try(&.allow_insecure_http?) || spec.try(&.allow_insecure_http) || false
        end

        # 只取密钥值供请求；vault 未装配或读失败按无 key 处理（由上游 401 暴露），
        # 错误细节不外泄（可能含密钥上下文）。
        private def api_key(name : String) : String?
          vault = @vault
          return if vault.nil?
          vault.get("provider", name, "api_key")
        rescue ::Sebas::Platform::Keys::VaultError
          nil
        end

        private def provider_name(params : Hash(String, JSON::Any)) : String | Result
          raw = params["provider"]?.try(&.as_s?)
          return Result.invalid("provider is required") if raw.nil?
          name = raw.strip
          return Result.invalid("provider must be a non-empty string") if name.empty?
          name
        end
      end
    end
  end
end
