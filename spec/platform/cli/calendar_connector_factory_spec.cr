require "spec"
require "../../../src/platform/cli/calendar_connector_factory"
require "../../../src/platform/config/loader"

# calendar.connectors → MirrorConnector 装配（契约 §9.13）：凭据只从 vault 的
# calendar/<account>/ 读，缺条目 / URL 非法 / 适配器构造失败一律记 issue 跳过。
# vault 是内存假件；适配器构造不触网，全程离线。
alias CalFactory = ::Sebas::Orchestration::Calendar

class FactorySpecVault < ::Sebas::Platform::Keys::Vault
  getter entries = {} of String => String

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @entries[namespaced_key(channel_type, account_id, name)] = secret
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    @entries[namespaced_key(channel_type, account_id, name)]?
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @entries.delete(namespaced_key(channel_type, account_id, name))
  end
end

FACTORY_NOW = Time.utc(2026, 12, 18, 8, 0, 0)

def factory_build(connectors : Array(String), vault : FactorySpecVault)
  yaml = (["agents:", "  main: { model: fake/chat }", "calendar:", "  connectors:"] +
          connectors.map { |line| "    #{line}" }).join("\n")
  calendar = ::Sebas::Platform::Config::Loader.from_content(yaml).calendar
  ::Sebas::Platform::CLI::CalendarConnectorFactory.build(calendar, vault, FACTORY_NOW)
end

def factory_single(array)
  array.size.should eq(1)
  array.first
end

def factory_collection(id : String, type : String = "calendar") : CalFactory::CollectionDescriptor
  CalFactory::CollectionDescriptor.new(provider: "caldav", account_id: "acct", collection_id: id, collection_type: type)
end

def factory_oauth_vault(account : String = "gmail") : FactorySpecVault
  vault = FactorySpecVault.new
  vault.set("calendar", account, "client_id", "cid")
  vault.set("calendar", account, "client_secret", "csecret")
  vault.set("calendar", account, "refresh_token", "rtoken")
  vault
end

describe "只读镜像连接器装配 CalendarConnectorFactory" do
  it "CalDAV：凭据齐备即装配，白名单与隐私档随连接器；作用域为不透明的全集合观测域" do
    vault = FactorySpecVault.new
    vault.set("calendar", "work", "password", "app-password")
    outcome = factory_build([
      "- account: work",
      "  provider: caldav",
      "  base_url: https://caldav.example.test",
      "  calendar_home_path: /dav/alice/",
      "  username: alice@example.test",
      "  privacy: details",
      "  collections: [\"/dav/alice/work/\"]",
    ], vault)

    outcome.issues.should be_empty
    connector = factory_single(outcome.connectors)
    connector.provider.should eq("caldav")
    connector.account.should eq("work")
    connector.adapter.should be_a(CalFactory::CalDAVAdapter)
    connector.collections.should eq(["/dav/alice/work/"])
    connector.allowlisted?("/dav/alice/work/").should be_true
    connector.allowlisted?("/dav/alice/home/").should be_false
    connector.privacy_profile.should eq("details")

    scope = connector.scope_policy.scope_for(factory_collection("/dav/alice/work/"))
    scope.cursor_scope.should eq("caldav:/dav/alice/work/")
    scope.windowed?.should be_false
  end

  it "CalDAV：username 缺省从 vault 取；声明时间窗则窗口编进作用域" do
    vault = FactorySpecVault.new
    vault.set("calendar", "home", "password", "pw")
    vault.set("calendar", "home", "username", "bob")
    outcome = factory_build([
      "- account: home",
      "  base_url: https://caldav.example.test",
      "  window:",
      "    from: 2026-01-01",
      "    to: 2027-01-01",
    ], vault)

    outcome.issues.should be_empty
    connector = factory_single(outcome.connectors)
    connector.privacy_profile.should eq("busy_only")
    scope = connector.scope_policy.scope_for(factory_collection("/cal/"))
    scope.windowed?.should be_true
    scope.window_start.should eq("2026-01-01T00:00:00Z")
    scope.window_end.should eq("2027-01-01T00:00:00Z")
    scope.cursor_scope.should eq("caldav:/cal/:2026-01-01..2027-01-01")
  end

  it "缺凭据 / 配置停用：不装配，issue 只含 vault 键路径与写入提示，不含秘密" do
    vault = FactorySpecVault.new
    outcome = factory_build(["- account: work", "  base_url: https://caldav.example.test"], vault)
    outcome.connectors.should be_empty
    issue = factory_single(outcome.issues)
    issue.account.should eq("work")
    issue.code.should eq("missing_credential")
    issue.message.should contain("calendar/work/password")
    issue.message.should contain("sebas mcp token set calendar/work/password")

    disabled = factory_build([
      "- account: off", "  base_url: https://caldav.example.test", "  enabled: false",
    ], vault)
    disabled.connectors.should be_empty
    factory_single(disabled.issues).code.should eq("disabled")
  end

  it "URL 能过配置校验但适配器拒收（如只有 scheme 的 base_url）：记 invalid_config，不抛穿" do
    vault = FactorySpecVault.new
    vault.set("calendar", "broken", "password", "pw")
    outcome = factory_build(["- account: broken", "  base_url: https://"], vault)
    outcome.connectors.should be_empty
    factory_single(outcome.issues).code.should eq("invalid_config")
  end

  it "Google：OAuth 刷新需 vault 三件套，缺 refresh_token 即不装配；齐备则装配" do
    google = ["- account: gmail", "  provider: google", "  auth:", "    token_url: https://oauth.example.test/token"]
    partial = factory_oauth_vault
    partial.delete("calendar", "gmail", "refresh_token")
    outcome = factory_build(google, partial)
    outcome.connectors.should be_empty
    factory_single(outcome.issues).message.should contain("calendar/gmail/refresh_token")

    outcome = factory_build(google, factory_oauth_vault)
    outcome.issues.should be_empty
    connector = factory_single(outcome.connectors)
    connector.adapter.should be_a(CalFactory::GoogleCalendarAdapter)
    connector.scope_policy.scope_for(factory_collection("primary")).cursor_scope.should eq("google:primary")
  end

  it "Google 静态 token：取 vault 的 access_token；缺省省略即不装配" do
    google = ["- account: gmail", "  provider: google"]
    empty = factory_build(google, FactorySpecVault.new)
    factory_single(empty.issues).message.should contain("calendar/gmail/access_token")

    vault = FactorySpecVault.new
    vault.set("calendar", "gmail", "access_token", "ya29.static")
    built = factory_build(google, vault)
    built.issues.should be_empty
    factory_single(built.connectors).adapter.should be_a(CalFactory::GoogleCalendarAdapter)
  end

  it "Microsoft：省略时间窗取按月对齐的缺省观测域；显式窗口优先；日历与 To Do 清单作用域分流" do
    vault = FactorySpecVault.new
    vault.set("calendar", "office", "access_token", "ey.static")
    default = factory_single(factory_build(["- account: office", "  provider: microsoft"], vault).connectors)
    default.adapter.should be_a(CalFactory::MicrosoftGraphAdapter)
    calendar = CalFactory::CollectionDescriptor.new(provider: "microsoft", account_id: "office", collection_id: "cal-1")
    scope = default.scope_policy.scope_for(calendar)
    scope.windowed?.should be_true
    scope.window_start.should eq("2026-09-01T00:00:00Z")
    scope.window_end.should eq("2028-01-01T00:00:00Z")
    todo = CalFactory::CollectionDescriptor.new(
      provider: "microsoft", account_id: "office", collection_id: "list-1", collection_type: "todo_list")
    todo_scope = default.scope_policy.scope_for(todo)
    todo_scope.windowed?.should be_false
    todo_scope.cursor_scope.should eq("graph:me:todo:list-1")

    explicit = factory_single(factory_build([
      "- account: office",
      "  provider: microsoft",
      "  mailbox: bob@example.test",
      "  window:",
      "    from: 2026-02-01",
      "    to: 2026-03-01",
    ], vault).connectors)
    scope = explicit.scope_policy.scope_for(calendar)
    scope.window_start.should eq("2026-02-01T00:00:00Z")
    scope.window_end.should eq("2026-03-01T00:00:00Z")
    scope.cursor_scope.should contain("graph:bob@example.test:calendar:cal-1")
  end
end
