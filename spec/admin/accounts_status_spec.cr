require "spec"
require "file_utils"
require "../../src/sebas"

# accounts.status 运行期快照（M8.8-WP2 #847，契约 accounts-admin-write.md §4.1）：
# health/bound 来自监督体双键快照 + 适配器（disabled/parked 独立状态）；token/
# rate_limit 为适配器只读内省（查询无副作用）；last_error/last_success_at 来自
# 进程内事件环；未绑定不伪造空态；Commands 未装配 501；IPC/HTTP 同一载荷。
class StatusIntrospectingAdapter < Sebas::Channels::ChannelAdapter
  getter health : String

  def initialize(channel_type : String, account_id : String, @health : String = "online",
                 @fingerprint : String? = nil,
                 @token : Sebas::Channels::Common::TokenSnapshot? = nil,
                 @rate : Sebas::Channels::Common::LimitSnapshot? = nil)
    super(channel_type, account_id)
  end

  def start : Nil
  end

  def stop : Nil
  end

  def send(peer : String, content : String, idempotency_key : String? = nil) : Sebas::Channels::SendResult
    Sebas::Channels::SendResult.success
  end

  def credential_fingerprint : String
    @fingerprint || account_id
  end

  def token_snapshot : Sebas::Channels::Common::TokenSnapshot
    @token || Sebas::Channels::Common::TokenSnapshot.new("not_applicable", nil)
  end

  def rate_limit_snapshot : Sebas::Channels::Common::LimitSnapshot?
    @rate
  end
end

ST_BASE_YAML = <<-YAML
  channels:
    email:
      accounts:
        - id: mail-main
          platform: imap
          receive: imap-idle
          credentials: { user: u@example.com, password: p }
        - id: mail-off
          platform: imap
          receive: imap-idle
          enabled: false
          credentials: { user: off@example.com, password: p }
    lark:
      accounts:
        - id: feishu-main
          platform: feishu.cn
          receive: webhook
          credentials: { app_id: cli_a1, app_secret: s1 }
  bindings: []
  agents:
    main: { model: fake/chat }
  YAML

def status_service_env(name : String, yaml : String = ST_BASE_YAML)
  dir = Path[Dir.tempdir, "sebas-accounts-status", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  path = dir / "config.yaml"
  File.write(path, yaml)
  reloads = 0
  manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |_config|
    ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
  end
  manager.reload_from_file.accepted.should be_true
  registry = ::Sebas::Channels::Registry.new
  supervisor = ::Sebas::Platform::Supervisor::Supervisor.new
  rebuilds = [] of String
  service = ::Sebas::Admin::Service::AccountsService.new(
    path,
    ->(text : String) { reloads += 1; manager.reload_from_content(text) },
    -> { ::Sebas::Platform::Config::CURRENT.get.channels },
    -> { ::Sebas::Platform::Config::CURRENT.get.bindings },
    registry, supervisor, nil,
    ->(_channel : String, _account_id : String) { "2026-12-17T00:00:00Z".as(String?) },
    ->(channel : String, account_id : String) { rebuilds << "#{channel}/#{account_id}"; nil })
  {service: service, path: path, registry: registry, supervisor: supervisor,
   reloads: -> { reloads }, rebuilds: rebuilds, dir: dir}
end

def status_payload(env, channel : String, account_id : String) : Hash(String, JSON::Any)
  params = JSON.parse({channel: channel, account_id: account_id}.to_json)
  result = env[:service].status(params)
  result.ok?.should be_true
  result.payload || raise("status has no payload")
end

module Sebas
  describe "accounts.status runtime snapshot (M8.8-WP2 #847)" do
    it "returns the contract shape for a bound account with introspection" do
      env = status_service_env("bound")
      rate = ::Sebas::Channels::Common::LimitSnapshot.new(5.0, 5, [
        ::Sebas::Channels::Common::BucketSnapshot.new("oc_x", 4.0, nil),
      ])
      adapter = StatusIntrospectingAdapter.new("lark", "feishu-main", "online",
        token: ::Sebas::Channels::Common::TokenSnapshot.new("valid", Time.utc + 1.hours),
        rate: rate)
      env[:registry].register(adapter)
      env[:supervisor].register(adapter)
      # register 会喂 connect 事件到进程级环；清掉后再验证 status 的空环读数。
      ::Sebas::Channels::Common::ACCOUNT_EVENTS.clear("lark", "feishu-main")

      payload = status_payload(env, "lark", "feishu-main")
      payload["channel"].as_s.should eq("lark")
      payload["account_id"].as_s.should eq("feishu-main")
      payload["health"].as_s.should eq("online")
      payload["bound"].as_bool.should be_true
      payload["token"].as_h["state"].as_s.should eq("valid")
      payload["token"].as_h["expires_at"].as_s.should_not be_nil
      payload["rate_limit"].as_h["rate"].as_f.should eq(5.0)
      payload["rate_limit"].as_h["burst"].as_i64.should eq(5)
      payload["rate_limit"].as_h["buckets"].as_a.size.should eq(1)
      payload["last_event_at"].as_s.should eq("2026-12-17T00:00:00Z")
      payload["last_error"].raw.should be_nil
      payload["last_success_at"].raw.should be_nil
    ensure
      ::Sebas::Channels::Common::ACCOUNT_EVENTS.clear("lark", "feishu-main")
    end

    it "keeps disabled and parked as independent health states" do
      env = status_service_env("states")
      status_payload(env, "email", "mail-off")["health"].as_s.should eq("disabled")

      # parked：同凭据第二账号被监督体拒启
      first = StatusIntrospectingAdapter.new("lark", "feishu-main", fingerprint: "dup-cred")
      second = StatusIntrospectingAdapter.new("lark", "feishu-main", fingerprint: "dup-cred")
      env[:registry].register(first)
      env[:supervisor].register(first).should eq(:registered)
      env[:supervisor].register(second).should eq(:parked)
      status_payload(env, "lark", "feishu-main")["health"].as_s.should eq("parked")
    ensure
      ::Sebas::Channels::Common::ACCOUNT_EVENTS.clear("lark", "feishu-main")
    end

    it "reports unbound accounts honestly with null token / rate_limit" do
      env = status_service_env("unbound")
      payload = status_payload(env, "lark", "feishu-main")
      payload["health"].as_s.should eq("unbound")
      payload["bound"].as_bool.should be_false
      payload["token"].raw.should be_nil
      payload["rate_limit"].raw.should be_nil
    end

    it "rejects unknown channel (400) and unknown account (404)" do
      env = status_service_env("errors")
      bad_channel = env[:service].status(JSON.parse({channel: "matrix", account_id: "neo"}.to_json))
      bad_channel.ok?.should be_false
      bad_channel.status.should eq(400)
      bad_account = env[:service].status(JSON.parse({channel: "lark", account_id: "ghost"}.to_json))
      bad_account.ok?.should be_false
      bad_account.status.should eq(404)
    end

    it "derives last_error / last_success_at from the runtime event ring" do
      env = status_service_env("ring")
      ring = ::Sebas::Channels::Common::ACCOUNT_EVENTS
      ring.record("lark", "feishu-main", "send", false, "lark code=230020")
      ring.record("lark", "feishu-main", "send", true, nil)

      payload = status_payload(env, "lark", "feishu-main")
      error = payload["last_error"].as_h
      error["operation"].as_s.should eq("send")
      error["message"].as_s.should eq("lark code=230020")
      error["at"].as_s.should_not be_nil
      payload["last_success_at"].as_s.should_not be_nil

      ring.clear("lark", "feishu-main")
      payload = status_payload(env, "lark", "feishu-main")
      payload["last_error"].raw.should be_nil
      payload["last_success_at"].raw.should be_nil
    end

    it "is side-effect free: no reload, no rebuild, stable repeated snapshot" do
      env = status_service_env("pure")
      adapter = StatusIntrospectingAdapter.new("lark", "feishu-main", "online")
      env[:registry].register(adapter)
      env[:supervisor].register(adapter)
      ::Sebas::Channels::Common::ACCOUNT_EVENTS.record("lark", "feishu-main", "send", true, nil)

      first = status_payload(env, "lark", "feishu-main")
      second = status_payload(env, "lark", "feishu-main")
      first.should eq(second)                # 同一无变更快照稳定
      env[:reloads].call.should eq(0)        # 不触发热更新写管线
      env[:rebuilds].empty?.should be_true   # 不触发适配器重建
      first.to_json.should_not contain("s1") # 不回显凭据值
    ensure
      ::Sebas::Channels::Common::ACCOUNT_EVENTS.clear("lark", "feishu-main")
    end

    it "feeds probe events into the ring and recycles entries on delete" do
      env = status_service_env("probe-delete")
      ring = ::Sebas::Channels::Common::ACCOUNT_EVENTS
      # 环是进程级单例，其他 spec 可能已喂过同名键：先清场，绝对计数才有意义。
      ring.clear("email", "mail-main")
      ring.clear("email", "mail-off")
      ring.clear("lark", "feishu-main")
      result = env[:service].probe
      result.ok?.should be_true
      # 四渠道逐账号各记一条 probe（email 2 + lark 1，wecom/slack 无账号）
      ring.size("email", "mail-main").should eq(1)
      ring.size("email", "mail-off").should eq(1)
      ring.size("lark", "feishu-main").should eq(1)
      ring.last_error("email", "mail-off").try(&.operation).should eq("probe") # disabled 账号未绑定 → 失败行

      # 注销回收：delete 后环条目清空
      params = JSON.parse({channel: "lark", account_id: "feishu-main"}.to_json)
      env[:service].delete(params).ok?.should be_true
      ring.size("lark", "feishu-main").should eq(0)
    ensure
      ::Sebas::Channels::Common::ACCOUNT_EVENTS.clear("email", "mail-main")
      ::Sebas::Channels::Common::ACCOUNT_EVENTS.clear("email", "mail-off")
      ::Sebas::Channels::Common::ACCOUNT_EVENTS.clear("lark", "feishu-main")
    end

    it "dispatches through Commands with the same payload on IPC and HTTP; 501 unwired" do
      dir = Path[Dir.tempdir, "sebas-accounts-status", "transports-#{Random::Secure.hex(4)}"]
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: "tok-status") { {} of String => JSON::Any }
      channels = ::Sebas::Channels::Registry.new
      http = ::Sebas::Admin::HTTP::Server.new(channels, ::Sebas::Admin::IPC::EventTap.new,
        "127.0.0.1", 0, "token", "tok-status") { {} of String => JSON::Any }
      http.commands = ipc.commands
      ipc.listen
      http.listen
      begin
        # 未装配：HTTP 传输统一 501，不伪造空态（§4.1 gateway 未启动口径）；
        # accounts.status 是读命令，WP1 已注册为 GET 查询串路由。
        headers = HTTP::Headers{"Authorization" => "Bearer tok-status"}
        query = "/api/v1/accounts.status?channel=lark&account_id=feishu-main"
        response = HTTP::Client.get("http://127.0.0.1:#{http.port}#{query}", headers: headers)
        response.status_code.should eq(501)

        # 装配后：IPC 与 HTTP 同一载荷（同一 Commands 实例，服务层单点语义）
        env = status_service_env("transports")
        adapter = StatusIntrospectingAdapter.new("lark", "feishu-main", "online")
        env[:registry].register(adapter)
        env[:supervisor].register(adapter)
        ipc.commands.accounts_service = env[:service]

        client = ::Sebas::Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil
        params = {"channel" => JSON::Any.new("lark"), "account_id" => JSON::Any.new("feishu-main")}
        ipc_payload = (client.request("accounts.status", params) || raise("no status reply"))["payload"]
        ipc_payload.as_h["health"].as_s.should eq("online")

        response = HTTP::Client.get("http://127.0.0.1:#{http.port}#{query}", headers: headers)
        response.status_code.should eq(200)
        JSON.parse(response.body).should eq(ipc_payload)
        client.close
      ensure
        http.close
        ipc.close
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "renders the CLI status panel (纯函数)" do
      payload = JSON.parse({
        "channel" => "lark", "account_id" => "feishu-main",
        "health" => "online", "bound" => true,
        "token" => {"state" => "valid", "expires_at" => "2026-12-17T11:00:00Z"},
        "rate_limit" => {"rate" => 5.0, "burst" => 5, "buckets" => [1]},
        "last_error" => {"at" => "2026-12-17T09:50:00Z", "operation" => "send", "message" => "boom"},
        "last_success_at" => "2026-12-17T09:55:00Z",
        "last_event_at" => "2026-12-17T09:56:00Z",
      }.to_json)
      text = ::Sebas::Platform::CLI::AccountsCommand.render_status(payload)
      text.should contain("lark/feishu-main")
      text.should contain("online")
      text.should contain("token: valid (expires 2026-12-17T11:00:00Z)")
      text.should contain("buckets=1")
      text.should contain("last_error: 2026-12-17T09:50:00Z send boom")

      # null 段（未绑定）：token/rate_limit/last_error 为 null，渲染不崩、只给标题行
      unbound = JSON.parse({
        "channel" => "email", "account_id" => "mail-x",
        "health" => "unbound", "bound" => false,
        "token" => nil, "rate_limit" => nil, "last_error" => nil,
        "last_success_at" => nil, "last_event_at" => nil,
      }.to_json)
      text = ::Sebas::Platform::CLI::AccountsCommand.render_status(unbound)
      text.should contain("email/mail-x\tunbound\tbound=false")
      text.should_not contain("token:")
      text.should_not contain("rate_limit:")
      text.should_not contain("last_error:")
    end
  end
end
