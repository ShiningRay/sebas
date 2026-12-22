require "log"
require "json"
require "http/client"
require "crystal_llm"
require "../log"
require "./stream"
require "./transport"
require "./error_text"

# Provider 层（M0-WP5 骨架）：规格表（编译期常量，A2）+ 实例池（A1：单实例→实例池）。
# design.md §4.1——每 agent 可绑不同模型/厂商；M1-WP8 的 provider key 热换以实例池为宿主。
module Sebas
  module Providers
    Log = Sebas::Log.for("providers")

    record Message, role : String, content : String do
      include JSON::Serializable
    end

    # 补全结果（typed rescue 转值纪律：LLM 错误转 Response 不炸进程）。
    # retryable/retry_after 由 HTTP 层显式携带，可靠性外壳不靠错误文本猜状态。
    record Completion, text : String, error : String?,
      retryable : Bool = false, retry_after : Time::Span? = nil do
      def self.error(message : String, retryable : Bool = false,
                     retry_after : Time::Span? = nil) : Completion
        new("", message, retryable, retry_after)
      end

      def ok? : Bool
        error.nil?
      end
    end

    # 厂商规格表（A2：编译期常量；新增厂商在此登记）
    record Spec, id : String, base_url : String, format : String,
      allow_insecure_http : Bool = false, default_model : String? = nil

    SPEC_TABLE = {
      "deepseek" => Spec.new("deepseek", "https://api.deepseek.com", "openai",
        default_model: "deepseek-chat"),
      "openai" => Spec.new("openai", "https://api.openai.com/v1", "openai",
        default_model: "gpt-4o-mini"),
      "openrouter" => Spec.new("openrouter", "https://openrouter.ai/api/v1", "openai",
        default_model: "openrouter/auto"),
      "anthropic" => Spec.new("anthropic", "https://api.anthropic.com/v1", "anthropic",
        default_model: "claude-3-5-sonnet-20241022"),
    } of String => Spec

    def self.spec_for(provider_ref : String) : Spec?
      SPEC_TABLE[provider_ref]?
    end

    def self.default_model(provider_ref : String) : String?
      spec_for(provider_ref).try(&.default_model)
    end

    # provider 级配置快照（#214）：GatewaySecrets 从 Config::ProviderConfig 映射；
    # 独立 record 让 Providers 层不依赖 Config 类型（依赖方向：gateway → providers）。
    # allow_insecure_http：显式放行远程明文 HTTP（默认 false，环回 http 不受此开关影响）。
    record ProviderCfg, api_key : String?, base_url : String?, protocol : String?,
      allow_insecure_http : Bool = false

    # 显式 protocol → wire 格式（#214：协议与厂商解耦）
    PROTOCOL_FORMATS = {
      "openai-compatible" => "openai",
      "anthropic"         => "anthropic",
    }

    # 装配决议（#214）：provider 名 / 模型名 / base_url / wire 格式 / 密钥的
    # 单一判定点（纯函数，同样输入必得同样输出）。
    #
    # - provider 名：`provider` > `provider_ref`（兼容）> model 前缀推断（遗留）
    # - 模型名：剥掉与 provider 名相同的冗余前缀（`deepseek/deepseek-chat` →
    #   `deepseek-chat`）；显式 provider 下裸名直传，openrouter 等自带斜杠的
    #   模型 ID（`openai/gpt-4o`）因前缀不等于 provider 名而不受影响
    # - base_url：provider 配置 > 规格表；两者皆缺 = fail-closed
    # - wire 格式：protocol 映射（PROTOCOL_FORMATS）；无 provider 配置时用规格表
    # - 密钥：provider 级 > agent 级（遗留过渡）；均缺返回 nil，装配侧 fail-closed
    # - 明文 HTTP：provider 配置 allow_insecure_http 显式放行（默认 false）
    record Resolution, name : String, model : String, base_url : String, format : String,
      api_key : String?, allow_insecure_http : Bool = false

    class ProviderResolveError < ::Exception; end

    def self.resolve(provider : String?, provider_ref : String?, model : String,
                     cfg : ProviderCfg?, spec : Spec?,
                     provider_key : String?, agent_key : String?) : Resolution
      name = provider_name(provider, provider_ref, model)
      model_name = model_name_for(name, model)
      key = provider_key || agent_key
      cfg ? resolve_configured(name, model_name, cfg, spec, key) : resolve_legacy(name, model_name, spec, key)
    end

    private def self.provider_name(provider : String?, provider_ref : String?, model : String) : String
      name = provider || provider_ref || model.split("/").first?
      if name.nil? || name.strip.empty?
        raise ProviderResolveError.new(
          "model '#{model}' does not encode a provider (legacy '<provider>/<model>' form) and agents.<name>.provider is unset")
      end
      name.strip
    end

    private def self.model_name_for(name : String, model : String) : String
      model_name = model.starts_with?("#{name}/") ? model.split("/", limit: 2)[1]? : model
      if model_name.nil? || model_name.strip.empty?
        raise ProviderResolveError.new("model '#{model}' has no model name after provider prefix '#{name}/'")
      end
      model_name
    end

    private def self.resolve_configured(name : String, model_name : String,
                                        cfg : ProviderCfg, spec : Spec?, key : String?) : Resolution
      base = cfg.base_url
      base = spec.try(&.base_url) if base.nil? || base.strip.empty?
      if base.nil? || base.strip.empty?
        raise ProviderResolveError.new("provider '#{name}': base_url missing (set providers.#{name}.base_url)")
      end
      format = PROTOCOL_FORMATS[cfg.protocol]?
      unless format
        raise ProviderResolveError.new(
          "provider '#{name}': unknown protocol '#{cfg.protocol}' (openai-compatible | anthropic)")
      end
      Resolution.new(name, model_name, base, format, key, cfg.allow_insecure_http)
    end

    private def self.resolve_legacy(name : String, model_name : String, spec : Spec?, key : String?) : Resolution
      unless spec
        raise ProviderResolveError.new(
          "unknown provider '#{name}' for model '#{model_name}': define a providers.#{name} block with base_url (legacy spec table miss)")
      end
      Resolution.new(name, model_name, spec.base_url, spec.format, key, spec.allow_insecure_http)
    end

    abstract class Provider
      # 流式入口（#451 §6.2）：默认实现退回非流式 complete，HttpProvider 覆盖为真 SSE。
      include StreamDefaults

      abstract def complete(messages : Array(Message)) : Completion

      getter model : String

      def initialize(@model : String)
      end
    end

    # OpenAI 兼容 / Anthropic 非流式 HTTP；重试与备用模型由 ResilientProvider 承载。
    class HttpProvider < Provider
      def self.retryable_status?(status : Int32) : Bool
        status.in?(408, 409, 425, 429) || status >= 500
      end

      # Retry-After 的上限：一天。超过它的提示对交互式 turn 已无等待意义，
      # 按「无法给出可用等待」处理为 nil（而不是转成超长 Time::Span）。
      MAX_RETRY_AFTER = 86_400.0

      def self.retry_after(headers : HTTP::Headers) : Time::Span?
        value = headers["Retry-After"]?.try(&.strip)
        return unless value
        if seconds = value.to_f?
          # 非有限值（Infinity/NaN）与越界值不得进入 Time::Span：
          # `Float#seconds` 会抛 OverflowError，而该异常会被 HTTP 层兜底
          # rescue 吞成永久错误，使本应重试的 429 变成直接失败。
          return unless seconds.finite? && seconds >= 0 && seconds <= MAX_RETRY_AFTER
          return seconds.seconds
        end
        time = HTTP.parse_time(value)
        return unless time
        delay = time - Time.utc
        # 与数字分支同口径：无可用等待（过去时间/非正值/超上限）一律 nil。
        return if delay <= Time::Span.zero
        return if delay > MAX_RETRY_AFTER.seconds
        delay
      rescue ArgumentError | OverflowError
        nil
      end

      private def http_error(response : HTTP::Client::Response) : Completion
        # 模型不存在时返回受控摘要（配置模型 + 服务端候选）；其它错误仍只报
        # 状态码，不把响应正文写进 error / 日志（§4.2.1 可观测性契约）。
        # 非流式路径 body 已缓冲在 response.body；流式路径 exec 带 block，正文在
        # body_io，需先读出才能分类（只读内存，不回显原文）。
        body = response.body
        if body.empty? && (io = response.body_io?)
          body = io.gets_to_end
        end
        Completion.error(ErrorText.http_error_message(response.status_code, body, @model),
          self.class.retryable_status?(response.status_code),
          self.class.retry_after(response.headers))
      end

      private def transport_error(ex : ::Exception) : Completion
        Completion.error("provider request failed: #{ex.message}", retryable: true)
      end

      def initialize(spec : Spec, @model : String, @api_key : String,
                     @timeout : Time::Span = 60.seconds, @client_base : String? = nil,
                     @allow_insecure_http : Bool = spec.allow_insecure_http)
        super(@model)
        @spec = spec
      end

      # 装配侧断言/诊断用：本实例是否显式放行远程明文 HTTP。
      getter? allow_insecure_http

      def complete(messages : Array(Message)) : Completion
        case @spec.format
        when "openai"
          complete_openai(messages)
        when "anthropic"
          complete_anthropic(messages)
        else
          Completion.error("provider format '#{@spec.format}' not implemented yet (M1)")
        end
      end

      # 传输守卫（CodeRabbit CWE-319）：携带凭据的请求默认拒绝明文 HTTP——
      # 远程端点必须 https；环回（localhost/127.0.0.1/::1）允许 http
      # （本地网关/测试环回）。provider 配置 allow_insecure_http: true 时显式
      # 放行远程明文 HTTP（局域网/自建 relay 场景），并由装配侧 WARN 提示风险。
      # 两个 wire 路径共用此守卫。
      # host 归一化：URI#host 对 IPv6 返回带方括号的 "[::1]"（Crystal 1.22 实测），
      # 先剥括号再比对环回表，否则环回 IPv6 被误拒（CodeRabbit）。
      # 判定唯一实现在 Providers::Transport（#726 抽取），发送路径与模型清单拉取共用。
      private def transport_guard(uri : URI) : String?
        Transport.guard(uri, @allow_insecure_http)
      end

      # 未写端口的 base_url 按 scheme 取默认（http→80 / https→443）：
      # 固定 443 会让环回 http://localhost 静默连 443 失败（CodeRabbit）。
      # 公开给 spec 直接断言默认端口解析（CodeRabbit 复审：不靠连接失败侧写端口）。
      def endpoint_port(uri : URI) : Int32
        uri.port || (uri.scheme == "https" ? 443 : 80)
      end

      private def complete_openai(messages : Array(Message)) : Completion
        base = @client_base || @spec.base_url
        uri = URI.parse(base)
        if error = transport_guard(uri)
          return Completion.error(error)
        end
        host = uri.host
        return Completion.error("provider base_url missing host") if host.nil? # fail-closed（守卫已拦远程，此处兜底类型收窄）
        path = uri.path.rstrip('/') + "/chat/completions"
        body = {model: @model, messages: messages.map { |message| {role: message.role, content: message.content} }}.to_json
        headers = HTTP::Headers{
          "Authorization" => "Bearer #{@api_key}",
          "Content-Type"  => "application/json",
        }
        client = HTTP::Client.new(host, endpoint_port(uri), uri.scheme == "https" || uri.port == 443)
        client.connect_timeout = @timeout
        client.read_timeout = @timeout
        response = client.post(path, headers: headers, body: body)
        return http_error(response) unless response.success?
        parsed = JSON.parse(response.body)
        text = parsed.dig?("choices", 0, "message", "content").try(&.as_s) || ""
        Completion.new(text, nil)
      rescue ex : IO::TimeoutError | Socket::Error | IO::Error
        transport_error(ex)
      rescue ex : ::Exception
        Completion.error("provider response failed: #{ex.message}")
      end

      # Anthropic Messages API（#214：显式 protocol 路径；非流式、纯文本）。
      # system 消息提升为顶层 system 参数；其余角色映射 user/assistant；
      # 连续同角色合并、首条非 user 时补占位 turn（Anthropic 校验硬约束：
      # 首条必须 user、角色严格交替）。
      private def complete_anthropic(messages : Array(Message)) : Completion
        uri = URI.parse(@spec.base_url)
        if error = transport_guard(uri)
          return Completion.error(error)
        end
        host = uri.host
        return Completion.error("provider base_url missing host") if host.nil? # fail-closed（守卫已拦远程，此处兜底类型收窄）
        system_text, turns = normalize_anthropic_messages(messages)
        turns.unshift({role: "user", content: "(continue)"}) if turns.empty? || turns.first[:role] == "assistant"
        body = {model: @model, max_tokens: 4096, messages: turns}
        body = body.merge({system: system_text}) unless system_text.empty?
        headers = HTTP::Headers{
          "x-api-key"         => @api_key,
          "anthropic-version" => "2023-06-01",
          "Content-Type"      => "application/json",
        }
        path = uri.path.rstrip('/') + "/messages"
        client = HTTP::Client.new(host, endpoint_port(uri), uri.scheme == "https" || uri.port == 443)
        client.connect_timeout = @timeout
        client.read_timeout = @timeout
        response = client.post(path, headers: headers, body: body.to_json)
        return http_error(response) unless response.success?
        parsed = JSON.parse(response.body)
        blocks = parsed.dig?("content").try(&.as_a) || [] of JSON::Any
        text = blocks.select { |block| block.dig?("type").try(&.as_s) == "text" }
          .map { |block| block.dig?("text").try(&.as_s) || "" }.join
        Completion.new(text, nil)
      rescue ex : IO::TimeoutError | Socket::Error | IO::Error
        transport_error(ex)
      rescue ex : ::Exception
        Completion.error("provider response failed: #{ex.message}")
      end

      # system 消息提升 + 角色归一（user/assistant）+ 连续同角色合并
      private def normalize_anthropic_messages(messages : Array(Message)) : Tuple(String, Array(NamedTuple(role: String, content: String)))
        system_text = messages.select { |msg| msg.role == "system" }.map(&.content).join("\n\n")
        merged = [] of NamedTuple(role: String, content: String)
        messages.reject { |msg| msg.role == "system" }.each do |msg|
          role = msg.role == "assistant" ? "assistant" : "user"
          prev = merged.last?
          if prev && prev[:role] == role
            merged[-1] = {role: role, content: "#{prev[:content]}\n\n#{msg.content}"}
          else
            merged << {role: role, content: msg.content}
          end
        end
        {system_text, merged}
      end
    end
  end
end

require "./http_stream"
