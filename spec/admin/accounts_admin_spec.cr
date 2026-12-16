require "spec"
require "file_utils"
require "../../src/platform/keys/win_credential_manager"
require "../../src/admin/accounts_admin"
require "../../src/platform/config/loader"
require "../support/gateway_spec_helper"

# 渠道账号管理面（M8.2-WP1 #143）：四渠道枚举、disable 停 fiber、enable 重建、
# rotate-credential 写 vault、probe typed error。
class FakeChannelAdapter < Sebas::Channels::ChannelAdapter
  @@stops = 0
  @@starts = 0

  def self.stops : Int32
    @@stops
  end

  def self.starts : Int32
    @@starts
  end

  def self.reset : Nil
    @@stops = 0
    @@starts = 0
  end

  def initialize(channel_type : String, account_id : String, @health_value : String = "online")
    super(channel_type, account_id)
  end

  def start : Nil
    @@starts += 1
  end

  def stop : Nil
    @@stops += 1
  end

  def send(peer : String, content : String, idempotency_key : String? = nil) : Sebas::Channels::SendResult
    Sebas::Channels::SendResult.success
  end

  def health : String
    @health_value
  end
end

def accounts_yaml : String
  gw_random_port_yaml + <<-YAML

    agents:
      main: { model: fake/chat }

    channels:
      email:
        accounts:
          - id: mail-main
            platform: imap
            receive: imap-idle
            credentials: { user: u@example.com, password: p }
          - id: main
            platform: imap
            receive: imap-idle
            credentials: { user: main@example.com, password: p }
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
          - id: slack-main
            credentials: { app_token: xapp-1, bot_token: xoxb-1 }
    YAML
end

def accounts_admin_setup : {Sebas::Admin::AccountsAdmin, Sebas::Channels::Registry, Sebas::Platform::Supervisor::Supervisor}
  config = ::Sebas::Platform::Config::Loader.from_content(accounts_yaml)
  registry = ::Sebas::Channels::Registry.new
  supervisor = ::Sebas::Platform::Supervisor::Supervisor.new
  rebuilds = [] of String
  admin = ::Sebas::Admin::AccountsAdmin.new(
    config, registry, supervisor, nil,
    ->(_channel : String, _account_id : String) { nil.as(String?) },
    ->(channel : String, account_id : String) { rebuilds << "#{channel}/#{account_id}"; nil })
  {admin, registry, supervisor}
end

describe Sebas::Admin::AccountsAdmin do
  before_each { FakeChannelAdapter.reset }

  it "lists all four channels including unbound slack accounts" do
    admin, _registry, _supervisor = accounts_admin_setup
    entries = admin.entries
    entries.map(&.channel).uniq!.sort!.should eq(%w[email lark slack wecom])
    slack = entries.find { |entry| entry.account_id == "slack-main" }
    slack.should_not be_nil
    slack.try(&.bound).should be_false
    slack.try(&.health).should eq("unbound")
  end

  it "disable stops the adapter fiber and enable rebuilds from config" do
    admin, registry, supervisor = accounts_admin_setup
    adapter = FakeChannelAdapter.new("slack", "slack-main")
    registry.register(adapter)
    supervisor.register(adapter)

    admin.disable("slack", "slack-main").should be_nil
    registry.find("slack", "slack-main").should be_nil
    FakeChannelAdapter.stops.should eq(1)

    admin.enable("slack", "slack-main").should be_nil
    entries = admin.entries
    entries.find { |entry| entry.account_id == "slack-main" }.try(&.health).should eq("unbound")
  end

  it "disable removes only the target channel account even with a same-name cross-channel account (M8 #844)" do
    admin, registry, supervisor = accounts_admin_setup
    email_adapter = FakeChannelAdapter.new("email", "main")
    slack_adapter = FakeChannelAdapter.new("slack", "slack-main")
    registry.register(email_adapter)
    registry.register(slack_adapter)
    supervisor.register(email_adapter)
    supervisor.register(slack_adapter)

    admin.disable("email", "main").should be_nil
    registry.find("email", "main").should be_nil
    supervisor.health_status("email", "main").should be_nil
    supervisor.health_status("slack", "slack-main").should eq("registered")
    FakeChannelAdapter.stops.should eq(1)
  end

  it "rejects enable on an account that was never disabled" do
    admin, _registry, _supervisor = accounts_admin_setup
    admin.enable("slack", "slack-main").should eq("not disabled: slack/slack-main")
  end

  it "probe reports typed errors for unbound and disabled accounts" do
    admin, _registry, _supervisor = accounts_admin_setup
    probe = admin.probe
    probe.find { |entry| entry.account_id == "slack-main" }.try(&.error).should eq("not bound")

    admin.disable("email", "mail-main")
    admin.probe.find { |entry| entry.account_id == "mail-main" }.try(&.error).should eq("disabled")
  end

  it "rotates credentials into the vault and surfaces the new value" do
    config = ::Sebas::Platform::Config::Loader.from_content(accounts_yaml)
    dir = Dir.tempdir
    vault_path = Path[dir] / "accounts-vault-#{Random::Secure.hex(4)}.vault"
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(vault_path, nil)
    registry = ::Sebas::Channels::Registry.new
    supervisor = ::Sebas::Platform::Supervisor::Supervisor.new
    admin = ::Sebas::Admin::AccountsAdmin.new(
      config, registry, supervisor, vault,
      ->(_channel : String, _account_id : String) { nil.as(String?) },
      ->(_channel : String, _account_id : String) { nil.as(String?) })

    admin.rotate("slack", "slack-main", "bot_token", "xoxb-rotated").should be_nil
    vault.get("slack", "slack-main", "bot_token").should eq("xoxb-rotated")
    File.delete(vault_path) if File.exists?(vault_path)
  end

  it "rotate fails loudly when no vault is wired" do
    admin, _registry, _supervisor = accounts_admin_setup
    admin.rotate("slack", "slack-main", "bot_token", "xoxb-rotated").should eq("vault unavailable")
  end
end
