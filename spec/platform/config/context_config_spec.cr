require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/reload"
require "../../../src/platform/config/agent_manifest_parser"
require "../../../src/agents/context/settings"
require "../../../src/plugins/context_extensions"
require "../../../src/plugins/context_contract"
require "../../../src/plugins/package"
require "../../../src/plugins/service"

# M12.7-WP1 #1154（契约 §5 / §11 E2–E3）：context 配置 schema/loader、全局 +
# per-agent 继承、插件选择 fail-closed（未知/未启用/未声明 provides/能力未批准/
# 冲突选择）、安装/启用不静默替换 builtin、热更新原子保旧、卸载被引用拒绝。

module ContextConfigSpec
  def self.with_tmp(& : Path -> Nil) : Nil
    tmp = Path[Dir.tempdir, "sebas-context-config-spec-#{Random::Secure.hex(4)}"]
    FileUtils.mkdir_p(tmp)
    begin
      yield tmp
    ensure
      FileUtils.rm_rf(tmp)
    end
  end

  def self.make_dev_plugin(root : Path, id : String,
                           provides : Array(String),
                           capabilities : Array(String) = [] of String,
                           hooks : Array(String) = [] of String,
                           version : String = "1.0.0") : Path
    dir = root / "plugins" / id
    FileUtils.mkdir_p(dir)
    manifest = {
      "schema_version" => 1,
      "id"             => id,
      "version"        => version,
      "api_version"    => "1",
      "entrypoint"     => "plugin.rb",
      "provides"       => provides,
      "capabilities"   => capabilities,
      "hooks"          => hooks,
    }
    File.write(dir / "manifest.json", manifest.to_json, encoding: "UTF-8")
    File.write(dir / "plugin.rb", "puts 'ok'\n", encoding: "UTF-8")
    dir
  end

  def self.make_package(tmp : Path, id : String,
                        provides : Array(String),
                        capabilities : Array(String) = [] of String,
                        hooks : Array(String) = [] of String,
                        version : String = "1.0.0") : Path
    dir = tmp / "src-#{id}-#{version}"
    FileUtils.mkdir_p(dir)
    manifest = {
      "schema_version" => 1,
      "id"             => id,
      "version"        => version,
      "api_version"    => "1",
      "entrypoint"     => "plugin.rb",
      "provides"       => provides,
      "capabilities"   => capabilities,
      "hooks"          => hooks,
    }
    File.write(dir / "manifest.json", manifest.to_json, encoding: "UTF-8")
    File.write(dir / "plugin.rb", "puts 'ok'\n", encoding: "UTF-8")
    pkg = tmp / "#{id}-#{version}.sebas-plugin"
    Sebas::Plugins::Package.pack(dir, pkg)
    pkg
  end

  def self.base_agents : String
    "agents:\n  main:\n    model: fake/chat\n"
  end

  def self.dev_yaml(context_block : String, extra = "") : String
    "plugins:\n  dir: plugins\n#{extra}#{context_block}#{base_agents}"
  end
end

describe "context 配置链与插件选择（M12.7-WP1 #1154 E2–E3）" do
  it "E2 无 context 块保持旧配置默认 builtin/builtin/fail_closed/0；全局+per-agent 逐字段继承" do
    legacy = ContextConfigSpec.base_agents
    config = Sebas::Platform::Config::Loader.from_content(legacy)
    config.context.should be_nil
    config.agents["main"].context.should be_nil
    default = Sebas::Agents::Context::Settings.resolve(config, "main")
    default.builder.should eq("builtin")
    default.compactor.should eq("builtin")
    default.on_error.should eq("fail_closed")
    default.budget_tokens.should eq(0)
    default.builtin_builder?.should be_true
    default.builtin_compactor?.should be_true
    default.fallback_to_builtin?.should be_false
    default.plugin_ids.should be_empty

    ContextConfigSpec.with_tmp do |tmp|
      ContextConfigSpec.make_dev_plugin(tmp, "ctx-builder", ["context.builder"], ["context.retrieval"])
      ContextConfigSpec.make_dev_plugin(tmp, "ctx-compactor", ["session.compactor"])
      ContextConfigSpec.make_dev_plugin(tmp, "ctx-both", ["context.builder", "session.compactor"])
      yaml = "plugins:\n  dir: plugins\n" + <<-YAML
        context:
          builder: plugin:ctx-builder
          compactor: plugin:ctx-compactor
          on_error: builtin
          budget_tokens: 4096
        agents:
          main:
            model: fake/chat
          overridden:
            model: fake/chat
            context:
              builder: builtin
              budget_tokens: 0
          partial:
            model: fake/chat
            context:
              compactor: plugin:ctx-both
        YAML
      config2 = Sebas::Platform::Config::Loader.from_content(yaml, config_dir: tmp)
      config2.context.try(&.builder).should eq("plugin:ctx-builder")
      main = Sebas::Agents::Context::Settings.resolve(config2, "main")
      main.builder.should eq("plugin:ctx-builder")
      main.compactor.should eq("plugin:ctx-compactor")
      main.on_error.should eq("builtin")
      main.budget_tokens.should eq(4096)
      main.builder_plugin_id.should eq("ctx-builder")
      main.compactor_plugin_id.should eq("ctx-compactor")
      main.plugin_ids.should eq(["ctx-builder", "ctx-compactor"])
      main.fallback_to_builtin?.should be_true

      overridden = Sebas::Agents::Context::Settings.resolve(config2, "overridden")
      overridden.builder.should eq("builtin")
      overridden.compactor.should eq("plugin:ctx-compactor")
      overridden.on_error.should eq("builtin")
      overridden.budget_tokens.should eq(0)
      overridden.builtin_builder?.should be_true

      partial = Sebas::Agents::Context::Settings.resolve(config2, "partial")
      partial.builder.should eq("plugin:ctx-builder")
      partial.compactor.should eq("plugin:ctx-both")
      partial.budget_tokens.should eq(4096)

      ghost = Sebas::Agents::Context::Settings.resolve(config2, "ghost")
      ghost.builder.should eq("plugin:ctx-builder")
      ghost.compactor.should eq("plugin:ctx-compactor")

      global = Sebas::Agents::Context::Settings.resolve(config2)
      global.builder.should eq("plugin:ctx-builder")
    end
  end

  it "E2 原始 yaml 非法值/未知键/非 mapping/预算类型 fail-closed 且旧配置不变" do
    cases = {
      "top unknown key" => {
        "context:\n  mystery: 1\n#{ContextConfigSpec.base_agents}",
        "context.mystery unknown key",
      },
      "agent unknown key" => {
        "agents:\n  main:\n    model: fake/chat\n    context:\n      mystery: 1\n",
        "agents.main.context.mystery unknown key",
      },
      "top non-mapping" => {
        "context: true\n#{ContextConfigSpec.base_agents}",
        "context must be a mapping",
      },
      "agent non-mapping" => {
        "agents:\n  main:\n    model: fake/chat\n    context: []\n",
        "agents.main.context must be a mapping",
      },
      "builder non-string" => {
        "context:\n  builder: [\"plugin:a\", \"plugin:b\"]\n#{ContextConfigSpec.base_agents}",
        "context.builder must be a string",
      },
      "builder invalid" => {
        "context:\n  builder: custom\n#{ContextConfigSpec.base_agents}",
        "context.builder must be builtin or plugin:<id>",
      },
      "builder bad id" => {
        "context:\n  builder: plugin:Bad_ID\n#{ContextConfigSpec.base_agents}",
        "context.builder must be builtin or plugin:<id>",
      },
      "compactor empty id" => {
        "context:\n  compactor: \"plugin:\"\n#{ContextConfigSpec.base_agents}",
        "context.compactor must be builtin or plugin:<id>",
      },
      "agent on_error invalid" => {
        "agents:\n  main:\n    model: fake/chat\n    context:\n      on_error: silent\n",
        "agents.main.context.on_error must be fail_closed or builtin",
      },
      "budget negative" => {
        "context:\n  budget_tokens: -1\n#{ContextConfigSpec.base_agents}",
        "context.budget_tokens must be a non-negative 32-bit integer",
      },
      "budget non-int" => {
        "context:\n  budget_tokens: nope\n#{ContextConfigSpec.base_agents}",
        "context.budget_tokens must be a non-negative 32-bit integer",
      },
      "budget bool" => {
        "context:\n  budget_tokens: true\n#{ContextConfigSpec.base_agents}",
        "context.budget_tokens must be a non-negative 32-bit integer",
      },
      "budget overflow" => {
        "context:\n  budget_tokens: 999999999999\n#{ContextConfigSpec.base_agents}",
        "context.budget_tokens must be a non-negative 32-bit integer",
      },
    }
    cases.each do |_label, (yaml, expected)|
      err = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(yaml)
      end
      err.errors.join("\n").should contain(expected)
    end

    # null context 保持无块语义，不误拒旧配置。
    null_ctx = Sebas::Platform::Config::Loader.from_content("context:\n#{ContextConfigSpec.base_agents}")
    Sebas::Agents::Context::Settings.resolve(null_ctx, "main").builder.should eq("builtin")
  end

  it "E2/E3 开发目录插件选择：未声明 provides/未知/冲突/坏目录 fail-closed，合法选择生效" do
    ContextConfigSpec.with_tmp do |tmp|
      ContextConfigSpec.make_dev_plugin(tmp, "ctx-builder", ["context.builder"], ["context.retrieval"])
      ContextConfigSpec.make_dev_plugin(tmp, "ctx-compactor", ["session.compactor"])
      ContextConfigSpec.make_dev_plugin(tmp, "plain", ["memory.backend"])
      ContextConfigSpec.make_dev_plugin(tmp, "hooky-ctx", ["context.builder"], hooks: ["llm.request.before"])
      ContextConfigSpec.make_dev_plugin(tmp, "observe-compactor", ["session.compactor"], hooks: ["session.compact.before", "session.compact.after"])

      valid = ContextConfigSpec.dev_yaml("context:\n  builder: plugin:ctx-builder\n  compactor: plugin:ctx-compactor\n")
      config = Sebas::Platform::Config::Loader.from_content(valid, config_dir: tmp)
      Sebas::Agents::Context::Settings.resolve(config, "main").builder.should eq("plugin:ctx-builder")

      unknown = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(
          ContextConfigSpec.dev_yaml("context:\n  builder: plugin:ghost\n"), config_dir: tmp)
      end
      unknown.errors.join("\n").should contain("context.builder: unknown_plugin")
      unknown.errors.join("\n").should contain("unknown plugin 'ghost'")

      undeclared = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(
          ContextConfigSpec.dev_yaml("context:\n  builder: plugin:plain\n"), config_dir: tmp)
      end
      undeclared.errors.join("\n").should contain("context.builder: undeclared_provide")
      undeclared.errors.join("\n").should contain("does not declare provides 'context.builder'")

      wrong_slot = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(
          ContextConfigSpec.dev_yaml("context:\n  compactor: plugin:ctx-builder\n"), config_dir: tmp)
      end
      wrong_slot.errors.join("\n").should contain("does not declare provides 'session.compactor'")

      conflict = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(
          ContextConfigSpec.dev_yaml("context:\n  builder: plugin:hooky-ctx\n"), config_dir: tmp)
      end
      conflict.errors.join("\n").should contain("context.builder: conflicting_selection")
      conflict.errors.join("\n").should contain("llm.request.before")

      # session.compact.* 保持 observe；同插件作为 compactor 不触 builder 双路径冲突。
      observe_config = Sebas::Platform::Config::Loader.from_content(
        ContextConfigSpec.dev_yaml("context:\n  builder: plugin:ctx-builder\n  compactor: plugin:observe-compactor\n"), config_dir: tmp)
      Sebas::Agents::Context::Settings.resolve(observe_config, "main").compactor.should eq("plugin:observe-compactor")

      missing_dir = expect_raises(Sebas::Platform::Config::ValidationError) do
        yaml = "plugins:\n  dir: missing-plugins\ncontext:\n  builder: plugin:ctx-builder\n#{ContextConfigSpec.base_agents}"
        Sebas::Platform::Config::Loader.from_content(yaml, config_dir: tmp)
      end
      missing_dir.errors.join("\n").should contain("unknown_plugin")

      # 坏 manifest 的插件不能被选（fail-closed，不静默跳过或回落 builtin）。
      bad_dir = tmp / "plugins" / "broken"
      FileUtils.mkdir_p(bad_dir)
      File.write(bad_dir / "manifest.json", "{\"schema_version\":1,\"id\":\"broken\"", encoding: "UTF-8")
      broken = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(
          ContextConfigSpec.dev_yaml("context:\n  builder: plugin:broken\n"), config_dir: tmp)
      end
      broken.errors.join("\n").should contain("context.builder: unknown_plugin")
    end
  end

  it "E2/E3 安装态插件：未启用/能力未批准/未声明 provides 拒绝，启用+批准后可选" do
    ContextConfigSpec.with_tmp do |tmp|
      data = tmp / "data"
      service = Sebas::Plugins::PluginService.new(data)
      pkg = ContextConfigSpec.make_package(tmp, "ctx-pkg", ["context.builder"], ["context.retrieval"])
      service.install(pkg.to_s)
      yaml = "gateway:\n  data_dir: data\ncontext:\n  builder: plugin:ctx-pkg\n#{ContextConfigSpec.base_agents}"

      disabled = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(yaml, config_dir: tmp)
      end
      disabled.errors.join("\n").should contain("context.builder: plugin_disabled")
      disabled.errors.join("\n").should contain("is not enabled")

      service.enable("ctx-pkg")
      enabled_config = Sebas::Platform::Config::Loader.from_content(yaml, config_dir: tmp)
      Sebas::Agents::Context::Settings.resolve(enabled_config, "main").builder.should eq("plugin:ctx-pkg")

      # capability 未批准（篡改 registry 已授权集，模拟新增能力待再次显式批准）→ 拒绝。
      reg_path = data / "plugins" / "registry.json"
      reg = JSON.parse(File.read(reg_path, encoding: "UTF-8"))
      reg["ctx-pkg"].as_h["approved_capabilities"] = JSON::Any.new([] of JSON::Any)
      File.write(reg_path, reg.to_json, encoding: "UTF-8")
      unapproved = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(yaml, config_dir: tmp)
      end
      unapproved.errors.join("\n").should contain("context.builder: unapproved_capability")
      unapproved.errors.join("\n").should contain("context.retrieval")

      service.approve_capabilities("ctx-pkg", ["context.retrieval"])
      Sebas::Platform::Config::Loader.from_content(yaml, config_dir: tmp)

      plain_pkg = ContextConfigSpec.make_package(tmp, "plain-pkg", ["memory.backend"])
      service.install(plain_pkg.to_s)
      service.enable("plain-pkg")
      wrong = expect_raises(Sebas::Platform::Config::ValidationError) do
        yaml2 = "gateway:\n  data_dir: data\ncontext:\n  builder: plugin:plain-pkg\n#{ContextConfigSpec.base_agents}"
        Sebas::Platform::Config::Loader.from_content(yaml2, config_dir: tmp)
      end
      wrong.errors.join("\n").should contain("context.builder: undeclared_provide")
      wrong.errors.join("\n").should contain("does not declare provides 'context.builder'")

      service.disable("ctx-pkg")
      disabled_again = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(yaml, config_dir: tmp)
      end
      disabled_again.errors.join("\n").should contain("plugin_disabled")
    end
  end

  it "E2/E3 安装/启用插件不静默替换 builtin；唯一 active 且卸载被引用 fail-closed" do
    ContextConfigSpec.with_tmp do |tmp|
      data = tmp / "data"
      service = Sebas::Plugins::PluginService.new(data)
      pkg = ContextConfigSpec.make_package(tmp, "ctx-pkg", ["context.builder"], ["context.retrieval"])
      service.install(pkg.to_s)
      service.enable("ctx-pkg")

      no_context = "gateway:\n  data_dir: data\n#{ContextConfigSpec.base_agents}"
      resolved = Sebas::Agents::Context::Settings.resolve(
        Sebas::Platform::Config::Loader.from_content(no_context, config_dir: tmp), "main")
      resolved.builder.should eq("builtin")
      resolved.compactor.should eq("builtin")

      explicit_builtin = "gateway:\n  data_dir: data\ncontext:\n  builder: builtin\n#{ContextConfigSpec.base_agents}"
      resolved2 = Sebas::Agents::Context::Settings.resolve(
        Sebas::Platform::Config::Loader.from_content(explicit_builtin, config_dir: tmp), "main")
      resolved2.builder.should eq("builtin")

      # 卸载守卫：配置引用 plugin:ctx-pkg 时先 disable 后 uninstall 仍 fail-closed 并列出引用。
      config_root = tmp / "config-root"
      FileUtils.mkdir_p(config_root)
      File.write(config_root / "config.yaml", "context:\n  builder: plugin:ctx-pkg\n", encoding: "UTF-8")
      service.references("ctx-pkg", config_root).should_not be_empty
      service.disable("ctx-pkg")
      err = expect_raises(Sebas::Plugins::InstallError) do
        service.uninstall("ctx-pkg", config_root: config_root)
      end
      err.message.to_s.should contain("referenced by")
      err.message.to_s.should contain("plugin:ctx-pkg")
      service.installer.registry.has_key?("ctx-pkg").should be_true

      File.write(config_root / "config.yaml", "context:\n  builder: builtin\n", encoding: "UTF-8")
      service.uninstall("ctx-pkg", config_root: config_root)
      service.installer.registry.has_key?("ctx-pkg").should be_false
    end
  end

  it "E2 热更新原子切换：合法切换生效，非法/未知/冲突选择拒绝并保留旧配置快照" do
    ContextConfigSpec.with_tmp do |tmp|
      ContextConfigSpec.make_dev_plugin(tmp, "ctx-builder", ["context.builder"], ["context.retrieval"])
      ContextConfigSpec.make_dev_plugin(tmp, "hooky-ctx", ["context.builder"], hooks: ["llm.request.before"])
      path = tmp / "config.yaml"
      previous = Sebas::Platform::Config::CURRENT.get
      begin
        base = <<-YAML
          plugins:
            dir: plugins
          context:
            builder: builtin
            on_error: fail_closed
            budget_tokens: 512
          agents:
            main:
              model: fake/chat
          YAML
        File.write(path, base, encoding: "UTF-8")
        manager = Sebas::Platform::Config::ReloadManager.new(path.to_s) do |_config|
          Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
        end
        manager.reload_from_file.accepted.should be_true
        Sebas::Agents::Context::Settings.resolve(Sebas::Platform::Config::CURRENT.get, "main").builder.should eq("builtin")

        switched = base.gsub("builder: builtin", "builder: plugin:ctx-builder")
        manager.reload_from_content(switched).accepted.should be_true
        Sebas::Agents::Context::Settings.resolve(Sebas::Platform::Config::CURRENT.get, "main").builder.should eq("plugin:ctx-builder")

        unknown = switched.gsub("plugin:ctx-builder", "plugin:ghost")
        rejected = manager.reload_from_content(unknown)
        rejected.accepted.should be_false
        rejected.errors.join("\n").should contain("unknown_plugin")
        old = Sebas::Agents::Context::Settings.resolve(Sebas::Platform::Config::CURRENT.get, "main")
        old.builder.should eq("plugin:ctx-builder")
        old.budget_tokens.should eq(512)

        conflict = switched.gsub("plugin:ctx-builder", "plugin:hooky-ctx")
        rejected2 = manager.reload_from_content(conflict)
        rejected2.accepted.should be_false
        rejected2.errors.join("\n").should contain("conflicting_selection")
        Sebas::Agents::Context::Settings.resolve(Sebas::Platform::Config::CURRENT.get, "main")
          .builder.should eq("plugin:ctx-builder")

        bad_raw = switched.gsub("on_error: fail_closed", "on_error: silent")
        rejected3 = manager.reload_from_content(bad_raw)
        rejected3.accepted.should be_false
        rejected3.errors.join("\n").should contain("on_error")
        Sebas::Platform::Config::CURRENT.get.context.try(&.builder).should eq("plugin:ctx-builder")

        # 插件状态在运行期失效（manifest 缺失/插件禁用）时重载同样 fail-closed 且保留旧快照。
        File.delete(tmp / "plugins" / "ctx-builder" / "manifest.json")
        stale = manager.reload_from_content(switched)
        stale.accepted.should be_false
        stale.errors.join("\n").should contain("unknown_plugin")
        Sebas::Agents::Context::Settings.resolve(Sebas::Platform::Config::CURRENT.get, "main")
          .builder.should eq("plugin:ctx-builder")
        ContextConfigSpec.make_dev_plugin(tmp, "ctx-builder", ["context.builder"], ["context.retrieval"])

        back = switched.gsub("plugin:ctx-builder", "builtin")
        manager.reload_from_content(back).accepted.should be_true
        Sebas::Agents::Context::Settings.resolve(Sebas::Platform::Config::CURRENT.get, "main").builder.should eq("builtin")
      ensure
        Sebas::Platform::Config::CURRENT.set(previous)
      end
    end
  end

  it "E2 AMF/agents.d per-agent context 映射与选择校验" do
    ContextConfigSpec.with_tmp do |tmp|
      ContextConfigSpec.make_dev_plugin(tmp, "ctx-builder", ["context.builder"])
      manifest = Sebas::Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/writer.yml")
        amf: v1
        id: writer
        model: fake/chat
        context:
          builder: plugin:ctx-builder
          compactor: builtin
          on_error: builtin
          budget_tokens: 2048
        YAML
      config = manifest.config.should_not be_nil
      ctx = config.as(Sebas::Platform::Config::AgentConfig).context
      ctx.try(&.builder).should eq("plugin:ctx-builder")
      ctx.try(&.compactor).should eq("builtin")
      ctx.try(&.on_error).should eq("builtin")
      ctx.try(&.budget_tokens).should eq(2048)

      error = expect_raises(Sebas::Platform::Config::AgentManifestError) do
        Sebas::Platform::Config::AgentManifestParser.parse(<<-YAML, source: "agents.d/broken.yml")
          amf: v1
          id: broken
          model: fake/chat
          context:
            builder: not-a-selection
            budget_tokens: -5
            mystery: 1
          YAML
      end
      message = error.message.to_s
      message.should contain("#broken.context.builder")
      message.should contain("#broken.context.budget_tokens")
      message.should contain("#broken.context.mystery: unknown field")

      # 配置目录 agents.d 条目进入装载链，插件选择同样经过 Loader 校验。
      FileUtils.mkdir_p(tmp / "agents.d")
      File.write(tmp / "agents.d" / "writer.yml", <<-YAML, encoding: "UTF-8")
        amf: v1
        id: writer
        model: fake/chat
        context:
          builder: plugin:ctx-builder
          budget_tokens: 1024
        YAML
      yaml = "plugins:\n  dir: plugins\nagents:\n  main:\n    model: fake/chat\n"
      config2 = Sebas::Platform::Config::Loader.from_content(yaml, config_dir: tmp)
      writer = Sebas::Agents::Context::Settings.resolve(config2, "writer")
      writer.builder.should eq("plugin:ctx-builder")
      writer.budget_tokens.should eq(1024)
      writer.on_error.should eq("fail_closed")

      File.write(tmp / "agents.d" / "writer.yml", <<-YAML, encoding: "UTF-8")
        amf: v1
        id: writer
        model: fake/chat
        context:
          builder: plugin:ghost
        YAML
      bad = expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(yaml, config_dir: tmp)
      end
      bad.errors.join("\n").should contain("#writer.context.builder: unknown_plugin")
    end
  end
end
