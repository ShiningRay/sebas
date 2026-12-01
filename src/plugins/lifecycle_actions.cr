require "json"
require "./manifest"
require "./protocol"
require "./runner"

# 显式生命周期动作执行器（演进 P2，#26；plugin-evolution.md §3.1 / design.md §12.3）。
#
# 四项生命周期动作均由宿主在明确节点显式触发，绝不由 hook 隐式触发，也不在
# validate/pack 阶段执行：
# - install：只准备插件自有数据/schema，必须幂等，严格受 approved_capabilities 约束，
#   失败不回滚包安装（留在 disabled）；
# - enable：验证配置与宿主 driver、准备运行时必要状态，失败不激活（保旧版）；
# - disable：尽力停止新任务、释放自有逻辑资源，失败不阻断禁用；
# - upgrade：与 active 指针切换同事务（由 MigrationCoordinator 排空+检查点），失败保旧。
module Sebas
  module Plugins
    class LifecycleError < ::Exception
      getter code : String
      getter outcome : CallOutcome?

      def initialize(@code : String, message : String, @outcome : CallOutcome? = nil)
        super(message)
      end
    end

    class LifecycleExecutor
      getter runner : Runner
      property config_provider : (String -> JSON::Any)?
      # 可用宿主 driver 集合提供器（用于 enable/activate 前校验 manifest 声明的
      # capability 是否均有已登记 driver；nil 表示未启用该预检，保持向后兼容）。
      property available_drivers : (-> Set(String))?

      def initialize(@runner : Runner,
                     @config_provider : (String -> JSON::Any)? = nil,
                     @available_drivers : (-> Set(String))? = nil)
      end

      # enable/activate 预检：校验配置与宿主 driver。任一项不满足即抛 LifecycleError，
      # 阻止指针切换与激活（§3.1 enable：失败不激活）。
      def preflight_enable!(plugin : LoadedPlugin) : JSON::Any
        config = config_for(plugin.id)
        validate_config_against_schema!(plugin.manifest, config)
        if driver_source = @available_drivers
          available = driver_source.call
          missing = plugin.manifest.capabilities_list.reject { |cap| available.includes?(cap) }
          unless missing.empty?
            raise LifecycleError.new("driver_missing",
              "plugin #{plugin.id} requires unavailable host driver(s): #{missing.join(", ")}")
          end
        end
        config
      end

      # 显式执行生命周期动作。approved_capabilities 默认空集（fail-closed）：
      # 未经宿主批准的 capability 一律在 Runner#dispatch_capability 拒绝，避免
      # 未启用/未审查包在 install/upgrade 节点调用宿主 driver。
      def execute(plugin : LoadedPlugin, action : String,
                  payload : JSON::Any = JSON::Any.new({} of String => JSON::Any),
                  idempotency_key : String? = nil,
                  config : JSON::Any? = nil,
                  approved_capabilities : Array(String) = [] of String) : CallOutcome
        unless LIFECYCLE_ACTIONS.includes?(action)
          raise LifecycleError.new("invalid_lifecycle_action",
            "action '#{action}' is not a lifecycle action (#{LIFECYCLE_ACTIONS.join(", ")})")
        end
        unless plugin.manifest.declares_action?(action)
          return CallOutcome.success(
            JSON::Any.new({"skipped" => JSON::Any.new(true), "action" => JSON::Any.new(action)}),
            0_i64)
        end
        resolved_config = config || config_for(plugin.id)
        context = JSON::Any.new({
          "lifecycle" => JSON::Any.new(true),
          "plugin_id" => JSON::Any.new(plugin.id),
          "version"   => JSON::Any.new(plugin.manifest.version),
          "action"    => JSON::Any.new(action),
        })
        request = Protocol::Request.new(
          request_id: "lc-#{action}-#{Random::Secure.hex(6)}",
          plugin_id: plugin.id,
          action: action,
          context: context,
          payload: payload,
          config: resolved_config,
          idempotency_key: idempotency_key,
        )
        @runner.call(plugin, request, approved_capabilities: approved_capabilities)
      end

      private def config_for(plugin_id : String) : JSON::Any
        provider = @config_provider
        return JSON::Any.new({} of String => JSON::Any) unless provider
        provider.call(plugin_id)
      rescue ex : ::Exception
        raise LifecycleError.new("config_load_failed",
          "failed to load config for plugin #{plugin_id}: #{ex.message}")
      end

      # manifest.config_schema 基础校验（§12.6 格式：顶层字段 → {type, required}）：
      # 验证必填字段存在与 JSON 原语类型匹配，缺项、类型不符或未知类型名即拒绝激活。
      private def validate_config_against_schema!(manifest : Manifest, config : JSON::Any) : Nil
        schema = manifest.config_schema
        return unless schema
        schema_hash = schema.as_h?
        return unless schema_hash
        cfg_hash = config.as_h?
        unless cfg_hash
          raise LifecycleError.new("invalid_config",
            "plugin #{manifest.id} config must be a JSON object")
        end
        schema_hash.each do |field, spec|
          spec_hash = spec.as_h?
          next unless spec_hash
          required = spec_hash["required"]?.try(&.as_bool?) == true
          value = cfg_hash[field]?
          if value.nil? || value.raw.nil?
            if required
              raise LifecycleError.new("invalid_config",
                "plugin #{manifest.id} config missing required field '#{field}'")
            end
            next
          end
          if expected_type = spec_hash["type"]?.try(&.as_s?)
            unless matches_schema_type?(value, expected_type)
              raise LifecycleError.new("invalid_config",
                "plugin #{manifest.id} config field '#{field}' must be #{expected_type}")
            end
          end
        end
      end

      private def matches_schema_type?(value : JSON::Any, expected : String) : Bool
        raw = value.raw
        case expected
        when "string"  then raw.is_a?(String)
        when "integer" then raw.is_a?(Int64)
        when "number"  then raw.is_a?(Int64) || raw.is_a?(Float64)
        when "boolean" then raw.is_a?(Bool)
        when "object"  then raw.is_a?(Hash)
        when "array"   then raw.is_a?(Array)
        else                false
        end
      end
    end
  end
end
