require "spec"
require "file_utils"
require "../../src/sebas"

# provider 写管线（M9.4-WP2 #721）：入参校验 → resolve 预检 → YAML 合并 →
# reload 先验后换 → 原子写回；delete 的引用检查与 vault 残留清理。
def pw_base_yaml : String
  <<-YAML
    channels:
      email:
        accounts:
          - id: acc-a
            platform: h1
            receive: imap-idle
            credentials: { user: u, password: p }
    agents:
      main: { model: fake/chat }
      other: { model: fake/chat, provider: deepseek }
    bindings:
      - { channel: email, account: acc-a, peer: "*", agent: main }
    providers:
      deepseek: { protocol: openai-compatible }
    gateway:
      http: { bind: 127.0.0.1, port: 18790 }
    YAML
end

def pw_env(name : String, yaml : String = pw_base_yaml)
  dir = Path[Dir.tempdir, "sebas-providers-writer", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  path = dir / "config.yaml"
  File.write(path, yaml)
  manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |_config|
    ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
  end
  manager.reload_from_file.accepted.should be_true
  writer = pw_writer(path, manager)
  {dir: dir, path: path, manager: manager, writer: writer}
end

def pw_writer(path : Path, manager : ::Sebas::Platform::Config::ReloadManager,
              vault : ::Sebas::Platform::Keys::Vault? = nil) : ::Sebas::Admin::Service::ProvidersWriter
  ::Sebas::Admin::Service::ProvidersWriter.new(
    path,
    ->(text : String) { manager.reload_from_content(text) },
    -> { ::Sebas::Platform::Config::CURRENT.get.providers },
    -> { ::Sebas::Platform::Config::CURRENT.get.agents },
    vault
  )
end

module Sebas
  describe "provider 写命令 (M9.4-WP2 #721)" do
    it "create 落盘并热更新 CURRENT.providers" do
      env = pw_env("create")
      writer = env[:writer]
      result = writer.create(JSON.parse(%({"name": "relay", "protocol": "openai-compatible", "base_url": "https://relay.example/v1"})))
      result.status.should eq(200)
      pw_payload(result)["applied"].as_bool.should be_true
      ::Sebas::Platform::Config::CURRENT.get.providers.has_key?("relay").should be_true
      File.read(env[:path]).should contain("relay:")
      File.read(env[:path]).should contain("https://relay.example/v1")
      FileUtils.rm_rf(env[:dir])
    end

    it "create 重名返回 409" do
      env = pw_env("dup")
      writer = env[:writer]
      writer.create(JSON.parse(%({"name": "deepseek", "protocol": "openai-compatible"}))).status.should eq(409)
      FileUtils.rm_rf(env[:dir])
    end

    it "非法 name / protocol / 缺 base_url 返回 400 且不落盘" do
      env = pw_env("invalid")
      writer = env[:writer]
      before = File.read(env[:path])
      writer.create(JSON.parse(%({"name": "Bad", "protocol": "openai-compatible"}))).status.should eq(400)
      writer.create(JSON.parse(%({"name": "x", "protocol": "weird"}))).status.should eq(400)
      writer.create(JSON.parse(%({"name": "x", "protocol": "openai-compatible"}))).status.should eq(400)
      File.read(env[:path]).should eq(before)
      FileUtils.rm_rf(env[:dir])
    end

    it "远程明文 http 需要 allow_insecure_http" do
      env = pw_env("http")
      writer = env[:writer]
      writer.create(JSON.parse(%({"name": "remote", "protocol": "openai-compatible", "base_url": "http://remote.example/v1"}))).status.should eq(400)
      ok = writer.create(JSON.parse(%({"name": "remote", "protocol": "openai-compatible", "base_url": "http://remote.example/v1", "allow_insecure_http": true})))
      ok.status.should eq(200)
      File.read(env[:path]).should contain("allow_insecure_http: true")
      FileUtils.rm_rf(env[:dir])
    end

    it "update 改 base_url 生效，改 protocol 返回 400" do
      env = pw_env("update")
      writer = env[:writer]
      writer.create(JSON.parse(%({"name": "relay", "protocol": "openai-compatible", "base_url": "https://a.example/v1"}))).status.should eq(200)
      writer.update(JSON.parse(%({"name": "relay", "base_url": "https://b.example/v1"}))).status.should eq(200)
      ::Sebas::Platform::Config::CURRENT.get.providers["relay"].base_url.should eq("https://b.example/v1")
      writer.update(JSON.parse(%({"name": "relay", "protocol": "anthropic"}))).status.should eq(400)
      FileUtils.rm_rf(env[:dir])
    end

    it "update 未知 provider 返回 404" do
      env = pw_env("update-404")
      writer = env[:writer]
      writer.update(JSON.parse(%({"name": "nope", "base_url": "https://n.example/v1"}))).status.should eq(404)
      FileUtils.rm_rf(env[:dir])
    end

    it "delete 被 agents 引用返回 409 带 referenced_by" do
      env = pw_env("delete-ref")
      writer = env[:writer]
      result = writer.delete("deepseek")
      result.status.should eq(409)
      refs = pw_payload(result)["referenced_by"].as_a
      refs.map { |item| {item["agent"].as_s, item["field"].as_s} }.should contain({"other", "provider"})
      ::Sebas::Platform::Config::CURRENT.get.providers.has_key?("deepseek").should be_true
      FileUtils.rm_rf(env[:dir])
    end

    it "delete 未被引用时删段并清 vault" do
      env = pw_env("delete-ok")
      vault = pw_fake_vault
      writer = pw_writer(env[:path], env[:manager], vault)
      writer.create(JSON.parse(%({"name": "tmp", "protocol": "openai-compatible", "base_url": "https://tmp.example/v1", "api_key": "sk-secret"}))).status.should eq(200)
      vault.get("provider", "tmp", "api_key").should eq("sk-secret")
      writer.delete("tmp").status.should eq(200)
      ::Sebas::Platform::Config::CURRENT.get.providers.has_key?("tmp").should be_false
      File.read(env[:path]).should_not contain("tmp:")
      vault.get("provider", "tmp", "api_key").should be_nil
      FileUtils.rm_rf(env[:dir])
    end

    it "reload 拒绝时返回 400 且文件不动" do
      env = pw_env("reject")
      rejecting = ::Sebas::Admin::Service::ProvidersWriter.new(
        env[:path],
        ->(_text : String) { ::Sebas::Platform::Config::ReloadResult.new(false, ["boom"], [] of String, [] of String) },
        -> { ::Sebas::Platform::Config::CURRENT.get.providers },
        -> { ::Sebas::Platform::Config::CURRENT.get.agents },
        nil
      )
      before = File.read(env[:path])
      result = rejecting.create(JSON.parse(%({"name": "relay", "protocol": "openai-compatible", "base_url": "https://r.example/v1"})))
      result.status.should eq(400)
      result.error.to_s.should contain("boom")
      File.read(env[:path]).should eq(before)
      FileUtils.rm_rf(env[:dir])
    end

    it "vault 不可用时 create 成功但回执 warnings 明示密钥未存" do
      env = pw_env("vault-warn")
      writer = env[:writer]
      result = writer.create(JSON.parse(%({"name": "relay", "protocol": "openai-compatible", "base_url": "https://r.example/v1", "api_key": "sk-x"})))
      result.status.should eq(200)
      warnings = pw_payload(result)["warnings"].as_a.map(&.as_s)
      warnings.any?(&.includes?("vault unavailable")).should be_true
      warnings.join.should_not contain("sk-x")
      FileUtils.rm_rf(env[:dir])
    end

    it "rotate-key 只写 vault 并回执状态，不动 YAML" do
      env = pw_env("rotate")
      vault = pw_fake_vault
      writer = pw_writer(env[:path], env[:manager], vault)
      vault.set("provider", "deepseek", "api_key", "sk-old")
      before = File.read(env[:path])

      result = writer.rotate_key(JSON.parse(%({"name": "deepseek", "api_key": "sk-new"})))

      result.status.should eq(200)
      pw_payload(result)["name"].as_s.should eq("deepseek")
      pw_payload(result)["api_key"]["status"].as_s.should eq("configured")
      vault.get("provider", "deepseek", "api_key").should eq("sk-new")
      File.read(env[:path]).should eq(before)
      pw_payload(result).to_s.should_not contain("sk-new")
      FileUtils.rm_rf(env[:dir])
    end

    it "rotate-key 未知 provider 返回 404 且不写 vault" do
      env = pw_env("rotate-unknown")
      vault = pw_fake_vault
      writer = pw_writer(env[:path], env[:manager], vault)

      result = writer.rotate_key(JSON.parse(%({"name": "nope", "api_key": "sk-new"})))

      result.status.should eq(404)
      vault.get("provider", "nope", "api_key").should be_nil
      FileUtils.rm_rf(env[:dir])
    end

    it "rotate-key 缺 api_key 返回 400" do
      env = pw_env("rotate-missing")
      writer = pw_writer(env[:path], env[:manager], pw_fake_vault)

      writer.rotate_key(JSON.parse(%({"name": "deepseek"}))).status.should eq(400)
      writer.rotate_key(JSON.parse(%({"api_key": "sk-x"}))).status.should eq(400)
      FileUtils.rm_rf(env[:dir])
    end

    it "rotate-key vault 不可用时 500，回执不含密钥且配置不动" do
      env = pw_env("rotate-fail")
      before = File.read(env[:path])
      writer = pw_writer(env[:path], env[:manager], FailingVault.new)

      result = writer.rotate_key(JSON.parse(%({"name": "deepseek", "api_key": "sk-secret"})))

      result.status.should eq(500)
      result.payload.should be_nil
      (result.error || raise "expected error text").should_not contain("sk-secret")
      File.read(env[:path]).should eq(before)
      FileUtils.rm_rf(env[:dir])
    end

    # models.add / models.remove（M9.5 扩展）：手动模型条目写 providers.<name>
    # 的 extra_models / hidden_models，同一先验后换管线落盘。
    it "models.add 追加 extra_models 并落盘回读" do
      env = pw_env("models-add")
      writer = env[:writer]

      result = writer.add_model(JSON.parse(%({"name": "deepseek", "model": "deepseek-local-7b"})))

      result.status.should eq(200)
      payload = pw_payload(result)
      payload["applied"].as_bool.should be_true
      payload["extra_models"].as_a.map(&.as_s).should eq(["deepseek-local-7b"])
      payload["hidden_models"].as_a.should be_empty
      File.read(env[:path]).should contain("extra_models")
      ::Sebas::Platform::Config::CURRENT.get.providers["deepseek"].extra_models.should eq(["deepseek-local-7b"])
      FileUtils.rm_rf(env[:dir])
    end

    it "models.add 重复条目幂等 200，配置不动" do
      env = pw_env("models-add-dup")
      writer = env[:writer]
      writer.add_model(JSON.parse(%({"name": "deepseek", "model": "m1"})))

      before = File.read(env[:path])
      result = writer.add_model(JSON.parse(%({"name": "deepseek", "model": "m1"})))

      result.status.should eq(200)
      pw_payload(result)["extra_models"].as_a.map(&.as_s).should eq(["m1"])
      File.read(env[:path]).should eq(before)
      FileUtils.rm_rf(env[:dir])
    end

    it "models.remove：extra 条目直接移除；非 extra 条目进 hidden_models" do
      env = pw_env("models-remove")
      writer = env[:writer]
      writer.add_model(JSON.parse(%({"name": "deepseek", "model": "m1"})))

      result = writer.remove_model(JSON.parse(%({"name": "deepseek", "model": "m1"})))
      result.status.should eq(200)
      payload = pw_payload(result)
      payload["extra_models"].as_a.should be_empty
      payload["hidden_models"].as_a.should be_empty

      hidden_result = writer.remove_model(JSON.parse(%({"name": "deepseek", "model": "deepseek-chat"})))
      hidden_result.status.should eq(200)
      pw_payload(hidden_result)["hidden_models"].as_a.map(&.as_s).should eq(["deepseek-chat"])
      ::Sebas::Platform::Config::CURRENT.get.providers["deepseek"].hidden_models.should eq(["deepseek-chat"])
      FileUtils.rm_rf(env[:dir])
    end

    it "models.enable 从 hidden 解除隐藏，未隐藏条目幂等 200" do
      env = pw_env("models-enable")
      writer = env[:writer]
      writer.remove_model(JSON.parse(%({"name": "deepseek", "model": "deepseek-chat"})))

      enable_result = writer.enable_model(JSON.parse(%({"name": "deepseek", "model": "deepseek-chat"})))
      enable_result.status.should eq(200)
      pw_payload(enable_result)["hidden_models"].as_a.should be_empty
      ::Sebas::Platform::Config::CURRENT.get.providers["deepseek"].hidden_models.should be_empty

      again = writer.enable_model(JSON.parse(%({"name": "deepseek", "model": "deepseek-chat"})))
      again.status.should eq(200)
      FileUtils.rm_rf(env[:dir])
    end

    it "models.enable 参数缺失或 provider 不存在按 400/404 拒绝" do
      env = pw_env("models-enable-bad")
      writer = env[:writer]

      writer.enable_model(JSON.parse(%({"name": "deepseek"}))).status.should eq(400)
      writer.enable_model(JSON.parse(%({"name": "nope", "model": "m"}))).status.should eq(404)
      FileUtils.rm_rf(env[:dir])
    end

    it "models.add/remove 参数缺失或 provider 不存在按 400/404 拒绝" do
      env = pw_env("models-bad")
      writer = env[:writer]

      writer.add_model(JSON.parse(%({"name": "deepseek"}))).status.should eq(400)
      writer.remove_model(JSON.parse(%({"model": "m"}))).status.should eq(400)
      writer.add_model(JSON.parse(%({"name": "nope", "model": "m"}))).status.should eq(404)
      FileUtils.rm_rf(env[:dir])
    end
  end
end

def pw_payload(result : ::Sebas::Admin::Service::Result) : Hash(String, JSON::Any)
  result.payload || raise "expected a payload (status #{result.status})"
end

def pw_fake_vault : FakeVault
  FakeVault.new
end

class FailingVault < ::Sebas::Platform::Keys::Vault
  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    raise ::Sebas::Platform::Keys::VaultError.new("store is locked")
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    nil
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
  end
end

class FakeVault < ::Sebas::Platform::Keys::Vault
  @entries = {} of String => String

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @entries[namespaced_key(channel_type, account_id, name)] = secret
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    @entries[namespaced_key(channel_type, account_id, name)]?
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @entries.delete(namespaced_key(channel_type, account_id, name))
  end
end
