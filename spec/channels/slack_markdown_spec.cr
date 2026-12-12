require "spec"
require "../../src/channels/slack/markdown"

# Slack mrkdwn 转换（M8.1-WP5 #141）：粗体/链接/删除线/围栏代码块不误伤。
module Sebas
  describe "Channels::Slack::Markdown" do
    it "转换粗体/链接/删除线且保留围栏代码块" do
      source = "**bold** and [label](https://example.com/a) and ~~gone~~\n```\n**not bold**\n```"
      Channels::Slack::Markdown.to_mrkdwn(source).should eq(
        "*bold* and <https://example.com/a|label> and ~gone~\n```\n**not bold**\n```")
    end

    it "纯文本原样返回" do
      Channels::Slack::Markdown.to_mrkdwn("- item\nplain").should eq("- item\nplain")
    end
  end
end
