require "json"

# Provider 错误文本的受控摘要（模型不存在等可诊断场景）。
#
# 设计约束（docs/design/spec/04-architecture.md §4.2.1 可观测性）：
# 最终错误保留逐候选失败摘要，**不记录凭据或响应正文**。因此这里只在内存里
# 解析一次响应体，用于判断错误类别与提取服务端给出的候选模型 id；写进
# Completion.error / 日志 / 用户消息的只有受控摘要（HTTP 状态、配置模型、
# 通过白名单校验的模型 id），绝不回显原始响应正文。
module Sebas
  module Providers
    module ErrorText
      # Completion.error 中的机器可识别前缀；Runtime 据此生成中文用户提示。
      MODEL_UNAVAILABLE_MARKER = "model unavailable:"
      # 用户可见提示的固定前缀（turn_status / e2e_harness 据此识别 provider 失败轮）。
      USER_PREFIX = "模型不可用："

      # 上游端点把「模型请求了本会话未提供的工具」作为普通文本返回时的前缀。
      TOOL_UNAVAILABLE_PREFIX = "工具调用不可用："

      MAX_SUGGESTIONS       =  5
      MAX_SUGGESTION_LENGTH = 80

      # 模型尝试调用会话外工具时，部分中转/聚合端点（如 free-first 分组）返回的
      # 普通文本。不是 Sebas 的报错，也不是最终回答；Runtime 在把它交给用户前拦下。
      TOOL_UNAVAILABLE_PATTERNS = [
        /\A\s*\(?\s*The model (?:asked for|requested) a tool this session (?:doesn't|does not) have\.?\s*\)?\s*\z/i,
      ] of Regex

      # 仅用于启发式判断的模型不存在表述（4xx 且无结构化 code 时兜底）。
      # 5xx 不参与启发式，避免把服务端故障误报成模型配置错误。
      MODEL_MISSING_PATTERNS = [
        /knows no model/i,
        /\bmodel_not_found\b/i,
        /\b(?:no such|unknown|invalid|unsupported|unrecognized|missing)\s+(?:model|model[_ ]id)\b/i,
        /\bmodel\b[^.;\n]{0,80}?\b(?:does not exist|doesn't exist|not found|not available|not exist|is not supported|isn't supported|is unavailable)\b/i,
        /\b(?:does not exist|not found|unknown|invalid|unsupported)\b[^.;\n]{0,30}?\bmodel\b/i,
        /模型[^。\n]{0,20}?(?:不存在|未找到|不可用|无效|不支持)/,
      ] of Regex

      # 从响应体提取出的结构化字段（只用于分类与候选提取，不外露原文）。
      record Detail, message : String?, code : String?, type : String?

      # HttpProvider 的错误文本：模型不存在时给出受控摘要，其他错误保持既有
      # `provider HTTP <status>`（不新增响应正文暴露）。
      def self.http_error_message(status : Int32, body : String, model : String) : String
        detail = extract(body)
        return "provider HTTP #{status}" unless model_missing?(status, detail)
        suggestions = suggestions_from(detail.message, model)
        marker = "#{MODEL_UNAVAILABLE_MARKER} \"#{model}\" (HTTP #{status})"
        suggestions.empty? ? marker : "#{marker}; available: #{suggestions.join(", ")}"
      end

      # 用户可见中文提示；仅当 error 含 model-unavailable 标记时返回，否则 nil。
      # agent_id 来自 session_key（agent:<id>:...），用于指出要改的配置项。
      def self.user_reply(error : String, agent_id : String) : String?
        match = error.match(/model unavailable: "([^"]*)" \(HTTP (\d+)\)(?:; available: ([^\n|]*))?/)
        return unless match
        model = match[1]
        status = match[2]
        suggestions = (match[3]? || "").split(", ").map(&.strip).reject(&.empty?)
        config_key = agent_id.empty? ? "该 agent 的 model" : "agents.#{agent_id}.model"
        lines = [
          "#{USER_PREFIX}当前模型 \"#{model}\" 在服务端不存在或不可用（HTTP #{status}）。",
          "请把配置中的 #{config_key} 改成服务端提供的模型后重试（保存后自动生效）。",
        ]
        if suggestions.empty?
          lines << "服务端未返回候选模型；可通过服务端的 /v1/models 查看可用模型。"
        else
          lines << "服务端提示可用模型：#{suggestions.join("、")}"
        end
        lines.join("\n")
      end

      # 该文本是否为 model-unavailable 的用户提示（turn_status / e2e 失败轮识别）。
      def self.model_unavailable_reply?(text : String) : Bool
        text.starts_with?(USER_PREFIX)
      end

      # 上游返回的“模型请求了会话外工具”文本：在 Runtime 里转为失败终答，不再
      # 当普通回答透传（否则 turn 会被记成 success，用户只看到一句英文）。
      def self.tool_unavailable_content?(text : String) : Bool
        TOOL_UNAVAILABLE_PATTERNS.any? { |pattern| text.matches?(pattern) }
      end

      # 用户可见中文提示（turn_status / e2e_harness 据此识别 provider 失败轮）。
      def self.tool_unavailable_reply : String
        [
          "#{TOOL_UNAVAILABLE_PREFIX}模型尝试调用本会话未提供的工具，本次操作没有执行。",
          "本会话只能使用系统提示中列出的工具（默认没有 bash/shell；如需执行本地命令，" \
          "请在配置中启用 command.exec 并加入 tools.allow，调用仍需人工审批）。",
          "发送 /new 可封存当前话题并开启新话题后重试。",
        ].join("\n")
      end

      # 工具调用失败时回注给模型的纠正提示。上游已把原生 tool call 丢弃，
      # 只留下 tool_unavailable_content? 的文本；Runtime 把它作为 assistant
      # 消息保留，再追加这条 user 消息，让模型用受支持的协议或直接回答。
      def self.tool_unavailable_feedback : String
        "Tool call not executed: the tool you tried is not available in this session. " \
        "Use only the tools listed in the system prompt with the fenced JSON protocol, " \
        "or answer without a tool call."
      end

      def self.tool_unavailable_reply?(text : String) : Bool
        text.starts_with?(TOOL_UNAVAILABLE_PREFIX)
      end

      # provider 失败终答的统一识别（Runtime#turn_status 与 e2e_harness 共用；
      # 新的失败形态只改这里，避免两处口径漂移）。
      def self.provider_failure_reply?(text : String) : Bool
        text.starts_with?("(provider error") || model_unavailable_reply?(text) || tool_unavailable_reply?(text)
      end

      # 解析响应体中的 error.message / code / type；解析失败时把原文仅用于模式
      # 匹配（message 字段），调用方不得把它写进输出。非 JSON 的纯文本同样只用于
      # 匹配，避免响应正文外泄。
      def self.extract(body : String) : Detail
        raw = body.strip
        return Detail.new(nil, nil, nil) if raw.empty?
        parsed = JSON.parse(raw)
        message = nil
        code = nil
        type = nil
        if hash = parsed.as_h?
          if error = hash["error"]?
            if err_text = error.as_s?
              message = err_text
            elsif err_hash = error.as_h?
              message = scalar(err_hash["message"]?) || scalar(err_hash["msg"]?)
              code = scalar(err_hash["code"]?)
              type = scalar(err_hash["type"]?)
            end
          end
          if message.nil?
            message = scalar(hash["message"]?)
            code ||= scalar(hash["code"]?)
            top_type = scalar(hash["type"]?)
            type ||= top_type if top_type && top_type != "error"
          end
        end
        Detail.new(message, code, type)
      rescue JSON::ParseException
        # 非 JSON 响应（部分网关直接回纯文本）；只用于匹配，不原样外泄。
        Detail.new(raw, nil, nil)
      end

      # 分类：结构化 code/type 优先；无结构化标记时仅对 400/404/422 做文本启发式。
      def self.model_missing?(status : Int32, detail : Detail) : Bool
        code = detail.code.to_s.downcase
        type = detail.type.to_s.downcase
        message = detail.message.to_s
        return true if code.matches?(/\A(?:model_not_found|model_not_exist|model_not_exists|invalid_model|unknown_model|model_unavailable|unsupported_model)\z/)
        return true if type == "model_not_found"
        return true if type == "not_found_error" && message.downcase.includes?("model")
        return false unless status.in?(400, 404, 422)
        MODEL_MISSING_PATTERNS.any? { |pattern| message.matches?(pattern) }
      end

      # 从 "did you mean ...?" 中提取候选模型 id；只保留安全字符集与合理长度，
      # 去重并排除当前模型。解析不到时返回空数组。
      def self.suggestions_from(message : String?, model : String) : Array(String)
        text = message.to_s
        match = text.match(/did you mean(?:\s+one of(?:\s+these)?)?[:\s]+([^?]+)\?/i)
        return [] of String unless match
        candidates = match[1].split(/,\s*|\s+or\s+/).map do |token|
          token.strip.gsub(/\A[`"' ]+/, "").gsub(/[`"'.,;]+\z/, "").strip
        end
        candidates.select! do |token|
          token.size <= MAX_SUGGESTION_LENGTH &&
            token.matches?(/\A[A-Za-z0-9][A-Za-z0-9._:\/@+\-]*\z/) &&
            token.downcase != model.downcase
        end
        candidates.uniq.first(MAX_SUGGESTIONS)
      end

      private def self.scalar(value : JSON::Any?) : String?
        return unless value
        return value.as_s if value.as_s?
        return value.raw.to_s if value.as_i64? || value.as_bool?
        nil
      end
    end
  end
end
