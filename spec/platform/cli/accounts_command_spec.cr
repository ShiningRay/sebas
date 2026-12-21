require "spec"
require "json"
require "../../../src/platform/cli/accounts_command"

# `sebas accounts` 的纯渲染与目标解析（M8.2-WP1 #143）；IPC 路径在
# gateway_accounts_admin_spec 里覆盖，这里只钉面向人的输出契约。
describe Sebas::Platform::CLI::AccountsCommand do
  it "parses channel/account targets and rejects malformed ones" do
    Sebas::Platform::CLI::AccountsCommand.split_target("slack/slack-main").should eq({"slack", "slack-main"})
    Sebas::Platform::CLI::AccountsCommand.split_target("slack").should be_nil
    Sebas::Platform::CLI::AccountsCommand.split_target("slack/").should be_nil
    Sebas::Platform::CLI::AccountsCommand.split_target(nil).should be_nil
  end

  it "renders list rows with bound/unbound status and last event" do
    entries = [
      JSON.parse(%({"channel":"slack","account_id":"main","bound":true,"health":"online","last_event_at":"2026-12-12T04:00:00Z","error":null})),
      JSON.parse(%({"channel":"email","account_id":"mail","bound":false,"health":"unbound","last_event_at":null,"error":null})),
    ] of ::JSON::Any
    lines = Sebas::Platform::CLI::AccountsCommand.render_entries(entries, probe: false).split('\n')
    lines[0].should eq("slack/main\tbound\tonline\t2026-12-12T04:00:00Z")
    lines[1].should eq("email/mail\tunbound\tunbound\t-")
  end

  it "renders probe rows with the typed error when one is present" do
    entries = [
      JSON.parse(%({"channel":"slack","account_id":"main","bound":false,"health":"unbound","last_event_at":null,"error":"not bound"})),
    ] of ::JSON::Any
    Sebas::Platform::CLI::AccountsCommand.render_entries(entries, probe: true).should eq("slack/main\terror: not bound\tunbound\t-")
  end

  it "renders pairing code display lines (terminal only, same command payload as panel)" do
    payload = JSON.parse(%({"channel":"dingtalk","account_id":"main","agent_id":"main","code":"ABCD-EFGH","expires_at":"2026-12-21T12:00:00Z"}))
    text = Sebas::Platform::CLI::AccountsCommand.render_pairing(payload)
    text.should contain("dingtalk/main")
    text.should contain("agent: main")
    text.should contain("code: ABCD-EFGH")
    text.should contain("2026-12-21T12:00:00Z")
    text.should contain("单聊")
    text.should_not contain("elevated")
  end
end
