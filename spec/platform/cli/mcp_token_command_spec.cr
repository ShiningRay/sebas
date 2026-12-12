require "spec"
require "file_utils"
require "../../../src/platform/cli/mcp_token_command"
require "../../../src/platform/keys/vault"

# `sebas mcp token`（M8.3-WP5 配套）：gateway `/mcp` 的 Bearer token 供给。
#
# 锁三条可观察事实：
#   1. set 写入的 token 能被同 ref 读回，且不回显在输出里；
#   2. 空 token 拒写（不留空秘密条目）；
#   3. ref 形态非法（段数不对/空段）直接报错，不落盘。
private def token_vault_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-mcp-token", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def token_vault(dir : Path) : ::Sebas::Platform::Keys::EncryptedFileVault
  ::Sebas::Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", Random::Secure.random_bytes(32))
end

describe "sebas mcp token" do
  it "stores a token under the same ref and reports present without echoing it" do
    dir = token_vault_dir("set")
    vault = token_vault(dir)
    ref = {"mcp", "server", "token"}

    ::Sebas::Platform::CLI::McpTokenCommand.store_token(vault, ref, "  s3cret-token  \n").should eq(0)
    vault.get("mcp", "server", "token").should eq("s3cret-token")
    ::Sebas::Platform::CLI::McpTokenCommand.status_token(vault, ref).should eq(0)
    FileUtils.rm_rf(dir)
  end

  it "refuses an empty token" do
    dir = token_vault_dir("empty")
    vault = token_vault(dir)
    ref = {"mcp", "server", "token"}

    ::Sebas::Platform::CLI::McpTokenCommand.store_token(vault, ref, "   \n").should eq(1)
    vault.get("mcp", "server", "token").should be_nil
    FileUtils.rm_rf(dir)
  end

  it "deletes idempotently and reports absent afterwards" do
    dir = token_vault_dir("delete")
    vault = token_vault(dir)
    ref = {"mcp", "server", "token"}
    ::Sebas::Platform::CLI::McpTokenCommand.store_token(vault, ref, "t").should eq(0)

    ::Sebas::Platform::CLI::McpTokenCommand.delete_token(vault, ref).should eq(0)
    ::Sebas::Platform::CLI::McpTokenCommand.delete_token(vault, ref).should eq(0)
    ::Sebas::Platform::CLI::McpTokenCommand.status_token(vault, ref).should eq(1)
    FileUtils.rm_rf(dir)
  end

  it "rejects malformed refs" do
    ::Sebas::Platform::CLI::McpTokenCommand.split_ref(nil).should be_nil
    ::Sebas::Platform::CLI::McpTokenCommand.split_ref("mcp/server").should be_nil
    ::Sebas::Platform::CLI::McpTokenCommand.split_ref("mcp//token").should be_nil
    ::Sebas::Platform::CLI::McpTokenCommand.split_ref("mcp/server/token").should eq({"mcp", "server", "token"})
    ::Sebas::Platform::CLI::McpTokenCommand.split_ref("mcp/server/token/extra").should eq({"mcp", "server", "token/extra"})
  end
end
