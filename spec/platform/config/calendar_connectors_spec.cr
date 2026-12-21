require "spec"
require "../../../src/platform/config/loader"

# 只读镜像连接器配置面（calendar.connectors / calendar.sync，契约 §9.13）：
# 声明完整性、账号唯一、provider 与隐私档闭集、时间窗与轮询间隔的边界。
#
# YAML 一律块状写法：flow mapping 里 URL 的 `:` 在 macOS libyaml 会判非法（CI 实测）。
private def calendar_connectors_yaml(connectors : Array(String), sync : String? = nil) : String
  lines = ["agents:", "  main: { model: fake/chat }", "calendar:"]
  if sync
    lines << "  sync:"
    lines << "    #{sync}"
  end
  unless connectors.empty?
    lines << "  connectors:"
    connectors.each { |line| lines << "    #{line}" }
  end
  lines.join("\n")
end

private def caldav_connector(extra : Array(String) = [] of String) : Array(String)
  ["- account: work", "  provider: caldav", "  base_url: https://caldav.example.test"] + extra
end

private def connector_errors(yaml : String) : String
  error = expect_raises(::Sebas::Platform::Config::ValidationError) do
    ::Sebas::Platform::Config::Loader.from_content(yaml)
  end
  error.errors.join("\n")
end

private def cc_window_of(connector : ::Sebas::Platform::Config::ConnectorConfig) : ::Sebas::Platform::Config::ConnectorWindowConfig
  declared = connector.window
  raise "连接器未声明 window" if declared.nil?
  declared
end

describe "只读镜像连接器配置（calendar.connectors）" do
  it "整段留空：无连接器、轮询间隔取缺省，加载无害" do
    config = ::Sebas::Platform::Config::Loader.from_content(calendar_connectors_yaml([] of String))
    config.calendar.connectors.should be_empty
    config.calendar.sync.poll_interval_seconds.should eq(900)
    config.calendar.sync.interval.should eq(15.minutes)
  end

  it "CalDAV 连接器：缺省凭据名 password、缺省隐私档 busy_only、白名单与时间窗原样读出" do
    yaml = calendar_connectors_yaml(caldav_connector([
      "  username: alice@example.test",
      "  calendar_home_path: /dav/alice/",
      "  collections: [\"/dav/alice/work/\"]",
      "  window:",
      "    from: \"2026-01-01\"",
      "    to: \"2027-01-01\"",
    ]))
    connector = ::Sebas::Platform::Config::Loader.from_content(yaml).calendar.connectors.first
    connector.provider.should eq("caldav")
    connector.account.should eq("work")
    connector.enabled?.should be_true
    connector.privacy.should eq("busy_only")
    connector.privacy_details?.should be_false
    connector.credential_name.should eq("password")
    connector.auth.oauth?.should be_false
    connector.collections.should eq(["/dav/alice/work/"])
    cc_window_of(connector).from_time.should eq(Time.utc(2026, 1, 1))
    cc_window_of(connector).to_time.should eq(Time.utc(2027, 1, 1))
  end

  it "隐私档与凭据名可显式覆盖；details 才在管理面显示标题" do
    yaml = calendar_connectors_yaml(caldav_connector([
      "  privacy: details",
      "  auth:",
      "    credential: app_password",
    ]))
    connector = ::Sebas::Platform::Config::Loader.from_content(yaml).calendar.connectors.first
    connector.privacy_details?.should be_true
    connector.credential_name.should eq("app_password")
  end

  it "回环 http 放行（进程内假服务与本地自托管），非回环 http 拒绝" do
    loopback = calendar_connectors_yaml(["- account: local", "  base_url: http://127.0.0.1:8800"])
    ::Sebas::Platform::Config::Loader.from_content(loopback).calendar.connectors.size.should eq(1)

    message = connector_errors(calendar_connectors_yaml(["- account: plain", "  base_url: http://caldav.example.test"]))
    message.should contain("必须是 https:// 或回环 http")
  end

  it "Google 走 OAuth 刷新：token_url 给出即 oauth，静态凭据名缺省 access_token" do
    yaml = calendar_connectors_yaml([
      "- account: gmail",
      "  provider: google",
      "  auth:",
      "    token_url: https://oauth.example.test/token",
      "    scope: calendar.readonly",
    ])
    connector = ::Sebas::Platform::Config::Loader.from_content(yaml).calendar.connectors.first
    connector.auth.oauth?.should be_true
    connector.auth.scope.should eq("calendar.readonly")
    connector.credential_name.should eq("access_token")
  end

  it "Microsoft 连接器可省 base_url 与时间窗（装配期取缺省端点与按月对齐窗口）" do
    yaml = calendar_connectors_yaml(["- account: office", "  provider: microsoft", "  mailbox: me@example.test"])
    connector = ::Sebas::Platform::Config::Loader.from_content(yaml).calendar.connectors.first
    connector.base_url.should be_nil
    connector.window.should be_nil
    connector.include_todo?.should be_true
  end

  it "账号重复被拒：同账号两条会让镜像库的集合归属二义" do
    yaml = calendar_connectors_yaml(caldav_connector + ["- account: work", "  provider: google"])
    connector_errors(yaml).should contain("账号重复：work")
  end

  it "provider 与隐私档都是闭集，越界即拒" do
    connector_errors(calendar_connectors_yaml(["- account: x", "  provider: ical"])).should contain("provider 必须是 caldav/google/microsoft")
    connector_errors(calendar_connectors_yaml(caldav_connector(["  privacy: full"]))).should contain("privacy 必须是 busy_only/details")
  end

  it "account 缺失、为空，CalDAV 缺 base_url，calendar_home_path 不以斜杠开头均被拒" do
    missing = expect_raises(::Sebas::Platform::Config::ConfigError) do
      ::Sebas::Platform::Config::Loader.from_content(calendar_connectors_yaml(["- provider: caldav"]))
    end
    missing.message.to_s.should contain("Missing YAML attribute: account")
    connector_errors(calendar_connectors_yaml(["- account: \"\"", "  provider: caldav", "  base_url: https://caldav.example.test"]))
      .should contain("account 不能为空")
    connector_errors(calendar_connectors_yaml(["- account: a", "  provider: caldav"]))
      .should contain("base_url 不能为空")
    connector_errors(calendar_connectors_yaml(caldav_connector(["  calendar_home_path: dav"])))
      .should contain("必须以 / 开头")
  end

  it "时间窗：格式、先后与空白名单条目都校验；不加引号的日期同样接受" do
    connector_errors(calendar_connectors_yaml(caldav_connector(["  window: { from: 2026-13-01, to: 2027-01-01 }"])))
      .should contain("必须是 YYYY-MM-DD")
    connector_errors(calendar_connectors_yaml(caldav_connector(["  window: { from: 2027-01-01, to: 2026-01-01 }"])))
      .should contain("必须早于 to")
    connector_errors(calendar_connectors_yaml(caldav_connector(["  collections: [\"\"]"])))
      .should contain("collections 含空条目")

    unquoted = calendar_connectors_yaml(caldav_connector([
      "  window:",
      "    from: 2026-02-01",
      "    to: 2026-03-01",
    ]))
    loaded = ::Sebas::Platform::Config::Loader.from_content(unquoted).calendar.connectors.first
    window = cc_window_of(loaded)
    window.from_time.should eq(Time.utc(2026, 2, 1))
    window.to_time.should eq(Time.utc(2026, 3, 1))
  end

  it "OAuth token_url 只许 https 或回环 http（禁止明文发送 client_secret）" do
    yaml = calendar_connectors_yaml([
      "- account: gmail",
      "  provider: google",
      "  auth:",
      "    token_url: http://oauth.example.test/token",
    ])
    connector_errors(yaml).should contain("auth.token_url 必须是 https:// 或回环 http")
  end

  it "轮询间隔下限 30 秒" do
    yaml = calendar_connectors_yaml([] of String, sync: "poll_interval_seconds: 10")
    connector_errors(yaml).should contain("不得小于 30")
  end

  it "连接器签名：任一装配字段变化即不同，轮询间隔参与比较（热更新重建判据）" do
    base = ::Sebas::Platform::Config::Loader.from_content(calendar_connectors_yaml(caldav_connector)).calendar
    same = ::Sebas::Platform::Config::Loader.from_content(calendar_connectors_yaml(caldav_connector)).calendar
    changed = ::Sebas::Platform::Config::Loader.from_content(calendar_connectors_yaml(caldav_connector(["  privacy: details"]))).calendar
    faster = ::Sebas::Platform::Config::Loader.from_content(
      calendar_connectors_yaml(caldav_connector, sync: "poll_interval_seconds: 300")).calendar

    base.connectors_signature.should eq(same.connectors_signature)
    base.connectors_signature.should_not eq(changed.connectors_signature)
    base.connectors_signature.should_not eq(faster.connectors_signature)
  end
end
