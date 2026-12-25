require "spec"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/platform/store/store"

# 工具视图（M9.3-WP2 #715，契约 capability-admin-view.md §3.2）。
#
# 断言落三件事：① 生效面与 turn 期同一装配（allow 裁剪 / 前台档收窄都只差一次
# `Face.build` 调用）；② 差集口径是词表而不是自由文本；③ 两传输同形——`tools.list`
# 在服务层只存在一份，IPC 与 HTTP 都经 `Commands#call`，这里用注入前后对照断言。
private def tools_view_config(yaml : String) : Sebas::Platform::Config::Config
  Sebas::Platform::Config::Config.from_yaml(yaml)
end

private def tools_view(config : Sebas::Platform::Config::Config) : Sebas::Admin::Service::ToolsView
  Sebas::Admin::Service::ToolsView.new(Sebas::Channels::Registry.new, nil, config_provider: -> { config })
end

private def tools_view_params(agent : String) : Hash(String, JSON::Any)
  {"agent" => JSON::Any.new(agent)}
end

private def tools_view_json(result : Sebas::Admin::Service::Result) : JSON::Any
  JSON::Any.new(result.payload || raise "expected payload (status #{result.status}: #{result.error})")
end

private def tools_view_tool(payload : JSON::Any, name : String) : JSON::Any?
  payload["tools"].as_a.find { |item| item["name"].as_s == name }
end

private CONTRACT_SOURCES = %w[builtin skills assembly web dialog_fork plugin]

describe "工具视图 ToolsView（M9.3-WP2 #715）" do
  it "省略 agent 取主 agent，allow 归一为 \"*\"，内置工具标 included" do
    config = tools_view_config("agents:\n  main:\n    model: test\n")
    result = tools_view(config).list({} of String => JSON::Any)

    result.status.should eq(200)
    payload = tools_view_json(result)
    payload["agent"].as_s.should eq("main")
    payload["allow"]["raw"].as_a.map(&.as_s).should eq(["*"])
    payload["allow"]["normalized"].raw.should eq("*")

    tool = tools_view_tool(payload, "session.read") || raise "missing session.read"
    tool["included"].as_bool.should be_true
    tool["source"].as_s.should eq("builtin")
    CONTRACT_SOURCES.should contain(tool["source"].as_s)
    Sebas::Tools::Face::REASONS.should contain(tool["excluded_by"].as_s) if tool["excluded_by"]?
  end

  it "solo 模式省略 agent 取唯一 agent，显式指定其他 id 仍 404" do
    config = tools_view_config("mode: solo\nagents:\n  assistant:\n    model: test\n")
    result = tools_view(config).list({} of String => JSON::Any)
    result.status.should eq(200)
    tools_view_json(result)["agent"].as_s.should eq("assistant")

    missing = tools_view(config).list(tools_view_params("main"))
    missing.status.should eq(404)
  end

  it "allow 白名单只留 session.read：其余工具 included=false 且 excluded_by=tools.allow" do
    config = tools_view_config(
      "agents:\n  main:\n    model: test\n    tools:\n      allow:\n        - session.read\n")
    result = tools_view(config).list({} of String => JSON::Any)

    result.status.should eq(200)
    payload = tools_view_json(result)
    payload["allow"]["raw"].as_a.map(&.as_s).should eq(["session.read"])
    payload["allow"]["normalized"].as_a.map(&.as_s).should eq(["session.read"])

    (tools_view_tool(payload, "session.read") || raise "missing session.read")["included"].as_bool.should be_true

    excluded_tools = payload["tools"].as_a.select { |item| item["excluded_by"]?.try(&.as_s) == "tools.allow" }
    excluded_tools.should_not be_empty
    excluded_tools.each do |item|
      item["included"].as_bool.should be_false
      Sebas::Tools::Face::REASONS.should contain(item["excluded_by"].as_s)
    end
  end

  it "allow=[] 时生效面为空、normalized 为 []，所有工具 included=false" do
    config = tools_view_config(
      "agents:\n  main:\n    model: test\n    tools:\n      allow: []\n")
    result = tools_view(config).list({} of String => JSON::Any)

    result.status.should eq(200)
    payload = tools_view_json(result)
    payload["allow"]["normalized"].as_a.should be_empty
    payload["tools"].as_a.each(&.["included"].as_bool.should(be_false))
    payload["excluded"].as_a.should_not be_empty
    payload["excluded"].as_a.each do |item|
      CONTRACT_SOURCES.should contain(item["source"].as_s)
      Sebas::Tools::Face::REASONS.should contain(item["reason"].as_s)
    end
  end

  it "前台档 agent：白名单外的内置工具记 front_desk_narrowed" do
    config = tools_view_config("agents:\n  reception:\n    model: test\n")
    result = tools_view(config).list(tools_view_params("reception"))

    result.status.should eq(200)
    payload = tools_view_json(result)
    narrowed = payload["tools"].as_a.select { |item| item["excluded_by"]?.try(&.as_s) == "front_desk_narrowed" }
    narrowed.should_not be_empty
    narrowed.each(&.["included"].as_bool.should(be_false))
  end

  it "显式 agent 原样回显，未知 agent 404 not_found" do
    config = tools_view_config("agents:\n  main:\n    model: test\n")
    view = tools_view(config)

    found = view.list(tools_view_params("main"))
    found.status.should eq(200)
    tools_view_json(found)["agent"].as_s.should eq("main")

    missing = view.list(tools_view_params("nobody"))
    missing.status.should eq(404)
    missing.error.to_s.should contain("not_found")
  end

  it "agent 非字符串或空串 400" do
    config = tools_view_config("agents:\n  main:\n    model: test\n")
    view = tools_view(config)

    view.list({"agent" => JSON::Any.new(3_i64)}).status.should eq(400)
    view.list(tools_view_params("  ")).status.should eq(400)
    view.list(tools_view_params("")).status.should eq(400)
  end

  it "side_effect / risk 取生效面工具定义，取值不越词表" do
    config = tools_view_config("agents:\n  main:\n    model: test\n")
    payload = tools_view_json(tools_view(config).list({} of String => JSON::Any))

    payload["tools"].as_a.each do |item|
      %w[read_only file_write net_write irreversible].should contain(item["side_effect"].as_s)
      %w[low medium high].should contain(item["risk"].as_s)
    end
  end

  it "included 集合与 turn 期 Face.build 下发集合逐名一致" do
    config = tools_view_config(
      "agents:\n  main:\n    model: test\n    tools:\n      allow:\n        - session.read\n")
    payload = tools_view_json(tools_view(config).list({} of String => JSON::Any))
    face = Sebas::Tools::Face.build(
      Sebas::Channels::Registry.new, nil, config.agents["main"], false, config: config)

    included = payload["tools"].as_a.select(&.["included"].as_bool).map(&.["name"].as_s)
    included.sort.should eq(face.names.sort)
  end

  it "Commands 未注入 tools_view 时回 501；注入后与视图同形" do
    dir = Path[Dir.tempdir, "sebas-tools-view-spec", Random::Secure.hex(4)]
    Dir.mkdir_p(dir)
    store = Sebas::Platform::Store::Store.new(dir / "sebas.db")
    commands = Sebas::Admin::Service::Commands.new(store, dir)

    (commands.call("tools.list", {} of String => JSON::Any) || raise "tools.list missing").status.should eq(501)

    config = tools_view_config("agents:\n  main:\n    model: test\n")
    view = tools_view(config)
    commands.tools_view = view
    via_command = commands.call("tools.list", {} of String => JSON::Any) || raise "tools.list missing"
    via_view = view.list({} of String => JSON::Any)
    via_command.status.should eq(via_view.status)
    via_command.payload.should eq(via_view.payload)
  end
end
