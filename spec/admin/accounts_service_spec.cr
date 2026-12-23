require "spec"
require "file_utils"
require "http/client"
require "../../src/sebas"

# 账号命令服务（M8.8-WP1 #846 / M8.8-WP3 #848，契约 accounts-admin-write.md §4–§6）：
# list/probe 只读投影；create 的 Q4 缺凭据语义；enable/disable 写配置开关经
# 热更新管线；delete 的绑定引用 conflict 与双键摘除；update 的身份/凭据拒绝；
# rotate source-only（file/env/stdin）与存量明文迁移（vault 先写 + 同事务落
# refs + 失败回滚）；失败路径回滚。
class ServiceFakeChannelAdapter < Sebas::Channels::ChannelAdapter
  @@stops = 0

  def self.stops : Int32
    @@stops
  end

  def self.reset : Nil
    @@stops = 0
  end

  def initialize(channel_type : String, account_id : String, @health_value : String = "online")
    super(channel_type, account_id)
  end

  def start : Nil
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

describe "账号 display_name（M11-WP4 #930）" do
  it "accounts.list 回执返回 display_name；缺省为 null" do
    env = accounts_service_env("display-name-list")
    rows = service_rows(env[:service])
    lark = rows.find { |row| row["channel"].as_s == "lark" && row["account_id"].as_s == "feishu-main" } ||
           raise "missing lark account row"
    lark.as_h.has_key?("display_name").should be_true
    lark["display_name"].raw.should be_nil
  end

  it "accounts.update 可改 display_name 且热更新生效；空串清除" do
    env = accounts_service_env("display-name-update")
    result = env[:service].update(JSON.parse(
      %({"channel":"lark","account_id":"feishu-main","display_name":"工作飞书"})))
    result.status.should eq(200)
    lark = ::Sebas::Platform::Config::CURRENT.get.channels.lark.try(&.accounts.find { |a| a.id == "feishu-main" })
    lark.try(&.display_name).should eq("工作飞书")
    row = service_rows(env[:service]).find do |item|
      item["channel"].as_s == "lark" && item["account_id"].as_s == "feishu-main"
    end || raise "missing lark account row"
    row["display_name"].as_s.should eq("工作飞书")
    File.read(env[:path]).should contain("display_name: 工作飞书")

    cleared = env[:service].update(JSON.parse(
      %({"channel":"lark","account_id":"feishu-main","display_name":""})))
    cleared.status.should eq(200)
    lark_after = ::Sebas::Platform::Config::CURRENT.get.channels.lark.try(&.accounts.find { |a| a.id == "feishu-main" })
    lark_after.try(&.display_name).should be_nil
    File.read(env[:path]).should_not contain("display_name")
  end

  it "Loader 拒绝空白 display_name 与超过 80 字符的 display_name" do
    blank = <<-YAML
      agents:
        main: { model: fake/chat }
      channels:
        lark:
          accounts:
            - id: lark-a
              platform: feishu.cn
              receive: ws-longconn
              display_name: "   "
              credentials: { app_id: a, app_secret: b }
      YAML
    expect_raises(::Sebas::Platform::Config::ValidationError, /display_name/) do
      ::Sebas::Platform::Config::Loader.from_content(blank)
    end

    long = <<-YAML
      agents:
        main: { model: fake/chat }
      channels:
        lark:
          accounts:
            - id: lark-a
              platform: feishu.cn
              receive: ws-longconn
              display_name: #{("x" * 81).to_json}
              credentials: { app_id: a, app_secret: b }
      YAML
    expect_raises(::Sebas::Platform::Config::ValidationError, /display_name/) do
      ::Sebas::Platform::Config::Loader.from_content(long)
    end
  end
end

class ServiceFakeVault < Sebas::Platform::Keys::Vault
  getter store = Hash(String, String).new

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @store["#{channel_type}/#{account_id}/#{name}"] = secret
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    @store["#{channel_type}/#{account_id}/#{name}"]?
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @store.delete("#{channel_type}/#{account_id}/#{name}")
  end
end

# 迁移 vault 写失败注入：对轮换名 set 抛 VaultError（明文组先行写入已成功），
# 用于验证逆序恢复快照、无半态（fail-closed）。
class RotateFailOnPasswordVault < ServiceFakeVault
  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    raise ::Sebas::Platform::Keys::VaultError.new("boom") if name == "password"
    super
  end
end

AS_BASE_YAML = <<-YAML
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
        - id: slack-main
          credentials: { app_token: xapp-1, bot_token: xoxb-1 }
    telegram:
      accounts:
        - id: tg-main
          bot_username: sebas_tg_bot
          bot_token: "123:legacy"
  agents:
    main: { model: fake/chat }
  bindings:
    - { channel: email, account: mail-main, peer: "*", agent: main }
  YAML

def accounts_service_env(name : String, yaml : String = AS_BASE_YAML,
                         vault : ::Sebas::Platform::Keys::Vault | Bool = false)
  dir = Path[Dir.tempdir, "sebas-accounts-service", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  path = dir / "config.yaml"
  File.write(path, yaml)
  manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |_config|
    ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
  end
  manager.reload_from_file.accepted.should be_true
  registry = ::Sebas::Channels::Registry.new
  supervisor = ::Sebas::Platform::Supervisor::Supervisor.new
  rebuilds = [] of String
  fake_vault = vault.is_a?(Bool) ? (vault ? ServiceFakeVault.new : nil) : vault
  service = ::Sebas::Admin::Service::AccountsService.new(
    path,
    ->(text : String) { manager.reload_from_content(text) },
    -> { ::Sebas::Platform::Config::CURRENT.get.channels },
    -> { ::Sebas::Platform::Config::CURRENT.get.bindings },
    registry, supervisor, fake_vault,
    ->(_channel : String, _account_id : String) { nil.as(String?) },
    ->(channel : String, account_id : String) { rebuilds << "#{channel}/#{account_id}"; nil })
  {
    service: service, path: path, manager: manager,
    registry: registry, supervisor: supervisor,
    rebuilds: rebuilds, vault: fake_vault,
  }
end

def service_rows(service : ::Sebas::Admin::Service::AccountsService) : Array(JSON::Any)
  payload = service.list.payload || raise "accounts.list has no payload"
  payload["accounts"].raw.as(Array(JSON::Any))
end

def service_list_health(service : ::Sebas::Admin::Service::AccountsService,
                        channel : String, account_id : String) : String
  rows = service_rows(service)
  row = rows.find { |entry| entry["channel"].as_s == channel && entry["account_id"].as_s == account_id } ||
        raise "row not found: #{channel}/#{account_id}"
  row["health"].as_s
end

module Sebas
  describe "账号命令服务 (M8.8-WP1 #846 / WP3 #848)" do
    it "list 覆盖五渠道且未绑定账号可见；Q4 缺凭据账号报 missing" do
      env = accounts_service_env("list")
      env[:service].create(::JSON.parse(%({"channel":"email","account_id":"mail-late","platform":"imap"})))
      rows = service_rows(env[:service])
      rows.map(&.["channel"].as_s).uniq!.sort!.should eq(%w[email lark slack telegram wecom])
      rows.find { |row| row["account_id"].as_s == "mail-late" }.try(&.["health"].as_s).should eq("missing")
      rows.find { |row| row["account_id"].as_s == "mail-main" }.try(&.["health"].as_s).should eq("unbound")
      telegram = rows.find { |row| row["channel"].as_s == "telegram" && row["account_id"].as_s == "tg-main" }
      telegram.try(&.["address"].as_s).should eq("sebas_tg_bot")
    end

    it "create 拒绝 credentials/credential_refs、未知字段、坏 id、未知渠道与重复" do
      env = accounts_service_env("create-reject")
      env[:service].create(::JSON.parse(%({"channel":"email","account_id":"m2","platform":"imap","credentials":{}}))).status.should eq(400)
      env[:service].create(::JSON.parse(%({"channel":"email","account_id":"m2","platform":"imap","bogus":1}))).status.should eq(400)
      env[:service].create(::JSON.parse(%({"channel":"email","account_id":"Bad_ID","platform":"imap"}))).status.should eq(400)
      env[:service].create(::JSON.parse(%({"channel":"matrix","account_id":"t1"}))).status.should eq(400)
      env[:service].create(::JSON.parse(%({"channel":"email","account_id":"mail-main","platform":"imap"}))).status.should eq(409)
    end

    it "create 落盘 allow_missing_credentials 且 Loader 先验通过；结构缺项仍拒绝" do
      env = accounts_service_env("create-q4")
      result = env[:service].create(::JSON.parse(%({"channel":"email","account_id":"mail-late","platform":"imap"})))
      result.status.should eq(200)
      create_payload = result.payload || raise "create has no payload"
      create_payload["health"].as_s.should eq("missing")
      File.read(env[:path]).should contain("allow_missing_credentials")
      # 结构校验不豁免：缺 platform 的 email 账号即便置位也拒绝
      bad = env[:service].create(::JSON.parse(%({"channel":"email","account_id":"m3"})))
      bad.status.should eq(400)
      bad.error.to_s.should contain("platform (IMAP host) is required")
    end

    it "rotate 只收来源（M8.8-WP3 #848）：secret 明文载荷显式拒绝且零副作用" do
      env = accounts_service_env("rotate-legacy", vault: true)
      before = File.read(env[:path])
      result = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-main","name":"password","secret":"p2"})))
      result.status.should eq(400)
      result.error.to_s.should contain("takes 'source'")
      File.read(env[:path]).should eq(before)
      rotated_vault = env[:vault] || raise "vault not wired in spec env"
      rotated_vault.store.should be_empty
    end

    it "telegram 管理面：get 暴露非秘密身份、create/update/rotate/enable 走同一管线" do
      env = accounts_service_env("telegram-admin", vault: true)
      get = env[:service].get(::JSON.parse(%({"channel":"telegram","account_id":"tg-main"})))
      get.status.should eq(200)
      detail = get.payload || raise "telegram get has no payload"
      detail["bot_username"].as_s.should eq("sebas_tg_bot")

      created = env[:service].create(::JSON.parse(
        %({"channel":"telegram","account_id":"tg-late","bot_username":"late_bot","api_base_url":"https://api.telegram.test"})))
      created.status.should eq(200)
      (created.payload || raise "telegram create has no payload")["health"].as_s.should eq("missing")
      File.read(env[:path]).should contain("allow_missing_credentials")
      service_list_health(env[:service], "telegram", "tg-late").should eq("missing")

      rotated = env[:service].rotate(::JSON.parse(
        %({"channel":"telegram","account_id":"tg-late","name":"bot_token","source":{"kind":"stdin"},"stdin_value":"456:new"})))
      rotated.status.should eq(200)
      (rotated.payload || raise "telegram rotate has no payload")["migrated"].raw.should be_false
      File.read(env[:path]).should contain("keyring:telegram/tg-late/bot_token")
      File.read(env[:path]).should_not contain("456:new")
      service_list_health(env[:service], "telegram", "tg-late").should eq("unbound")

      # 凭据字段仍不可经 update 写；非秘密身份字段可改。
      env[:service].update(::JSON.parse(%({"channel":"telegram","account_id":"tg-late","credentials":{}}))).status.should eq(400)
      updated = env[:service].update(::JSON.parse(%({"channel":"telegram","account_id":"tg-late","bot_username":"late_bot_2"})))
      updated.status.should eq(200)
      File.read(env[:path]).should contain("late_bot_2")

      env[:rebuilds].clear
      enabled = env[:service].enable(::JSON.parse(%({"channel":"telegram","account_id":"tg-late"})))
      enabled.status.should eq(200)
      env[:rebuilds].should contain("telegram/tg-late")
    end

    it "telegram 旧直写 bot_token 首次 rotate 迁入 vault 并从 YAML 移除" do
      env = accounts_service_env("telegram-legacy", vault: true)
      before = File.read(env[:path])
      before.should contain("123:legacy")
      result = env[:service].rotate(::JSON.parse(
        %({"channel":"telegram","account_id":"tg-main","name":"bot_token","source":{"kind":"stdin"},"stdin_value":"789:rotated"})))
      result.status.should eq(200)
      (result.payload || raise "telegram legacy rotate has no payload")["migrated"].raw.should be_true
      text = File.read(env[:path])
      text.should_not contain("123:legacy")
      text.should_not contain("789:rotated")
      text.should contain("credential_refs")
      text.should contain("keyring:telegram/tg-main/bot_token")
      rotated_vault = env[:vault] || raise "vault not wired in spec env"
      rotated_vault.store["telegram/tg-main/bot_token"].should eq("789:rotated")
    end

    it "telegram 手工创建带 bot_token：明文只进 vault，引用落盘并触发重建" do
      env = accounts_service_env("telegram-token-create", vault: true)
      result = env[:service].create(::JSON.parse(
        %({"channel":"telegram","account_id":"tg-manual","bot_username":"manual_bot","bot_token":"123456:manual-secret","api_base_url":"https://api.telegram.test"})))
      result.status.should eq(200)
      payload = result.payload || raise "telegram token create has no payload"
      payload["health"].as_s.should eq("unbound")
      payload.to_json.should_not contain("123456:manual-secret")
      text = File.read(env[:path])
      text.should contain("credential_refs")
      text.should contain("keyring:telegram/tg-manual/bot_token")
      text.should_not contain("123456:manual-secret")
      text.should_not contain("allow_missing_credentials")
      vault = env[:vault] || raise "vault not wired in spec env"
      vault.store["telegram/tg-manual/bot_token"].should eq("123456:manual-secret")
      env[:rebuilds].should contain("telegram/tg-manual")
      service_list_health(env[:service], "telegram", "tg-manual").should eq("unbound")
      get = env[:service].get(::JSON.parse(%({"channel":"telegram","account_id":"tg-manual"})))
      (get.payload || raise "telegram token get has no payload")["credential_refs"].as_a.map(&.as_s).should eq(["bot_token"])
    end

    it "telegram 手工创建校验：空 token 400、无 vault 500，均不改配置" do
      env = accounts_service_env("telegram-token-invalid", vault: true)
      before = File.read(env[:path])
      empty = env[:service].create(::JSON.parse(
        %({"channel":"telegram","account_id":"tg-empty","bot_token":"   "})))
      empty.status.should eq(400)
      File.read(env[:path]).should eq(before)
      vault = env[:vault] || raise "vault not wired in spec env"
      vault.store.should be_empty

      no_vault = accounts_service_env("telegram-token-novault")
      no_vault_before = File.read(no_vault[:path])
      missing = no_vault[:service].create(::JSON.parse(
        %({"channel":"telegram","account_id":"tg-novault","bot_token":"123456:manual-secret"})))
      missing.status.should eq(500)
      File.read(no_vault[:path]).should eq(no_vault_before)
    end

    it "telegram 手工创建候选被 Loader 拒绝时回滚已写 vault" do
      env = accounts_service_env("telegram-token-reject", vault: true)
      vault = env[:vault] || raise "vault not wired in spec env"
      before = File.read(env[:path])
      rejecting = ::Sebas::Admin::Service::AccountsService.new(
        env[:path],
        ->(_text : String) { ::Sebas::Platform::Config::ReloadResult.new(false, ["boom"], [] of String, [] of String) },
        -> { ::Sebas::Platform::Config::CURRENT.get.channels },
        -> { ::Sebas::Platform::Config::CURRENT.get.bindings },
        env[:registry], env[:supervisor], vault,
        ->(_channel : String, _account_id : String) { nil.as(String?) },
        ->(channel : String, account_id : String) { env[:rebuilds] << "#{channel}/#{account_id}"; nil })
      result = rejecting.create(::JSON.parse(
        %({"channel":"telegram","account_id":"tg-reject","bot_token":"123456:rejected-secret"})))
      result.status.should eq(400)
      result.error.to_s.should contain("boom")
      File.read(env[:path]).should eq(before)
      vault.store.should be_empty
    end

    it "rotate name 严格校验：只收该渠道/形态必需凭据名" do
      env = accounts_service_env("rotate-name", vault: true)
      result = env[:service].rotate(::JSON.parse(
        %({"channel":"email","account_id":"mail-main","name":"api_key","source":{"kind":"stdin"},"stdin_value":"v"})
      ))
      result.status.should eq(400)
      result.error.to_s.should contain("user, password")
    end

    it "rotate 来源三形态：file/env 由 gateway 就地读取，来源错误 typed 400" do
      env = accounts_service_env("rotate-source", vault: true)
      env[:service].create(::JSON.parse(%({"channel":"email","account_id":"mail-late","platform":"imap"})))
      rotated_vault = env[:vault] || raise "vault not wired in spec env"
      dir = Path[env[:path]].parent

      # file：值由 gateway 读取，尾随换行去掉；值不进回执。
      # Windows tempdir 路径含反斜杠，不能插进 JSON 字面量（\U 是非法转义，
      # #575 同类可移植坑）——动态路径一律 JSON::Any 构造由序列化器转义。
      secret_file = dir / "rotate-secret.txt"
      File.write(secret_file, "p-file\n")
      file_source = ::JSON::Any.new({
        "channel"    => ::JSON::Any.new("email"),
        "account_id" => ::JSON::Any.new("mail-late"),
        "name"       => ::JSON::Any.new("password"),
        "source"     => ::JSON::Any.new({
          "kind" => ::JSON::Any.new("file"),
          "path" => ::JSON::Any.new(secret_file.to_s),
        } of String => ::JSON::Any),
      } of String => ::JSON::Any)
      result = env[:service].rotate(file_source)
      result.status.should eq(200)
      result.error.should be_nil
      rotated_vault.store["email/mail-late/password"].should eq("p-file")

      # env：读 gateway 进程环境
      ENV["SEBAS_SPEC_ROTATE_SECRET"] = "p-env"
      env_result = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-late","name":"user","source":{"kind":"env","name":"SEBAS_SPEC_ROTATE_SECRET"}})))
      env_result.status.should eq(200)
      rotated_vault.store["email/mail-late/user"].should eq("p-env")
      ENV.delete("SEBAS_SPEC_ROTATE_SECRET")
      unset = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-late","name":"user","source":{"kind":"env","name":"SEBAS_SPEC_ROTATE_SECRET"}})))
      unset.status.should eq(400)
      unset.error.to_s.should contain("not set or empty")

      # 来源错误逐条 typed 400（缺 source、未知 kind、未知字段、stdin 值越权）
      missing = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-late","name":"password"})))
      missing.status.should eq(400)
      missing.error.to_s.should contain("source is required")
      unknown_kind = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-late","name":"password","source":{"kind":"paste","value":"x"}})))
      unknown_kind.status.should eq(400)
      unknown_kind.error.to_s.should contain("unknown source kind")
      extra_field = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-late","name":"password","source":{"kind":"file","path":"/x","value":"y"}})))
      extra_field.status.should eq(400)
      extra_field.error.to_s.should contain("unknown source fields")
      stray_source = ::JSON::Any.new({
        "channel"    => ::JSON::Any.new("email"),
        "account_id" => ::JSON::Any.new("mail-late"),
        "name"       => ::JSON::Any.new("password"),
        "source"     => ::JSON::Any.new({
          "kind" => ::JSON::Any.new("file"),
          "path" => ::JSON::Any.new(secret_file.to_s),
        } of String => ::JSON::Any),
        "stdin_value" => ::JSON::Any.new("z"),
      } of String => ::JSON::Any)
      stray_value = env[:service].rotate(stray_source)
      stray_value.status.should eq(400)
      stray_value.error.to_s.should contain("stdin_value is only valid")
      ghost = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"ghost","name":"password","source":{"kind":"stdin"},"stdin_value":"p"})))
      ghost.status.should eq(404)
    end

    it "rotate stdin 缺值 400；Q4 首填落 credential_refs，凭据补齐后 health 离开 missing" do
      env = accounts_service_env("rotate-q4", vault: true)
      env[:service].create(::JSON.parse(%({"channel":"email","account_id":"mail-late","platform":"imap"})))
      adapter = ServiceFakeChannelAdapter.new("email", "mail-late")
      env[:rebuilds].clear
      no_value = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-late","name":"password","source":{"kind":"stdin"}})))
      no_value.status.should eq(400)
      no_value.error.to_s.should contain("local CLI channel")

      result = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-late","name":"password","source":{"kind":"stdin"},"stdin_value":"p2"})))
      result.status.should eq(200)
      payload = result.payload || raise "rotate has no payload"
      payload["migrated"].raw.should be_false
      payload["applied"].raw.should be_true
      rotated_vault = env[:vault] || raise "vault not wired in spec env"
      rotated_vault.store["email/mail-late/password"].should eq("p2")
      # Q4 首填必须落 refs：只写 vault 会让重启丢凭据
      config_text = File.read(env[:path])
      config_text.should contain("keyring:email/mail-late/password")
      config_text.should contain("allow_missing_credentials")
      env[:rebuilds].should contain("email/mail-late")
      env[:registry].register(adapter)
      env[:supervisor].register(adapter)
      service_list_health(env[:service], "email", "mail-late").should eq("online")
    end

    it "rotate 无 vault 时 fail-closed 且配置不动" do
      env = accounts_service_env("rotate-novault")
      result = env[:service].rotate(::JSON.parse(%({"channel":"slack","account_id":"slack-main","name":"bot_token","source":{"kind":"stdin"},"stdin_value":"xoxb-2"})))
      result.status.should eq(500)
      File.read(env[:path]).should contain("xoxb-1")
    end

    it "存量明文账号首次 rotate 显式迁移：整组明文迁 vault、配置只留 refs，再 rotate 只动 vault" do
      env = accounts_service_env("rotate-migrate", vault: true)
      result = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-main","name":"password","source":{"kind":"stdin"},"stdin_value":"p2"})))
      result.status.should eq(200)
      payload = result.payload || raise "rotate has no payload"
      payload["migrated"].raw.should be_true
      migrated_vault = env[:vault] || raise "vault not wired in spec env"
      migrated_vault.store["email/mail-main/user"].should eq("u@example.com")
      migrated_vault.store["email/mail-main/password"].should eq("p2")
      config_text = File.read(env[:path])
      config_text.should_not contain("user: u@example.com")
      config_text.should contain("keyring:email/mail-main/user")
      config_text.should contain("keyring:email/mail-main/password")
      env[:rebuilds].should contain("email/mail-main")

      # 已迁移账号再 rotate：只写 vault，配置一字不动
      before = File.read(env[:path])
      env[:rebuilds].clear
      second = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-main","name":"password","source":{"kind":"stdin"},"stdin_value":"p3"})))
      second.status.should eq(200)
      (second.payload || raise "second has no payload")["migrated"].raw.should be_false
      File.read(env[:path]).should eq(before)
      migrated_vault.store["email/mail-main/password"].should eq("p3")
      env[:rebuilds].should contain("email/mail-main")
      service_list_health(env[:service], "email", "mail-main").should eq("unbound")
    end

    it "迁移 vault 写失败：明文与 vault 原样恢复，无半态（fail-closed）" do
      env = accounts_service_env("rotate-vault-fail",
        vault: RotateFailOnPasswordVault.new)
      before = File.read(env[:path])
      result = env[:service].rotate(::JSON.parse(%({"channel":"email","account_id":"mail-main","name":"password","source":{"kind":"stdin"},"stdin_value":"p2"})))
      result.status.should eq(500)
      result.error.to_s.should contain("key store unavailable")
      File.read(env[:path]).should eq(before)
      failed_vault = env[:vault] || raise "vault not wired in spec env"
      failed_vault.store.should be_empty
    end

    it "迁移候选被 Loader 拒绝：vault 回滚快照、配置与运行态不动（§6 先验后换）" do
      env = accounts_service_env("rotate-reject", vault: true)
      before = File.read(env[:path])
      reject_service = ::Sebas::Admin::Service::AccountsService.new(
        env[:path],
        ->(_text : String) { ::Sebas::Platform::Config::ReloadResult.new(false, ["boom"], [] of String, [] of String) },
        -> { ::Sebas::Platform::Config::CURRENT.get.channels },
        -> { ::Sebas::Platform::Config::CURRENT.get.bindings },
        env[:registry], env[:supervisor], env[:vault],
        ->(_channel : String, _account_id : String) { nil.as(String?) },
        ->(channel : String, account_id : String) { env[:rebuilds] << "#{channel}/#{account_id}"; nil })
      result = reject_service.rotate(::JSON.parse(%({"channel":"email","account_id":"mail-main","name":"password","source":{"kind":"stdin"},"stdin_value":"p2"})))
      result.status.should eq(400)
      result.error.to_s.should contain("boom")
      File.read(env[:path]).should eq(before)
      rejected_vault = env[:vault] || raise "vault not wired in spec env"
      rejected_vault.store.should be_empty
    end

    it "已迁移账号 rotate 不写 config.yaml，vault 命名空间按渠道/账号隔离（跨渠道同名）" do
      # heredoc 剥 2 空格基础缩进：运行时 lark 凭据行是 8 空格缩进
      refs_yaml = AS_BASE_YAML.gsub("        credentials: { app_id: cli_a1, app_secret: s1 }",
        "        credential_refs:\n          app_id: keyring:lark/feishu-main/app_id\n          app_secret: keyring:lark/feishu-main/app_secret")
      env = accounts_service_env("rotate-refs-only", refs_yaml, vault: true)
      before = File.read(env[:path])
      result = env[:service].rotate(::JSON.parse(%({"channel":"lark","account_id":"feishu-main","name":"app_secret","source":{"kind":"stdin"},"stdin_value":"s2"})))
      result.status.should eq(200)
      (result.payload || raise "rotate has no payload")["migrated"].raw.should be_false
      File.read(env[:path]).should eq(before)
      refs_vault = env[:vault] || raise "vault not wired in spec env"
      refs_vault.store.keys.should contain("lark/feishu-main/app_secret")

      # 同名凭据在另一渠道另一账号：vault 键不串
      env[:service].rotate(::JSON.parse(%({"channel":"slack","account_id":"slack-main","name":"bot_token","source":{"kind":"stdin"},"stdin_value":"xoxb-2"})))
      refs_vault.store["slack/slack-main/bot_token"].should eq("xoxb-2")
      refs_vault.store["lark/feishu-main/app_secret"].should eq("s2")
    end

    it "enable 缺凭据 precondition_failed 且不改配置；disable 写开关并摘适配器" do
      env = accounts_service_env("toggle")
      adapter = ServiceFakeChannelAdapter.new("slack", "slack-main")
      env[:registry].register(adapter)
      env[:supervisor].register(adapter)
      env[:service].create(::JSON.parse(%({"channel":"wecom","account_id":"corp-late","mode":"aibot-longconn"})))
      ServiceFakeChannelAdapter.reset
      result = env[:service].enable(::JSON.parse(%({"channel":"wecom","account_id":"corp-late"})))
      result.status.should eq(412)
      File.read(env[:path]).should contain("corp-late")    # create 已落盘
      File.read(env[:path]).should_not contain("enabled:") # 412 不改配置

      disable_result = env[:service].disable(::JSON.parse(%({"channel":"slack","account_id":"slack-main"})))
      disable_result.status.should eq(200)
      env[:registry].find("slack", "slack-main").should be_nil
      ServiceFakeChannelAdapter.stops.should eq(1)
      File.read(env[:path]).should contain("enabled: false")
      service_list_health(env[:service], "slack", "slack-main").should eq("disabled")
      # 幂等：再 disable 无变更成功
      idem = env[:service].disable(::JSON.parse(%({"channel":"slack","account_id":"slack-main"})))
      (idem.payload || raise "idem has no payload")["applied"].raw.should be_false
    end

    it "enable 重建已停用账号并经热更新生效" do
      env = accounts_service_env("enable")
      adapter = ServiceFakeChannelAdapter.new("email", "mail-main")
      env[:registry].register(adapter)
      env[:supervisor].register(adapter)
      env[:service].disable(::JSON.parse(%({"channel":"email","account_id":"mail-main"})))
      env[:registry].find("email", "mail-main").should be_nil
      env[:rebuilds].clear
      result = env[:service].enable(::JSON.parse(%({"channel":"email","account_id":"mail-main"})))
      result.status.should eq(200)
      env[:rebuilds].should contain("email/mail-main")
    end

    it "delete 遇显式绑定引用 conflict 并列出引用；无引用则删配置摘适配器" do
      env = accounts_service_env("delete")
      conflict = env[:service].delete(::JSON.parse(%({"channel":"email","account_id":"mail-main"})))
      conflict.status.should eq(409)
      delete_payload = conflict.payload || raise "conflict has no payload"
      delete_payload["referenced_by"].as_a.size.should eq(1)
      adapter = ServiceFakeChannelAdapter.new("slack", "slack-main")
      env[:registry].register(adapter)
      env[:supervisor].register(adapter)
      result = env[:service].delete(::JSON.parse(%({"channel":"slack","account_id":"slack-main"})))
      result.status.should eq(200)
      File.read(env[:path]).should_not contain("slack-main")
      env[:registry].find("slack", "slack-main").should be_nil
      result_payload = result.payload || raise "delete has no payload"
      result_payload["warnings"].as_a.first.as_s.should contain("vault namespace")
      env[:service].delete(::JSON.parse(%({"channel":"slack","account_id":"ghost"}))).status.should eq(404)
    end

    it "update 拒绝身份字段、凭据字段与 enabled；白名单字段可改且落盘" do
      env = accounts_service_env("update")
      env[:service].update(::JSON.parse(%({"channel":"email","account_id":"mail-main","account_id2":1})))
      # 身份字段与目标同值视为无改动放行（不同值等价于不存在该账号 → 404）
      env[:service].update(::JSON.parse(%({"channel":"email","account_id":"mail-main","platform":"imap2"}))).status.should eq(200)
      env[:service].update(::JSON.parse(%({"channel":"email","account_id":"mail-main","credentials":{}}))).status.should eq(400)
      env[:service].update(::JSON.parse(%({"channel":"email","account_id":"mail-main","enabled":true}))).status.should eq(400)
      result = env[:service].update(::JSON.parse(%({"channel":"email","account_id":"mail-main","platform":"imap2.example"})))
      result.status.should eq(200)
      File.read(env[:path]).should contain("imap2.example")
      env[:service].update(::JSON.parse(%({"channel":"email","account_id":"ghost","platform":"x"}))).status.should eq(404)
    end

    it "候选被 Loader 拒绝时文件与运行态都不动（先验后换）" do
      env = accounts_service_env("rollback")
      before = File.read(env[:path])
      result = env[:service].update(::JSON.parse(%({"channel":"email","account_id":"mail-main","receive":"gmail-api"})))
      result.status.should eq(400)
      File.read(env[:path]).should eq(before)
    end

    it "跨渠道同名账号互不串扰（双键，M8 #844 回归）" do
      extra = AS_BASE_YAML.gsub("  wecom:", "      - id: same-name\n        platform: imap\n        receive: imap-idle\n        credentials: { user: same@example.com, password: p }\n  wecom:")
      env = accounts_service_env("dual-key", extra)
      email_adapter = ServiceFakeChannelAdapter.new("email", "same-name")
      slack_adapter = ServiceFakeChannelAdapter.new("slack", "slack-main")
      env[:registry].register(email_adapter)
      env[:registry].register(slack_adapter)
      env[:supervisor].register(email_adapter)
      env[:supervisor].register(slack_adapter)
      ServiceFakeChannelAdapter.reset
      env[:service].disable(::JSON.parse(%({"channel":"email","account_id":"same-name"}))).status.should eq(200)
      env[:registry].find("email", "same-name").should be_nil
      env[:registry].find("slack", "slack-main") || raise "slack adapter should stay registered"
      env[:supervisor].health_status("slack", "slack-main").should eq("registered")
      ServiceFakeChannelAdapter.stops.should eq(1)
    end

    it "probe 对未绑定与 disabled 账号给 typed error" do
      env = accounts_service_env("probe")
      probe_payload = env[:service].probe.payload || raise "probe has no payload"
      rows = probe_payload["accounts"].raw.as(Array(JSON::Any))
      rows.find { |row| row["account_id"].as_s == "slack-main" }.try(&.["error"].as_s).should eq("not bound")
      env[:service].disable(::JSON.parse(%({"channel":"email","account_id":"mail-main"})))
      probe_payload2 = env[:service].probe.payload || raise "probe has no payload"
      rows2 = probe_payload2["accounts"].raw.as(Array(JSON::Any))
      rows2.find { |row| row["account_id"].as_s == "mail-main" }.try(&.["error"].as_s).should eq("disabled")
    end
  end

  # IPC 帧信封键豁免（#896 回归）：TUI/CLI 的 client.request 把载荷平铺进
  # {type, id, ...} 帧顶层，服务端 service_response 把整帧 data 当 params——
  # 闭集校验曾把信封键当业务未知字段，create/update 经 IPC/CLI 全部误拒
  # unknown fields: type, id（M8.8-WP5 #850 E2E 发现）。HTTP 直连不带信封键。
  describe "IPC 帧信封键 (#896)" do
    it "create/update/rotate 经 IPC 平铺帧成功；HTTP 同 service 行为不变" do
      env = accounts_service_env("ipc-envelope", vault: ServiceFakeVault.new)
      dir = Path[Dir.tempdir, "sebas-accounts-ipc", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: "tok-ipc") { {} of String => JSON::Any }
      ipc.commands.accounts_service = env[:service]
      http = ::Sebas::Admin::HTTP::Server.new(env[:registry], ::Sebas::Admin::IPC::EventTap.new,
        "127.0.0.1", 0, "token", "tok-ipc") { {} of String => JSON::Any }
      http.commands = ipc.commands
      ipc.listen
      http.listen
      secret_file = dir / "secret.txt"
      File.write(secret_file, "rotated-pass")
      begin
        client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil

        reply = client.request("accounts.create", {
          "channel"    => JSON::Any.new("email"),
          "account_id" => JSON::Any.new("mail-ipc"),
          "platform"   => JSON::Any.new("imap"),
        } of String => JSON::Any)
        reply.try(&.["ok"]?).try(&.as_bool?).should be_true,
          "create 经 IPC 平铺帧应成功（信封键豁免）：#{reply.try(&.["error"]?)}"

        reply = client.request("accounts.update", {
          "channel"    => JSON::Any.new("email"),
          "account_id" => JSON::Any.new("mail-ipc"),
          "receive"    => JSON::Any.new("imap-idle"),
        } of String => JSON::Any)
        reply.try(&.["ok"]?).try(&.as_bool?).should be_true,
          "update 经 IPC 平铺帧应成功（信封键豁免）：#{reply.try(&.["error"]?)}"

        reply = client.request("accounts.rotate-credential", {
          "channel"    => JSON::Any.new("email"),
          "account_id" => JSON::Any.new("mail-main"),
          "name"       => JSON::Any.new("password"),
          "source"     => JSON.parse(%({"kind":"file","path":#{secret_file.to_json}})),
        } of String => JSON::Any)
        reply.try(&.["ok"]?).try(&.as_bool?).should be_true,
          "rotate 经 IPC 平铺帧应成功：#{reply.try(&.["error"]?)}"

        client.close

        # 信封键不属于业务参数：闭集放行后也不产生落盘副作用
        # （account_node / apply_patch 只读白名单键）。
        File.read(env[:path]).should_not contain("type:")
        service_rows(env[:service]).find { |row| row["account_id"].as_s == "mail-ipc" }
          .try(&.["health"].as_s).should eq("missing")

        # HTTP 同一 service：不带信封键的常规载荷行为不变（同形对照）。
        headers = HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer tok-ipc"}
        response = HTTP::Client.post(
          "http://127.0.0.1:#{http.port}/api/v1/accounts.create",
          headers: headers,
          body: %({"channel":"email","account_id":"mail-http","platform":"imap"}))
        response.status_code.should eq(200)
        JSON.parse(response.body)["applied"].as_bool.should be_true
      ensure
        http.close
        ipc.close
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
