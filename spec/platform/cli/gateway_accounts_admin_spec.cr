require "spec"
require "json"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../support/gateway_spec_helper"

# 账号管理面接线（M8.2-WP1 #143）：gateway 注入的 handler 对 accounts.* /
# channels.probe 的端到端语义（真 gateway 装配，假 provider）。
def accounts_admin_yaml : String
  <<-YAML
    #{gw_random_port_yaml}

    channels:
      email:
        accounts:
          - id: mail-main
            platform: imap
            receive: imap-idle
            credentials: { user: u@example.com, password: p }
      wecom:
        accounts:
          - id: corp-main
            mode: app-callback
            callback_path: /msg
            credentials: { corpid: c1, agentid: a1, token: t1, aes_key: abcdefghijklmnopqrstuvwxyzabcdefghijklmnopq, secret: s1 }
      lark:
        accounts:
          - id: feishu-main
            platform: feishu.cn
            receive: webhook
            credentials: { app_id: cli_a1, app_secret: s1 }
      slack:
        accounts:
          - id: team-a
            credentials: { app_token: xapp-1, bot_token: xoxb-1 }
    agents:
      main: { model: fake/chat }
    YAML
end

def accounts_admin_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(accounts_admin_yaml)
end

def with_accounts_gateway(name : String, &) : Nil
  dir = gateway_tmp_dir(name)
  gateway = ::Sebas::Platform::CLI::Gateway.new(accounts_admin_config, dir) do |agent, key|
    _ = {agent, key} # provider 工厂不需要 agent/key，但保留签名以复用 Gateway 装配口径
    ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
  end
  begin
    yield gateway
  ensure
    gateway.shutdown
  end
end

describe "gateway accounts admin (#143)" do
  it "returns all four channels through accounts.list, including unbound ones" do
    with_accounts_gateway("accounts-list") do |gateway|
      status, payload = gateway.handle_accounts_admin("accounts.list", JSON.parse("{}"))
      status.should eq(200)
      entries = JSON.parse(payload)["accounts"].as_a
      channels = entries.map(&.["channel"].as_s).uniq!.sort!
      channels.should eq(%w[email lark slack wecom])
      entries.any? { |entry| entry["account_id"].as_s == "team-a" && entry["bound"].as_bool }.should be_true
    end
  end

  it "disable stops the adapter and lists the account as disabled" do
    with_accounts_gateway("accounts-disable") do |gateway|
      status, payload = gateway.handle_accounts_admin(
        "accounts.disable", JSON.parse(%({"channel":"slack","account_id":"team-a"})))
      status.should eq(200)
      payload.should contain("true")
      gateway.channels.find("slack", "team-a").should be_nil

      _status, listed = gateway.handle_accounts_admin("accounts.list", JSON.parse("{}"))
      entry = JSON.parse(listed)["accounts"].as_a.find { |item| item["account_id"].as_s == "team-a" }
      entry.should_not be_nil
      entry.try(&.["health"].as_s).should eq("disabled")
    end
  end

  it "probe reports bound accounts as ok and missing ones with a typed error" do
    with_accounts_gateway("accounts-probe") do |gateway|
      status, payload = gateway.handle_accounts_admin("channels.probe", JSON.parse("{}"))
      status.should eq(200)
      entries = JSON.parse(payload)["accounts"].as_a
      slack = entries.find { |entry| entry["account_id"].as_s == "team-a" }
      slack.should_not be_nil
      # 无网络环境下 Slack 适配器自报 offline，probe 应给 typed unhealthy 而不是崩
      error = slack.try(&.["error"].as_s?)
      (error.nil? || error == "unhealthy: offline").should be_true
      gateway.handle_accounts_admin("accounts.disable", JSON.parse(%({"channel":"slack","account_id":"team-a"})))
      _status, probed = gateway.handle_accounts_admin("channels.probe", JSON.parse("{}"))
      disabled = JSON.parse(probed)["accounts"].as_a.find { |entry| entry["account_id"].as_s == "team-a" }
      disabled.try(&.["error"].as_s).should eq("disabled")
    end
  end

  it "rejects writes for unknown channels with a typed error" do
    with_accounts_gateway("accounts-bad") do |gateway|
      status, payload = gateway.handle_accounts_admin(
        "accounts.disable", JSON.parse(%({"channel":"telegram","account_id":"x"})))
      status.should eq(409)
      payload.should contain("unknown channel")
    end
  end
end
