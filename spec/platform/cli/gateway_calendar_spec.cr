# spec-transport-ok: L3 层端到端——真 LiveHttpTransport 连本进程起的 127.0.0.1 假 CalDAV，装配链全程走生产代码
require "spec"
require "file_utils"
require "http/client"
require "json"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/keys/keys"
require "../../../src/platform/config/loader"
require "../../../src/providers/fake_provider"
require "../../support/fake_caldav_server"
require "../../support/gateway_spec_helper"

# 只读镜像同步驱动的 gateway 装配（契约 §9.13）：配置 → 工厂（读 vault）→ SyncRunner →
# 管理面闭包；热更新按连接器签名重建；停机停循环。CalDAV 走真传输打到进程内假服务，
# 证据属于 L3（协议层最小子集），不等于真机。
GW_CALDAV_HOME = "/dav/alice/"
GW_CALDAV_WORK = "/dav/alice/work/"

def gw_caldav_event_ics(uid : String, summary : String) : String
  [
    "BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VEVENT", "UID:#{uid}",
    "DTSTART:20261220T020000Z", "DTEND:20261220T030000Z", "SUMMARY:#{summary}",
    "END:VEVENT", "END:VCALENDAR", "",
  ].join("\r\n")
end

def gw_calendar_yaml(server : FakeCalDavServer?, extra : Array(String) = [] of String) : String
  lines = [gw_random_port_yaml, "agents:", "  main: { model: fake/chat }"]
  if server
    lines << "calendar:"
    lines << "  connectors:"
    lines << "    - account: alice"
    lines << "      provider: caldav"
    lines << "      base_url: #{server.base_url}"
    lines << "      calendar_home_path: #{server.home_path}"
    lines << "      username: alice"
    lines << "      privacy: details"
    extra.each { |line| lines << "    #{line}" }
  end
  lines.concat(extra) unless server
  lines.join("\n")
end

def gw_calendar_gateway(dir : Path, yaml : String) : ::Sebas::Platform::CLI::Gateway
  config_path = dir / "config.yaml"
  File.write(config_path, yaml)
  config = ::Sebas::Platform::Config::Loader.from_content(yaml)
  ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |_agent, _key|
    ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
  end
end

def gw_calendar_vault(dir : Path, account : String, name : String, secret : String) : Nil
  ::Sebas::Platform::Keys::EncryptedFileVault.open(
    dir / "secrets.vault", ::Sebas::Platform::Keys.platform_keyring).set("calendar", account, name, secret)
end

def gw_calendar_runner(gateway : ::Sebas::Platform::CLI::Gateway) : ::Sebas::Orchestration::Calendar::SyncRunner
  runner = gateway.calendar_sync
  raise "同步驱动未装配" if runner.nil?
  runner
end

def gw_calendar_admin(gateway : ::Sebas::Platform::CLI::Gateway, command : String,
                      params : Hash(String, JSON::Any) = {} of String => JSON::Any) : Tuple(Int32, String)
  admin = gateway.commitment_admin
  raise "commitment_admin 未装配" if admin.nil?
  admin.handle(command, JSON::Any.new(params))
end

def gw_calendar_server : FakeCalDavServer
  server = FakeCalDavServer.new(GW_CALDAV_HOME)
  server.add_calendar(GW_CALDAV_WORK, "工作日历", ["VEVENT"], "read_only")
  server.put_resource(GW_CALDAV_WORK, "#{GW_CALDAV_WORK}e1.ics",
    gw_caldav_event_ics("e1@example.test", "架构评审"), %("etag-e1"))
  server.serve
  server
end

describe "只读镜像同步驱动的 gateway 装配" do
  it "CalDAV 连接器：真传输打到进程内假服务，镜像落库，管理面读到带标题的对象与连接器状态" do
    dir = gateway_tmp_dir("calendar-caldav")
    gw_calendar_vault(dir, "alice", "password", "app-password")
    server = gw_calendar_server
    gateway = gw_calendar_gateway(dir, gw_calendar_yaml(server))
    begin
      runner = gw_calendar_runner(gateway)
      runner.issues.should be_empty
      runner.connectors.size.should eq(1)
      runner.connectors.first.privacy_profile.should eq("details")
      server.recorded_requests.should be_empty # 构造期零网络 I/O，循环在 run 里才起

      statuses = runner.run_once
      statuses.size.should eq(1)
      statuses.first.status.should eq("synced")
      statuses.first.upserted.should eq(1)
      server.recorded_requests.all?(&.authorized).should be_true # vault 里的密码确实被带上
      gateway.store.external_collection("caldav", "alice", GW_CALDAV_WORK).privacy_profile.should eq("details")

      _, objects = gw_calendar_admin(gateway, "external.objects.list",
        {"allow_cross_account_details" => JSON::Any.new(true)})
      titles = JSON.parse(objects)["objects"].as_a.map(&.["title"].as_s)
      titles.should eq(["架构评审"])

      _, body = gw_calendar_admin(gateway, "external.collections.list")
      listed = JSON.parse(body)
      listed["collections"].as_a.size.should eq(1)
      listed["collections"].as_a.first["privacy_profile"].as_s.should eq("details")
      listed["connectors"].as_a.first["status"].as_s.should eq("synced")
      listed["provider_verification"].as_a.first["status"].as_s.should eq("experimental_unverified")
    ensure
      gateway.shutdown
      server.close
    end
  end

  it "手动唤醒经 HTTP 路由受理：未带 token 401，未起循环 409，起循环后 202 且确实多跑一轮" do
    dir = gateway_tmp_dir("calendar-trigger")
    gw_calendar_vault(dir, "alice", "password", "app-password")
    server = gw_calendar_server
    previous_token = ENV["SEBAS_HTTP_TOKEN"]?
    ENV["SEBAS_HTTP_TOKEN"] = "tok-calendar"
    gateway = gw_calendar_gateway(dir, gw_calendar_yaml(server))
    begin
      gateway.http.listen
      base = "http://127.0.0.1:#{gateway.http.port}/api/v1"
      headers = HTTP::Headers{"Authorization" => "Bearer tok-calendar"}

      HTTP::Client.get("#{base}/external.collections.list").status_code.should eq(401)
      HTTP::Client.post("#{base}/external.sync.trigger").status_code.should eq(401)
      HTTP::Client.post("#{base}/external.sync.trigger", headers: headers).status_code.should eq(409)

      runner = gw_calendar_runner(gateway)
      runner.start
      wait_for { runner.status.first?.try(&.status) == "synced" }.should be_true
      server.reset_recorded_requests
      fired = HTTP::Client.post("#{base}/external.sync.trigger", headers: headers)
      fired.status_code.should eq(202)
      JSON.parse(fired.body)["triggered"].as_bool.should be_true
      # finished_at 只到秒，同一秒内跑完两轮时字符串相同；改用假服务的请求数判「确实多跑一轮」
      wait_for { !server.recorded_requests.empty? }.should be_true
      wait_for { !runner.in_progress? }.should be_true
      server.recorded_requests.size.should be > 0
      listed = HTTP::Client.get("#{base}/external.collections.list", headers: headers)
      listed.status_code.should eq(200)
      JSON.parse(listed.body)["collections"].as_a.size.should eq(1)
    ensure
      gateway.shutdown
      server.close
      if previous_token
        ENV["SEBAS_HTTP_TOKEN"] = previous_token
      else
        ENV.delete("SEBAS_HTTP_TOKEN")
      end
    end
  end

  it "热更新：签名不变保留同一驱动；连接器变了停旧起新；停机停循环" do
    dir = gateway_tmp_dir("calendar-reload")
    gw_calendar_vault(dir, "alice", "password", "app-password")
    server = gw_calendar_server
    gateway = gw_calendar_gateway(dir, gw_calendar_yaml(server))
    begin
      original = gw_calendar_runner(gateway)
      original.start
      wait_for { original.status.first?.try(&.status) == "synced" }.should be_true

      # 内容不变的热更新：同一对象，循环不被打断
      gateway.trigger_reload["accepted"].as_bool.should be_true
      gateway.calendar_sync.should be(original)
      original.running?.should be_true

      # 加一条缺凭据的新连接器：重建驱动；新驱动沿用「已启动」状态
      changed = gw_calendar_yaml(server, ["- account: nogmail", "  provider: google"])
      File.write(dir / "config.yaml", changed)
      gateway.trigger_reload["accepted"].as_bool.should be_true
      rebuilt = gw_calendar_runner(gateway)
      rebuilt.should_not be(original)
      original.running?.should be_false
      rebuilt.running?.should be_true
      wait_for { rebuilt.status.size == 2 && rebuilt.status.all? { |entry| entry.status != "pending" } }.should be_true
      rebuilt.status.find!(&.account.==("alice")).status.should eq("synced")
      flagged = rebuilt.status.find!(&.account.==("nogmail"))
      flagged.status.should eq(::Sebas::Orchestration::Calendar::SyncRunner::NOT_ASSEMBLED)
      flagged.errors.first.should contain("missing_credential")

      gateway.shutdown
      rebuilt.running?.should be_false
    ensure
      server.close
    end
  end

  it "未配置连接器：驱动为空，管理面 connectors 为空；缺凭据的连接器报 not_assembled，唤醒 409" do
    empty_dir = gateway_tmp_dir("calendar-empty")
    gateway = gw_calendar_gateway(empty_dir, gw_calendar_yaml(nil))
    begin
      gw_calendar_runner(gateway).empty?.should be_true
      _, body = gw_calendar_admin(gateway, "external.collections.list")
      JSON.parse(body)["connectors"].as_a.should be_empty
    ensure
      gateway.shutdown
    end

    missing_dir = gateway_tmp_dir("calendar-missing")
    yaml = gw_calendar_yaml(nil, [
      "calendar:", "  connectors:", "    - account: work", "      provider: caldav",
      "      base_url: https://caldav.example.test",
    ])
    gateway = gw_calendar_gateway(missing_dir, yaml)
    begin
      gw_calendar_runner(gateway).connectors.should be_empty
      _, body = gw_calendar_admin(gateway, "external.collections.list")
      entry = JSON.parse(body)["connectors"].as_a.first
      entry["status"].as_s.should eq(::Sebas::Orchestration::Calendar::SyncRunner::NOT_ASSEMBLED)
      entry["errors"].as_a.first.as_s.should contain("calendar/work/password")
      code, _ = gw_calendar_admin(gateway, "external.sync.trigger")
      code.should eq(409)
    ensure
      gateway.shutdown
    end
  end
end
