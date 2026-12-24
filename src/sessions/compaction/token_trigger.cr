# frozen_string_literal: true

require "../../providers/providers"
require "../../platform/store/topic_segment_store"
require "./settings"
require "./token_estimate"

# turn 边界 token 触发判定（M11.6-WP2 #981，契约 compaction-token-trigger.md §4.2）。
#
# 纯函数：输入会话 kind、本 turn 首轮消息、open 段与原文行、解析后的 token 配置、
# 校准样本；输出封口锚点与待摘要原文，或不触发。四个条件全部满足才触发：
# 1. 会话 kind 不是 fork_child，且存在 open 段；
# 2. token.enabled 为真；
# 3. 校准后估算 ≥ 阈值：calibrated = estimate × ratio_sample，无样本时 ratio_sample = 1；
# 4. open 段至少两条原文，且可封部分（末条之前的全部 open 段原文）估算 ≥ min_tokens。
#
# 锚点取 open 段倒数第二条原文的 id；末条（触发本 turn 的消息）不进摘要，由封口事务
# 紧接开下一段承接（契约 §4.3）。每 turn 边界至多触发一次由调用方保证（封口后不重判）。
module Sebas
  module Sessions
    module Compaction
      module TokenTrigger
        extend self

        # 校准样本（WP3 #982 提供样本表；本包按无样本判定）：样本带 model，
        # 与 agent 当前主模型不一致即按无样本处理（契约 §4.4）。
        record Calibration, model : String, ratio : Float64

        # 判定结果：anchor = open 段倒数第二条原文 id；transcript = [open.first, anchor]
        # 的原文 content（id 升序）。
        record Decision,
          anchor : Int64,
          transcript : Array(String),
          estimate : Int64,
          calibrated : Float64,
          threshold : Int32,
          min_tokens : Int32

        def evaluate(kind : String,
                     messages : Array(::Sebas::Providers::Message),
                     open : ::Sebas::Platform::Store::TopicSegment?,
                     open_rows : Array(::Sebas::Platform::Store::TranscriptRow),
                     settings : Settings::Resolved,
                     calibration : Calibration? = nil,
                     agent_model : String? = nil) : Decision?
          return if kind == ::Sebas::Platform::Store::TOPIC_SEGMENT_SKIP_KIND
          return unless open
          return unless settings.token_enabled

          rows = open_rows.select { |row| row.id >= open.first_transcript_id }
          rows.sort_by!(&.id)
          return if rows.size < 2

          estimate = TokenEstimate.estimate_messages(messages)
          calibrated = estimate * ratio_for(calibration, agent_model)
          threshold = settings.token_threshold_tokens
          return if calibrated < threshold

          sealable = rows[0...-1]
          return if TokenEstimate.estimate(sealable.map(&.content)) < settings.min_tokens

          anchor = rows[-2].id
          transcript = sealable.map(&.content)
          Decision.new(anchor, transcript, estimate, calibrated, threshold, settings.min_tokens)
        end

        # 封口后的前缀是否仍不低于阈值（E7：只记 warn，不再触发第二次）。
        def over_threshold?(messages : Array(::Sebas::Providers::Message),
                            settings : Settings::Resolved,
                            calibration : Calibration? = nil,
                            agent_model : String? = nil) : Bool
          return false unless settings.token_enabled
          estimate = TokenEstimate.estimate_messages(messages)
          estimate * ratio_for(calibration, agent_model) >= settings.token_threshold_tokens
        end

        def ratio_for(calibration : Calibration?, agent_model : String?) : Float64
          return 1.0 unless calibration
          return 1.0 unless agent_model && calibration.model == agent_model
          calibration.ratio
        end
      end
    end
  end
end
