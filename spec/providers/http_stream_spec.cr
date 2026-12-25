# spec-external-ok: 只连接 127.0.0.1 上的 SSE 桩服务，不发外网请求
require "spec"
require "http/server"
require "socket"
require "json"
require "../../src/providers/providers"
require "../../src/providers/resilience"
require "../../src/providers/fake_provider"

module Sebas
  # 未覆写 stream 的 Provider：验证 StreamDefaults 的默认实现（§6.2）。
  class PlainProvider < Providers::Provider
    def complete(messages : Array(Providers::Message)) : Providers::Completion
      Providers::Completion.new("plain reply", nil)
    end
  end

  # SSE 桩服务：按请求 path 回放预设分片并逐片 flush，模拟真实流式响应。
  # 分片内容含 `data:` 行、注释行、事件行与 [DONE] 标记，覆盖 §6.3/§6.4 的解析分支。
  def self.start_sse_server(routes : Hash(String, Array(String))) : {Socket::IPAddress, HTTP::Server}
    server = HTTP::Server.new do |context|
      chunks = routes[context.request.path]? || ["data: [DONE]\n\n"]
      response = context.response
      response.content_type = "text/event-stream"
      response.headers["Cache-Control"] = "no-cache"
      chunks.each do |chunk|
        response.print(chunk)
        response.flush
      end
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    {address, server}
  end

  def self.sse_provider(address : Socket::IPAddress, format : String, path : String, model : String = "test-model") : Providers::HttpProvider
    spec = Providers::Spec.new("sse", "http://127.0.0.1:#{address.port}#{path}", format)
    Providers::HttpProvider.new(spec, model, "test-key")
  end

  def self.collect_stream(provider : Providers::Provider, messages : Array(Providers::Message)) : Array(Providers::StreamEvent)
    events = [] of Providers::StreamEvent
    provider.stream(messages) { |event| events << event }
    events
  end

  describe "Provider SSE 流式（#451 §6）" do
    messages = [Providers::Message.new("user", "hi")]

    describe "OpenAI-compatible" do
      it "首文本时间只取首个非空 delta，usage-only 尾块不提前结束" do
        chunks = [
          "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\n",
          ": keepalive\n\n",
          "data: {\"choices\":[{\"delta\":{\"content\":\"\"}}]}\n\n",
          "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\n",
          "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n\n",
          "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20,\"prompt_tokens_details\":{\"cached_tokens\":40}}}\n\n",
          "data: [DONE]\n\n",
        ]
        address, server = start_sse_server({"/openai/chat/completions" => chunks})
        begin
          events = collect_stream(sse_provider(address, "openai", "/openai"), messages)
          events.first.should be_a(Providers::StreamStarted)
          deltas = events.select(Providers::StreamTextDelta)
          deltas.map(&.text).should eq(["Hel", "lo"])
          completed = events.last
          completed.should be_a(Providers::StreamCompleted)
          completed = completed.as(Providers::StreamCompleted)
          completed.first_text_at.should eq(deltas.first.at)
          completed.first_text_at.should_not eq(events.first.at)
          usage = completed.usage || raise "missing usage"
          usage.input_tokens.should eq(100)
          usage.output_tokens.should eq(20)
          usage.cached_input_tokens.should eq(40)
          usage.total_input_tokens.should eq(100)
          usage.cache_hit_rate.should eq(0.4)
        ensure
          server.close
        end
      end

      it "中间分片 usage:null 不崩溃，最终 usage 与文本正常收尾" do
        chunks = [
          "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}],\"usage\":null}\n\n",
          "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}],\"usage\":null}\n\n",
          "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":3,\"prompt_tokens_details\":null,\"completion_tokens_details\":null}}\n\n",
          "data: [DONE]\n\n",
        ]
        address, server = start_sse_server({"/openai/chat/completions" => chunks})
        begin
          events = collect_stream(sse_provider(address, "openai", "/openai"), messages)
          events.select(Providers::StreamTextDelta).map(&.text).should eq(["Hi"])
          completed = events.last.as(Providers::StreamCompleted)
          usage = completed.usage || raise "missing usage"
          usage.input_tokens.should eq(12)
          usage.output_tokens.should eq(3)
          usage.cached_input_tokens.should be_nil
          usage.thinking_tokens.should be_nil
        ensure
          server.close
        end
      end

      it "error:null 与 delta:null 分片按无错误/无文本忽略" do
        chunks = [
          "data: {\"error\":null,\"usage\":null,\"choices\":[{\"delta\":null},{\"delta\":{\"content\":\"ok\"}}]}\n\n",
          "data: [DONE]\n\n",
        ]
        address, server = start_sse_server({"/openai/chat/completions" => chunks})
        begin
          events = collect_stream(sse_provider(address, "openai", "/openai"), messages)
          events.select(Providers::StreamTextDelta).map(&.text).should eq(["ok"])
          events.last.should be_a(Providers::StreamCompleted)
        ensure
          server.close
        end
      end

      it "字符串 error 帧转为失败事件而不是解析崩溃" do
        chunks = ["data: {\"error\":\"upstream overloaded\"}\n\n"]
        address, server = start_sse_server({"/openai/chat/completions" => chunks})
        begin
          failed = collect_stream(sse_provider(address, "openai", "/openai"), messages).last.as(Providers::StreamFailed)
          failed.code.should eq("provider_stream_error")
          failed.message.should eq("upstream overloaded")
        ensure
          server.close
        end
      end

      it "SSE 错误帧转为失败事件且不携带 usage" do
        chunks = [
          "data: {\"choices\":[{\"delta\":{\"content\":\"par\"}}]}\n\n",
          "data: {\"error\":{\"message\":\"context length exceeded\",\"type\":\"invalid_request_error\"}}\n\n",
        ]
        address, server = start_sse_server({"/openai/chat/completions" => chunks})
        begin
          events = collect_stream(sse_provider(address, "openai", "/openai"), messages)
          failed = events.last
          failed.should be_a(Providers::StreamFailed)
          failed = failed.as(Providers::StreamFailed)
          failed.code.should eq("provider_stream_error")
          failed.message.should contain("context length exceeded")
          failed.first_text_at.should eq(events.select(Providers::StreamTextDelta).first.at)
          failed.retryable?.should be_false
        ensure
          server.close
        end
      end

      it "缺少 [DONE] 的中途断流判为截断失败并保留已测首文本时间" do
        chunks = ["data: {\"choices\":[{\"delta\":{\"content\":\"half\"}}]}\n\n"]
        address, server = start_sse_server({"/openai/chat/completions" => chunks})
        begin
          events = collect_stream(sse_provider(address, "openai", "/openai"), messages)
          failed = events.last.as(Providers::StreamFailed)
          failed.code.should eq("provider_stream_truncated")
          failed.first_text_at.should eq(events.select(Providers::StreamTextDelta).first.at)
        ensure
          server.close
        end
      end

      it "HTTP 非成功状态转失败事件并保留 retryable 语义" do
        server = HTTP::Server.new do |context|
          context.response.status_code = 429
          context.response.headers["Retry-After"] = "7"
          context.response.print %({"error":"rate limited"})
        end
        address = server.bind_tcp("127.0.0.1", 0)
        spawn { server.listen }
        begin
          events = collect_stream(sse_provider(address, "openai", "/openai"), messages)
          failed = events.last.as(Providers::StreamFailed)
          failed.code.should eq("provider_http_error")
          failed.retryable?.should be_true
          failed.retry_after.should eq(7.seconds)
        ensure
          server.close
        end
      end

      it "HTTP 404 模型不存在：流式失败事件携带受控摘要（不回显响应正文）" do
        server = HTTP::Server.new do |context|
          context.response.status_code = 404
          context.response.print %({"error":{"code":null,"message":"magpie knows no model \\"deepseek-chat\\"; did you mean auto/deepseek-v4.1-flash?","type":"invalid_request_error"}})
        end
        address = server.bind_tcp("127.0.0.1", 0)
        spawn { server.listen }
        begin
          events = collect_stream(sse_provider(address, "openai", "/openai", "deepseek-chat"), messages)
          failed = events.last.as(Providers::StreamFailed)
          failed.code.should eq("provider_http_error")
          failed.retryable?.should be_false
          failed.message.to_s.should contain(%(model unavailable: "deepseek-chat" (HTTP 404)))
          failed.message.to_s.should contain("auto/deepseek-v4.1-flash")
          failed.message.to_s.should_not contain("magpie knows no model")
        ensure
          server.close
        end
      end

      it "非 JSON 载荷判为解析失败而不是崩溃" do
        chunks = ["data: not-json\n\n", "data: [DONE]\n\n"]
        address, server = start_sse_server({"/openai/chat/completions" => chunks})
        begin
          failed = collect_stream(sse_provider(address, "openai", "/openai"), messages).last.as(Providers::StreamFailed)
          failed.code.should eq("provider_stream_parse")
        ensure
          server.close
        end
      end
    end

    describe "Anthropic" do
      it "message_start 输入 usage 与 message_delta 输出 usage 合并，输入按 cache 三段求和" do
        chunks = [
          "event: message_start\n",
          %(data: {"type":"message_start","message":{"usage":{"input_tokens":50,"cache_read_input_tokens":30,"cache_creation_input_tokens":20}}}\n\n),
          "event: content_block_delta\n",
          %(data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}\n\n),
          "event: message_delta\n",
          %(data: {"type":"message_delta","usage":{"output_tokens":10}}\n\n),
          "event: message_stop\n",
          %(data: {"type":"message_stop"}\n\n),
        ]
        address, server = start_sse_server({"/anthropic/messages" => chunks})
        begin
          events = collect_stream(sse_provider(address, "anthropic", "/anthropic"), messages)
          events.select(Providers::StreamTextDelta).map(&.text).should eq(["Hi"])
          completed = events.last.as(Providers::StreamCompleted)
          usage = completed.usage || raise "missing usage"
          usage.input_tokens.should eq(50)
          usage.output_tokens.should eq(10)
          usage.cached_input_tokens.should eq(30)
          usage.cache_creation_input_tokens.should eq(20)
          usage.total_input_tokens.should eq(100)
          usage.cache_hit_rate.should eq(0.3)
          completed.first_text_at.should_not be_nil
        ensure
          server.close
        end
      end

      it "null 的 usage/delta 帧不崩溃，error:null 按通用流错误收尾" do
        chunks = [
          %(data: {"type":"message_start","message":{"usage":null}}\n\n),
          %(data: {"type":"content_block_delta","delta":null}\n\n),
          %(data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}\n\n),
          %(data: {"type":"message_delta","usage":{"output_tokens":4}}\n\n),
          %(data: {"type":"message_stop"}\n\n),
        ]
        address, server = start_sse_server({"/anthropic/messages" => chunks})
        begin
          events = collect_stream(sse_provider(address, "anthropic", "/anthropic"), messages)
          events.select(Providers::StreamTextDelta).map(&.text).should eq(["Hi"])
          completed = events.last.as(Providers::StreamCompleted)
          usage = completed.usage || raise "missing usage"
          usage.input_tokens.should be_nil
          usage.output_tokens.should eq(4)
        ensure
          server.close
        end

        chunks = [
          %(data: {"type":"error","error":null}\n\n),
        ]
        address, server = start_sse_server({"/anthropic/messages" => chunks})
        begin
          failed = collect_stream(sse_provider(address, "anthropic", "/anthropic"), messages).last.as(Providers::StreamFailed)
          failed.code.should eq("provider_stream_error")
          failed.message.should eq("anthropic stream error")
        ensure
          server.close
        end
      end

      it "缺 message_stop 判为截断；error 事件转为失败帧" do
        chunks = [
          "event: content_block_delta\n",
          %(data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}\n\n),
        ]
        address, server = start_sse_server({"/anthropic/messages" => chunks})
        begin
          failed = collect_stream(sse_provider(address, "anthropic", "/anthropic"), messages).last.as(Providers::StreamFailed)
          failed.code.should eq("provider_stream_truncated")
        ensure
          server.close
        end

        chunks = [
          "event: error\n",
          %(data: {"type":"error","error":{"type":"overloaded_error","message":"overloaded"}}\n\n),
        ]
        address, server = start_sse_server({"/anthropic/messages" => chunks})
        begin
          failed = collect_stream(sse_provider(address, "anthropic", "/anthropic"), messages).last.as(Providers::StreamFailed)
          failed.code.should eq("provider_stream_error")
          failed.message.should contain("overloaded")
        ensure
          server.close
        end
      end
    end

    it "非流式默认实现只产 started/文本/completed，usage 为 nil（n/a 口径）" do
      provider = PlainProvider.new("plain/chat")
      events = collect_stream(provider, messages)
      events.size.should eq(3)
      events[0].should be_a(Providers::StreamStarted)
      events[1].should be_a(Providers::StreamTextDelta)
      completed = events[2].as(Providers::StreamCompleted)
      completed.usage.should be_nil
      completed.first_text_at.should_not be_nil
    end
  end
end
