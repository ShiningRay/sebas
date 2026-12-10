# spec-external-ok: OpenAI 端点是文档生成/解析的输入文本，不建连接
require "spec"
require "yaml"
require "../../../src/platform/setup/document"

# 结构化合并（M4x-Setup-WP1，#557；proposal §4、§5、§8.1）。
private def setup_answers(json : String) : ::Sebas::Platform::Setup::Answers
  ::Sebas::Platform::Setup::Answers.parse(json)
end

private def setup_document(existing : String = "") : ::Sebas::Platform::Setup::Document
  ::Sebas::Platform::Setup::Document.new(Path[Dir.tempdir, "sebas-setup-doc-spec", "cfg"], existing)
end

private def minimal_answers(extra : String = "") : ::Sebas::Platform::Setup::Answers
  payload = %({"provider":{"id":"deepseek"},"model":"deepseek-chat"}).sub(/\}\z/, "#{extra}}")
  setup_answers(payload)
end

describe "setup document merge (M4x-Setup-WP1 #557)" do
  it "produces a non-secret provider/agent/binding document from empty input" do
    result = setup_document.merge(minimal_answers)
    yaml = result.yaml
    result.changed?.should be_true
    result.changes.should contain("providers.deepseek.protocol")
    result.changes.should contain("agents.main.model")
    result.changes.should contain("channels.tui.accounts[id=local]")
    yaml.should contain("protocol: openai-compatible")
    yaml.should contain("provider: deepseek")
    yaml.should contain("model: deepseek-chat")
    yaml.should contain("account: local")
    yaml.should contain("agent: main")
    yaml.should_not contain("api_key")

    parsed = YAML.parse(yaml)
    persona = parsed["agents"]["main"]["persona_file"].as_s
    Path[persona].absolute?.should be_true
    persona.should contain("agents")
  end

  it "keeps unrelated configuration and unknown fields intact" do
    existing = <<-YAML
      providers:
        openai:
          protocol: openai-compatible
          base_url: https://api.openai.com/v1
      agents:
        other:
          provider: openai
          model: gpt-4o
      plugins:
        dir: ./plugins
      gateway:
        http: { bind: 127.0.0.1, port: 18790 }
      x-custom:
        keep: me
      YAML

    result = setup_document(existing).merge(minimal_answers)
    parsed = YAML.parse(result.yaml)
    parsed["providers"]["openai"]["base_url"].as_s.should eq("https://api.openai.com/v1")
    parsed["agents"]["other"]["model"].as_s.should eq("gpt-4o")
    parsed["plugins"]["dir"].as_s.should eq("./plugins")
    parsed["gateway"]["http"]["port"].as_i.should eq(18790)
    parsed["x-custom"]["keep"].as_s.should eq("me")
    parsed["agents"]["main"]["model"].as_s.should eq("deepseek-chat")
  end

  it "is idempotent: merging the same answers twice changes nothing" do
    first = setup_document.merge(minimal_answers)
    second = setup_document(first.yaml).merge(minimal_answers)
    second.changes.should be_empty
    second.yaml.should eq(first.yaml)
  end

  it "refuses to silently overwrite a different existing agent" do
    existing = <<-YAML
      agents:
        main:
          model: other-model
      YAML

    expect_raises(::Sebas::Platform::Setup::ConflictError, /main.model is 'other-model'/) do
      setup_document(existing).merge(minimal_answers)
    end

    adopted = setup_document(existing).merge(minimal_answers.with_adopt_existing(true))
    YAML.parse(adopted.yaml)["agents"]["main"]["model"].as_s.should eq("deepseek-chat")
  end

  it "refuses a same-specificity binding that routes elsewhere even when adopting" do
    existing = <<-YAML
      agents:
        main:
          model: deepseek-chat
          provider: deepseek
      bindings:
        - { channel: tui, account: local, peer: "*", agent: legacy }
      YAML

    expect_raises(::Sebas::Platform::Setup::ConflictError, /already routes to legacy/) do
      setup_document(existing).merge(minimal_answers)
    end
    expect_raises(::Sebas::Platform::Setup::ConflictError, /already routes to legacy/) do
      setup_document(existing).merge(minimal_answers.with_adopt_existing(true))
    end
  end

  it "rejects a malformed existing document instead of rewriting it" do
    expect_raises(::Sebas::Platform::Setup::DocumentError, /root must be a YAML mapping/) do
      setup_document("- just\n- a\n- list\n").merge(minimal_answers)
    end
    expect_raises(::Sebas::Platform::Setup::DocumentError, /not valid YAML/) do
      setup_document("a: [unclosed\n").merge(minimal_answers)
    end
  end

  it "computes the persona plan inside and outside the config dir" do
    dir = Path[Dir.tempdir, "sebas-setup-doc-spec", "cfg"]
    inside = ::Sebas::Platform::Setup::Document.persona_plan(minimal_answers, dir)
    inside.create.should be_true
    inside.outside_config_dir.should be_false
    inside.target.should eq((dir / "agents" / "main" / "SOUL.md").expand)

    outside_path = Path[Dir.tempdir, "elsewhere", "SOUL.md"].expand
    answers = setup_answers(
      %({"provider":{"id":"deepseek"},"model":"m"}).sub(/\}\z/, %(,"persona_file":"#{outside_path.to_s.gsub('\\', "/")}"})))
    outside = ::Sebas::Platform::Setup::Document.persona_plan(answers, dir)
    outside.outside_config_dir.should be_true
    outside.create.should be_false
    outside.target.should eq(outside_path)
  end

  it "warns when the peer routes to another agent through a more specific binding" do
    answers = minimal_answers
    document = setup_document
    document.route_warnings(answers, "main").should be_empty
    document.route_warnings(answers, "legacy").first.should contain("routes tui/local/operator to agent 'legacy'")
    document.route_warnings(answers, nil).first.should contain("no binding matches")
  end

  it "warns about pre-existing plaintext credentials without deleting them" do
    existing = <<-YAML
      providers:
        deepseek:
          protocol: openai-compatible
          api_key: sk-plaintext-existing
      YAML
    result = setup_document(existing).merge(minimal_answers)
    result.warnings.any?(&.includes?("plaintext credentials")).should be_true
    result.yaml.should contain("sk-plaintext-existing")
  end
end
