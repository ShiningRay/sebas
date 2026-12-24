# frozen_string_literal: true

require "../../providers/stream"
require "../../sessions/compaction/token_trigger"

module Sebas
  module Platform
    module CLI
      # 进程内 usage 校准样本表（M11.6-WP3 #982，契约 compaction-token-trigger.md §4.4）。
      #
      # 按会话键存最近一次有效首轮样本（`TokenTrigger::Calibration{model, ratio}`），
      # 不落库、重启即空；无效首轮不更新（保留此前有效样本）。配对条件：
      # round == 1、边界估算 > 0、成功模型 == agent 当前主模型、
      # `Usage#total_input_tokens` 已回报；ratio = actual / estimate 夹取到 [0.5, 4.0]。
      module UsageCalibration
        MIN_RATIO = 0.5
        MAX_RATIO = 4.0

        class Samples
          def initialize
            @samples = Hash(String, ::Sebas::Sessions::Compaction::TokenTrigger::Calibration).new
          end

          # 取本会话可用样本：样本 model 与 agent 当前主模型不一致按无样本处理。
          def get(session_key : String,
                  agent_model : String) : ::Sebas::Sessions::Compaction::TokenTrigger::Calibration?
            sample = @samples[session_key]?
            return unless sample
            sample.model == agent_model ? sample : nil
          end

          # 首轮 usage 到达时配对；无效情形不更新样本表（最近一次有效样本覆盖）。
          def record(session_key : String, round : Int32, model : String,
                     usage : ::Sebas::Providers::Usage, estimate : Int64,
                     agent_model : String) : ::Sebas::Sessions::Compaction::TokenTrigger::Calibration?
            return unless round == 1
            return if estimate <= 0
            return unless model == agent_model
            actual = usage.total_input_tokens
            return unless actual
            ratio = actual.to_f64 / estimate.to_f64
            ratio = MIN_RATIO if ratio < MIN_RATIO
            ratio = MAX_RATIO if ratio > MAX_RATIO
            sample = ::Sebas::Sessions::Compaction::TokenTrigger::Calibration.new(model, ratio)
            @samples[session_key] = sample
            sample
          end
        end
      end
    end
  end
end
