require "spec"
require "json"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../support/gateway_spec_helper"

# 账号命令服务接线（M8.8-WP1 #846）：gateway 装配 AccountsService → Commands，
# IPC 与 HTTP 经同一实例；此处经 `gateway.ipc.commands.call` 断言端到端语义。
def accounts_service_yaml : String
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
    bindings:
      - { channel: email, account: mail-main, peer: "*", agent: main }
    YAML
end

def accounts_service_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(accounts_service_yaml)
end

def with_accounts_gateway(name : String, &) : Nil
  dir = gateway_tmp_dir(name)
  # config 落盘并传入：ReloadManager 与 AccountsService 装配的既有口径
  path = dir / "config.yaml"
  File.write(path, accounts_service_yaml)
  gateway = ::Sebas::Platform::CLI::Gateway.new(accounts_service_config, dir, path.to_s) do |agent, key|
    _ = {agent, key} # provider 工厂不需要 agent/key，但保留签名以复用 Gateway 装配口径
    ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
  end
  begin
    yield gateway, path
  ensure
    gateway.shutdown
  end
end

def command_result(gateway : ::Sebas::Platform::CLI::Gateway, command : String,
                   params : String = "{}") : ::Sebas::Admin::Service::Result
  result = gateway.ipc.commands.call(command, ::JSON.parse(params).as_h)
  raise "nil result for #{command}" if result.nil?
  result
end

def payload_of(result : ::Sebas::Admin::Service::Result) : Hash(String, JSON::Any)
  result.payload || raise "no payload (status=#{result.status})"
end

describe "gateway accounts service (#846)" do
  it "returns all four channels through accounts.list, including unbound ones" do
    with_accounts_gateway("accounts-list") do |gateway, _path|
      result = command_result(gateway, "accounts.list")
      result.status.should eq(200)
      payload = payload_of(result)
      entries = payload["accounts"].as_a
      channels = entries.map(&.["channel"].as_s).uniq!.sort!
      channels.should eq(%w[email lark slack wecom])
      entries.any? { |entry| entry["account_id"].as_s == "team-a" && entry["bound"].as_bool }.should be_true
    end
  end

  it "create 落缺凭据账号（Q4）：list 报 missing、不装配适配器" do
    with_accounts_gateway("accounts-create-q4") do |gateway, _path|
      result = command_result(gateway, "accounts.create",
        %({"channel":"email","account_id":"mail-late","platform":"imap"}))
      result.status.should eq(200)
      listing = command_result(gateway, "accounts.list")
      rows = payload_of(listing)["accounts"].as_a
      rows.find { |row| row["account_id"].as_s == "mail-late" }.try(&.["health"].as_s).should eq("missing")
      # 写命令要求 token：经 AUTH_REQUIRED 单点，匿名调用被传输层拒绝（此处只证服务成形）
      ::Sebas::Admin::Service::Commands.auth_required?("accounts.create").should be_true
      # 收紧裁决（#853）：accounts 读命令不再匿名
      ::Sebas::Admin::Service::Commands.auth_required?("accounts.list").should be_true
    end
  end

  it "rotate-credential（source-only）后 Q4 账号凭据补齐并重建（health 离开 missing，refs 落盘）" do
    with_accounts_gateway("accounts-rotate-q4") do |gateway, path|
      gateway.ipc.commands.call("accounts.create",
        ::JSON.parse(%({"channel":"email","account_id":"mail-late","platform":"imap"})).as_h)
      # stdin 来源：值经 IPC 可信通道（stdin_value），不进 HTTP/参数列表（#848 契约 §4.3）
      result = command_result(gateway, "accounts.rotate-credential",
        %({"channel":"email","account_id":"mail-late","name":"password","source":{"kind":"stdin"},"stdin_value":"p2"}))
      result.status.should eq(200)
      # Q4 首填落 credential_refs：重启后的行为由 vault/refs 决定
      File.read(path).should contain("keyring:email/mail-late/password")
      listing = command_result(gateway, "accounts.list")
      rows = payload_of(listing)["accounts"].as_a
      rows.find { |row| row["account_id"].as_s == "mail-late" }.try(&.["health"].as_s).should_not eq("missing")
    end
  end

  it "delete 遇显式绑定引用返回 conflict 并列出引用" do
    with_accounts_gateway("accounts-delete-conflict") do |gateway, _path|
      result = command_result(gateway, "accounts.delete",
        %({"channel":"email","account_id":"mail-main"}))
      result.status.should eq(409)
      delete_payload = payload_of(result)
      delete_payload["referenced_by"].as_a.size.should eq(1)
    end
  end

  it "disable 写 enabled 开关并经热更新生效（list 报 disabled）" do
    with_accounts_gateway("accounts-disable-toggle") do |gateway, _path|
      result = command_result(gateway, "accounts.disable",
        %({"channel":"slack","account_id":"team-a"}))
      result.status.should eq(200)
      listing = command_result(gateway, "accounts.list")
      rows = payload_of(listing)["accounts"].as_a
      rows.find { |row| row["account_id"].as_s == "team-a" }.try(&.["health"].as_s).should eq("disabled")
    end
  end

  it "accounts.status 经 gateway 装配后返回运行期真值（M8.8-WP2 #847 实现）" do
    with_accounts_gateway("accounts-status-live") do |gateway, _path|
      result = command_result(gateway, "accounts.status",
        %({"channel":"email","account_id":"mail-main"}))
      result.status.should eq(200)
      payload = payload_of(result)
      payload["channel"].as_s.should eq("email")
      payload["account_id"].as_s.should eq("mail-main")
      payload["health"].as_s.should_not be_empty
      # 未绑定运行态不伪造 token/限流快照；成功回执不带错误文本
      unless payload["bound"].as_bool
        payload["token"].raw.should be_nil
        payload["rate_limit"].raw.should be_nil
      end
      result.error.should be_nil
    end
  end
end
