require "spec"
require "file_utils"
require "../../src/sebas"

# 渠道账号创建写管线（accounts.create）：email 账号三段式落盘热生效，
# 秘密只进 vault（YAML 留 keyring 引用），重复 409、未接渠道 400、
# reload 拒绝 / 写盘失败回删 vault 条目。
def aw_base_yaml : String
  <<-YAML
    channels:
      email:
        accounts:
          - id: acc-a
            platform: h1
            receive: imap-idle
            credentials: { user: u, password: p }
      tui:
        accounts: [{ id: local }]
    agents:
      main: { model: fake/chat }
    gateway:
      http: { bind: 127.0.0.1, port: 18790 }
    YAML
end

class AwFakeVault < ::Sebas::Platform::Keys::Vault
  getter stored : Hash(String, String)

  def initialize
    @stored = {} of String => String
  end

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @stored["#{channel_type}/#{account_id}/#{name}"] = secret
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    @stored["#{channel_type}/#{account_id}/#{name}"]?
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @stored.delete("#{channel_type}/#{account_id}/#{name}")
  end
end

def aw_env(name : String, yaml : String = aw_base_yaml)
  dir = Path[Dir.tempdir, "sebas-accounts-writer", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  path = dir / "config.yaml"
  File.write(path, yaml)
  manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |_config|
    ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
  end
  manager.reload_from_file.accepted.should be_true
  vault = AwFakeVault.new
  writer = ::Sebas::Admin::Service::AccountsWriter.new(
    path,
    ->(text : String) { manager.reload_from_content(text) },
    -> { ::Sebas::Platform::Config::CURRENT.get.channels },
    vault
  )
  {dir: dir, path: path, writer: writer, vault: vault}
end

module Sebas
  describe "accounts.create 写命令" do
    it "create 追加 email 账号：YAML 留引用、秘密进 vault、落盘热生效" do
      env = aw_env("create")
      result = env[:writer].create(JSON.parse(%({"channel": "email", "account_id": "acc-b", "platform": "imap.example.com", "user": "b@example.com", "password": "pw"})))
      result.status.should eq(200)
      payload = result.payload || raise "expected payload"
      payload["applied"].as_bool.should be_true
      payload["address"].as_s.should eq("b@example.com")

      # 进程内配置已热换：新账号可见，凭据在 vault，YAML 只留引用
      accounts = ::Sebas::Platform::Config::CURRENT.get.channels.email.try(&.accounts) || raise "email channel missing"
      accounts.size.should eq(2)
      added = accounts.find(&.id.==("acc-b")) || raise "added account missing"
      added.credential_refs["user"].should eq("keyring:email/acc-b/user")
      added.credential_refs["password"].should eq("keyring:email/acc-b/password")
      added.credentials.should be_empty
      env[:vault].get("email", "acc-b", "user").should eq("b@example.com")
      env[:vault].get("email", "acc-b", "password").should eq("pw")

      written = File.read(env[:path])
      written.should contain("id: acc-b")
      written.should contain("keyring:email/acc-b/password")
      written.should_not contain("b@example.com")
      FileUtils.rm_rf(env[:dir])
    end

    it "重复账号 409，校验失败 400 不落盘" do
      env = aw_env("validate")
      writer = env[:writer]

      duplicate = writer.create(JSON.parse(%({"channel": "email", "account_id": "acc-a", "platform": "h1", "user": "a@x.com", "password": "p"})))
      duplicate.status.should eq(409)

      bad_channel = writer.create(JSON.parse(%({"channel": "wecom", "account_id": "acc-x", "platform": "h1", "user": "a@x.com", "password": "p"})))
      bad_channel.status.should eq(400)

      bad_id = writer.create(JSON.parse(%({"channel": "email", "account_id": "Bad ID", "platform": "h1", "user": "a@x.com", "password": "p"})))
      bad_id.status.should eq(400)

      bad_user = writer.create(JSON.parse(%({"channel": "email", "account_id": "acc-x", "platform": "h1", "user": "not-an-email", "password": "p"})))
      bad_user.status.should eq(400)

      ::Sebas::Platform::Config::CURRENT.get.channels.email.try(&.accounts.size).should eq(1)
      File.read(env[:path]).should_not contain("acc-x")
      FileUtils.rm_rf(env[:dir])
    end

    it "reload 拒绝时不落盘且回删 vault 条目" do
      env = aw_env("rejected")
      # 造一个 reload 必拒的 writer：reload_from_content 恒返回 accepted=false
      broken_reload = ::Sebas::Admin::Service::AccountsWriter.new(
        env[:path],
        ->(_text : String) { ::Sebas::Platform::Config::ReloadResult.new(false, ["rejected by test"], [] of String, [] of String) },
        -> { ::Sebas::Platform::Config::CURRENT.get.channels },
        env[:vault]
      )
      result = broken_reload.create(JSON.parse(%({"channel": "email", "account_id": "acc-b", "platform": "h1", "user": "b@x.com", "password": "p"})))
      result.status.should eq(400)
      env[:vault].get("email", "acc-b", "user").should be_nil
      env[:vault].get("email", "acc-b", "password").should be_nil
      File.read(env[:path]).should_not contain("acc-b")
      FileUtils.rm_rf(env[:dir])
    end

    it "vault 未装配 fail-closed 400" do
      dir = Path[Dir.tempdir, "sebas-accounts-writer", "novault-#{Random::Secure.hex(4)}"]
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      path = dir / "config.yaml"
      File.write(path, aw_base_yaml)
      manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |_config|
        ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
      end
      manager.reload_from_file.accepted.should be_true
      writer = ::Sebas::Admin::Service::AccountsWriter.new(
        path,
        ->(text : String) { manager.reload_from_content(text) },
        -> { ::Sebas::Platform::Config::CURRENT.get.channels },
        nil
      )
      result = writer.create(JSON.parse(%({"channel": "email", "account_id": "acc-b", "platform": "h1", "user": "b@x.com", "password": "p"})))
      result.status.should eq(400)
      FileUtils.rm_rf(dir)
    end
  end
end
