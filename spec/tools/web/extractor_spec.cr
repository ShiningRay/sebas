require "spec"
require "../../../src/tools/web/extractor"

# 正文提取用例（M7.6-WP2 #482；契约 web-search-fetch.md §9.2）。
#
# 全部离线可跑：fixture 是磁盘上的 HTML，提取器不联网。断言用「应包含」
# 与「不应包含」两种方向——只断言包含，剔除规则漏掉也不会被发现。
require "../../fixtures/web/loader"

describe Sebas::Tools::Web::Extractor do
  it "优先取 article 正文，剔除导航、页脚、脚本与样式" do
    result = Sebas::Tools::Web::Extractor.extract_html(web_fixture("article.html"))

    result.title.should eq("文章标题示例")
    result.text.should contain("第一段正文")
    result.text.should contain("第二段正文")
    result.text.should contain("列表项一")
    result.text.should contain("引用内容")
    result.text.should_not contain("导航一")
    result.text.should_not contain("侧栏推荐")
    result.text.should_not contain("版权所有")
    result.text.should_not contain("should be dropped")
    result.text.should_not contain("color: red")
  end

  it "保留代码块原文（缩进与换行不被压平）" do
    text = Sebas::Tools::Web::Extractor.extract_html(web_fixture("article.html")).text

    text.should contain("func main() {\n    println(\"hi\")\n}")
  end

  it "隐藏节点四种写法都不进正文，颜色不影响可见性" do
    text = Sebas::Tools::Web::Extractor.extract_html(web_fixture("hidden.html")).text

    text.should contain("可见正文")
    text.should contain("颜色不影响可见性")
    text.should_not contain("hidden 属性")
    text.should_not contain("aria 隐藏")
    text.should_not contain("display none")
    text.should_not contain("visibility hidden")
  end

  it "空壳页面提取为空并提示疑似需要 JS" do
    result = Sebas::Tools::Web::Extractor.extract_html(web_fixture("js-shell.html"))

    result.empty?.should be_true
    result.js_suspected.should be_true
  end

  it "短页面即使有正文也不误报 js_required" do
    result = Sebas::Tools::Web::Extractor.extract_html("<html><body><p>短</p></body></html>")

    result.text.should eq("短")
    result.js_suspected.should be_false
  end

  it "标题先取 title 再退 h1" do
    with_title = Sebas::Tools::Web::Extractor.extract_html("<html><head><title>T</title></head><body><p>x</p></body></html>")
    with_title.title.should eq("T")

    h1_only = Sebas::Tools::Web::Extractor.extract_html("<html><body><h1>H1 标题</h1><p>x</p></body></html>")
    h1_only.title.should eq("H1 标题")

    neither = Sebas::Tools::Web::Extractor.extract_html("<html><body><p>x</p></body></html>")
    neither.title.should be_nil
  end

  it "畸形 HTML 由解析器容错，不抛异常" do
    result = Sebas::Tools::Web::Extractor.extract_html("<html><body><p>未闭合<div>内层")

    result.text.should contain("未闭合")
  end

  it "JSON 受限美化，非法 JSON 退回文本规范化" do
    Sebas::Tools::Web::Extractor.normalize_json(%({"a":1})).should eq("{\n  \"a\": 1\n}")
    Sebas::Tools::Web::Extractor.normalize_json("not json").should eq("not json")
  end

  it "文本规范化统一换行、去行尾空白、压掉连续空行" do
    Sebas::Tools::Web::Extractor.normalize_text("a  \r\n\r\n\r\nb\t\n").should eq("a\n\nb")
  end

  it "绝不返回原始 HTML" do
    result = Sebas::Tools::Web::Extractor.extract_html("<!doctype html><html><body><script>x()</script></body></html>")

    result.text.should_not contain("<")
    result.text.should_not contain("script")
  end
end
