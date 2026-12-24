require "spec"
require "../../src/mcp/auth/client_token_ref"
require "../../src/mcp/auth/token_ref"

module Sebas
  describe "MCP Client token_ref 稳定别名（M12-WP1 #1016）" do
    it "接受 mcp/<server>/<alias>，alias 是名称而非 16 位 digest" do
      Mcp::Auth::ClientTokenRef.valid?("mcp/remote/token", "remote").should be_true
      Mcp::Auth::ClientTokenRef.validate("mcp/remote/token", "remote").should be_nil
      Mcp::Auth::ClientTokenRef.valid?("mcp/remote/0123456789abcdef", "remote").should be_true
      Mcp::Auth::ClientTokenRef.valid?("mcp/remote/my_alias-2", "remote").should be_true
      Mcp::Auth::ClientTokenRef.alias_of("mcp/remote/token").should eq("token")
      Mcp::Auth::ClientTokenRef.alias_of("mcp/remote/0123456789abcdef").should eq("0123456789abcdef")
    end

    it "拒绝 colon 规范形、server 不一致与非法标识符" do
      {
        "mcp:remote:0123456789abcdef" => "格式应为",
        "mcp/remote"                  => "格式应为",
        "mcp/remote/token/extra"      => "格式应为",
        "mcp/remote/token/"           => "格式应为",
        ""                            => "格式应为",
        "mcp/other/token"             => "与配置 key",
        "mcp/remote/"                 => "格式应为",
        "mcp/remote/bad alias"        => "alias 非法",
        "mcp/remote/bad.alias"        => "alias 非法",
        "mcp/remote/-token"           => "alias 非法",
        "mcp/remote/token "           => "alias 非法",
        "mcp/remote/#{"a" * 129}"     => "alias 非法",
        "mcp/bad server/token"        => "server 段非法",
        "mcp//token"                  => "server 段非法",
      }.each do |value, fragment|
        msg = Mcp::Auth::ClientTokenRef.validate(value, "remote")
        msg.should_not be_nil
        msg.to_s.should contain(fragment)
        Mcp::Auth::ClientTokenRef.valid?(value, "remote").should be_false
      end
      Mcp::Auth::ClientTokenRef.alias_of("mcp/remote/bad alias").should be_nil
      Mcp::Auth::ClientTokenRef.alias_of("mcp/remote/").should be_nil
      Mcp::Auth::ClientTokenRef.alias_of("mcp/remote/token/").should be_nil
      Mcp::Auth::ClientTokenRef.alias_of("mcp:remote:0123456789abcdef").should be_nil
    end

    it "不调用会丢失 issuer/resource 的 TokenRef.parse" do
      parsed = Mcp::Auth::TokenRef.parse("mcp:remote:0123456789abcdef")
      parsed.issuer.should eq("")
      parsed.resource.should eq("")
      # Client 别名只保留 server/alias；绑定由 WP2 从 metadata 重新构造。
      Mcp::Auth::ClientTokenRef.alias_of("mcp/remote/token").should eq("token")
      Mcp::Auth::ClientTokenRef.valid?("mcp/remote/token", "remote").should be_true
    end
  end
end
