require "json"
require "yaml"
require "./result"
require "../../providers/providers"
require "../../platform/config/schema"
require "../../platform/config/reload"
require "../../platform/keys/vault"
require "../../log"

# provider 写管线（M9.4-WP2 #721，契约 provider-admin.md §4–§6）。
#
# 三段式：先校验入参并用 `Providers.resolve` 预检装配决议（解析失败整体拒绝、
# 不落盘），再用 `YAML::Any` 合并 `providers.<name>` 段后交给
# `reload_from_content` 先验后换（拒绝则进程内配置不动），最后同目录
# tmp+fsync+rename 原子写回。写盘失败回滚配置引用并返回 internal。
#
# 密钥只进 vault：`create`/`update` 的 `api_key` 在文件写成功后才写 vault，
# vault 失败不改写文件结果，只在回执 `warnings` 明示；任何路径都不回显、
# 不记录密钥值。`delete` 的引用检查只看 `agent.provider`、`agent.provider_ref`、
# `agent.fallbacks[].provider` 三个字段。
module Sebas
  module Admin
    module Service
      class ProvidersWriter
        Log = Sebas::Log.for("admin.providers_writer")

        NAME_RE     = /\A[a-z][a-z0-9_-]*\z/
        NAME_MAX    =  32
        MODEL_MAX   = 128
        LOOPBACK    = {"localhost", "127.0.0.1", "::1", "[::1]"}
        PROVIDER_NS = "provider"

        alias ProviderMap = Hash(String, ::Sebas::Platform::Config::ProviderConfig)
        alias AgentMap = Hash(String, ::Sebas::Platform::Config::AgentConfig)
        alias Reload = ::Sebas::Platform::Config::ReloadResult

        class ResolveFailure < ::Exception; end

        class Rejected < ::Exception
          getter errors : Array(String)

          def initialize(@errors : Array(String))
            super(@errors.join("; "))
          end
        end

        class WriteFailure < ::Exception; end

        def initialize(@config_path : Path,
                       @reload : Proc(String, Reload),
                       @providers : Proc(ProviderMap),
                       @agents : Proc(AgentMap),
                       @vault : ::Sebas::Platform::Keys::Vault?)
        end

        # POST providers.create：新 provider 不在规格表时 base_url 必填；重名 409。
        def create(params : JSON::Any) : Result
          name = required_name(params)
          protocol = string_param(params, "protocol") || raise ArgumentError.new("protocol is required")
          base_url = string_param(params, "base_url")
          allow = bool_param(params, "allow_insecure_http") || false
          api_key = string_param(params, "api_key")

          errors = [] of String
          validate_name(name, errors)
          validate_protocol(protocol, errors)
          validate_base_url(base_url, allow, errors)
          if base_url.nil? && ::Sebas::Providers.spec_for(name).nil?
            errors << "base_url is required for provider '#{name}' (not in the built-in spec table)"
          end
          raise ArgumentError.new(errors.join("; ")) unless errors.empty?
          return conflict("provider '#{name}' already exists") if @providers.call.has_key?(name)

          precheck(name, base_url, protocol, allow)

          raw = read_config
          doc = parse_document(raw)
          providers = ensure_mapping(doc, "providers")
          entry = {} of String => String
          entry["protocol"] = protocol
          entry["base_url"] = base_url if base_url
          node = mapping_node(entry)
          node.as_h[YAML::Any.new("allow_insecure_http")] = YAML::Any.new(true) if allow
          providers[YAML::Any.new(name)] = node

          reloaded = commit(name, raw, doc.to_yaml)
          warnings = [] of String
          store_api_key(name, api_key, warnings)
          receipt(name, reloaded, warnings)
        rescue ex : ArgumentError | ResolveFailure
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # POST providers.update：protocol 不可改（显式传入且不同即 400）；base_url
        # 传空串 = 回退规格表；allow_insecure_http 省略即保持现值。
        def update(params : JSON::Any) : Result
          name = required_name(params)
          current = @providers.call[name]?
          return not_found(name) unless current

          patch = parse_update(params, current)
          precheck(name, patch.base_url, current.protocol, patch.allow)

          raw = read_config
          doc = parse_document(raw)
          providers = ensure_mapping(doc, "providers")
          mapping = providers[YAML::Any.new(name)]?.try(&.as_h?)
          raise WriteFailure.new("providers.#{name} is not a YAML mapping") unless mapping
          apply_patch(mapping, patch)

          reloaded = commit(name, raw, doc.to_yaml)
          warnings = [] of String
          store_api_key(name, patch.api_key, warnings)
          receipt(name, reloaded, warnings)
        rescue ex : ArgumentError | ResolveFailure
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # update 入参的中间态：`*_given` 区分「省略」与「显式清空」。
        private record Patch, base_given : Bool, base_url : String?, allow_given : Bool,
          allow : Bool, api_key : String?

        private def parse_update(params : JSON::Any, current : ::Sebas::Platform::Config::ProviderConfig) : Patch
          if (protocol = string_param(params, "protocol")) && protocol != current.protocol
            raise ArgumentError.new("protocol cannot be changed (provider '#{current.protocol}')")
          end
          base_given = param_present?(params, "base_url")
          base_url = string_param(params, "base_url")
          allow_given = param_present?(params, "allow_insecure_http")
          allow = allow_given ? bool_param(params, "allow_insecure_http") || false : current.allow_insecure_http?
          errors = [] of String
          validate_base_url(base_url, allow, errors) if base_given && base_url
          raise ArgumentError.new(errors.join("; ")) unless errors.empty?
          Patch.new(base_given, base_url, allow_given, allow, string_param(params, "api_key"))
        end

        private def apply_patch(mapping : Hash(YAML::Any, YAML::Any), patch : Patch) : Nil
          if patch.base_given
            if url = patch.base_url
              set_scalar(mapping, "base_url", url)
            else
              mapping.delete(YAML::Any.new("base_url"))
            end
          end
          return unless patch.allow_given
          if patch.allow
            mapping[YAML::Any.new("allow_insecure_http")] = YAML::Any.new(true)
          else
            mapping.delete(YAML::Any.new("allow_insecure_http"))
          end
        end

        # POST models.add {name, model}：手动补充模型条目（远端拉取之外的本地/
        # 私有模型）。追加 extra_models 去重；该条目若在 hidden_models 中则同时
        # 解除隐藏。与 providers.* 同一先验后换管线：只改 providers.<name> 节点。
        def add_model(params : JSON::Any) : Result
          name, model = model_params(params)
          cfg = @providers.call[name]?
          return not_found(name) unless cfg

          extra = cfg.extra_models.dup
          hidden = cfg.hidden_models.dup
          if extra.includes?(model)
            return Result.ok(model_receipt(name, model, extra, hidden))
          end
          extra << model
          hidden.delete(model)
          write_model_lists(name, extra, hidden)
          Result.ok(model_receipt(name, model, extra, hidden))
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # POST models.remove {name, model}：extra 里的条目直接移除；远端拉取
        # 条目写入 hidden_models 隐藏（不碰缓存本体，刷新后仍隐藏）。
        def remove_model(params : JSON::Any) : Result
          name, model = model_params(params)
          cfg = @providers.call[name]?
          return not_found(name) unless cfg

          extra = cfg.extra_models.dup
          hidden = cfg.hidden_models.dup
          if extra.includes?(model)
            extra.delete(model)
          else
            hidden << model unless hidden.includes?(model)
          end
          write_model_lists(name, extra, hidden)
          Result.ok(model_receipt(name, model, extra, hidden))
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # POST models.enable {name, model}（滑块「启用」侧）：从 hidden_models
        # 移除隐藏标记；条目本就未隐藏时幂等 200。不碰 extra_models。
        def enable_model(params : JSON::Any) : Result
          name, model = model_params(params)
          cfg = @providers.call[name]?
          return not_found(name) unless cfg

          hidden = cfg.hidden_models.dup
          return Result.ok(model_receipt(name, model, cfg.extra_models, hidden)) unless hidden.includes?(model)
          hidden.delete(model)
          write_model_lists(name, cfg.extra_models, hidden)
          Result.ok(model_receipt(name, model, cfg.extra_models, hidden))
        rescue ex : ArgumentError
          Result.invalid(ex.message.to_s)
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # 两个模型命令共用的参数校验：provider 名沿用 NAME_RE；model 为非空串。
        private def model_params(params : JSON::Any) : {String, String}
          name = required_name(params)
          model = string_param(params, "model")
          raise ArgumentError.new("model is required") unless model
          model = model.strip
          raise ArgumentError.new("model is required") if model.empty?
          raise ArgumentError.new("model is too long (max #{MODEL_MAX} characters)") if model.size > MODEL_MAX
          {name, model}
        end

        # 只改 providers.<name> 节点的 extra_models / hidden_models 两个键，
        # 走与 providers.update 相同的先验后换落盘路径。
        private def write_model_lists(name : String, extra : Array(String), hidden : Array(String)) : Reload
          raw = read_config
          doc = parse_document(raw)
          providers = ensure_mapping(doc, "providers")
          mapping = providers[YAML::Any.new(name)]?.try(&.as_h?)
          raise WriteFailure.new("providers.#{name} is not a YAML mapping") unless mapping
          set_string_list(mapping, "extra_models", extra)
          set_string_list(mapping, "hidden_models", hidden)
          commit(name, raw, doc.to_yaml)
        end

        private def set_string_list(mapping : Hash(YAML::Any, YAML::Any), key : String, values : Array(String)) : Nil
          if values.empty?
            mapping.delete(YAML::Any.new(key)) # 空列表不落键，配置保持最小
          else
            wrapped = values.map { |v| YAML::Any.new(v) }
            mapping[YAML::Any.new(key)] = YAML::Any.new(wrapped)
          end
        end

        private def model_receipt(name : String, model : String, extra : Array(String), hidden : Array(String)) : Hash(String, JSON::Any)
          {
            "name"          => JSON::Any.new(name),
            "model"         => JSON::Any.new(model),
            "applied"       => JSON::Any.new(true),
            "extra_models"  => JSON::Any.new(extra.map { |v| JSON::Any.new(v) }),
            "hidden_models" => JSON::Any.new(hidden.map { |v| JSON::Any.new(v) }),
          }
        end

        # POST providers.delete：被 agents 引用即 409 带 referenced_by；删除落盘后
        # 清 vault 中的 provider 密钥（失败不回滚文件，只警告残留）。
        def delete(name : String) : Result
          return not_found(name) unless @providers.call.has_key?(name)

          references = collect_references(name)
          return conflict_with(references) unless references.empty?

          raw = read_config
          doc = parse_document(raw)
          providers = ensure_mapping(doc, "providers")
          providers.delete(YAML::Any.new(name))
          reloaded = commit(name, raw, doc.to_yaml)

          warnings = [] of String
          cleanup_api_key(name, warnings)
          Result.ok({
            "name"             => JSON::Any.new(name),
            "applied"          => JSON::Any.new(true),
            "restart_required" => JSON::Any.new(reloaded.restart_required.map { |item| JSON::Any.new(item) }),
            "degraded"         => JSON::Any.new(reloaded.degraded.map { |item| JSON::Any.new(item) }),
            "warnings"         => JSON::Any.new(warnings.map { |item| JSON::Any.new(item) }),
          })
        rescue ex : Rejected
          Result.invalid(ex.errors.join("; "))
        rescue ex : WriteFailure
          Result.failure("internal: #{ex.message}")
        end

        # POST providers.rotate-key（契约 §7）：只写 vault，不碰 YAML；provider 不存在
        # not_found；vault 不可用 fail-closed（internal），配置与旧值都不动。错误与日志
        # 只带 provider 名，密钥值不进任何输出。
        def rotate_key(params : JSON::Any) : Result
          name = params["name"]?.try(&.as_s?)
          return Result.invalid("name is required") if name.nil? || name.strip.empty?
          name = name.strip
          unless NAME_RE.matches?(name) && name.size <= NAME_MAX
            return Result.invalid("invalid name '#{name}': must match #{NAME_RE.inspect} and be at most #{NAME_MAX} characters")
          end

          secret = params["api_key"]?.try(&.as_s?)
          return Result.invalid("api_key is required") if secret.nil? || secret.strip.empty?

          return not_found(name) unless @providers.call.has_key?(name)

          vault = @vault
          return Result.failure("key store unavailable for provider '#{name}'", 500) if vault.nil?

          begin
            vault.set("provider", name, "api_key", secret)
          rescue error : ::Sebas::Platform::Keys::VaultError
            # 回执只带 provider 名；异常文本可能含实现细节，不进入任何输出。
            Log.debug { "provider '#{name}': key store unavailable (#{error.class.name})" }
            return Result.failure("key store unavailable for provider '#{name}'", 500)
          end

          Result.ok({
            "name"    => JSON::Any.new(name),
            "api_key" => JSON::Any.new({"status" => JSON::Any.new("configured")}),
          })
        end

        # 写盘前预检：解析失败即整体拒绝（不落盘、不改进程内配置）。
        private def precheck(name : String, base_url : String?, protocol : String, allow : Bool) : Nil
          cfg = ::Sebas::Providers::ProviderCfg.new(nil, base_url, protocol, allow)
          spec = ::Sebas::Providers.spec_for(name)
          ::Sebas::Providers.resolve(name, nil, "#{name}/probe", cfg, spec, nil, nil)
        rescue ex : ::Sebas::Providers::ProviderResolveError
          raise ResolveFailure.new(ex.message.to_s)
        end

        # 先验后换 → 原子写回；写失败把配置引用拉回旧文本并报 internal。
        private def commit(name : String, old : String, candidate : String) : Reload
          reloaded = @reload.call(candidate)
          raise Rejected.new(reloaded.errors) unless reloaded.accepted

          begin
            write_atomic(candidate)
          rescue ex
            begin
              @reload.call(old)
            rescue error
              Log.error { "provider '#{name}' config rollback failed: #{error.message}" }
            end
            raise WriteFailure.new("failed to write #{@config_path}: #{ex.message}")
          end
          reloaded
        end

        private def write_atomic(text : String) : Nil
          dir = @config_path.parent
          Dir.mkdir_p(dir)
          tmp = dir / ".#{@config_path.basename}.tmp"
          File.open(tmp, "w") do |file|
            file.print(text)
            file.flush
            file.fsync
          end
          File.rename(tmp, @config_path)
        end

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

        # providers 段缺失或为 nil 时补一个空 mapping；非 mapping 是坏配置，报 internal。
        private def ensure_mapping(doc : YAML::Any, key : String) : Hash(YAML::Any, YAML::Any)
          root = doc.as_h
          node = root[YAML::Any.new(key)]?
          if node.nil?
            created = YAML.parse("{}")
            root[YAML::Any.new(key)] = created
            return created.as_h
          end
          mapping = node.as_h?
          raise WriteFailure.new("#{key} is not a YAML mapping") unless mapping
          mapping
        end

        private def mapping_node(pairs : Hash(String, String)) : YAML::Any
          YAML.parse(pairs.to_yaml)
        end

        private def set_scalar(mapping : Hash(YAML::Any, YAML::Any), key : String, value : String) : Nil
          mapping[YAML::Any.new(key)] = YAML::Any.new(value)
        end

        private def required_name(params : JSON::Any) : String
          name = string_param(params, "name")
          raise ArgumentError.new("name is required") unless name
          name
        end

        private def validate_name(name : String, errors : Array(String)) : Nil
          return errors << "invalid name '#{name}': must match #{NAME_RE.inspect}" unless NAME_RE.matches?(name)
          errors << "invalid name '#{name}': must be at most #{NAME_MAX} characters" if name.size > NAME_MAX
        end

        private def validate_protocol(protocol : String, errors : Array(String)) : Nil
          return if ::Sebas::Providers::PROTOCOL_FORMATS.has_key?(protocol)
          errors << "unknown protocol '#{protocol}' (openai-compatible | anthropic)"
        end

        # 绝对 http(s) URL；远程明文 http 必须显式 allow_insecure_http（环回例外）。
        private def validate_base_url(base_url : String?, allow : Bool, errors : Array(String)) : Nil
          return if base_url.nil?
          uri = ::URI.parse(base_url)
          if uri.scheme.nil? || uri.host.nil? || !(base_url.starts_with?("http://") || base_url.starts_with?("https://"))
            errors << "base_url must be an absolute http(s) URL"
            return
          end
          if uri.scheme == "http"
            host = uri.host.to_s
            unless allow || LOOPBACK.includes?(host)
              errors << "plain http base_url '#{host}' requires allow_insecure_http: true (remote endpoint)"
            end
          end
        rescue ex : ::URI::Error
          errors << "base_url is not a valid URL: #{ex.message}"
        end

        private def collect_references(name : String) : Array(JSON::Any)
          refs = [] of JSON::Any
          @agents.call.each do |agent_id, agent|
            fields = [] of String
            fields << "provider" if agent.provider == name
            fields << "provider_ref" if agent.provider_ref == name
            fields << "fallbacks" if agent.fallbacks.any? { |fallback| fallback.provider == name }
            fields.each do |field|
              refs << JSON::Any.new({
                "agent" => JSON::Any.new(agent_id),
                "field" => JSON::Any.new(field),
              })
            end
          end
          refs
        end

        private def store_api_key(name : String, api_key : String?, warnings : Array(String)) : Nil
          return if api_key.nil? || api_key.strip.empty?
          vault = @vault
          unless vault
            warnings << "api_key was not stored: vault unavailable (provider '#{name}')"
            return
          end
          begin
            vault.set(PROVIDER_NS, name, "api_key", api_key)
            rescue : ::Sebas::Platform::Keys::VaultError
            Log.warn { "provider '#{name}': key store failed" }
            warnings << "api_key was not stored: vault error (provider '#{name}')"
          end
        end

        private def cleanup_api_key(name : String, warnings : Array(String)) : Nil
          vault = @vault
          return unless vault
          vault.delete(PROVIDER_NS, name, "api_key")
          rescue : ::Sebas::Platform::Keys::VaultError
          Log.warn { "provider '#{name}': key cleanup failed" }
          warnings << "vault cleanup failed: residual provider key may remain (provider '#{name}')"
        end

        private def receipt(name : String, reloaded : Reload, warnings : Array(String)) : Result
          Result.ok({
            "name"             => JSON::Any.new(name),
            "applied"          => JSON::Any.new(true),
            "restart_required" => JSON::Any.new(reloaded.restart_required.map { |item| JSON::Any.new(item) }),
            "degraded"         => JSON::Any.new(reloaded.degraded.map { |item| JSON::Any.new(item) }),
            "warnings"         => JSON::Any.new(warnings.map { |item| JSON::Any.new(item) }),
          })
        end

        private def string_param(params : JSON::Any, key : String) : String?
          value = params[key]?
          return unless value
          raise ArgumentError.new("#{key} must be a string") unless value.as_s?
          text = value.as_s.strip
          text.empty? ? nil : text
        end

        private def bool_param(params : JSON::Any, key : String) : Bool?
          value = params[key]?
          return unless value
          result = value.as_bool?
          raise ArgumentError.new("#{key} must be a boolean") if result.nil?
          result
        end

        private def param_present?(params : JSON::Any, key : String) : Bool
          params.as_h?.try(&.has_key?(key)) || false
        end

        private def conflict(message : String) : Result
          Result.failure("conflict: #{message}", 409)
        end

        private def conflict_with(references : Array(JSON::Any)) : Result
          Result.new(409, {"referenced_by" => JSON::Any.new(references)},
            "conflict: provider is referenced by agents (see referenced_by)")
        end

        private def not_found(name : String) : Result
          Result.failure("not_found: provider '#{name}'", 404)
        end
      end
    end
  end
end
