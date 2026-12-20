# spec-external-ok: iLink API 固定端点 ilinkai.weixin.qq.com 与 §3 账号形状断言，
# 白名单/装载校验需要真实平台域形状，零请求（#877，真机验证留 M10.2-WP9）。
# 微信账号装载校验（M10.2-WP3 #877，契约 §3）：独立文件避免与 loader_spec
# 既有 describe 顺序耦合。api_key 用明文测试值（env 引用会被 Loader fail-closed）。
require "spec"
require "../../../src/platform/config/loader"

private def weixin_yaml(accounts : String) : String
  body = accounts.gsub("\n", "\n    ")
  "providers:\n" +
    "  deepseek:\n" +
    "    api_key: sk-test\n" +
    "agents:\n" +
    "  main:\n" +
    "    model: deepseek-chat\n" +
    "channels:\n" +
    "  weixin:\n" +
    "    accounts:\n" +
    "    " + body + "\n"
end

describe "weixin 账号校验（M10.2-WP3 #877）" do
  it "合法 weixin 账号装载零错误" do
    config = ::Sebas::Platform::Config::Loader.from_content(weixin_yaml(<<-ACCT
      - id: personal
        bot_type: 3
        bot_id: wxbot@im.bot
        api_base_url: https://ilinkai.weixin.qq.com
        credential_refs:
          bot_token: keyring:weixin/personal/bot_token
      ACCT
    ))
    ::Sebas::Platform::Config::Loader.validate(config).should be_empty
  end

  it "缺 bot_token credential_refs → 拒绝（必需秘密只走 vault）" do
    acct_yaml = <<-ACCT
      - id: personal
        bot_type: 3
        bot_id: wxbot@im.bot
        api_base_url: https://ilinkai.weixin.qq.com
      ACCT
    yaml = weixin_yaml(acct_yaml)
    errors = begin
      ::Sebas::Platform::Config::Loader.from_content(yaml)
      [] of String
    rescue ex : ::Sebas::Platform::Config::ConfigError
      ex.message.is_a?(String) ? [ex.message] : [] of String
    end
    errors.join("\n").should contain("bot_token")
  end

  it "api_base_url 非白名单主机 / 非 HTTPS → 拒绝" do
    acct_yaml = <<-ACCT
      - id: personal
        bot_type: 3
        bot_id: wxbot@im.bot
        api_base_url: http://evil.example.com
        credential_refs:
          bot_token: keyring:weixin/personal/bot_token
      ACCT
    yaml = weixin_yaml(acct_yaml)
    errors = begin
      ::Sebas::Platform::Config::Loader.from_content(yaml)
      [] of String
    rescue ex : ::Sebas::Platform::Config::ConfigError
      ex.message.is_a?(String) ? [ex.message] : [] of String
    end
    errors.join("\n").should contain("not allowed")
  end

  it "bot_type 非 3 → 拒绝；bot_id 空 → 拒绝" do
    acct_yaml = <<-ACCT
      - id: personal
        bot_type: 2
        bot_id: ""
        api_base_url: https://ilinkai.weixin.qq.com
        credential_refs:
          bot_token: keyring:weixin/personal/bot_token
      ACCT
    yaml = weixin_yaml(acct_yaml)
    errors = begin
      ::Sebas::Platform::Config::Loader.from_content(yaml)
      [] of String
    rescue ex : ::Sebas::Platform::Config::ConfigError
      ex.message.is_a?(String) ? [ex.message] : [] of String
    end
    joined = errors.join("\n")
    joined.should contain("bot_type must be 3")
    joined.should contain("bot_id must not be empty")
  end

  it "同 ilink bot_id 两个账号 → 拒绝（避免多连接互踢）" do
    dup_yaml = <<-ACCT
      - id: a
        bot_type: 3
        bot_id: dup@im.bot
        api_base_url: https://ilinkai.weixin.qq.com
        credential_refs:
          bot_token: keyring:weixin/a/bot_token
      - id: b
        bot_type: 3
        bot_id: dup@im.bot
        api_base_url: https://ilinkai.weixin.qq.com
        credential_refs:
          bot_token: keyring:weixin/b/bot_token
      ACCT
    errors = begin
      ::Sebas::Platform::Config::Loader.from_content(weixin_yaml(dup_yaml))
      [] of String
    rescue ex : ::Sebas::Platform::Config::ConfigError
      ex.message.is_a?(String) ? [ex.message] : [] of String
    end
    errors.join("\n").should contain("duplicates an earlier weixin account")
  end
end
