# spec-external-ok: 工具面投影共享原语用例，纯内存配置与本地 Face，不访问外部服务
require "spec"
require "json"
require "../../src/tools/view_projection"
require "../../src/tools/face"
require "../../src/platform/config/schema"
require "../../src/channels/registry"

private def view_projection_config(yaml : String) : Sebas::Platform::Config::Config
  Sebas::Platform::Config::Config.from_yaml(yaml)
end

module Sebas
  describe "工具面投影共享原语 Tools::ViewProjection（M12.9-WP1 #1164）" do
    it "allow 归一化：* 与空数组/精确名单口径稳定" do
      star = Tools::ViewProjection.allow_payload(["*"])
      star["raw"].as_a.map(&.as_s).should eq(["*"])
      star["normalized"].as_s.should eq("*")

      empty = Tools::ViewProjection.allow_payload([] of String)
      empty["raw"].as_a.should be_empty
      empty["normalized"].as_a.should be_empty

      exact = Tools::ViewProjection.allow_payload(["session.read", "memory.search"])
      exact["raw"].as_a.map(&.as_s).should eq(["session.read", "memory.search"])
      exact["normalized"].as_a.map(&.as_s).should eq(["session.read", "memory.search"])
    end

    it "来源词与副作用词映射闭集稳定" do
      Tools::ViewProjection.contract_source(Tools::Face::SOURCE_BASE).should eq("builtin")
      Tools::ViewProjection.contract_source(Tools::Face::SOURCE_SKILLS).should eq("skills")
      Tools::ViewProjection.contract_source(Tools::Face::SOURCE_COLLABORATION).should eq("assembly")
      Tools::ViewProjection.contract_source(Tools::Face::SOURCE_COMMAND).should eq("assembly")
      Tools::ViewProjection.contract_source(Tools::Face::SOURCE_WEB).should eq("web")
      Tools::ViewProjection.contract_source(Tools::Face::SOURCE_FORK).should eq("dialog_fork")
      Tools::ViewProjection.contract_source(Tools::Face::SOURCE_PLUGIN).should eq("plugin")
      Tools::ViewProjection.contract_source(Tools::Face::SOURCE_CONFIG).should eq("builtin")

      Tools::ViewProjection.wire_side_effect(Tools::SideEffect::ReadOnly).should eq("read_only")
      Tools::ViewProjection.wire_side_effect(Tools::SideEffect::FileWrite).should eq("file_write")
      Tools::ViewProjection.wire_side_effect(Tools::SideEffect::NetWrite).should eq("net_write")
      Tools::ViewProjection.wire_side_effect(Tools::SideEffect::Irreversible).should eq("irreversible")
      Tools::ViewProjection.wire_side_effect(nil).should eq("read_only")
    end

    it "tools_payload / excluded_payload 与 Face 生效面/排除原因同源" do
      config = view_projection_config("agents:\n  main:\n    model: test\n    tools:\n      allow: [session.read]\n")
      full = Tools::Face.build_with_allow(Channels::Registry.new, nil, ["*"], false, config: config)
      effective = Tools::Face.build_with_allow(Channels::Registry.new, nil, ["session.read"], false, config: config)

      tools = Tools::ViewProjection.tools_payload(effective, full)
      included = tools.select(&.["included"].as_bool).map(&.["name"].as_s)
      included.should eq(effective.names.sort)
      included.should eq(["session.read"])
      included.each do |name|
        entry = tools.find { |item| item["name"].as_s == name } || raise "missing #{name}"
        entry["excluded_by"]?.should be_nil
        %w[builtin skills assembly web dialog_fork plugin].should contain(entry["source"].as_s)
        %w[read_only file_write net_write irreversible].should contain(entry["side_effect"].as_s)
        %w[low medium high].should contain(entry["risk"].as_s)
      end

      excluded = Tools::ViewProjection.excluded_payload(effective)
      excluded.should_not be_empty
      excluded.each do |item|
        Tools::Face::REASONS.should contain(item["reason"].as_s)
        %w[builtin skills assembly web dialog_fork plugin].should contain(item["source"].as_s)
      end
      allow_excluded = tools.select { |item| item["excluded_by"]?.try(&.as_s) == "tools.allow" }
      allow_excluded.should_not be_empty
      allow_excluded.each(&.["included"].as_bool.should(be_false))
    end
  end
end
