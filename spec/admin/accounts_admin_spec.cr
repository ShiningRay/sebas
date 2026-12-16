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

  it "EmailAccount#masked_user 掩码：本地部分首尾保留中间 ***，域名全显，异常输入归 -" do
    make = ->(user : String?) {
      yaml = user ? "id: a\ncredentials:\n  user: \"#{user}\"\n" : "id: a\n"
      ::Sebas::Platform::Config::EmailAccount.from_yaml(yaml)
    }
    make.call("pingfan.ray@gmail.com").masked_user.should eq("p***y@gmail.com")
    make.call("ab@x.com").masked_user.should eq("a***@x.com")
    make.call("nouser@x.com").masked_user.should eq("n***r@x.com")
    make.call("no-at-sign").masked_user.should eq("-")
    make.call(nil).masked_user.should eq("-")
  end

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

  describe "detail (accounts.get)" do
    it "明文凭据账号：配置层字段直读，凭据只给引用名不回显值" do
      admin, _registry, _supervisor = accounts_admin_setup
      detail = admin.detail("email", "mail-main") || raise "expected detail"
      detail["channel"].as_s.should eq("email")
      detail["account_id"].as_s.should eq("mail-main")
      detail["address"].as_s.should eq("u@example.com")
      detail["bound"].as_bool.should be_false
      detail["health"].as_s.should eq("unbound")
      detail["platform"].as_s.should eq("imap")
      detail["receive"].as_s.should eq("imap-idle")
      detail["smtp_host"].as_s?.should be_nil
      detail["credential_refs"].as_a.should be_empty
    end

    it "ref 形态账号：地址回读 vault，引用名清单排序输出；未知账号 nil" do
      # 追加一个 ref 形态 email 账号（凭据只留 keyring 引用，明文在 vault）。
      # 注意 accounts_yaml 经 heredoc 剥离后容器缩进是 2 空格、条目 6 空格。
      insertion = <<-YAML
              - id: ref-mail
                platform: imap2
                credential_refs:
                  user: keyring:email/ref-mail/user
                  password: keyring:email/ref-mail/password
        YAML
      patched = accounts_yaml.gsub("  wecom:", insertion + "\n  wecom:")
      config = ::Sebas::Platform::Config::Loader.from_content(patched)
      dir = Dir.tempdir
      vault_path = Path[dir] / "accounts-detail-#{Random::Secure.hex(4)}.vault"
      vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(vault_path, nil)
      vault.set("email", "ref-mail", "user", "ref-user@example.com")
      registry = ::Sebas::Channels::Registry.new
      supervisor = ::Sebas::Platform::Supervisor::Supervisor.new
      admin = ::Sebas::Admin::AccountsAdmin.new(
        config, registry, supervisor, vault,
        ->(_channel : String, _account_id : String) { nil.as(String?) },
        ->(_channel : String, _account_id : String) { nil.as(String?) })

      detail = admin.detail("email", "ref-mail") || raise "expected detail"
      detail["address"].as_s.should eq("ref-user@example.com")
      detail["platform"].as_s.should eq("imap2")
      detail["credential_refs"].as_a.map(&.as_s).should eq(%w[password user])
      admin.detail("email", "ghost").should be_nil
      admin.detail("tui", "local").should be_nil # tui 不在管理面四渠道闭集
      File.delete(vault_path) if File.exists?(vault_path)
    end
  end
end
