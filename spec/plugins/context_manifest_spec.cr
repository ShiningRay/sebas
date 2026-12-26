require "spec"
require "../../src/plugins/manifest"
require "../../src/plugins/context_extensions"

def context_manifest_json(**fields) : String
  {"schema_version" => 1}.merge(fields.to_h).to_json
end

describe "context manifest provides 与选择校验（M12.7-WP1 #1154 E1–E3）" do
  it "provides 识别 context.builder / session.compactor 及 capability 声明" do
    manifest = Sebas::Plugins::Manifest.parse(context_manifest_json(
      id: "ctx-demo", version: "1.0.0", api_version: "1",
      provides: ["context.builder", "session.compactor"],
      capabilities: ["context.retrieval"],
    ))
    manifest.declares_provide?("context.builder").should be_true
    manifest.declares_provide?("session.compactor").should be_true
    manifest.declares_provide?("memory.backend").should be_false
    manifest.provides_context_builder?.should be_true
    manifest.provides_session_compactor?.should be_true
    manifest.capabilities_list.should eq(["context.retrieval"])
    Sebas::Plugins::RECOGNIZED_PROVIDES.should contain("context.builder")
    Sebas::Plugins::RECOGNIZED_PROVIDES.should contain("session.compactor")

    plain = Sebas::Plugins::Manifest.parse(context_manifest_json(
      id: "plain", version: "1.0.0", api_version: "1",
      provides: ["memory.backend"],
    ))
    plain.provides_context_builder?.should be_false
    plain.provides_session_compactor?.should be_false
  end

  it "Catalog/resolve_selection 错误码：unknown/disabled/undeclared/unapproved/conflict/state/catalog" do
    manifest = Sebas::Plugins::Manifest.parse(context_manifest_json(
      id: "ctx-demo", version: "1.0.0", api_version: "1",
      provides: ["context.builder"],
      capabilities: ["context.retrieval"],
    ))
    ok_state = Sebas::Plugins::ContextExtensions::PluginState.new(
      "ctx-demo", true, "1.0.0", manifest, ["context.retrieval"], "registry")
    catalog = Sebas::Plugins::ContextExtensions::Catalog.new({"ctx-demo" => ok_state})
    selection = Sebas::Plugins::ContextExtensions.resolve_selection(catalog, "builder", "plugin:ctx-demo")
    selection.try(&.id).should eq("ctx-demo")
    selection.try(&.version).should eq("1.0.0")
    Sebas::Plugins::ContextExtensions.resolve_selection(catalog, "builder", "builtin").should be_nil

    unknown = expect_raises(Sebas::Plugins::ContextExtensions::SelectionError) do
      Sebas::Plugins::ContextExtensions.resolve_selection(catalog, "builder", "plugin:ghost")
    end
    unknown.code.should eq("unknown_plugin")
    unknown.message.to_s.should contain("unknown plugin 'ghost'")

    syntax = expect_raises(Sebas::Plugins::ContextExtensions::SelectionError) do
      Sebas::Plugins::ContextExtensions.resolve_selection(catalog, "builder", "plugin:Bad_ID")
    end
    syntax.code.should eq("invalid_selection")

    disabled_state = Sebas::Plugins::ContextExtensions::PluginState.new(
      "ctx-demo", false, nil, nil, [] of String, "registry")
    disabled_catalog = Sebas::Plugins::ContextExtensions::Catalog.new({"ctx-demo" => disabled_state})
    disabled = expect_raises(Sebas::Plugins::ContextExtensions::SelectionError) do
      Sebas::Plugins::ContextExtensions.resolve_selection(disabled_catalog, "builder", "plugin:ctx-demo")
    end
    disabled.code.should eq("plugin_disabled")
    disabled.message.to_s.should contain("not enabled")

    provide = expect_raises(Sebas::Plugins::ContextExtensions::SelectionError) do
      Sebas::Plugins::ContextExtensions.resolve_selection(catalog, "compactor", "plugin:ctx-demo")
    end
    provide.code.should eq("undeclared_provide")
    provide.message.to_s.should contain("session.compactor")

    unapproved_state = Sebas::Plugins::ContextExtensions::PluginState.new(
      "ctx-demo", true, "1.0.0", manifest, [] of String, "registry")
    unapproved_catalog = Sebas::Plugins::ContextExtensions::Catalog.new({"ctx-demo" => unapproved_state})
    unapproved = expect_raises(Sebas::Plugins::ContextExtensions::SelectionError) do
      Sebas::Plugins::ContextExtensions.resolve_selection(unapproved_catalog, "builder", "plugin:ctx-demo")
    end
    unapproved.code.should eq("unapproved_capability")
    unapproved.message.to_s.should contain("context.retrieval")

    state_error = Sebas::Plugins::ContextExtensions::PluginState.new(
      "ctx-demo", true, "1.0.0", manifest, ["context.retrieval"], "registry", "manifest missing")
    error_catalog = Sebas::Plugins::ContextExtensions::Catalog.new({"ctx-demo" => state_error})
    invalid_state = expect_raises(Sebas::Plugins::ContextExtensions::SelectionError) do
      Sebas::Plugins::ContextExtensions.resolve_selection(error_catalog, "builder", "plugin:ctx-demo")
    end
    invalid_state.code.should eq("plugin_state_error")

    corrupt_catalog = Sebas::Plugins::ContextExtensions::Catalog.new({} of String => Sebas::Plugins::ContextExtensions::PluginState, "registry corrupted")
    corrupt = expect_raises(Sebas::Plugins::ContextExtensions::SelectionError) do
      Sebas::Plugins::ContextExtensions.resolve_selection(corrupt_catalog, "builder", "plugin:ctx-demo")
    end
    corrupt.code.should eq("plugin_catalog_error")

    hooky_manifest = Sebas::Plugins::Manifest.parse(context_manifest_json(
      id: "hooky-ctx", version: "1.0.0", api_version: "1",
      provides: ["context.builder", "session.compactor"],
      hooks: ["llm.request.before"],
    ))
    hooky_state = Sebas::Plugins::ContextExtensions::PluginState.new(
      "hooky-ctx", true, "1.0.0", hooky_manifest, [] of String, "registry")
    hooky_catalog = Sebas::Plugins::ContextExtensions::Catalog.new({"hooky-ctx" => hooky_state})
    conflict = expect_raises(Sebas::Plugins::ContextExtensions::SelectionError) do
      Sebas::Plugins::ContextExtensions.resolve_selection(hooky_catalog, "builder", "plugin:hooky-ctx")
    end
    conflict.code.should eq("conflicting_selection")
    conflict.message.to_s.should contain("llm.request.before")
    # 同一插件作为 compactor 不触 builder 双路径冲突（session.compact.* 保持 observe）。
    Sebas::Plugins::ContextExtensions.resolve_selection(hooky_catalog, "compactor", "plugin:hooky-ctx")
      .try(&.id).should eq("hooky-ctx")
  end
end
