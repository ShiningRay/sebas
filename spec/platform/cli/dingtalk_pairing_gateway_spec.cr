# spec-external-ok: 钉钉 gateway 装配 + owner 配对端到端（不启动真实网络）：真
# BindingsWriter/ReloadManager/热更新/管理面命令，仅入站由 spec 调用生产闸；
# 零网络、零真实凭据（M10.3-WP4 #890；契约 §7.3/§8/§10）。
require "spec"
require "file_utils"
require "json"
require "log"
require "../../../src/platform/keys/keys"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"

alias DtGwNorm = Sebas::Channels::Dingtalk::NormalizedInbound

private def dt_gw_dir(tag : String) : Path
  dir = Path[Dir.tempdir, "sebas-dt-gateway", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def dt_gw_vault(dir : Path, client_id : String = "ding-client-gw",
                        secret : String = "sec-ding-secret") : Nil
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(
    dir / "secrets.vault", ::Sebas::Platform::Keys.platform_keyring)
  vault.set("dingtalk", "main", "client_id", client_id)
  vault.set("dingtalk", "main", "client_secret", secret)
end

private def dt_gw_yaml(client_id : String = "ding-client-gw", with_account : Bool = true,
                       bindings : String = "") : String
  lines = [
    gw_random_port_yaml,
    "channels:",
  ]
  if with_account
    lines.concat([
      "  dingtalk:",
      "    accounts:",
      "      - id: main",
      "        client_id: #{client_id}",
      "        credential_refs:",
      "          client_id: keyring:dingtalk/main/client_id",
      "          client_secret: keyring:dingtalk/main/client_secret",
    ])
  else
    lines << "  tui:"
    lines << "    accounts: [{ id: local }]"
  end
  lines << "agents:"
  lines << "  main: { model: fake/chat }"
  lines << "  reception: { model: fake/reception }"
  unless bindings.empty?
    lines << "bindings:"
    lines << bindings
  end
  lines.join("\n") + "\n"
end

private def dt_gw_gateway(dir : Path, yaml : String)
  path = dir / "config.yaml"
  File.write(path, yaml)
  config = ::Sebas::Platform::Config::Loader.from_content(yaml)
  ::Sebas::Platform::CLI::Gateway.new(config, dir, path.to_s) do |agent, _key|
    ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
  end
end

private def dt_gw_inbound(sender : String, content : String, group : Bool = false,
                          msg : String = "m1") : DtGwNorm
  data = {
    "msgId"            => ::JSON::Any.new(msg),
    "msgtype"          => ::JSON::Any.new("text"),
    "conversationType" => ::JSON::Any.new(group ? 2 : 1),
    "conversationId"   => ::JSON::Any.new(group ? "group-gw" : "conv-gw"),
    "senderStaffId"    => ::JSON::Any.new(sender),
    "text"             => ::JSON::Any.new({"content" => ::JSON::Any.new(content)}),
  } of String => ::JSON::Any
  data["isInAtList"] = ::JSON::Any.new(true) if group
  Sebas::Channels::Dingtalk.normalize_inbound("main", ::JSON::Any.new(data)) || fail("expected normalized inbound")
end

private def dt_gw_regenerate(gateway : ::Sebas::Platform::CLI::Gateway,
                             account_id : String = "main") : String
  params = {"account_id" => ::JSON::Any.new(account_id)}
  result = gateway.ipc.commands.call("dingtalk.pairing.regenerate", params)
  result.should_not be_nil
  result.try(&.status).should eq(200)
  (result.try(&.payload) || fail("expected pairing payload"))["code"].as_s
end

private def dt_gw_rules(gateway : ::Sebas::Platform::CLI::Gateway, peer : String) : String?
  Sebas::Routing::Table.resolve(gateway.rules, "dingtalk", "main", peer)
end

describe "钉钉 gateway 装配与 owner 配对（M10.3-WP4 #890）" do
  it "gateway 从 vault 解析凭据并注册 StreamAdapter；缺失凭据启动 fail-closed" do
    dir = dt_gw_dir("wire")
    yaml = dt_gw_yaml
    missing = dt_gw_dir("wire-missing")
    File.write(missing / "config.yaml", yaml)
    expect_raises(::Sebas::Platform::Keys::CredentialRefError) do
      dt_gw_gateway(missing, yaml)
    end
    FileUtils.rm_rf(missing)

    dt_gw_vault(dir)
    gateway = dt_gw_gateway(dir, yaml)
    begin
      account = gateway.config.channels.dingtalk.try(&.accounts.first) || fail("missing account")
      account.client_id.should eq("ding-client-gw")
      File.read(dir / "config.yaml").should contain("keyring:dingtalk/main/client_secret")
      File.read(dir / "config.yaml").should_not contain("sec-ding-secret")
      adapter = gateway.channels.find("dingtalk", "main")
      adapter.should be_a(Sebas::Channels::Dingtalk::StreamAdapter)
      gateway.supervisor.adapter_for("dingtalk", "main").should be(adapter)
      gateway.supervisor.health_status("dingtalk", "main").should_not be_nil
    ensure
      gateway.shutdown
    end
    FileUtils.rm_rf(dir)
  end

  it "regenerate→单聊正确码→绑定经既有热更新生效；码不进日志/配置/Bus；旧码与群聊不配对" do
    dir = dt_gw_dir("pairing")
    dt_gw_vault(dir)
    gateway = dt_gw_gateway(dir, dt_gw_yaml)
    config_path = dir / "config.yaml"
    adapter_before = gateway.channels.find("dingtalk", "main") || fail("adapter not wired")
    gate = gateway.dingtalk_inbound_gate("main")
    mem = Log::MemoryBackend.new
    Log.setup do |config|
      config.bind "sebas.dingtalk.pairing", :debug, mem
      config.bind "sebas.gateway", :debug, mem
      config.bind "sebas.config.reload", :debug, mem
    end
    begin
      # 未配对：任何普通消息（单聊/群聊）均 fail-closed，不写配置、不入 Bus。
      gate.call(dt_gw_inbound("stranger", "hello", msg: "u0"), false).should be_false
      gate.call(dt_gw_inbound("stranger", "hello", group: true, msg: "u0g"), false).should be_false
      File.read(config_path).should_not contain("bindings:")
      dt_gw_rules(gateway, "c2c:staff-owner").should be_nil

      code1 = dt_gw_regenerate(gateway)
      code2 = dt_gw_regenerate(gateway)
      code1.should_not eq(code2)
      # 旧码失效：不绑定、不消耗新码。
      gate.call(dt_gw_inbound("staff-old", code1, msg: "p-old"), false).should be_false
      dt_gw_rules(gateway, "c2c:staff-old").should be_nil

      # 正确码：只写 c2c exact-peer 绑定并热更新；码消息本身不触发 Agent/不进 Bus。
      gate.call(dt_gw_inbound("staff-owner", code2, msg: "p-ok"), false).should be_false
      dt_gw_rules(gateway, "c2c:staff-owner").should eq("main")
      dt_gw_rules(gateway, "c2c:staff-old").should be_nil
      config_text = File.read(config_path)
      config_text.should contain("c2c:staff-owner")
      config_text.should_not contain("group-gw")
      config_text.should_not contain("elevated_allow_from")
      config_text.should_not contain(code1)
      config_text.should_not contain(code2)
      gateway.config.gateway.commands.elevated_allow_from.should be_empty
      # 绑定写入触发的热更新不得重建/重启钉钉适配器（配对后连接保持同一实例）。
      gateway.channels.find("dingtalk", "main").should be(adapter_before)
      gateway.supervisor.adapter_for("dingtalk", "main").should be(adapter_before)

      # 已配对：同码（任何发送者）与群聊（无显式绑定）在入站闸前丢弃；仅 owner 单聊放行。
      gate.call(dt_gw_inbound("staff-owner", code2, msg: "p-reuse"), false).should be_false
      gate.call(dt_gw_inbound("staff-other", code2, msg: "p-reuse2"), false).should be_false
      dt_gw_rules(gateway, "c2c:staff-other").should be_nil
      gate.call(dt_gw_inbound("staff-other", "hello", msg: "u-other"), false).should be_false
      gate.call(dt_gw_inbound("staff-owner", "hi group", group: true, msg: "u-group"), false).should be_false
      gate.call(dt_gw_inbound("staff-owner", "hello", msg: "u-owner"), false).should be_true

      # DB 只存哈希+盐：明文码/显示码不出现在任何配对表列值中。
      raw_cells = String.build do |io|
        gateway.store.db.query("SELECT code_hash, salt, agent_id, status FROM dingtalk_pairings") do |result_set|
          result_set.each do
            4.times { io << result_set.read(String) << "\n" }
          end
        end
      end
      raw_cells.should_not contain(code1)
      raw_cells.should_not contain(code2)
      raw_cells.should contain("used")

      logs = mem.entries.map(&.message.to_s).join("\n")
      [code1, code2].each { |secret| logs.should_not contain(secret) }
      # 日志留下审计事实，但不含码/哈希。
      logs.should contain("dingtalk pairing")
    ensure
      Log.builder.clear
      gateway.shutdown
    end
    FileUtils.rm_rf(dir)
  end

  it "热更新移除 dingtalk 账号后适配器从注册表与监督体摘除" do
    dir = dt_gw_dir("reapply")
    dt_gw_vault(dir)
    yaml = dt_gw_yaml
    gateway = dt_gw_gateway(dir, yaml)
    begin
      gateway.channels.find("dingtalk", "main").should_not be_nil
      config_path = dir / "config.yaml"
      File.write(config_path, dt_gw_yaml(with_account: false))
      gateway.trigger_reload
      gateway.channels.find("dingtalk", "main").should be_nil
      gateway.supervisor.adapter_for("dingtalk", "main").should be_nil
    ensure
      gateway.shutdown
    end
    FileUtils.rm_rf(dir)
  end

  it "owner-only 渠道闸：dingtalk 无 binding 不进前台 fallback（Reception 口径）" do
    Sebas::Agents::Reception.no_fallback_channel?("dingtalk").should be_true
    Sebas::Agents::Reception.no_fallback_channel?("email").should be_false
  end
end
