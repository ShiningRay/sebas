# spec-external-ok: 钉钉账号装载形状与 client_id 唯一性断言，零网络、零真实
# 凭据（M10.3-WP1 #887，contract dingtalk-channel-onboarding.md §5）。
require "spec"
require "../../../src/platform/config/loader"

private def dingtalk_yaml(accounts : String, bindings : String = "") : String
  body = accounts.gsub("\n", "\n    ")
  yaml = "providers:\n" +
         "  deepseek:\n" +
         "    api_key: sk-test\n" +
         "agents:\n" +
         "  main:\n" +
         "    model: deepseek-chat\n" +
         "channels:\n" +
         "  dingtalk:\n" +
         "    accounts:\n" +
         "    " + body + "\n"
  yaml += "bindings:\n" + bindings unless bindings.empty?
  yaml
end

private def dingtalk_errors(yaml : String) : String
  ::Sebas::Platform::Config::Loader.from_content(yaml)
  ""
rescue ex : ::Sebas::Platform::Config::ConfigError
  ex.message.to_s
end

private def dingtalk_account_yaml(id : String = "main", client_id : String = "ding-app-1",
                                  ref_names : Array(String) = %w[client_id client_secret],
                                  ref_account : String = id) : String
  lines = ["- id: #{id}", "  client_id: #{client_id}", "  credential_refs:"]
  ref_names.each do |name|
    lines << "    #{name}: keyring:dingtalk/#{ref_account}/#{name}"
  end
  lines.join("\n") + "\n"
end

describe "dingtalk 账号校验（M10.3-WP1 #887）" do
  it "手工配置（client_id + 两条 credential_refs）可加载，binding 能解析账号" do
    yaml = dingtalk_yaml(dingtalk_account_yaml, "  - channel: dingtalk\n    account: main\n    agent: main\n")
    config = ::Sebas::Platform::Config::Loader.from_content(yaml)
    ::Sebas::Platform::Config::Loader.validate(config).should be_empty
    channel = config.channels.dingtalk || raise "expected dingtalk channel"
    channel.accounts.size.should eq(1)
    account = channel.accounts.first
    account.client_id.should eq("ding-app-1")
    account.credential_refs.should eq({
      "client_id"     => "keyring:dingtalk/main/client_id",
      "client_secret" => "keyring:dingtalk/main/client_secret",
    })
    account.credentials_complete?.should be_true
    config.channels.account_ids("dingtalk").should eq(["main"])

    # 仅 Stream：不设 receive / mode 字段。
    raw = YAML.parse(yaml)
    account_node = raw["channels"]["dingtalk"]["accounts"][0]
    account_node["mode"]?.should be_nil
    account_node["receive"]?.should be_nil
  end

  it "缺 client_id 身份字段 → 拒绝" do
    acct = <<-ACCT
      - id: main
        credential_refs:
          client_id: keyring:dingtalk/main/client_id
          client_secret: keyring:dingtalk/main/client_secret
      ACCT
    errors = dingtalk_errors(dingtalk_yaml(acct))
    errors.should contain("client_id must not be empty")
  end

  it "credential_refs 缺 client_secret 或 client_id → 拒绝（不能写半套凭据）" do
    no_secret = dingtalk_account_yaml(ref_names: ["client_id"])
    dingtalk_errors(dingtalk_yaml(no_secret)).should contain("credential_refs.client_secret is required")

    no_id = dingtalk_account_yaml(ref_names: ["client_secret"])
    dingtalk_errors(dingtalk_yaml(no_id)).should contain("credential_refs.client_id is required")
  end

  it "引用指到其他账号命名空间 → 通用引用校验拒绝" do
    wrong = dingtalk_account_yaml(ref_account: "other")
    dingtalk_errors(dingtalk_yaml(wrong)).should contain("credential_refs.client_id")
  end

  it "同 client_id 的第二个账号装载期被拒" do
    accounts = dingtalk_account_yaml("a", "dup-client") + dingtalk_account_yaml("b", "dup-client")
    errors = dingtalk_errors(dingtalk_yaml(accounts))
    errors.should contain("channels.dingtalk.accounts[1].client_id 'dup-client' duplicates an earlier dingtalk account")
  end
end
