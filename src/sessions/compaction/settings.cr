# frozen_string_literal: true

require "../../platform/config/schema"
require "../../platform/config/duration"

# 话题段压缩配置解析（M4x-TopicSeg-WP2 #540，契约 §7.1/§7.2）：逐字段继承链
# 内置默认 → gateway.compaction → agents.<id>.compaction。schema 字段可空，
# 未写的字段回退上一级；idle_after 解析失败视为未设置（loader 已校验，
# 运行期不抛——热更新的配置在装载前已被 validate 拦截）。
module Sebas
  module Sessions
    module Compaction
      module Settings
        DEFAULT_ENABLED         = true
        DEFAULT_IDLE_AFTER      = 30.minutes
        DEFAULT_MIN_TOKENS      = 2000
        DEFAULT_PREFIX_SEGMENTS =    3
        # M11.6-WP1 #980（契约 §4.6）：动态封口阈值默认值
        DEFAULT_TOKEN_ENABLED        = true
        DEFAULT_TOKEN_RATIO          =   0.8
        DEFAULT_TOKEN_CONTEXT_WINDOW = 32000

        record Resolved,
          enabled : Bool,
          idle_after : ::Time::Span,
          min_tokens : Int32,
          prefix_segments : Int32,
          token_enabled : Bool,
          token_ratio : Float64,
          token_context_window : Int32,
          token_threshold_tokens : Int32 do
          def token_threshold : Int32
            token_threshold_tokens
          end

          def token : TokenSettings
            TokenSettings.new(token_enabled, token_ratio, token_context_window, token_threshold_tokens)
          end
        end

        record TokenSettings,
          enabled : Bool,
          ratio : Float64,
          context_window : Int32,
          threshold_tokens : Int32

        def self.resolve(config : ::Sebas::Platform::Config::Config, agent_id : String) : Resolved
          agent_compaction = config.agents[agent_id]?.try(&.compaction)
          gateway_compaction = config.gateway.compaction
          agent_idle = agent_compaction.try(&.idle)
          gateway_idle = gateway_compaction.try(&.idle)

          # Bool 的 false 是 falsy，不能用 `||` 链回退——必须按 nil 判
          enabled = agent_idle.try(&.enabled)
          enabled = gateway_idle.try(&.enabled) if enabled.nil?
          enabled = DEFAULT_ENABLED if enabled.nil?
          idle_after = parse_idle(agent_idle.try(&.idle_after)) ||
                       parse_idle(gateway_idle.try(&.idle_after)) ||
                       DEFAULT_IDLE_AFTER
          min_tokens = agent_idle.try(&.min_tokens) || gateway_idle.try(&.min_tokens) || DEFAULT_MIN_TOKENS
          prefix_segments = agent_compaction.try(&.prefix_segments) ||
                            gateway_compaction.try(&.prefix_segments) ||
                            DEFAULT_PREFIX_SEGMENTS

          # 动态封口 token 配置（M11.6-WP1 #980）：
          # 内置默认 → gateway.compaction.token → models.<agent.model> → agent。
          gateway_token = gateway_compaction.try(&.token)
          agent_token = agent_compaction.try(&.token)
          token = resolve_token(config, agent_id, gateway_token, agent_token)

          Resolved.new(enabled, idle_after, min_tokens, prefix_segments,
            token.enabled, token.ratio, token.context_window, token.threshold_tokens)
        end

        private def self.resolve_token(config : ::Sebas::Platform::Config::Config,
                                       agent_id : String,
                                       gateway_token : ::Sebas::Platform::Config::CompactionTokenConfig?,
                                       agent_token : ::Sebas::Platform::Config::CompactionTokenConfig?) : TokenSettings
          model_token = resolve_model_token(config, agent_id, gateway_token)
          enabled = resolve_token_enabled(agent_token, gateway_token)
          ratio = resolve_token_ratio(agent_token, gateway_token)
          window = resolve_token_window(agent_token, gateway_token, model_token)
          threshold = resolve_token_threshold(agent_token, gateway_token, model_token, window, ratio)
          TokenSettings.new(enabled, ratio, window, threshold)
        end

        private def self.resolve_model_token(config : ::Sebas::Platform::Config::Config,
                                             agent_id : String,
                                             gateway_token : ::Sebas::Platform::Config::CompactionTokenConfig?)
          models = gateway_token.try(&.models)
          return unless models
          model = config.agents[agent_id]?.try(&.model)
          return unless model
          models[model]?
        end

        private def self.resolve_token_enabled(agent_token : ::Sebas::Platform::Config::CompactionTokenConfig?,
                                               gateway_token : ::Sebas::Platform::Config::CompactionTokenConfig?) : Bool
          enabled = agent_token.try(&.enabled)
          enabled = gateway_token.try(&.enabled) if enabled.nil?
          enabled.nil? ? DEFAULT_TOKEN_ENABLED : enabled
        end

        private def self.resolve_token_ratio(agent_token : ::Sebas::Platform::Config::CompactionTokenConfig?,
                                             gateway_token : ::Sebas::Platform::Config::CompactionTokenConfig?) : Float64
          raw = agent_token.try(&.ratio)
          raw = gateway_token.try(&.ratio) if raw.nil?
          case raw
          when Int64   then raw.to_f64
          when Float64 then raw
          else              DEFAULT_TOKEN_RATIO
          end
        end

        private def self.resolve_token_window(agent_token : ::Sebas::Platform::Config::CompactionTokenConfig?,
                                              gateway_token : ::Sebas::Platform::Config::CompactionTokenConfig?,
                                              model_token : ::Sebas::Platform::Config::CompactionTokenModelConfig?) : Int32
          window = agent_token.try(&.context_window)
          window = model_token.try(&.context_window) if window.nil?
          window = gateway_token.try(&.context_window) if window.nil?
          window.nil? ? DEFAULT_TOKEN_CONTEXT_WINDOW : window
        end

        private def self.resolve_token_threshold(agent_token : ::Sebas::Platform::Config::CompactionTokenConfig?,
                                                 gateway_token : ::Sebas::Platform::Config::CompactionTokenConfig?,
                                                 model_token : ::Sebas::Platform::Config::CompactionTokenModelConfig?,
                                                 window : Int32, ratio : Float64) : Int32
          explicit = agent_token.try(&.threshold_tokens)
          explicit = model_token.try(&.threshold_tokens) if explicit.nil?
          explicit = gateway_token.try(&.threshold_tokens) if explicit.nil?
          explicit || (window * ratio).floor.to_i32
        end

        private def self.parse_idle(raw : String?) : ::Time::Span?
          return if raw.nil?
          ::Sebas::Platform::Config::Duration.parse(raw)
        end
      end
    end
  end
end
