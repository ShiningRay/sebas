require "spec"
require "file_utils"
require "../../src/platform/store/store"
require "../../src/tools/registry"
require "../../src/mcp/protocol/types"
require "../../src/mcp/client/catalog"
require "../../src/mcp/bridge/resource_tools"
require "../../src/mcp/bridge/prompt_tools"

def catalog_resource(uri : String, name : String = "res") : ::Sebas::Mcp::Protocol::Types::Resource
  ::Sebas::Mcp::Protocol::Types::Resource.new(uri, name, "text/plain")
end

def catalog_template(template : String, name : String = "tpl") : ::Sebas::Mcp::Protocol::Types::ResourceTemplate
  ::Sebas::Mcp::Protocol::Types::ResourceTemplate.new(template, name, "text/plain")
end

def catalog_prompt(name : String) : ::Sebas::Mcp::Protocol::Types::Prompt
  ::Sebas::Mcp::Protocol::Types::Prompt.new(name, "远程提示词", ["topic"])
end

def catalog_ctx(dir : Path) : {::Sebas::Tools::ToolContext, ::Sebas::Platform::Store::Store}
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  {::Sebas::Tools::ToolContext.new("agent:main:s:e:p", "internal", "evt", store), store}
end

module Sebas
  describe "MCP Resources 与 Prompts（M8.3-WP7 #468）" do
    it "具体 URI 与模板展开 URI 都可解析" do
      catalog = Mcp::Client::Catalog.new("docs",
        resources: [catalog_resource("file:///readme.md")],
        templates: [catalog_template("file:///logs/{name}.txt")])
      catalog.resolve("file:///readme.md").should eq("file:///readme.md")
      catalog.resolve("file:///logs/2026-12-11.txt").should eq("file:///logs/2026-12-11.txt")
      Mcp::Client::Template.expand("file:///logs/{name}.txt", {"name" => "a"}).should eq("file:///logs/a.txt")
    end

    it "未知 URI 拒绝，模板不匹配也拒绝" do
      catalog = Mcp::Client::Catalog.new("docs", templates: [catalog_template("file:///logs/{name}.txt")])
      expect_raises(Mcp::Client::Catalog::UnknownUri) { catalog.resolve("file:///etc/passwd") }
      expect_raises(Mcp::Client::Catalog::UnknownUri) { catalog.resolve("file:///logs/a/b.txt") }
    end

    it "scope 拒绝：越权 URI 即使存在也不可读" do
      catalog = Mcp::Client::Catalog.new("docs",
        resources: [catalog_resource("file:///secret.md"), catalog_resource("file:///public.md")],
        scope: ->(uri : String) { !uri.includes?("secret") })
      expect_raises(Mcp::Client::Catalog::ScopeDenied) { catalog.resolve("file:///secret.md") }
      catalog.resolve("file:///public.md").should eq("file:///public.md")
    end

    it "读取受字节上限约束：超限拒绝、未超限放行" do
      catalog = Mcp::Client::Catalog.new("docs", resources: [catalog_resource("file:///big.txt")], max_bytes: 8)
      expect_raises(Mcp::Client::Catalog::ByteLimitExceeded) do
        catalog.read("file:///big.txt") { "0123456789" }
      end
      catalog.read("file:///big.txt") { "01234567" }.should eq("01234567")
    end

    it "resource.list 输出清单并标记不可信" do
      catalog = Mcp::Client::Catalog.new("docs",
        resources: [catalog_resource("file:///readme.md", "readme")],
        templates: [catalog_template("file:///logs/{name}.txt", "logs")])
      ctx, store = catalog_ctx(Path.new(Dir.tempdir) / "mcp-catalog-list")
      result = Mcp::Bridge::ResourceListTool.new(catalog).run(JSON.parse("{}"), ctx)
      result.ok?.should be_true
      result.output.should contain("不可信")
      result.output.should contain("file:///readme.md")
      result.output.should contain("file:///logs/{name}.txt")
      store.close
    end

    it "resource.read 成功带不可信标记，未知 URI 报错" do
      catalog = Mcp::Client::Catalog.new("docs", resources: [catalog_resource("file:///readme.md")])
      ctx, store = catalog_ctx(Path.new(Dir.tempdir) / "mcp-catalog-read")
      tool = Mcp::Bridge::ResourceReadTool.new(catalog, ->(_uri : String) { "# 标题" })
      ok = tool.run(JSON.parse(%({"uri":"file:///readme.md"})), ctx)
      ok.ok?.should be_true
      ok.output.should contain("不可信")
      ok.output.should contain("# 标题")

      bad = tool.run(JSON.parse(%({"uri":"file:///nope.md"})), ctx)
      bad.ok?.should be_false
      (bad.error || "").should contain("未知资源 URI")
      store.close
    end

    it "resource.read 缺 uri 参数即拒绝" do
      catalog = Mcp::Client::Catalog.new("docs")
      ctx, store = catalog_ctx(Path.new(Dir.tempdir) / "mcp-catalog-args")
      result = Mcp::Bridge::ResourceReadTool.new(catalog, ->(_uri : String) { "" }).run(JSON.parse("{}"), ctx)
      result.ok?.should be_false
      (result.error || "").should contain("uri")
      store.close
    end

    it "prompt.list 列出名称与参数" do
      catalog = Mcp::Client::Catalog.new("docs", prompts: [catalog_prompt("summarize")])
      ctx, store = catalog_ctx(Path.new(Dir.tempdir) / "mcp-catalog-prompts")
      result = Mcp::Bridge::PromptListTool.new(catalog).run(JSON.parse("{}"), ctx)
      result.ok?.should be_true
      result.output.should contain("summarize")
      result.output.should contain("topic")
      store.close
    end

    it "prompt.get 只返回模板内容、明确不执行；未知 prompt 报错" do
      catalog = Mcp::Client::Catalog.new("docs", prompts: [catalog_prompt("summarize")])
      ctx, store = catalog_ctx(Path.new(Dir.tempdir) / "mcp-catalog-promptget")
      tool = Mcp::Bridge::PromptGetTool.new(catalog, ->(_name : String) { "请总结 {topic}" })
      ok = tool.run(JSON.parse(%({"name":"summarize"})), ctx)
      ok.ok?.should be_true
      ok.output.should contain("不执行")
      ok.output.should contain("不可信")
      ok.output.should contain("请总结 {topic}")

      bad = tool.run(JSON.parse(%({"name":"missing"})), ctx)
      bad.ok?.should be_false
      (bad.error || "").should contain("未知 prompt")
      store.close
    end
  end
end
