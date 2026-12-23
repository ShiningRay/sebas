require "spec"
require "../../src/providers/providers"

module Sebas
  describe "Providers::ErrorText（模型不存在错误摘要）" do
    it "magpie 风格 404：识别模型不存在并提取 did-you-mean 候选，不回显响应正文" do
      body = %({"error":{"code":null,"message":"magpie knows no model \\"deepseek-chat\\"; did you mean auto/deepseek-v4.1-flash, auto/deepseek-v4.1-flash-free, auto/deepseek-v4.1-flash-1214? Name a model as provider/model.","type":"invalid_request_error","param":null}})
      message = Providers::ErrorText.http_error_message(404, body, "deepseek-chat")
      message.should eq(
        %(model unavailable: "deepseek-chat" (HTTP 404); available: auto/deepseek-v4.1-flash, auto/deepseek-v4.1-flash-free, auto/deepseek-v4.1-flash-1214))

      reply = Providers::ErrorText.user_reply(message, "main").to_s
      reply.should contain("模型不可用：")
      reply.should contain("deepseek-chat")
      reply.should contain("agents.main.model")
      reply.should contain("auto/deepseek-v4.1-flash")
      reply.should_not contain("magpie knows no model")
      Providers::ErrorText.model_unavailable_reply?(reply).should be_true
    end

    it "OpenAI 风格 code=model_not_found：无候选时给出通用修复提示" do
      body = %({"error":{"message":"The model `gpt-4` does not exist or you do not have access to it.","type":"invalid_request_error","code":"model_not_found"}})
      message = Providers::ErrorText.http_error_message(404, body, "gpt-4")
      message.should eq(%(model unavailable: "gpt-4" (HTTP 404)))
      reply = Providers::ErrorText.user_reply(message, "writer").to_s
      reply.should contain("agents.writer.model")
      reply.should contain("服务端未返回候选模型")
      reply.should contain("/v1/models")
      reply.should_not contain("does not exist or you do not have access")
    end

    it "Anthropic 风格 not_found_error：按 message 中的 model 归类" do
      body = %({"type":"error","error":{"type":"not_found_error","message":"model: claude-x not found"}})
      message = Providers::ErrorText.http_error_message(404, body, "claude-x")
      message.should eq(%(model unavailable: "claude-x" (HTTP 404)))
    end

    it "通用文本兜底只在 4xx 生效；5xx 与普通错误保持 provider HTTP N" do
      Providers::ErrorText.http_error_message(404, "model foo not found", "foo").should start_with("model unavailable:")
      Providers::ErrorText.http_error_message(400, %({"error":{"message":"unknown model bar"}}), "bar").should start_with("model unavailable:")
      Providers::ErrorText.http_error_message(500, %({"error":{"message":"model foo not found"}}), "foo").should eq("provider HTTP 500")
      Providers::ErrorText.http_error_message(404, "Not Found", "foo").should eq("provider HTTP 404")
      Providers::ErrorText.http_error_message(401, %({"error":{"message":"invalid api key"}}), "foo").should eq("provider HTTP 401")
      Providers::ErrorText.http_error_message(429, %({"error":"rate limited"}), "foo").should eq("provider HTTP 429")
    end

    it "候选 id 过滤不安全字符并排除当前模型；普通错误不生成用户提示" do
      body = %({"error":{"message":"model x not found; did you mean <script>alert(1)</script>, x, good-model-1, good-model-2?"}})
      message = Providers::ErrorText.http_error_message(404, body, "x")
      message.should contain("good-model-1")
      message.should contain("good-model-2")
      message.should_not contain("script")
      message.should_not contain("x,")
      Providers::ErrorText.user_reply("provider HTTP 404", "main").should be_nil
      Providers::ErrorText.user_reply("provider HTTP 500: boom", "main").should be_nil
      Providers::ErrorText.model_unavailable_reply?("(provider error: provider HTTP 404)").should be_false
    end

    it "agent id 缺失时使用通用配置措辞" do
      reply = Providers::ErrorText.user_reply(
        %(model unavailable: "m" (HTTP 404)), "主对话").to_s
      reply.should contain("主对话")
      reply = Providers::ErrorText.user_reply(%(model unavailable: "m" (HTTP 404)), "").to_s
      reply.should contain("该 agent 的 model")
    end

    it "上游“模型请求了会话外工具”文本：转为失败提示，不原样透传" do
      [
        "(The model asked for a tool this session doesn't have.)",
        "The model asked for a tool this session doesn't have.",
        "(The model asked for a tool this session does not have)",
        "(The model requested a tool this session doesn't have.)",
      ].each do |text|
        Providers::ErrorText.tool_unavailable_content?(text).should be_true
      end
      Providers::ErrorText.tool_unavailable_content?("The model asked for a tool this session doesn't have. Extra").should be_false
      Providers::ErrorText.tool_unavailable_content?("我尝试了 bash，但没有执行。").should be_false

      reply = Providers::ErrorText.tool_unavailable_reply
      reply.should start_with("工具调用不可用：")
      reply.should contain("command.exec")
      reply.should contain("/new")
      reply.should_not contain("The model asked")
      Providers::ErrorText.tool_unavailable_reply?(reply).should be_true
      Providers::ErrorText.provider_failure_reply?(reply).should be_true
      Providers::ErrorText.provider_failure_reply?("(provider error: x)").should be_true
      Providers::ErrorText.provider_failure_reply?("普通回答").should be_false

      feedback = Providers::ErrorText.tool_unavailable_feedback
      feedback.should contain("not available in this session")
      feedback.should contain("fenced JSON protocol")
      feedback.should_not start_with(Providers::ErrorText::TOOL_UNAVAILABLE_PREFIX)
    end
  end
end
