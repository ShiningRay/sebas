require "./providers"
require "./stream"

# HttpProvider 真 SSE 流式路径（M7.5-WP1 #451，契约 tui-runtime-metrics.md §6.3/§6.4/§6.5）：
# 与非流式 complete 同文件族分离，避免 providers.cr 越过 400 行体量闸；两者共享
# 传输守卫、端点端口与 Anthropic 消息归一（private 方法在同一类型内跨文件可见）。
module Sebas
  module Providers
    class HttpProvider < Provider
      # §6.2：流式入口。首文本时间由本层记录（§4.2），usage 归一化后才算权威值。
      def stream(messages : Array(Message), &block : StreamEvent -> Nil) : Nil
        case @spec.format
        when "openai"
          stream_openai(messages, block)
        when "anthropic"
          stream_anthropic(messages, block)
        else
          block.call(StreamFailed.new(
            code: "provider_unsupported_format",
            message: "provider format '#{@spec.format}' not implemented yet (M1)",
            first_text_at: nil,
          ))
        end
      end

      # OpenAI-compatible SSE（§6.3）：stream=true + stream_options.include_usage。
      # 最终 usage chunk 的 choices 可能为空——只能由 [DONE] 结束，不能因空 choices 提前收尾。
      private def stream_openai(messages : Array(Message), block : StreamEvent -> Nil) : Nil
        base = @client_base || @spec.base_url
        uri = URI.parse(base)
        if error = transport_guard(uri)
          return block.call(StreamFailed.new(code: "provider_config", message: error, first_text_at: nil))
        end
        host = uri.host
        return block.call(StreamFailed.new(code: "provider_config", message: "provider base_url missing host", first_text_at: nil)) if host.nil?
        path = uri.path.rstrip('/') + "/chat/completions"
        body = {
          model:          @model,
          messages:       messages.map { |message| {role: message.role, content: message.content} },
          stream:         true,
          stream_options: {include_usage: true},
        }.to_json
        headers = HTTP::Headers{
          "Authorization" => "Bearer #{@api_key}",
          "Content-Type"  => "application/json",
          "Accept"        => "text/event-stream",
        }
        perform_stream(host, uri, path, headers, body, block) do |payload, state|
          if error_payload = JsonField.get(payload, "error")
            state.fail!("provider_stream_error", stream_error_message(error_payload))
            next
          end
          if usage_payload = JsonField.get(payload, "usage")
            state.usage = Usage.from_openai(usage_payload)
          end
          choices = JsonField.get(payload, "choices").try(&.as_a?) || [] of ::JSON::Any
          choices.each do |choice|
            delta = JsonField.get(choice, "delta")
            next unless delta
            text = JsonField.get(delta, "content").try(&.as_s?)
            next if text.nil? || text.empty?
            state.text!(text, block)
          end
        end
      end

      # Anthropic Messages 流式（§6.4）：message_start 给初始 usage，
      # content_block_delta.text_delta 记首文本，message_delta 更新输出，message_stop 结束。
      private def stream_anthropic(messages : Array(Message), block : StreamEvent -> Nil) : Nil
        uri = URI.parse(@spec.base_url)
        if error = transport_guard(uri)
          return block.call(StreamFailed.new(code: "provider_config", message: error, first_text_at: nil))
        end
        host = uri.host
        return block.call(StreamFailed.new(code: "provider_config", message: "provider base_url missing host", first_text_at: nil)) if host.nil?
        system_text, turns = normalize_anthropic_messages(messages)
        turns.unshift({role: "user", content: "(continue)"}) if turns.empty? || turns.first[:role] == "assistant"
        body = {model: @model, max_tokens: 4096, messages: turns, stream: true}
        body = body.merge({system: system_text}) unless system_text.empty?
        headers = HTTP::Headers{
          "x-api-key"         => @api_key,
          "anthropic-version" => "2023-06-01",
          "Content-Type"      => "application/json",
          "Accept"            => "text/event-stream",
        }
        path = uri.path.rstrip('/') + "/messages"
        perform_stream(host, uri, path, headers, body.to_json, block) do |payload, state|
          handle_anthropic_event(payload, state, block)
        end
      end

      # 单事件分派（复杂度拆解）：各分支只做一件事，语义见 §6.4。
      private def handle_anthropic_event(payload : ::JSON::Any, state : StreamState,
                                         block : StreamEvent -> Nil) : Nil
        case JsonField.get(payload, "type").try(&.as_s?)
        when "message_start"
          usage_payload = JsonField.get(JsonField.get(payload, "message"), "usage")
          state.usage = Usage.from_anthropic(usage_payload) if usage_payload
        when "content_block_delta"
          emit_anthropic_text(payload, state, block)
        when "message_delta"
          apply_anthropic_output_usage(payload, state)
        when "message_stop"
          state.done!
        when "error"
          fail_anthropic_stream(payload, state)
        when "ping"
          # 保活帧：不计 TTFT（§4.2 role-only/keepalive 排除）
        end
      end

      private def emit_anthropic_text(payload : ::JSON::Any, state : StreamState,
                                      block : StreamEvent -> Nil) : Nil
        delta = JsonField.get(payload, "delta")
        return unless delta
        return unless JsonField.get(delta, "type").try(&.as_s?) == "text_delta"
        text = JsonField.get(delta, "text").try(&.as_s?)
        return if text.nil? || text.empty?
        state.text!(text, block)
      end

      private def apply_anthropic_output_usage(payload : ::JSON::Any, state : StreamState) : Nil
        usage_payload = JsonField.get(payload, "usage")
        return unless usage_payload
        merged = Usage.from_anthropic(usage_payload)
        state.usage = state.usage.try(&.merge(merged)) || merged
      end

      private def fail_anthropic_stream(payload : ::JSON::Any, state : StreamState) : Nil
        error_payload = JsonField.get(payload, "error")
        message = error_payload ? stream_error_message(error_payload) : "anthropic stream error"
        state.fail!("provider_stream_error", message)
      end

      # 错误帧的受控文本：优先 error.message，字符串错误直接使用，其余退回 JSON 原文。
      private def stream_error_message(error_payload : ::JSON::Any) : String
        if hash = error_payload.as_h?
          text = hash["message"]?.try(&.as_s?)
          return text if text && !text.empty?
          return error_payload.to_json
        end
        text = error_payload.as_s?
        return text if text && !text.empty?
        error_payload.to_json
      end

      # 共用传输骨架：连一次、按 SSE data 行喂给解析块，收尾统一转完成/失败事件。
      private def perform_stream(host : String, uri : URI, path : String, headers : HTTP::Headers,
                                 body : String, block : StreamEvent -> Nil,
                                 &parser : ::JSON::Any, StreamState -> Nil) : Nil
        client = HTTP::Client.new(host, endpoint_port(uri), uri.scheme == "https" || uri.port == 443)
        client.connect_timeout = @timeout
        client.read_timeout = @timeout
        state = StreamState.new
        block.call(StreamStarted.new(state.started_at))
        begin
          client.exec("POST", path, headers, body) do |response|
            unless response.success?
              failure = http_error(response)
              state.fail!("provider_http_error", failure.error || "provider HTTP #{response.status_code}",
                retryable: failure.retryable, retry_after: failure.retry_after)
              next
            end
            each_sse_data(response.body_io) do |data|
              next if state.failed?
              if data == "[DONE]"
                state.done!
                next
              end
              begin
                payload = ::JSON.parse(data)
              rescue ex : ::JSON::ParseException
                state.fail!("provider_stream_parse", "provider stream payload is not JSON: #{ex.message}")
                next
              end
              parser.call(payload, state)
            end
          end
        rescue ex : IO::TimeoutError | Socket::Error | IO::Error
          state.fail!("provider_stream_transport", "provider stream failed: #{ex.message}", retryable: true)
        rescue ex : ::Exception
          state.fail!("provider_stream_failed", "provider stream failed: #{ex.message}")
        end
        state.emit(block)
      end

      # SSE 帧：只认 `data:` 行；注释行（`:`）、事件名与空行跳过。
      private def each_sse_data(io : IO, &block : String -> Nil) : Nil
        while line = io.gets
          line = line.chomp
          next if line.empty?
          next if line.starts_with?(":")
          next unless line.starts_with?("data:")
          data = line.lchop("data:").strip
          next if data.empty?
          block.call(data)
        end
      end

      # 一次流式请求的可变状态：时间点与 usage 累积都在这里，避免解析块回传多值。
      private class StreamState
        getter started_at : Time::Instant
        property first_text_at : Time::Instant?
        property usage : Usage?
        property? done : Bool = false
        property? failed : Bool = false
        getter code : String = "provider_stream_truncated"
        getter message : String = "provider stream ended before completion marker"
        getter? retryable : Bool = false
        getter retry_after : Time::Span?

        def initialize
          @started_at = Time.instant
        end

        def text!(text : String, block : StreamEvent -> Nil) : Nil
          at = Time.instant
          @first_text_at ||= at
          block.call(StreamTextDelta.new(text, at))
        end

        def done! : Nil
          @done = true
        end

        def fail!(code : String, message : String, retryable : Bool = false, retry_after : Time::Span? = nil) : Nil
          return if @failed
          @failed = true
          @code = code
          @message = message
          @retryable = retryable
          @retry_after = retry_after
        end

        def emit(block : StreamEvent -> Nil) : Nil
          if @failed
            block.call(StreamFailed.new(
              code: @code, message: @message, first_text_at: @first_text_at,
              retryable: @retryable, retry_after: @retry_after,
            ))
          elsif @done
            block.call(StreamCompleted.new(@usage, @first_text_at))
          else
            block.call(StreamFailed.new(
              code: "provider_stream_truncated",
              message: "provider stream ended before completion marker",
              first_text_at: @first_text_at,
              retryable: true,
            ))
          end
        end
      end
    end
  end
end
