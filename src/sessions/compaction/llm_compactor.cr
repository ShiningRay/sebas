require "json"
require "../../log"
require "../../providers/providers"
require "./compactor"
require "./token_estimate"

# LLM 摘要压缩器（M7 生产压缩器，M7.9-WP1 #424）：
# `SessionCompactor` 首个生产实现——把会话转写交给绑定 agent 的 Provider
# 生成结构化摘要，替掉 `CompactionTailCompactor` 的尾部拼接占位。
#
# 契约（#424）：
# - 输入 = 会话转写（`Array(String)`）；输出 = `CompactionResult`（summary /
#   summary_tokens / dropped_count）；
# - 落库由调用方（`CompactionRunner#run` 的 commit 回调）唯一提交，本类不写
#   store；失败抛异常由 runner 跳过 `compact.after`（§12.11）；
# - 模型调用走**该 agent 绑定**的 Provider 实例（autobot A5 教训：不得与用户
#   turn 共用全局单 provider）——构造注入 `Proc(String, Provider)` 按 agent 取；
# - token 估算用保守启发式（CJK 按 1、其余 4 字符≈1，与 `IdleSealer` 同口径），
#   与 provider tokenizer 解耦；
# - 超长输入先按字符预算截断尾（保留最近内容），并计入日志，不做二次 LLM 调用。
module Sebas
  module Sessions
    module Compaction
      class LLMCompactor < SessionCompactor
        Log = ::Sebas::Log.for("sessions.compaction.llm")

        # 摘要提示词（结构化四段：关键事实 / 决策 / 待办 / 未决问题）。
        # 版本号随提示词变更递增，便于审计与回溯（摘要本身不落版本字段）。
        PROMPT_VERSION = 1

        SYSTEM_PROMPT = <<-TEXT
          你是会话压缩器。请把给定的会话转写压缩成一份结构化摘要，供后续对话继续使用。
          只输出摘要正文，不要寒暄、不要解释、不要重复原文。按下面四段组织，每段简短：

          关键事实：对话中已确立的事实、结论与数据。
          决策：已做出的决定及其理由。
          待办：已承诺但尚未完成的事项。
          未决问题：仍未解决、需要后续澄清的问题。

          保持中文原貌；不确定的细节不要编造。若某段为空，写「无」。
          TEXT

        # 单次送入模型的转写字符上限（保守 48000 字符 ≈ 12000 token，
        # 覆盖主流 32k 上下文窗口的一半，留出摘要输出余量）。
        DEFAULT_INPUT_LIMIT = 48_000

        # 摘要 token 目标（写进提示词，指导模型控制长度）
        DEFAULT_SUMMARY_TOKENS = 600

        # 摘要落库前的硬截断（避免异常长输出撑爆转写行）
        MAX_SUMMARY_CHARS = 8_000

        getter input_limit : Int32
        getter summary_tokens_hint : Int32

        # provider_for：按 agent_id 取该 agent 绑定的 Provider 实例。
        # session_key 五段键第二段即 agent；解析不出时退回 "main"。
        def initialize(@provider_for : String -> ::Sebas::Providers::Provider,
                       @input_limit : Int32 = DEFAULT_INPUT_LIMIT,
                       @summary_tokens_hint : Int32 = DEFAULT_SUMMARY_TOKENS)
        end

        def compact(session_key : String, transcript : Array(String)) : CompactionResult
          return empty_result if transcript.empty?

          text = transcript_text(transcript)
          provider = @provider_for.call(agent_of(session_key))
          completion = provider.complete([
            ::Sebas::Providers::Message.new("system", SYSTEM_PROMPT),
            ::Sebas::Providers::Message.new("user", prompt_body(text, transcript.size)),
          ])
          unless completion.ok?
            # 失败上抛：runner 不触发 compact.after，归档流程按 §12.11 继续
            raise CompactionError.new("provider failed: #{completion.error}")
          end

          summary = normalize_summary(completion.text)
          raise CompactionError.new("provider returned empty summary") if summary.empty?

          result = CompactionResult.new(summary, LLMCompactor.estimate_tokens(summary), transcript.size)
          input_entries = transcript.size
          input_chars = transcript.sum(&.size)
          fields = "model=#{provider.model} input_entries=#{input_entries} " \
                   "input_chars=#{input_chars} summary_tokens=#{result.summary_tokens}"
          Log.info { "compaction summary complete: #{fields}" }
          result
        end

        # token 启发式（与 IdleSealer 同口径，便于口径对齐与 spec 复用）：
        # CJK（ord ≥ 0x2E80）按 1 token，其余按 4 字符 ≈ 1 token。
        def self.estimate_tokens(text : String) : Int32
          TokenEstimate.estimate(text).to_i32
        end

        def self.estimate_tokens(texts : Array(String)) : Int32
          TokenEstimate.estimate(texts).to_i32
        end

        # 会话键第二段即 agent；不合法键退回 "main"（与 Gateway 各处口径一致）。
        def self.agent_of(session_key : String) : String
          name = session_key.split(":")[1]?
          name && !name.empty? ? name : "main"
        end

        private def agent_of(session_key : String) : String
          LLMCompactor.agent_of(session_key)
        end

        # 转写拼接：按条序号标注，超限从尾部保留（丢最老的，符合「近期更重要」）。
        private def transcript_text(transcript : Array(String)) : String
          builder = String::Builder.new
          total = transcript.sum(&.size)
          start = 0
          if total > @input_limit
            kept = 0
            cursor = transcript.size - 1
            while cursor >= 0 && kept + transcript[cursor].size <= @input_limit
              kept += transcript[cursor].size
              cursor -= 1
            end
            start = (cursor + 1).clamp(0, transcript.size - 1)
            Log.info { "compaction input truncated: #{total} chars → tail from entry #{start + 1}/#{transcript.size}" }
          end
          (start...transcript.size).each do |position|
            builder << "## " << (position + 1) << "\n" << transcript[position] << "\n\n"
          end
          builder.to_s
        end

        private def prompt_body(text : String, count : Int32) : String
          String.build do |io|
            io << "会话共 " << count << " 条转写，以下为内容（序号即原顺序）：\n\n"
            io << text
            io << "\n请输出不超过约 " << @summary_tokens_hint << " token 的摘要。"
          end
        end

        # 归一：剥掉模型偶尔附带的三引号/代码围栏，压掉行尾空白与首尾空行，
        # 再按 MAX_SUMMARY_CHARS 硬截断。
        private def normalize_summary(raw : String) : String
          text = raw.strip
          text = text.lchop("```").strip if text.starts_with?("```")
          text = text.rchop("```").strip if text.ends_with?("```")
          text = text.lines.map(&.rstrip).join('\n').strip
          text.size > MAX_SUMMARY_CHARS ? text[0, MAX_SUMMARY_CHARS] : text
        end

        private def empty_result : CompactionResult
          CompactionResult.new("", 0, 0)
        end
      end

      # 压缩链路错误（provider 失败 / 空摘要）；runner 视为「压缩失败」，
      # 跳过 compact.after 并让归档继续（§12.11）。
      class CompactionError < ::Exception
      end
    end
  end
end
