require "spec"
require "file_utils"
require "json"
require "../../src/plugins/manifest"
require "../../src/plugins/registry"
require "../../src/plugins/runner"
require "../../src/plugins/dispatch"
require "../../src/plugins/capabilities"
require "../../src/plugins/cache_store"
require "../../src/plugins/lifecycle_actions"
require "../../src/plugins/service"
require "../../src/plugins/benchmark"

# 演进 P2：显式初始化生命周期动作、缓存边界与性能测量（#26；
# docs/design/review/plugin-evolution.md §三 / docs/design/spec/12-plugin-layer.md §12.3, §12.10）。
#
# 验收覆盖三组行为：
#   1. 显式生命周期动作（§3.1）：install（幂等、失败不回滚安装）、enable（校验配置与
#      driver、失败不激活且保旧版）、disable（尽力释放、失败不阻断禁用并失效缓存）、
#      upgrade（与 activate 排空+检查点同事务、失败恢复旧数据保旧版）；validate/pack/
#      hook/tool_actions 均不隐式触发或暴露生命周期动作。
#   2. 缓存边界（§3.2）：每动作进程 `$` 变量不跨调用保留；VersionedCacheStore 随
#      (plugin_id, active_version, config_digest) 自动失效；scope/插件隔离、TTL 过期、
#      容量上限与单值大小限制；敏感上下文/完整 prompt/凭据 fail-closed 拦截；经
#      cache_store.{get,set,delete} capability 真实子进程往返。
#   3. 性能分解测量（§3.2）：Runner::CallMetrics 记录 compose/spawn/startup_and_load/
#      handler/capability_rtt/teardown 分解耗时与文件数/程序字节数；PluginBenchmark
#      跑空壳基线对照输出统计与各阶段占比。

private def with_p2_tmp(& : Path -> Nil) : Nil
  tmp = Path[Dir.tempdir, "sebas-p2-spec-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(tmp)
  begin
    yield tmp
  ensure
    FileUtils.rm_rf(tmp)
  end
end

# 造一个 CRuby 替身解释器命令（等价于 mruby-sebas-stdio + mruby-sebas-json，
# 使三平台无需额外二进制即可端到端实跑真实子进程）。
private def p2_ruby_interpreter(tmp : Path) : Array(String)?
  ruby = Process.find_executable("ruby")
  return unless ruby
  shim = tmp / "sebas_stdio_shim.rb"
  unless File.exists?(shim)
    File.write(shim, <<-RUBY, encoding: "UTF-8") # ameba:disable Style/HeredocEscape, Style/HeredocIndent
      require "json"
      def sebas_read
        $stdin.gets
      end

      def sebas_print(s)
        $stdout.print(s)
        $stdout.flush
      end
    RUBY
  end
  [ruby.as(String), "-r", shim.to_s]
end

private def build_p2_plugin_pkg(tmp : Path, dir_name : String, pkg_name : String,
                                manifest_hash : Hash(String, JSON::Any),
                                script : String,
                                libs : Hash(String, String) = {} of String => String) : Path
  src = tmp / dir_name
  FileUtils.mkdir_p(src)
  File.write(src / "manifest.json", manifest_hash.to_json, encoding: "UTF-8")
  File.write(src / "plugin.rb", script, encoding: "UTF-8")
  libs.each do |rel, body|
    target = src / rel
    FileUtils.mkdir_p(target.parent)
    File.write(target, body, encoding: "UTF-8")
  end
  pkg = tmp / pkg_name
  ::Sebas::Plugins::Package.pack(src, pkg)
  pkg
end

private def p2_manifest_json(id : String = "demo-p2", version : String = "1.0.0",
                             actions : Array(String) = ["run"],
                             hooks : Array(String) = [] of String,
                             capabilities : Array(String) = [] of String,
                             data_schema : Int32 = 0,
                             features : Array(String)? = nil,
                             config_schema : JSON::Any? = nil) : Hash(String, JSON::Any)
  out = {
    "schema_version" => JSON::Any.new(1_i64),
    "id"             => JSON::Any.new(id),
    "version"        => JSON::Any.new(version),
    "api_version"    => JSON::Any.new("1"),
    "entrypoint"     => JSON::Any.new("plugin.rb"),
    "actions"        => JSON::Any.new(actions.map { |x| JSON::Any.new(x) }),
    "hooks"          => JSON::Any.new(hooks.map { |x| JSON::Any.new(x) }),
    "capabilities"   => JSON::Any.new(capabilities.map { |x| JSON::Any.new(x) }),
    "data_schema"    => JSON::Any.new(data_schema.to_i64),
  } of String => JSON::Any
  out["features"] = JSON::Any.new(features.map { |x| JSON::Any.new(x) }) if features
  out["config_schema"] = config_schema if config_schema
  out
end

describe "P2 显式生命周期动作（plugin-evolution.md §3.1 / §12.3）" do
  it "Manifest 将 upgrade 纳入 LIFECYCLE_ACTIONS，不进 tool_actions" do
    raw = p2_manifest_json(actions: ["install", "enable", "disable", "upgrade", "search"]).to_json
    manifest = ::Sebas::Plugins::Manifest.parse(raw)
    ::Sebas::Plugins::LIFECYCLE_ACTIONS.should eq(["install", "enable", "disable", "upgrade"])
    manifest.tool_actions.should eq(["search"])
  end

  it "install action 失败不回滚包安装（包留在 disabled），且可显式幂等重试" do
    with_p2_tmp do |tmp|
      interp = p2_ruby_interpreter(tmp)
      unless interp
        pending "需要 ruby"
        next
      end

      runner = ::Sebas::Plugins::Runner.new(interp)
      caps = ::Sebas::Plugins::CapabilityDispatcher.new
      attempts = [] of String
      should_fail = true
      caps.register("setup_driver.init") do |_pid, _params, _ctx, replay_key|
        attempts << (replay_key || "")
        raise ::Sebas::Plugins::CapabilityDispatcher::CapabilityError.new("init_err", "db busy") if should_fail
        JSON.parse(%({"ready": true}))
      end
      runner.capability_handler = ->(plugin : ::Sebas::Plugins::LoadedPlugin, cap : String, params : JSON::Any, replay : String?) do
        caps.dispatch(plugin.id, cap, params, JSON.parse("{}"), replay)
      end

      executor = ::Sebas::Plugins::LifecycleExecutor.new(runner)
      svc = ::Sebas::Plugins::PluginService.new(tmp / "data", lifecycle: executor)

      script = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        on_action "install" do |_payload|
          capability("setup_driver.init", {"step" => "schema"})
        end
        on_action "run" do |_payload|
          {"ok" => true}
        end
      RUBY
      pkg = build_p2_plugin_pkg(tmp, "src-inst", "inst.sebas-plugin",
        p2_manifest_json(actions: ["install", "run"], capabilities: ["setup_driver.init"]),
        script)

      # pack 不执行生命周期动作
      attempts.should be_empty

      # install：包落盘成功但 install action 失败 → 不回滚包安装，留在 disabled
      id, version, _sha, fresh = svc.install(pkg)
      id.should eq("demo-p2")
      version.should eq("1.0.0")
      fresh.should be_true
      rec = svc.installer.registry["demo-p2"]
      rec.enabled?.should be_false
      rec.active_version.should be_nil
      svc.last_lifecycle_outcome.try(&.ok).should be_false
      attempts.size.should eq(1)
      attempts.first.should start_with("lifecycle:install:demo-p2:1.0.0:")

      # 显式重跑 install action：带相同幂等键并成功
      should_fail = false
      retry_outcome = svc.run_install_action("demo-p2")
      retry_outcome.ok.should be_true
      attempts.size.should eq(2)
      attempts[1].should eq(attempts[0])
    end
  end

  it "enable 校验 config_schema 与宿主 driver，且 enable action 失败时不激活" do
    with_p2_tmp do |tmp|
      interp = p2_ruby_interpreter(tmp)
      unless interp
        pending "需要 ruby"
        next
      end

      runner = ::Sebas::Plugins::Runner.new(interp)
      current_config = JSON.parse("{}")
      available_drivers = Set(String).new
      executor = ::Sebas::Plugins::LifecycleExecutor.new(
        runner,
        config_provider: ->(_id : String) { current_config },
        available_drivers: -> { available_drivers }
      )
      svc = ::Sebas::Plugins::PluginService.new(tmp / "data", lifecycle: executor)

      schema = JSON.parse(%({"endpoint": {"type": "string", "required": true}, "allow_enable": {"type": "boolean", "required": false}}))
      script = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        on_action "enable" do |_payload|
          unless $config["allow_enable"] == true
            raise SebasPluginError.new("probe_failed", "upstream not ready")
          end
          {"enabled" => true}
        end
        on_action "run" do |_payload|
          {"ok" => true}
        end
      RUBY
      pkg = build_p2_plugin_pkg(tmp, "src-en", "en.sebas-plugin",
        p2_manifest_json(actions: ["enable", "run"], capabilities: ["memory_driver.write"], config_schema: schema),
        script)
      svc.install(pkg)

      # 1. 缺必填配置 → 拒绝激活
      ex1 = expect_raises(::Sebas::Plugins::InstallError) { svc.enable("demo-p2") }
      ex1.message.to_s.should contain("missing required field 'endpoint'")
      svc.installer.registry["demo-p2"].enabled?.should be_false

      # 2. 配置齐全但缺宿主 driver → 拒绝激活
      current_config = JSON.parse(%({"endpoint": "https://example.invalid", "allow_enable": false}))
      ex2 = expect_raises(::Sebas::Plugins::InstallError) { svc.enable("demo-p2") }
      ex2.message.to_s.should contain("unavailable host driver")
      svc.installer.registry["demo-p2"].enabled?.should be_false

      # 3. driver 就绪但 enable action 失败 → 失败不激活
      available_drivers << "memory_driver.write"
      ex3 = expect_raises(::Sebas::Plugins::InstallError) { svc.enable("demo-p2") }
      ex3.message.to_s.should contain("probe_failed")
      svc.installer.registry["demo-p2"].enabled?.should be_false
      svc.installer.registry["demo-p2"].active_version.should be_nil

      # 4. 配置允许启用 → enable action 成功并激活
      current_config = JSON.parse(%({"endpoint": "https://example.invalid", "allow_enable": true}))
      svc.enable("demo-p2")
      rec = svc.installer.registry["demo-p2"]
      rec.enabled?.should be_true
      rec.active_version.should eq("1.0.0")
    end
  end

  it "disable 尽力执行动作、失败不阻断禁用并自动失效缓存" do
    with_p2_tmp do |tmp|
      interp = p2_ruby_interpreter(tmp)
      unless interp
        pending "需要 ruby"
        next
      end

      runner = ::Sebas::Plugins::Runner.new(interp)
      executor = ::Sebas::Plugins::LifecycleExecutor.new(runner)
      cache = ::Sebas::Plugins::VersionedCacheStore.new
      svc = ::Sebas::Plugins::PluginService.new(tmp / "data", lifecycle: executor, cache_store: cache)

      script = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        on_action "disable" do |_payload|
          raise SebasPluginError.new("cleanup_warn", "remote cleanup unreachable")
        end
        on_action "run" do |_payload|
          {"ok" => true}
        end
      RUBY
      pkg = build_p2_plugin_pkg(tmp, "src-dis", "dis.sebas-plugin",
        p2_manifest_json(actions: ["disable", "run"]), script)
      svc.install(pkg)
      svc.enable("demo-p2")

      digest = ::Sebas::Plugins::VersionedCacheStore.config_digest(JSON.parse("{}"))
      cache.set("demo-p2", "1.0.0", digest, "default", "k1", JSON::Any.new("v1"))
      cache.count_for("demo-p2").should eq(1)

      # disable action 失败但不阻断宿主禁用，且本插件缓存被清空
      svc.disable("demo-p2")
      svc.installer.registry["demo-p2"].enabled?.should be_false
      svc.installer.registry["demo-p2"].active_version.should be_nil
      svc.last_lifecycle_outcome.try(&.error_code).should eq("cleanup_warn")
      cache.count_for("demo-p2").should eq(0)
    end
  end

  it "upgrade action 与 activate 指针切换同事务：失败恢复检查点保旧版，成功切新版并清缓存" do
    with_p2_tmp do |tmp|
      interp = p2_ruby_interpreter(tmp)
      unless interp
        pending "需要 ruby"
        next
      end

      runner = ::Sebas::Plugins::Runner.new(interp)
      executor = ::Sebas::Plugins::LifecycleExecutor.new(runner)
      cache = ::Sebas::Plugins::VersionedCacheStore.new
      svc = ::Sebas::Plugins::PluginService.new(tmp / "data", lifecycle: executor, cache_store: cache)

      v1_script = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        on_action "run" do |_payload|
          {"ver" => 1}
        end
      RUBY
      pkg1 = build_p2_plugin_pkg(tmp, "src-u1", "u1.sebas-plugin",
        p2_manifest_json(version: "1.0.0", actions: ["run"], data_schema: 1), v1_script)
      svc.install(pkg1)
      svc.enable("demo-p2")

      # 预置 v1 数据与缓存
      data_file = tmp / "data" / "plugin-data" / "demo-p2" / "state.txt"
      FileUtils.mkdir_p(data_file.parent)
      File.write(data_file, "v1-data", encoding: "UTF-8")
      digest = ::Sebas::Plugins::VersionedCacheStore.config_digest(JSON.parse("{}"))
      cache.set("demo-p2", "1.0.0", digest, "default", "k1", JSON::Any.new("v1-cached"))

      # v2 声明 upgrade 且模拟失败：数据回调改动被检查点回滚，active 保持 1.0.0
      v2_fail_script = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        on_action "upgrade" do |payload|
          raise SebasPluginError.new("upgrade_rejected", "cannot migrate from " + payload["from_version"].to_s)
        end
        on_action "run" do |_payload|
          {"ver" => 2}
        end
      RUBY
      pkg2 = build_p2_plugin_pkg(tmp, "src-u2", "u2.sebas-plugin",
        p2_manifest_json(version: "2.0.0", actions: ["upgrade", "run"], data_schema: 2), v2_fail_script)
      svc.upgrade("demo-p2", pkg2)

      expect_raises(::Sebas::Plugins::MigrationError) do
        svc.activate("demo-p2", "2.0.0", ->(data_dir : Path) {
          File.write(data_dir / "state.txt", "dirty-v2-data", encoding: "UTF-8")
          true
        })
      end
      svc.installer.registry["demo-p2"].active_version.should eq("1.0.0")
      File.read(data_file, encoding: "UTF-8").should eq("v1-data")
      cache.get("demo-p2", "1.0.0", digest, "default", "k1")[:hit].should be_true

      # v2.1 upgrade 成功：切指针到 2.1.0、保留迁移数据、旧版缓存失效
      v21_ok_script = <<-RUBY # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        on_action "upgrade" do |payload|
          {"migrated_from" => payload["from_version"], "to" => payload["to_version"]}
        end
        on_action "run" do |_payload|
          {"ver" => 21}
        end
      RUBY
      pkg21 = build_p2_plugin_pkg(tmp, "src-u21", "u21.sebas-plugin",
        p2_manifest_json(version: "2.1.0", actions: ["upgrade", "run"], data_schema: 2), v21_ok_script)
      svc.upgrade("demo-p2", pkg21)
      res = svc.activate("demo-p2", "2.1.0", ->(data_dir : Path) {
        File.write(data_dir / "state.txt", "v21-data", encoding: "UTF-8")
        true
      })
      res[:activated].should be_true
      res[:migrated].should be_true
      svc.installer.registry["demo-p2"].active_version.should eq("2.1.0")
      File.read(data_file, encoding: "UTF-8").should eq("v21-data")
      cache.count_for("demo-p2").should eq(0)
    end
  end

  it "hook 派发路径绝不隐式触发 install/enable/disable/upgrade 生命周期动作" do
    with_p2_tmp do |tmp|
      interp = p2_ruby_interpreter(tmp)
      unless interp
        pending "需要 ruby"
        next
      end

      dir = tmp / "plugins" / "demo-hook"
      FileUtils.mkdir_p(dir)
      File.write(dir / "manifest.json", p2_manifest_json(
        id: "demo-hook",
        actions: ["install", "enable"],
        hooks: ["gateway.start"]
      ).to_json, encoding: "UTF-8")
      File.write(dir / "plugin.rb", <<-RUBY, encoding: "UTF-8") # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        $ran_lifecycle = false
        on_action "install" do |_p|
          $ran_lifecycle = true
          {"ran" => "install"}
        end
        on_action "enable" do |_p|
          $ran_lifecycle = true
          {"ran" => "enable"}
        end
        on_hook "gateway.start" do |_p|
          {"ran_lifecycle" => $ran_lifecycle}
        end
      RUBY

      registry = ::Sebas::Plugins::Registry.new
      registry.load_dir(tmp / "plugins").ok?.should be_true
      runner = ::Sebas::Plugins::Runner.new(interp)
      dispatch = ::Sebas::Plugins::Dispatch.new(registry, runner)
      outcomes = dispatch.call_hook("gateway.start", JSON.parse("{}"), JSON.parse("{}"))
      outcomes.size.should eq(1)
      outcomes.first[1].ok.should be_true
      outcomes.first[1].value.try(&.[]("ran_lifecycle").as_bool).should be_false
    end
  end
end

describe "P2 缓存边界（plugin-evolution.md §3.2 / §12.10）" do
  it "按 (plugin_id, active_version, config_digest, scope) 隔离，版本或配置变更自动失效" do
    now = 1_000_000_i64
    store = ::Sebas::Plugins::VersionedCacheStore.new(
      default_ttl_ms: 10_000_i64,
      max_ttl_ms: 60_000_i64,
      max_entries_per_plugin: 3,
      now_provider: -> { now }
    )
    d1 = ::Sebas::Plugins::VersionedCacheStore.config_digest(JSON.parse(%({"a": 1, "b": 2})))
    d1_reordered = ::Sebas::Plugins::VersionedCacheStore.config_digest(JSON.parse(%({"b": 2, "a": 1})))
    d2 = ::Sebas::Plugins::VersionedCacheStore.config_digest(JSON.parse(%({"a": 1, "b": 3})))
    d1.should eq(d1_reordered)
    d1.should_not eq(d2)

    store.set("p1", "1.0.0", d1, "agent:main", "summary_meta", JSON.parse(%({"count": 7})))
    # 键序不同的等价配置仍命中
    store.get("p1", "1.0.0", d1_reordered, "agent:main", "summary_meta")[:hit].should be_true
    # scope 隔离
    store.get("p1", "1.0.0", d1, "agent:other", "summary_meta")[:hit].should be_false
    # 插件隔离
    store.get("p2", "1.0.0", d1, "agent:main", "summary_meta")[:hit].should be_false
    # 版本切换自然失效
    store.get("p1", "1.1.0", d1, "agent:main", "summary_meta")[:hit].should be_false
    # 配置变更自然失效
    store.get("p1", "1.0.0", d2, "agent:main", "summary_meta")[:hit].should be_false

    # TTL 过期自动失效
    now += 10_001_i64
    store.get("p1", "1.0.0", d1, "agent:main", "summary_meta")[:hit].should be_false
  end

  it "强制容量上限（FIFO 淘汰）、单值大小与非法 TTL 拒绝" do
    now = 5_000_i64
    store = ::Sebas::Plugins::VersionedCacheStore.new(
      default_ttl_ms: 10_000_i64,
      max_ttl_ms: 20_000_i64,
      max_entries_per_plugin: 2,
      max_value_bytes: 64,
      now_provider: -> { now }
    )
    d = ::Sebas::Plugins::VersionedCacheStore.config_digest(JSON.parse("{}"))

    # 非法 TTL 拒绝
    ex_ttl = expect_raises(::Sebas::Plugins::CacheError) do
      store.set("p1", "1.0.0", d, "s", "k", JSON::Any.new("x"), ttl_ms: 0_i64)
    end
    ex_ttl.code.should eq("invalid_ttl")

    # 超上限 TTL 钳制到 max_ttl_ms
    res = store.set("p1", "1.0.0", d, "s", "k1", JSON::Any.new("v1"), ttl_ms: 999_999_i64)
    res[:expires_at_ms].should eq(now + 20_000_i64)

    # 超单值字节数拒绝
    ex_big = expect_raises(::Sebas::Plugins::CacheError) do
      store.set("p1", "1.0.0", d, "s", "big", JSON::Any.new("a" * 100))
    end
    ex_big.code.should eq("value_too_large")

    # 达到单插件上限 2 后写入第 3 条淘汰最旧的 k1
    store.set("p1", "1.0.0", d, "s", "k2", JSON::Any.new("v2"))
    store.set("p1", "1.0.0", d, "s", "k3", JSON::Any.new("v3"))
    store.get("p1", "1.0.0", d, "s", "k1")[:hit].should be_false
    store.get("p1", "1.0.0", d, "s", "k2")[:hit].should be_true
    store.get("p1", "1.0.0", d, "s", "k3")[:hit].should be_true
  end

  it "拒绝持久化敏感上下文、完整 prompt 与凭据（键名与值形态双拦截）" do
    store = ::Sebas::Plugins::VersionedCacheStore.new
    d = ::Sebas::Plugins::VersionedCacheStore.config_digest(JSON.parse("{}"))

    ["full_prompt", "system_prompt", "user.api_key", "auth:token", "credentials"].each do |bad_key|
      ex = expect_raises(::Sebas::Plugins::CacheError) do
        store.set("p1", "1.0.0", d, "s", bad_key, JSON::Any.new("safe"))
      end
      ex.code.should eq("sensitive_data_rejected")
    end

    # 嵌套对象中的敏感键
    ex_nested = expect_raises(::Sebas::Plugins::CacheError) do
      store.set("p1", "1.0.0", d, "s", "ctx", JSON.parse(%({"meta": {"password": "123"}})))
    end
    ex_nested.code.should eq("sensitive_data_rejected")

    # 隐藏在普通键下的凭据值形态（API Key / Bearer / 私钥头）
    ["sk-1234567890abcdef123456", "Bearer eyJhbGciOiJIUzI1NiJ9", "-----BEGIN RSA PRIVATE KEY-----\nabc"].each do |secret|
      ex = expect_raises(::Sebas::Plugins::CacheError) do
        store.set("p1", "1.0.0", d, "s", "note", JSON::Any.new(secret))
      end
      ex.code.should eq("sensitive_data_rejected")
    end
    store.size.should eq(0)
  end

  it "不破坏无跨调用 Ruby 状态边界：$ 全局变量跨调用不保留，跨调用仅走批准的 cache_store capability" do
    with_p2_tmp do |tmp|
      interp = p2_ruby_interpreter(tmp)
      unless interp
        pending "需要 ruby"
        next
      end

      dir = tmp / "plugins" / "stateful-test"
      FileUtils.mkdir_p(dir)
      File.write(dir / "manifest.json", p2_manifest_json(
        id: "stateful-test",
        version: "1.0.0",
        actions: ["probe"],
        capabilities: ["cache_store.get", "cache_store.set"]
      ).to_json, encoding: "UTF-8")
      File.write(dir / "plugin.rb", <<-RUBY, encoding: "UTF-8") # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        $global_counter ||= 0
        on_action "probe" do |payload|
          $global_counter += 1
          got = capability("cache_store.get", {"scope" => "s1", "key" => "hits"})
          prev = got["hit"] ? got["value"].to_i : 0
          next_val = prev + 1
          capability("cache_store.set", {"scope" => "s1", "key" => "hits", "value" => next_val, "ttl_ms" => 60000})
          {"global_counter" => $global_counter, "cached_hits" => next_val, "seen_hit" => got["hit"]}
        end
      RUBY

      registry = ::Sebas::Plugins::Registry.new
      registry.load_dir(tmp / "plugins").ok?.should be_true
      runner = ::Sebas::Plugins::Runner.new(interp)
      caps = ::Sebas::Plugins::CapabilityDispatcher.new
      cache = ::Sebas::Plugins::VersionedCacheStore.new
      active_config = JSON.parse(%({"mode": "a"}))
      cache.register_capabilities(
        caps,
        version_provider: ->(pid : String) { registry.plugin(pid).try(&.manifest.version) || "0.0.0" },
        config_provider: ->(_pid : String) { active_config }
      )
      runner.capability_handler = ->(plugin : ::Sebas::Plugins::LoadedPlugin, cap : String, params : JSON::Any, replay : String?) do
        caps.dispatch(plugin.id, cap, params, JSON.parse("{}"), replay)
      end

      dispatch = ::Sebas::Plugins::Dispatch.new(registry, runner)
      out1 = dispatch.call_action("stateful-test", "probe", JSON.parse("{}"), JSON.parse("{}"))
      out1.ok.should be_true
      out1.value.try(&.[]("global_counter").as_i).should eq(1)
      out1.value.try(&.[]("cached_hits").as_i).should eq(1)
      out1.value.try(&.[]("seen_hit").as_bool).should be_false

      # 第二次调用：$global_counter 仍为 1（无跨调用 Ruby 状态），但宿主 cache_store 命中
      out2 = dispatch.call_action("stateful-test", "probe", JSON.parse("{}"), JSON.parse("{}"))
      out2.ok.should be_true
      out2.value.try(&.[]("global_counter").as_i).should eq(1)
      out2.value.try(&.[]("cached_hits").as_i).should eq(2)
      out2.value.try(&.[]("seen_hit").as_bool).should be_true

      # 配置变更 → 缓存自然失效，下一次调用 seen_hit 回到 false
      active_config = JSON.parse(%({"mode": "b"}))
      out3 = dispatch.call_action("stateful-test", "probe", JSON.parse("{}"), JSON.parse("{}"))
      out3.ok.should be_true
      out3.value.try(&.[]("seen_hit").as_bool).should be_false
      out3.value.try(&.[]("cached_hits").as_i).should eq(1)
    end
  end

  it "cache_store.delete 往返、字段闭集与未声明 capability 拒绝" do
    with_p2_tmp do |tmp|
      interp = p2_ruby_interpreter(tmp)
      unless interp
        pending "需要 ruby"
        next
      end

      # 1. 未声明 cache_store.get 时宿主直接以 capability_not_authorized 拒绝
      dir_unauth = tmp / "plugins" / "unauth-cache"
      FileUtils.mkdir_p(dir_unauth)
      File.write(dir_unauth / "manifest.json", p2_manifest_json(
        id: "unauth-cache",
        actions: ["try_cache"],
        capabilities: [] of String
      ).to_json, encoding: "UTF-8")
      File.write(dir_unauth / "plugin.rb", <<-RUBY, encoding: "UTF-8") # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        on_action "try_cache" do |_p|
          capability("cache_store.get", {"scope" => "s1", "key" => "k"})
        end
      RUBY

      # 2. 声明 cache_store.set/get/delete 时的删除与非法字段拒绝
      dir_auth = tmp / "plugins" / "auth-cache"
      FileUtils.mkdir_p(dir_auth)
      File.write(dir_auth / "manifest.json", p2_manifest_json(
        id: "auth-cache",
        actions: ["del_roundtrip", "bad_field"],
        capabilities: ["cache_store.get", "cache_store.set", "cache_store.delete"]
      ).to_json, encoding: "UTF-8")
      File.write(dir_auth / "plugin.rb", <<-RUBY, encoding: "UTF-8") # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        on_action "del_roundtrip" do |_p|
          capability("cache_store.set", {"scope" => "s1", "key" => "k", "value" => "ok"})
          d1 = capability("cache_store.delete", {"scope" => "s1", "key" => "k"})
          g1 = capability("cache_store.get", {"scope" => "s1", "key" => "k"})
          {"deleted" => d1["deleted"], "hit_after" => g1["hit"]}
        end
        on_action "bad_field" do |_p|
          capability("cache_store.get", {"scope" => "s1", "key" => "k", "extra" => 1})
        end
      RUBY

      registry = ::Sebas::Plugins::Registry.new
      registry.load_dir(tmp / "plugins").ok?.should be_true
      runner = ::Sebas::Plugins::Runner.new(interp)
      caps = ::Sebas::Plugins::CapabilityDispatcher.new
      cache = ::Sebas::Plugins::VersionedCacheStore.new
      cache.register_capabilities(
        caps,
        version_provider: ->(pid : String) { registry.plugin(pid).try(&.manifest.version) || "0.0.0" },
        config_provider: ->(_pid : String) { JSON::Any.new({} of String => JSON::Any) }
      )
      runner.capability_handler = ->(plugin : ::Sebas::Plugins::LoadedPlugin, cap : String, params : JSON::Any, replay : String?) do
        caps.dispatch(plugin.id, cap, params, JSON.parse("{}"), replay)
      end
      dispatch = ::Sebas::Plugins::Dispatch.new(registry, runner)

      unauth_out = dispatch.call_action("unauth-cache", "try_cache", JSON.parse("{}"), JSON.parse("{}"))
      unauth_out.ok.should be_false
      unauth_out.error_code.should eq("capability_not_authorized")

      del_out = dispatch.call_action("auth-cache", "del_roundtrip", JSON.parse("{}"), JSON.parse("{}"))
      del_out.ok.should be_true
      del_out.value.try(&.[]("deleted").as_bool).should be_true
      del_out.value.try(&.[]("hit_after").as_bool).should be_false

      bad_out = dispatch.call_action("auth-cache", "bad_field", JSON.parse("{}"), JSON.parse("{}"))
      bad_out.ok.should be_false
      bad_out.error_code.should eq("capability_failed")
    end
  end
end

describe "P2 性能分解测量（plugin-evolution.md §3.2）" do
  it "Runner::CallMetrics 记录多文件与 capability RTT 分解耗时，PluginBenchmark 产出基线对照报告" do
    with_p2_tmp do |tmp|
      interp = p2_ruby_interpreter(tmp)
      unless interp
        pending "需要 ruby"
        next
      end

      dir = tmp / "bench-plugin"
      FileUtils.mkdir_p(dir / "lib")
      manifest = p2_manifest_json(
        id: "bench-plugin",
        version: "1.0.0",
        actions: ["work"],
        capabilities: ["echo_driver.ping"],
        features: ["multi-file-v1"]
      )
      File.write(dir / "manifest.json", manifest.to_json, encoding: "UTF-8")
      File.write(dir / "lib" / "helper.rb", <<-RUBY, encoding: "UTF-8") # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        module BenchHelper
          def self.double(n)
            n.to_i * 2
          end
        end
      RUBY
      File.write(dir / "plugin.rb", <<-RUBY, encoding: "UTF-8") # ameba:disable Style/HeredocEscape, Style/HeredocIndent
        require_relative "lib/helper"
        on_action "work" do |payload|
          echoed = capability("echo_driver.ping", {"n" => payload["n"]})
          {"doubled" => BenchHelper.double(echoed["n"])}
        end
      RUBY

      runner = ::Sebas::Plugins::Runner.new(interp)
      runner.capability_handler = ->(_plugin : ::Sebas::Plugins::LoadedPlugin, _cap : String, params : JSON::Any, _replay : String?) do
        sleep 5.milliseconds
        params
      end

      loaded = ::Sebas::Plugins::LoadedPlugin.new(dir, ::Sebas::Plugins::Manifest.parse(manifest.to_json))
      req = ::Sebas::Plugins::Protocol::Request.new(
        request_id: "m-1",
        plugin_id: loaded.id,
        action: "work",
        context: JSON.parse("{}"),
        payload: JSON.parse(%({"n": 21})),
        config: JSON.parse("{}"),
        idempotency_key: nil
      )
      outcome = runner.call(loaded, req)
      outcome.ok.should be_true
      outcome.value.try(&.[]("doubled").as_i).should eq(42)

      metrics = outcome.metrics || fail("expected CallMetrics")
      metrics.lib_file_count.should eq(1)
      metrics.program_bytes.should be > 0
      metrics.capability_calls.should eq(1)
      metrics.capability_rtt_ms.should be >= 4.0
      metrics.total_ms.should be >= metrics.capability_rtt_ms
      metrics.compose_ms.should be >= 0.0
      metrics.spawn_ms.should be >= 0.0
      metrics.startup_and_load_ms.should be >= 0.0
      metrics.handler_ms.should be >= 0.0
      metrics.teardown_ms.should be >= 0.0

      # 跑完整基线对照 benchmark
      bench = ::Sebas::Plugins::PluginBenchmark.new(runner)
      report = bench.measure(loaded, "work", payload: JSON.parse(%({"n": 5})), iterations: 3, warmup: 1)
      report.plugin_id.should eq("bench-plugin")
      report.iterations.should eq(3)
      report.succeeded.should eq(3)
      report.failed.should eq(0)
      report.lib_file_count.should eq(1)
      report.capability_calls_per_run.should eq(1.0)
      report.total.mean_ms.should be > 0.0
      report.baseline_startup.mean_ms.should be > 0.0
      report.startup_and_load.mean_ms.should be > 0.0
      report.capability_rtt.mean_ms.should be >= 4.0
      report.script_and_lib_load_delta_ms.should be >= 0.0
      # JSON 序列化往返成立
      parsed = JSON.parse(report.to_json)
      parsed["shares"]["capability_rtt_pct"].as_f.should be >= 0.0
    end
  end
end
