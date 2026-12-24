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
        templates: [catalog_template("file:///logs/{name}.txt")],
        scope: ->(_uri : String) { true })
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
      catalog = Mcp::Client::Catalog.new("docs", resources: [catalog_resource("file:///big.txt")],
        scope: ->(_uri : String) { true }, max_bytes: 8)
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
      catalog = Mcp::Client::Catalog.new("docs", resources: [catalog_resource("file:///readme.md")],
        scope: ->(_uri : String) { true })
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

    it "Catalog 缺 scope fail-closed；context_scope 消费 ToolContext；ResourceReadTool 不得忽略 ctx" do
      no_scope = Mcp::Client::Catalog.new("docs",
        resources: [catalog_resource("file:///readme.md")])
      expect_raises(Mcp::Client::Catalog::ScopeDenied) { no_scope.resolve("file:///readme.md") }
      expect_raises(Mcp::Client::Catalog::ScopeDenied) do
        no_scope.read("file:///readme.md") { "body" }
      end

      ctx_catalog = Mcp::Client::Catalog.new("docs",
        resources: [catalog_resource("file:///public.md"), catalog_resource("file:///secret.md")],
        context_scope: ->(uri : String, ctx : Tools::ToolContext) do
          !ctx.session_key.empty? && !uri.includes?("secret")
        end)
      expect_raises(Mcp::Client::Catalog::ScopeDenied) do
        ctx_catalog.resolve("file:///public.md")
      end
      ctx, store = catalog_ctx(Path[Dir.tempdir, "sebas-wp2-catalog-ctx", Random::Secure.hex(4)])
      ctx_catalog.resolve("file:///public.md", ctx).should eq("file:///public.md")
      expect_raises(Mcp::Client::Catalog::ScopeDenied) do
        ctx_catalog.resolve("file:///secret.md", ctx)
      end
      tool = Mcp::Bridge::ResourceReadTool.new(ctx_catalog, ->(_uri : String) { "body" })
      ok = tool.run(JSON.parse(%({"uri":"file:///public.md"})), ctx)
      ok.ok?.should be_true
      ok.output.should contain("body")
      denied = tool.run(JSON.parse(%({"uri":"file:///secret.md"})), ctx)
      denied.ok?.should be_false
      (denied.error || "").should contain("scope")
      store.close
    end

    it "四个通用 resource/prompt 工具经 catalog_provider 读取最新 Catalog" do
      old = Mcp::Client::Catalog.new("docs",
        resources: [catalog_resource("file:///old.md")],
        prompts: [catalog_prompt("old_prompt")],
        scope: ->(_uri : String) { true })
      fresh = Mcp::Client::Catalog.new("docs",
        resources: [catalog_resource("file:///new.md")],
        prompts: [catalog_prompt("new_prompt")],
        scope: ->(_uri : String) { true })
      current = old
      provider = -> { current }
      ctx, store = catalog_ctx(Path[Dir.tempdir, "sebas-wp2-catalog-provider", Random::Secure.hex(4)])
      list_tool = Mcp::Bridge::ResourceListTool.new(old, catalog_provider: provider)
      read_tool = Mcp::Bridge::ResourceReadTool.new(old, ->(uri : String) { "body:#{uri}" },
        catalog_provider: provider)
      prompt_list = Mcp::Bridge::PromptListTool.new(old, catalog_provider: provider)
      prompt_get = Mcp::Bridge::PromptGetTool.new(old, ->(name : String) { "prompt:#{name}" },
        catalog_provider: provider)
      list_tool.run(JSON.parse("{}"), ctx).output.should contain("file:///old.md")
      current = fresh
      list_tool.run(JSON.parse("{}"), ctx).output.should contain("file:///new.md")
      list_tool.run(JSON.parse("{}"), ctx).output.should_not contain("file:///old.md")
      read_tool.run(JSON.parse(%({"uri":"file:///new.md"})), ctx).ok?.should be_true
      read_tool.run(JSON.parse(%({"uri":"file:///old.md"})), ctx).ok?.should be_false
      prompt_list.run(JSON.parse("{}"), ctx).output.should contain("new_prompt")
      prompt_list.run(JSON.parse("{}"), ctx).output.should_not contain("old_prompt")
      prompt_get.run(JSON.parse(%({"name":"new_prompt"})), ctx).ok?.should be_true
      prompt_get.run(JSON.parse(%({"name":"old_prompt"})), ctx).ok?.should be_false
      store.close
    end
  end
end
