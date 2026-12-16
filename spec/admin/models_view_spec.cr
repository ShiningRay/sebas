# spec-external-ok: 只连接 127.0.0.1 上的桩服务，不发外网请求
require "spec"
require "http/server"
require "socket"
require "json"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/admin/service/models_view"
require "../../src/providers/models"
require "../../src/platform/store/store"

# models.list / models.refresh（M9.5-WP2 #727，契约 models-admin.md §3/§5）。
#
# 断言落五件事：① 未命中拉取并写缓存（cached:false → cached:true，桩命中数只加一次）；
# ② refresh 恒拉取并覆盖；③ 端点变更后旧缓存不命中；④ 错误码显式（not_found/unauthorized/
# unreachable），失败不写缓存、不返回空清单；⑤ 未注入时 501，注入后与直调同形。
private module ModelsViewStub
  def self.start(body : String = %({"data":[{"id":"gpt-4o","owned_by":"openai"},{"id":"gpt-4o-mini"}]}),
                 status : Int32 = 200) : {Socket::IPAddress, HTTP::Server, Proc(Int32)}
    hits = 0
    server = HTTP::Server.new do |context|
      hits += 1
      context.response.status_code = status
      context.response.content_type = "application/json"
      context.response.print body
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    {address, server, -> { hits }}
  end
end

# 测试用 vault：只存字符串；记录被问过的键（验证密钥只用于请求）。
private class ModelsViewFakeVault < Sebas::Platform::Keys::Vault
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

private def models_view_providers(specs : Hash(String, String)) : Proc(Hash(String, Sebas::Platform::Config::ProviderConfig))
  configs = specs.transform_values { |yaml| Sebas::Platform::Config::ProviderConfig.from_yaml(yaml) }
  -> { configs }
end

private def models_view_payload(result : Sebas::Admin::Service::Result) : JSON::Any
  JSON::Any.new(result.payload || raise "expected payload (status #{result.status}: #{result.error})")
end

private def models_view_provider(name : String, base_url : String,
                                 extra : String = "") : String
  "protocol: openai-compatible\nbase_url: #{base_url}\n#{extra}"
end

describe "models 视图 ModelsView（M9.5-WP2 #727）" do
  it "list 未命中先拉取：cached:false，命中后 cached:true 且桩只被请求一次" do
    address, server, hits = ModelsViewStub.start
    begin
      view = Sebas::Admin::Service::ModelsView.new(
        models_view_providers({"openai" => models_view_provider("openai", "http://127.0.0.1:#{address.port}/v1")}),
        ModelsViewFakeVault.new({"provider/openai/api_key" => "sk-test"}))

      first = models_view_payload(view.list({"provider" => JSON::Any.new("openai")}))
      first["provider"].as_s.should eq("openai")
      first["base_url"].as_s.should eq("http://127.0.0.1:#{address.port}/v1")
      first["cached"].as_bool.should be_false
      first["fetched_at"].as_s.should_not be_empty
      first["models"].as_a.map(&.["id"].as_s).should eq(["gpt-4o", "gpt-4o-mini"])
      first["models"].as_a[0]["owned_by"].as_s.should eq("openai")
      hits.call.should eq(1)

      second = models_view_payload(view.list({"provider" => JSON::Any.new("openai")}))
      second["cached"].as_bool.should be_true
      second["fetched_at"].as_s.should eq(first["fetched_at"].as_s)
      hits.call.should eq(1)
    ensure
      server.close
    end
  end

  # models.add / models.remove 写入面（M9.5 扩展）：payload 合并 extra − hidden，
  # extra 条目 owned_by="manual"，缓存本体不动（桩命中数不增）。
  it "payload 合并 extra_models，hidden 条目返回 enabled:false 供滑块灰显" do
    address, server, hits = ModelsViewStub.start
    begin
      view = Sebas::Admin::Service::ModelsView.new(
        models_view_providers({"openai" => models_view_provider("openai", "http://127.0.0.1:#{address.port}/v1",
          <<-YAML
            extra_models:
              - local-7b
            hidden_models:
              - gpt-4o-mini
            YAML
        )}),
        ModelsViewFakeVault.new({"provider/openai/api_key" => "sk-test"}))

      first = models_view_payload(view.list({"provider" => JSON::Any.new("openai")}))
      ids = first["models"].as_a.map(&.["id"].as_s)
      ids.should contain("gpt-4o")
      ids.should contain("local-7b")
      ids.should contain("gpt-4o-mini") # hidden 条目仍返回（enabled:false），禁用行留在清单才滑得回来
      manual = first["models"].as_a.find! { |entry| entry["id"].as_s == "local-7b" }
      manual["owned_by"].as_s.should eq("manual")
      hidden_entry = first["models"].as_a.find! { |entry| entry["id"].as_s == "gpt-4o-mini" }
      hidden_entry["enabled"].as_bool.should be_false
      visible_entry = first["models"].as_a.find! { |entry| entry["id"].as_s == "gpt-4o" }
      visible_entry["enabled"].as_bool.should be_true
      hits.call.should eq(1)

      second = models_view_payload(view.list({"provider" => JSON::Any.new("openai")}))
      second["cached"].as_bool.should be_true
      second["models"].as_a.map(&.["id"].as_s).sort!.should eq(first["models"].as_a.map(&.["id"].as_s).sort!)
      hits.call.should eq(1)
    ensure
      server.close
    end
  end

  it "refresh 恒拉取并覆盖缓存（cached:false，fetched_at 前进）" do
    address, server, hits = ModelsViewStub.start
    begin
      view = Sebas::Admin::Service::ModelsView.new(
        models_view_providers({"openai" => models_view_provider("openai", "http://127.0.0.1:#{address.port}/v1")}), nil)

      first = models_view_payload(view.list({"provider" => JSON::Any.new("openai")}))
      sleep 10.milliseconds
      refreshed = models_view_payload(view.refresh({"provider" => JSON::Any.new("openai")}))
      refreshed["cached"].as_bool.should be_false
      # RFC3339 秒级精度：同秒内刷新时间戳可相等，断言不倒退 + 覆盖由命中数证明
      Time.parse_rfc3339(refreshed["fetched_at"].as_s)
        .should be >= Time.parse_rfc3339(first["fetched_at"].as_s)
      hits.call.should eq(2)
    ensure
      server.close
    end
  end

  it "端点变更后旧缓存不命中：换 base_url 走新端点拉取" do
    first_address, first_server, first_hits = ModelsViewStub.start
    second_address, second_server, second_hits = ModelsViewStub.start(
      body: %({"data":[{"id":"gpt-5"}]}))
    begin
      providers = models_view_providers({
        "openai" => models_view_provider("openai", "http://127.0.0.1:#{first_address.port}/v1"),
      })
      view = Sebas::Admin::Service::ModelsView.new(providers, nil)
      models_view_payload(view.list({"provider" => JSON::Any.new("openai")}))["models"].as_a[0]["id"].as_s
        .should eq("gpt-4o")
      first_hits.call.should eq(1)

      # 模拟配置热更新换端点：同一视图、providers 快照换新
      changed = models_view_providers({
        "openai" => models_view_provider("openai", "http://127.0.0.1:#{second_address.port}/v1"),
      })
      view = Sebas::Admin::Service::ModelsView.new(changed, nil, view.cache)
      payload = models_view_payload(view.list({"provider" => JSON::Any.new("openai")}))
      payload["cached"].as_bool.should be_false
      payload["models"].as_a[0]["id"].as_s.should eq("gpt-5")
      second_hits.call.should eq(1)
      first_hits.call.should eq(1)
    ensure
      first_server.close
      second_server.close
    end
  end

  it "provider 不存在（配置与规格表均无）→ 404 not_found 且不发请求" do
    view = Sebas::Admin::Service::ModelsView.new(models_view_providers({} of String => String), nil)
    result = view.list({"provider" => JSON::Any.new("nope")})
    result.status.should eq(404)
    (result.error || raise "expected error").should contain("not_found")
  end

  it "401 → 401 unauthorized，不写缓存（再次 list 仍触网）" do
    address, server, hits = ModelsViewStub.start(status: 401, body: %({"error":{"message":"bad key"}}))
    begin
      view = Sebas::Admin::Service::ModelsView.new(
        models_view_providers({"openai" => models_view_provider("openai", "http://127.0.0.1:#{address.port}/v1")}), nil)
      result = view.list({"provider" => JSON::Any.new("openai")})
      result.status.should eq(401)
      (result.error || raise "expected error").should contain("unauthorized")
      view.list({"provider" => JSON::Any.new("openai")}).status.should eq(401)
      hits.call.should eq(2)
    ensure
      server.close
    end
  end

  it "远程明文 http 拒绝发凭据 → 502 unreachable" do
    view = Sebas::Admin::Service::ModelsView.new(
      models_view_providers({"remote" => models_view_provider("remote", "http://api.example.com/v1")}), nil)
    result = view.list({"provider" => JSON::Any.new("remote")})
    result.status.should eq(502)
    (result.error || raise "expected error").should contain("unreachable")
  end

  it "空 provider → 400" do
    view = Sebas::Admin::Service::ModelsView.new(models_view_providers({} of String => String), nil)
    view.list({"provider" => JSON::Any.new("  ")}).status.should eq(400)
    view.list({} of String => JSON::Any).status.should eq(400)
  end

  it "Commands 未注入回 501；注入后与直调同形" do
    dir = Path[Dir.tempdir].join("sebas-models-view-#{Random::Secure.hex(6)}")
    store = Sebas::Platform::Store::Store.new(dir.join("sebas.db"))
    commands = Sebas::Admin::Service::Commands.new(store, dir)
    (commands.call("models.list", {"provider" => JSON::Any.new("openai")}) || raise "models.list missing")
      .status.should eq(501)
    (commands.call("models.refresh", {"provider" => JSON::Any.new("openai")}) || raise "models.refresh missing")
      .status.should eq(501)

    address, server, _hits = ModelsViewStub.start
    begin
      commands.models_view = Sebas::Admin::Service::ModelsView.new(
        models_view_providers({"openai" => models_view_provider("openai", "http://127.0.0.1:#{address.port}/v1")}), nil)
      result = commands.call("models.list", {"provider" => JSON::Any.new("openai")}) || raise "models.list missing"
      result.status.should eq(200)
      payload = models_view_payload(result)
      payload["provider"].as_s.should eq("openai")
      payload["models"].as_a.size.should eq(2)
    ensure
      server.close
    end
  end
end

describe "models 缓存 Models::Cache（契约 §5）" do
  it "同 provider + 同 base_url + 未过期才命中；TTL 600s 后过期" do
    cache = Sebas::Providers::Models::Cache.new
    models = [Sebas::Providers::Models::Entry.new("gpt-4o", "openai")]
    now = Time.utc
    cache.store("openai", "https://api.openai.com/v1", models, now)

    cache.lookup("openai", "https://api.openai.com/v1", now + 599.seconds).should_not be_nil
    cache.lookup("openai", "https://api.openai.com/v1", now + 601.seconds).should be_nil
    cache.lookup("openai", "https://other.example.com/v1", now).should be_nil
    cache.lookup("other", "https://api.openai.com/v1", now).should be_nil
  end

  it "reset 清空全部条目" do
    cache = Sebas::Providers::Models::Cache.new
    cache.store("openai", "https://api.openai.com/v1", [] of Sebas::Providers::Models::Entry)
    cache.reset
    cache.lookup("openai", "https://api.openai.com/v1").should be_nil
  end
end
