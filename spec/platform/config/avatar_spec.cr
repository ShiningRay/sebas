require "spec"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/avatar"

# M9.1-WP3（#679）：avatar 形态判定与配置校验。
# 只判形状不判可达：emoji 单字素簇（含 ZWJ / 旗帜 / 肤色修饰）与绝对 http(s) URL
# 通过；空串、控制字符、非 http(s) scheme、多字素簇、相对路径一律拒绝。
def avatar_config(avatar_line : String) : ::Sebas::Platform::Config::Config
  yaml = String.build do |io|
    io << "agents:\n"
    io << "  main:\n"
    io << "    model: openai/gpt-4o-mini\n"
    io << "    " << avatar_line << "\n" unless avatar_line.empty?
  end
  ::Sebas::Platform::Config::Loader.from_content(yaml, nil)
end

module Sebas
  describe "Config::Avatar (M9.1-WP3 #679)" do
    describe "合法形态" do
      {
        "🦊"                           => "emoji",
        "✅"                           => "emoji",
        "👨‍👩‍👧‍👦"                     => "emoji",
        "🇨🇳"                          => "emoji",
        "👍🏽"                          => "emoji",
        "https://example.com/fox.png" => "url",
        "http://127.0.0.1:8080/a.png" => "url",
        "HTTPS://Example.com/a.png"   => "url",
      }.each do |value, expected|
        it "接受 #{value.inspect} → #{expected}" do
          kind = ::Sebas::Platform::Config::Avatar.kind?(value) || raise "kind not classified for #{value.inspect}"
          kind.to_wire.should eq expected
          ::Sebas::Platform::Config::Avatar.error?(value).should be_nil
        end
      end
    end

    describe "非法形态" do
      {
        ""                                   => "empty",
        "ab"                                 => "multi grapheme",
        "🦊🦊"                                 => "multi grapheme",
        "agents/main/avatar.png"             => "relative path",
        "file:///etc/passwd"                 => "file scheme",
        "data:image/png;base64,iVBORw0KGgo=" => "data url",
        "javascript:alert(1)"                => "javascript scheme",
        "https://"                           => "no host",
        "fox\u{0000}.png"                    => "control char",
        "🦊\n"                                => "trailing newline (control)",
      }.each do |value, label|
        it "拒绝 #{label}" do
          ::Sebas::Platform::Config::Avatar.kind?(value).should be_nil
          ::Sebas::Platform::Config::Avatar.error?(value).should_not be_nil
        end
      end
    end

    describe "配置校验定位" do
      it "合法 avatar 通过校验并进入配置树" do
        config = avatar_config(%(avatar: "🦊"))
        config.agents["main"].avatar.should eq "🦊"
      end

      it "多字素簇被拒且错误定位到 agents.main.avatar" do
        error = begin
          avatar_config(%(avatar: "🦊🦊"))
          nil
        rescue ex : ::Sebas::Platform::Config::ConfigError
          ex.message.to_s
        end
        (error || raise "expected ConfigError for multi-grapheme avatar").should contain "agents.main.avatar"
      end

      it "data: URL 被拒（Q8：不放大响应体）" do
        error = begin
          avatar_config(%(avatar: "data:image/png;base64,AAAA"))
          nil
        rescue ex : ::Sebas::Platform::Config::ConfigError
          ex.message.to_s
        end
        (error || raise "expected ConfigError for data: URL").should contain "agents.main.avatar"
      end

      it "未设置 avatar 时为 nil，不报错" do
        config = avatar_config("")
        config.agents["main"].avatar.should be_nil
      end
    end
  end
end
