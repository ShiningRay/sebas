require "spec"
require "json"
require "../../../src/platform/setup/answers"

# 非秘密答案 schema 与秘密包装（M4x-Setup-WP1，#557；proposal §2/§3.7/§4）。
private def parse_answers(json : String) : ::Sebas::Platform::Setup::Answers
  ::Sebas::Platform::Setup::Answers.parse(json)
end

private def parse_problems(json : String) : Array(String)
  parse_answers(json)
  raise "expected AnswerError, got valid Answers"
rescue ex : ::Sebas::Platform::Setup::AnswerError
  ex.problems
end

describe "setup answers (M4x-Setup-WP1 #557)" do
  it "applies documented defaults for a minimal answers file" do
    answers = parse_answers(%({"provider":{"id":"deepseek"},"model":"deepseek-chat"}))
    answers.provider_id.should eq("deepseek")
    answers.protocol.should eq("openai-compatible")
    answers.model.should eq("deepseek-chat")
    answers.agent_id.should eq("main")
    answers.channel.should eq("tui")
    answers.tui?.should be_true
    answers.peer.should eq("*")
    answers.credential.should be_nil
  end

  it "rejects unknown fields instead of ignoring them" do
    problems = parse_problems(%({"provider":{"id":"deepseek"},"model":"m","unknown":1}))
    problems.any?(&.includes?("unknown field 'unknown'")).should be_true

    nested = parse_problems(%({"provider":{"id":"deepseek","extra":"x"},"model":"m"}))
    nested.any?(&.includes?("answers.provider has unknown field 'extra'")).should be_true
  end

  it "rejects secrets in answers at any depth" do
    problems = parse_problems(%({"provider":{"id":"deepseek"},"model":"m","api_key":"sk-abc"}))
    problems.any?(&.includes?("answers.api_key")).should be_true

    nested = parse_problems(%({"provider":{"id":"deepseek","apiKey":"sk-abc"},"model":"m"}))
    nested.any?(&.includes?("answers.provider.apiKey")).should be_true

    # 嵌套在允许的节里、再下一层的秘密同样要报出来
    deeper = parse_problems(%({"provider":{"id":"deepseek"},"model":"m","agent":{"id":"main","nested":{"secret":"z"}}}))
    deeper.any?(&.includes?("answers.agent.nested.secret")).should be_true
  end

  it "requires provider and model" do
    parse_problems(%({"model":"m"})).should eq(["answers.provider is required"])

    parse_problems(%({"provider":{"id":"deepseek"}})).should eq(["answers.model is required"])
  end

  it "rejects an unsupported answers schema version" do
    problems = parse_problems(%({"schema":99,"provider":{"id":"deepseek"},"model":"m"}))
    problems.any?(&.includes?("answers.schema must be 1")).should be_true
  end

  it "rejects malformed scope values" do
    parse_problems(%({"provider":{"id":"DeepSeek"},"model":"m"}))
      .any?(&.includes?("provider.id must match")).should be_true
    parse_problems(%({"provider":{"id":"deepseek","protocol":"grpc"},"model":"m"}))
      .any?(&.includes?("provider.protocol must be one of")).should be_true
    parse_problems(%({"provider":{"id":"deepseek"},"model":""}))
      .any?(&.includes?("model must not be empty")).should be_true
    parse_problems(%({"provider":{"id":"deepseek"},"model":" deepseek-chat"}))
      .any?(&.includes?("leading or trailing whitespace")).should be_true
    parse_problems(%({"provider":{"id":"deepseek"},"model":"deep\\u0001seek"}))
      .any?(&.includes?("control characters")).should be_true
    parse_problems(%({"provider":{"id":"deepseek"},"model":"m","channel":"email"}))
      .any?(&.includes?("channel must be one of")).should be_true
    parse_problems(%({"provider":{"id":"deepseek"},"model":"m","data_dir":""}))
      .any?(&.includes?("data_dir must not be empty")).should be_true
  end

  it "enforces HTTPS for non-loopback endpoints but allows loopback HTTP" do
    https = parse_answers(%({"provider":{"id":"deepseek","base_url":"https://api.example.com"},"model":"m"}))
    https.base_url.should eq("https://api.example.com")

    loopback = parse_answers(%({"provider":{"id":"custom","base_url":"http://127.0.0.1:8080"},"model":"m"}))
    loopback.base_url.should eq("http://127.0.0.1:8080")

    remote_http = parse_problems(%({"provider":{"id":"custom","base_url":"http://api.example.com"},"model":"m"}))
    remote_http.any?(&.includes?("must use HTTPS for non-loopback hosts")).should be_true

    credentials = parse_problems(%({"provider":{"id":"custom","base_url":"https://user:pw@api.example.com"},"model":"m"}))
    credentials.any?(&.includes?("must not embed credentials")).should be_true

    not_a_url = parse_problems(%({"provider":{"id":"custom","base_url":"api.example.com"},"model":"m"}))
    not_a_url.any?(&.includes?("must be http or https")).should be_true
  end

  it "never renders the credential in inspect, to_s, review lines or JSON" do
    answers = parse_answers(%({"provider":{"id":"deepseek"},"model":"deepseek-chat"})).with_credential("sk-super-secret-value")
    secret = answers.credential || raise "credential missing"

    secret.reveal.should eq("sk-super-secret-value")
    secret.to_s.should contain("[REDACTED]")
    secret.to_s.should_not contain("sk-super-secret-value")
    answers.inspect.should_not contain("sk-super-secret-value")

    review = answers.review_lines.join("\n")
    review.should contain("provider/deepseek/api_key [will be written]")
    review.should_not contain("sk-super-secret-value")

    serialized = answers.to_json
    serialized.should_not contain("sk-super-secret-value")
    serialized.should_not contain("api_key")
    # 草稿序列化必须能被自己的严格解析器读回（往返一致）
    reparsed = ::Sebas::Platform::Setup::Answers.parse(serialized)
    reparsed.provider_id.should eq("deepseek")
    reparsed.model.should eq("deepseek-chat")
    reparsed.credential.should be_nil
  end

  it "keeps credential equality on the digest only" do
    first = parse_answers(%({"provider":{"id":"deepseek"},"model":"m"})).with_credential("key-a")
    same = parse_answers(%({"provider":{"id":"deepseek"},"model":"m"})).with_credential("key-a")
    other = parse_answers(%({"provider":{"id":"deepseek"},"model":"m"})).with_credential("key-b")

    first_secret = first.credential || raise "credential missing"
    same_secret = same.credential || raise "credential missing"
    other_secret = other.credential || raise "credential missing"
    (first_secret == same_secret).should be_true
    (first_secret == other_secret).should be_false
    first_secret.digest.should_not eq("key-a")
  end

  it "marks a skipped channel as non-conversational" do
    answers = parse_answers(%({"provider":{"id":"deepseek"},"model":"m","channel":"skip"}))
    answers.tui?.should be_false
    answers.review_lines.join("\n").should contain("skipped (configuration only)")
  end
end
