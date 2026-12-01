require "json"
require "digest"
require "./capabilities"

# 插件版本化缓存存储（演进 P2，#26；plugin-evolution.md §3.2 / design.md §12.10）。
#
# 边界与不变量：
# 1. 每动作进程中的 `$` 变量、block 与 Ruby 对象不是缓存（进程退出即销毁）；
#    跨调用状态只能经宿主批准的 versioned store 承载。
# 2. 缓存键锚定于 `(plugin_id, active_version, config_digest, scope, key)`——
#    插件版本切换或配置变更后自动失效，且不因在途旧代并发写入而误清新代条目。
# 3. 经 capability 调用时，scope 绑定宿主注入的可信上下文前缀（agent/account/
#    session），插件不能自报 scope 越权读写其他主体的缓存。
# 4. 禁止持久化敏感上下文、完整 prompt 与凭据（键分词+复合词与值形态双层拦截）。
# 5. 强制 scope、容量（单插件 + 全局 + 单值字节数）与正 TTL（受宿主上限钳制）。
module Sebas
  module Plugins
    class CacheError < ::Exception
      getter code : String

      def initialize(@code : String, message : String)
        super(message)
      end
    end

    class VersionedCacheStore
      DEFAULT_TTL_MS         =   300_000_i64 # 5 分钟
      MAX_TTL_MS             = 3_600_000_i64 # 1 小时
      MAX_ENTRIES_PER_PLUGIN =           256
      MAX_TOTAL_ENTRIES      =          4096
      MAX_VALUE_BYTES        =        65_536 # 64 KiB
      KEY_MAX                =           128

      # 敏感单词词根（按 `_` `-` `.` `:` `/` 分词后命中任一词根即拒绝，
      # 覆盖 bot_token / auth_token / client_secret / db_password / raw_prompt /
      # chat_history 等带前后缀键名）。
      SENSITIVE_TOKENS = Set{
        "prompt",
        "transcript",
        "messages",
        "history",
        "secret",
        "password",
        "passwd",
        "token",
        "authorization",
        "credential",
        "credentials",
        "cookie",
        "cookies",
      }

      # 复合敏感词（剥离 `_` `-` 后整段匹配或后缀匹配，覆盖 openai_api_key /
      # private_key / session_secret 等多词组合）。
      SENSITIVE_COMPOUNDS = [
        "apikey",
        "privatekey",
        "secretkey",
        "accesstoken",
        "refreshtoken",
        "idtoken",
        "fullprompt",
        "systemprompt",
        "userprompt",
        "sessionsecret",
        "conversationhistory",
      ]

      # 凭据值形态守卫（兜底：即使藏在普通键名下也拦截常见明文密钥/JWT/私钥/认证头）。
      SENSITIVE_VALUE_PATTERNS = [
        /\bsk-[A-Za-z0-9_\-]{16,}\b/,
        /\bgh[pous]_[A-Za-z0-9]{20,}\b/,
        /\bgithub_pat_[A-Za-z0-9_]{20,}\b/,
        /\bAKIA[0-9A-Z]{16}\b/,
        /\bBearer\s+[A-Za-z0-9._\-]{8,}\b/i,
        /\bBasic\s+[A-Za-z0-9+\/=]{8,}\b/i,
        /\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\b/,
        /-----BEGIN\s+[A-Z0-9 ]*PRIVATE KEY-----/,
      ]

      private record CacheKey,
        plugin_id : String,
        active_version : String,
        config_digest : String,
        scope : String,
        key : String

      private record CacheEntry,
        value : JSON::Any,
        expires_at_ms : Int64,
        seq : Int64

      getter default_ttl_ms : Int64
      getter max_ttl_ms : Int64
      getter max_entries_per_plugin : Int32
      getter max_total_entries : Int32
      getter max_value_bytes : Int32

      @entries = Hash(CacheKey, CacheEntry).new
      @seq = 0_i64
      @mutex = Mutex.new
      @now_provider : -> Int64

      def initialize(@default_ttl_ms : Int64 = DEFAULT_TTL_MS,
                     @max_ttl_ms : Int64 = MAX_TTL_MS,
                     @max_entries_per_plugin : Int32 = MAX_ENTRIES_PER_PLUGIN,
                     @max_total_entries : Int32 = MAX_TOTAL_ENTRIES,
                     @max_value_bytes : Int32 = MAX_VALUE_BYTES,
                     @now_provider : (-> Int64) = -> { Time.utc.to_unix_ms })
        raise ArgumentError.new("default_ttl_ms must be positive") unless @default_ttl_ms > 0
        raise ArgumentError.new("max_ttl_ms must be >= default_ttl_ms") unless @max_ttl_ms >= @default_ttl_ms
        raise ArgumentError.new("max_entries_per_plugin must be positive") unless @max_entries_per_plugin > 0
        raise ArgumentError.new("max_total_entries must be positive") unless @max_total_entries > 0
        raise ArgumentError.new("max_value_bytes must be positive") unless @max_value_bytes > 0
      end

      # 规范化配置摘要：递归按键字典序序列化，消除键顺序噪声，任意值变更
      # 即产出不同 SHA-256，驱动缓存自然失效。
      def self.config_digest(config : JSON::Any) : String
        canonical = JSON.build { |json| write_canonical(config, json) }
        Digest::SHA256.hexdigest(canonical)
      end

      private def self.write_canonical(node : JSON::Any, json : JSON::Builder) : Nil
        case raw = node.raw
        when Hash
          json.object do
            raw.keys.sort!.each do |k|
              json.field(k) { write_canonical(raw[k], json) }
            end
          end
        when Array
          json.array do
            raw.each { |item| write_canonical(item, json) }
          end
        else
          node.to_json(json)
        end
      end

      def get(plugin_id : String, active_version : String, config_digest : String,
              scope : String, key : String) : NamedTuple(hit: Bool, value: JSON::Any?)
        validate_identifier!("scope", scope)
        validate_identifier!("key", key)
        cache_key = CacheKey.new(plugin_id, active_version, config_digest, scope, key)
        now = @now_provider.call
        @mutex.synchronize do
          entry = @entries[cache_key]?
          return {hit: false, value: nil} unless entry
          if entry.expires_at_ms <= now
            @entries.delete(cache_key)
            return {hit: false, value: nil}
          end
          {hit: true, value: entry.value}
        end
      end

      def set(plugin_id : String, active_version : String, config_digest : String,
              scope : String, key : String, value : JSON::Any,
              ttl_ms : Int64? = nil) : NamedTuple(ok: Bool, expires_at_ms: Int64)
        validate_identifier!("scope", scope)
        validate_identifier!("key", key)
        reject_sensitive_key!("scope", scope)
        reject_sensitive_key!("key", key)
        reject_sensitive_value!(value)

        effective_ttl = ttl_ms.nil? ? @default_ttl_ms : ttl_ms
        if effective_ttl <= 0
          raise CacheError.new("invalid_ttl", "cache ttl_ms must be positive (got #{effective_ttl})")
        end
        effective_ttl = Math.min(effective_ttl, @max_ttl_ms)

        encoded_size = value.to_json.bytesize
        if encoded_size > @max_value_bytes
          raise CacheError.new("value_too_large",
            "cache value size #{encoded_size} exceeds limit #{@max_value_bytes} bytes")
        end

        now = @now_provider.call
        expires_at = now + effective_ttl
        cache_key = CacheKey.new(plugin_id, active_version, config_digest, scope, key)

        @mutex.synchronize do
          evict_expired_locked(now)
          # 不做跨代整插件清空：热重载/升级窗口内旧代在途调用若写回，不得把
          # 新代刚写入的缓存条目误清零；跨代自然由 (version, config_digest) 隔离，
          # 显式失效应由 disable/activate/uninstall 调 invalidate_plugin 完成。
          unless @entries.has_key?(cache_key)
            enforce_plugin_cap_locked(plugin_id)
            enforce_total_cap_locked
          end

          @seq += 1
          @entries[cache_key] = CacheEntry.new(value, expires_at, @seq)
        end
        {ok: true, expires_at_ms: expires_at}
      end

      def delete(plugin_id : String, active_version : String, config_digest : String,
                 scope : String, key : String) : Bool
        validate_identifier!("scope", scope)
        validate_identifier!("key", key)
        cache_key = CacheKey.new(plugin_id, active_version, config_digest, scope, key)
        @mutex.synchronize { !@entries.delete(cache_key).nil? }
      end

      # 显式失效某插件全部缓存（disable / activate / uninstall 时调用）。
      def invalidate_plugin(plugin_id : String) : Int32
        @mutex.synchronize do
          before = @entries.size
          @entries.reject! { |k, _| k.plugin_id == plugin_id }
          before - @entries.size
        end
      end

      def size : Int32
        now = @now_provider.call
        @mutex.synchronize do
          evict_expired_locked(now)
          @entries.size
        end
      end

      def count_for(plugin_id : String) : Int32
        now = @now_provider.call
        @mutex.synchronize do
          evict_expired_locked(now)
          @entries.count { |k, _| k.plugin_id == plugin_id }
        end
      end

      # 向宿主 CapabilityDispatcher 注册 cache_store.{get,set,delete} 三项独立
      # capability（§12.2 字段闭集：不同操作独立 capability 名称，须经 manifest
      # 声明与宿主授权）。版本、配置与宿主上下文隔离前缀均由宿主注入，插件无法
      # 伪造跨版本/跨插件/跨主体键。
      def register_capabilities(dispatcher : CapabilityDispatcher,
                                version_provider : (String -> String),
                                config_provider : (String -> JSON::Any)) : Nil
        dispatcher.register("cache_store.get") do |plugin_id, params, context, _replay_key|
          scope, key = extract_scope_key(params, {"scope", "key"}, "cache_store.get")
          bound_scope = bind_host_scope(context, scope)
          version = version_provider.call(plugin_id)
          digest = VersionedCacheStore.config_digest(config_provider.call(plugin_id))
          res = run_cache_op { get(plugin_id, version, digest, bound_scope, key) }
          JSON.parse(JSON.build do |json|
            json.object do
              json.field("hit", res[:hit])
              json.field("value") { res[:value] ? res[:value].to_json(json) : json.null }
            end
          end)
        end

        dispatcher.register("cache_store.set") do |plugin_id, params, context, _replay_key|
          scope, key = extract_scope_key(params, {"scope", "key", "value", "ttl_ms"}, "cache_store.set")
          obj = params.as_h
          unless obj.has_key?("value")
            raise CapabilityDispatcher::CapabilityError.new("invalid_params", "cache_store.set requires 'value'")
          end
          ttl_raw = obj["ttl_ms"]?
          ttl_ms = if ttl_raw.nil? || ttl_raw.raw.nil?
                     nil
                   elsif iv = ttl_raw.as_i64?
                     iv
                   else
                     raise CapabilityDispatcher::CapabilityError.new("invalid_params", "cache_store.set 'ttl_ms' must be an integer")
                   end
          bound_scope = bind_host_scope(context, scope)
          version = version_provider.call(plugin_id)
          digest = VersionedCacheStore.config_digest(config_provider.call(plugin_id))
          res = run_cache_op { set(plugin_id, version, digest, bound_scope, key, obj["value"], ttl_ms) }
          JSON.parse(%({"ok": true, "expires_at_ms": #{res[:expires_at_ms]}}))
        end

        dispatcher.register("cache_store.delete") do |plugin_id, params, context, _replay_key|
          scope, key = extract_scope_key(params, {"scope", "key"}, "cache_store.delete")
          bound_scope = bind_host_scope(context, scope)
          version = version_provider.call(plugin_id)
          digest = VersionedCacheStore.config_digest(config_provider.call(plugin_id))
          deleted = run_cache_op { delete(plugin_id, version, digest, bound_scope, key) }
          JSON.parse(%({"ok": true, "deleted": #{deleted}}))
        end
      end

      # 宿主身份锚定 scope：若宿主注入的 context 含 agent_id/account_id/session_key，
      # 则将其编码为不可绕过的命名空间前缀；先单独校验用户传入的 scope 合法性与敏感词。
      private def bind_host_scope(context : JSON::Any, user_scope : String) : String
        run_cache_op do
          validate_identifier!("scope", user_scope)
          reject_sensitive_key!("scope", user_scope)
        end
        ctx_h = context.as_h?
        return user_scope unless ctx_h
        identity_parts = [] of String
        {"agent_id", "account_id", "session_key"}.each do |field|
          if val = ctx_h[field]?.try(&.as_s?)
            identity_parts << "#{field}=#{val}" unless val.empty?
          end
        end
        return user_scope if identity_parts.empty?
        prefix = Digest::SHA256.hexdigest(identity_parts.join("|"))[0, 16]
        "ctx:#{prefix}:#{user_scope}"
      end

      private def run_cache_op(&)
        yield
      rescue ex : CacheError
        raise CapabilityDispatcher::CapabilityError.new(ex.code, ex.message.to_s)
      end

      private def extract_scope_key(params : JSON::Any, allowed : Tuple, op : String) : {String, String}
        obj = params.as_h?
        unless obj
          raise CapabilityDispatcher::CapabilityError.new("invalid_params", "#{op} params must be an object")
        end
        obj.each_key do |k|
          unless allowed.includes?(k)
            raise CapabilityDispatcher::CapabilityError.new("invalid_params", "#{op} unknown field '#{k}'")
          end
        end
        scope = obj["scope"]?.try(&.as_s?)
        key = obj["key"]?.try(&.as_s?)
        unless scope && key
          raise CapabilityDispatcher::CapabilityError.new("invalid_params", "#{op} requires string 'scope' and 'key'")
        end
        {scope, key}
      end

      private def validate_identifier!(field : String, value : String) : Nil
        unless (1..KEY_MAX).covers?(value.size) && /\A[a-zA-Z0-9][a-zA-Z0-9._:\-\/]*\z/.matches?(value)
          raise CacheError.new("invalid_#{field}",
            "cache #{field} must match [a-zA-Z0-9][a-zA-Z0-9._:-/]* of 1..#{KEY_MAX} chars (got #{value.inspect})")
        end
      end

      private def reject_sensitive_key!(label : String, raw_key : String) : Nil
        raw_key.split(/[.:\/]/).each do |segment|
          compact = segment.downcase.gsub(/[_\-]/, "")
          SENSITIVE_COMPOUNDS.each do |compound|
            if compact == compound || compact.ends_with?(compound)
              raise CacheError.new("sensitive_data_rejected",
                "cache refuses sensitive #{label} '#{raw_key}' (§3.2)")
            end
          end
          segment.split(/[_\-]/).each do |token|
            if SENSITIVE_TOKENS.includes?(token.downcase)
              raise CacheError.new("sensitive_data_rejected",
                "cache refuses sensitive #{label} '#{raw_key}' (§3.2)")
            end
          end
        end
      end

      private def reject_sensitive_value!(node : JSON::Any) : Nil
        case raw = node.raw
        when Hash
          raw.each do |k, v|
            reject_sensitive_key!("field", k)
            reject_sensitive_value!(v)
          end
        when Array
          raw.each { |item| reject_sensitive_value!(item) }
        when String
          SENSITIVE_VALUE_PATTERNS.each do |pattern|
            if pattern.matches?(raw)
              raise CacheError.new("sensitive_data_rejected",
                "cache refuses value matching credential pattern (§3.2)")
            end
          end
        end
      end

      private def evict_expired_locked(now : Int64) : Nil
        @entries.reject! { |_, entry| entry.expires_at_ms <= now }
      end

      private def enforce_plugin_cap_locked(plugin_id : String) : Nil
        while @entries.count { |k, _| k.plugin_id == plugin_id } >= @max_entries_per_plugin
          oldest = @entries.select { |k, _| k.plugin_id == plugin_id }.min_by? { |_, v| v.seq }
          break unless oldest
          @entries.delete(oldest[0])
        end
      end

      private def enforce_total_cap_locked : Nil
        while @entries.size >= @max_total_entries
          oldest = @entries.min_by? { |_, v| v.seq }
          break unless oldest
          @entries.delete(oldest[0])
        end
      end
    end
  end
end
