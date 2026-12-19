# spec-external-ok: 断言 SPEC_TABLE 规格表真实 base_url（api.deepseek.com / api.openai.com）字面量，纯配置断言零请求（#855）
require "spec"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/platform/store/store"

# providers 只读视图（M9.4-WP1 #720，契约 provider-admin.md §3）。
#
# 断言落四件事：① `base_url_source` 两态——显式配置 `config`、缺省回退
# `spec_table`（空白串视为缺省）；② `api_key.status` 只看 vault 有无，值绝不
# 出现在载荷/错误里；③ 未知 name 404、空名 400；④ 两传输同形——`Commands`
# 未注入 501，注入后与直调 `providers.list` 的 status/payload 一致。
private def providers_view_fixture(specs : Hash(String, String)) : Proc(Hash(String, Sebas::Platform::Config::ProviderConfig))
  configs = specs.transform_values { |yaml| Sebas::Platform::Config::ProviderConfig.from_yaml(yaml) }
  -> { configs }
end

private def providers_view_json(result : Sebas::Admin::Service::Result) : JSON::Any
  JSON::Any.new(result.payload || raise "expected payload (status #{result.status}: #{result.error})")
end

# 测试用 vault：只存字符串，记录被问过的键（验证只读「有无」）。
private class ProvidersViewFakeVault < Sebas::Platform::Keys::Vault
  getter reads = [] of String

  def initialize(@entries = {} of String => String)
  end

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @entries[namespaced_key(channel_type, account_id, name)] = secret
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    key = namespaced_key(channel_type, account_id, name)
    @reads << key
    @entries[key]?
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @entries.delete(namespaced_key(channel_type, account_id, name))
  end
end

private def providers_view_dir : Path
  Path[Dir.tempdir].join("sebas-providers-view-#{Random::Secure.hex(6)}")
end

describe "providers 只读视图 ProvidersView（M9.4-WP1 #720）" do
  it "显式缺省 base_url 回退 SPEC_TABLE：deepseek → spec_table + 规格表 base_url" do
    providers = providers_view_fixture({
      "deepseek" => "protocol: openai-compatible\n",
    })
    view = Sebas::Admin::Service::ProvidersView.new(providers, nil)

    payload = providers_view_json(view.list({} of String => JSON::Any))
    entry = payload["providers"].as_a.first
    entry["name"].as_s.should eq("deepseek")
    entry["base_url"].as_s.should eq("https://api.deepseek.com")
    entry["base_url_source"].as_s.should eq("spec_table")
    entry["protocol"].as_s.should eq("openai-compatible")
    entry["allow_insecure_http"].as_bool.should be_false
    entry["api_key"]["status"].as_s.should eq("missing")
  end

  it "显式配置显示 config 值；空白串视为缺省，仍回退规格表" do
    providers = providers_view_fixture({
      "custom" => "base_url: https://relay.example.com/v1\nprotocol: anthropic\nallow_insecure_http: true\n",
      "openai" => "base_url: \"   \"\nprotocol: openai-compatible\n",
    })
    view = Sebas::Admin::Service::ProvidersView.new(providers, nil)

    custom = providers_view_json(view.get({"name" => JSON::Any.new("custom")}))
    custom["base_url"].as_s.should eq("https://relay.example.com/v1")
    custom["base_url_source"].as_s.should eq("config")
    custom["protocol"].as_s.should eq("anthropic")
    custom["allow_insecure_http"].as_bool.should be_true

    blank = providers_view_json(view.get({"name" => JSON::Any.new("openai")}))
    blank["base_url"].as_s.should eq("https://api.openai.com/v1")
    blank["base_url_source"].as_s.should eq("spec_table")
  end

  it "api_key.status 只看 vault 有无：configured 不回显值，missing 不编造" do
    providers = providers_view_fixture({
      "openai"    => "protocol: openai-compatible\n",
      "anthropic" => "protocol: anthropic\n",
    })
    vault = ProvidersViewFakeVault.new({"provider/openai/api_key" => "sk-secret-value"})
    view = Sebas::Admin::Service::ProvidersView.new(providers, vault)

    configured = providers_view_json(view.get({"name" => JSON::Any.new("openai")}))
    configured["api_key"]["status"].as_s.should eq("configured")
    configured.to_json.should_not contain("sk-secret-value")

    missing = providers_view_json(view.get({"name" => JSON::Any.new("anthropic")}))
    missing["api_key"]["status"].as_s.should eq("missing")

    # 只读「有无」：每个 provider 恰好问一次，键名固定。
    vault.reads.sort!.should eq(["provider/anthropic/api_key", "provider/openai/api_key"])
  end

  it "未装配 vault 时按 missing（fail-closed），不猜「应该有」" do
    providers = providers_view_fixture({"openai" => "protocol: openai-compatible\n"})
    view = Sebas::Admin::Service::ProvidersView.new(providers, nil)

    payload = providers_view_json(view.list({} of String => JSON::Any))
    payload["providers"].as_a.first["api_key"]["status"].as_s.should eq("missing")
  end

  it "未知 name 404 not_found；空名 400；错误只带 provider 名" do
    providers = providers_view_fixture({"openai" => "protocol: openai-compatible\n"})
    vault = ProvidersViewFakeVault.new({"provider/openai/api_key" => "sk-secret-value"})
    view = Sebas::Admin::Service::ProvidersView.new(providers, vault)

    missing = view.get({"name" => JSON::Any.new("nope")})
    missing.status.should eq(404)
    missing.error.to_s.should contain("not_found")
    missing.error.to_s.should_not contain("sk-secret-value")

    view.get({} of String => JSON::Any).status.should eq(400)
    view.get({"name" => JSON::Any.new("")}).status.should eq(400)
    view.get({"name" => JSON::Any.new("   ")}).status.should eq(400)
  end

  it "Commands 未注入时 501，注入后与直调同形（IPC/HTTP 共用一份语义）" do
    dir = providers_view_dir
    Dir.mkdir_p(dir)
    store = Sebas::Platform::Store::Store.new(dir / "sebas.db")
    commands = Sebas::Admin::Service::Commands.new(store, dir)
    providers = providers_view_fixture({"deepseek" => "protocol: openai-compatible\n"})

    (commands.call("providers.list", {} of String => JSON::Any) || raise "providers.list missing").status.should eq(501)

    view = Sebas::Admin::Service::ProvidersView.new(providers, nil)
    commands.providers_view = view
    via_command = commands.call("providers.list", {} of String => JSON::Any) || raise "providers.list missing"
    via_view = view.list({} of String => JSON::Any)
    via_command.status.should eq(via_view.status)
    via_command.payload.should eq(via_view.payload)

    via_get = commands.call("providers.get", {"name" => JSON::Any.new("deepseek")}) || raise "providers.get missing"
    via_get.status.should eq(200)
    via_get.payload.should eq(view.get({"name" => JSON::Any.new("deepseek")}).payload)
  end
end
