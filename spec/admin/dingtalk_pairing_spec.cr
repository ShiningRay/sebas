# spec-external-ok: 钉钉 owner 配对协调器断言，纯 SQLite + 注入时钟/绑定写替身，
# 零网络、零真实凭据（M10.3-WP4 #890；契约 §7.3/§8/§10）。
require "spec"
require "json"
require "log"
require "file_utils"
require "../../src/admin/service/dingtalk_pairing"
require "../../src/channels/dingtalk/dingtalk"
require "../../src/channels/dingtalk/pairing_code"
require "../../src/platform/store/store"
require "../../src/platform/store/dingtalk_pairing_store"

alias DpSvc = Sebas::Admin::Service::DingtalkPairingService
alias DpRes = Sebas::Admin::Service::Result
alias DpCode = Sebas::Channels::Dingtalk::PairingCode
alias DpNorm = Sebas::Channels::Dingtalk::NormalizedInbound

class DpClock
  property now : ::Time

  def initialize(@now : ::Time)
  end
end

class DpEnv
  getter root : Path
  getter db_store : ::Sebas::Platform::Store::Store
  getter pairing_store : ::Sebas::Platform::Store::DingtalkPairingStore
  getter clock : DpClock
  getter bindings : Array(::Sebas::Platform::Config::BindingConfig)
  getter calls : Array({String, String, String})
  getter service : DpSvc
  property? fail_bind : Bool = false

  def initialize(tag : String)
    @root = Path[Dir.tempdir, "sebas-dt-pairing-svc", "#{tag}-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(@root)
    Dir.mkdir_p(@root)
    @db_store = ::Sebas::Platform::Store::Store.new(@root / "sebas.db")
    @pairing_store = ::Sebas::Platform::Store::DingtalkPairingStore.new(@db_store.db)
    @clock = DpClock.new(::Time.unix(1_700_000_000_i64))
    @bindings = [] of ::Sebas::Platform::Config::BindingConfig
    @calls = [] of {String, String, String}
    @service = DpSvc.new(
      @pairing_store,
      -> { @bindings },
      -> { [::Sebas::Platform::Config::DingtalkAccount.from_yaml("id: main\nclient_id: ding-app-1\n")] },
      -> { ["main"] },
      ->(account_id : String, peer : String, agent_id : String) do
        @calls << {account_id, peer, agent_id}
        if @fail_bind
          DpRes.failure("bind rejected", 500)
        else
          @bindings << ::Sebas::Platform::Config::BindingConfig.from_yaml(
            "channel: dingtalk\naccount: #{account_id}\npeer: \"#{peer}\"\nagent: #{agent_id}\n")
          DpRes.ok
        end
      end,
      -> { @clock.now },
    )
  end

  def issue(account_id : String = "main", agent_id : String? = nil) : Tuple(String, String)
    params = {} of String => ::JSON::Any
    params["account_id"] = ::JSON::Any.new(account_id)
    params["agent_id"] = ::JSON::Any.new(agent_id) if agent_id
    result = @service.regenerate(::JSON::Any.new(params))
    result.status.should eq(200)
    payload = result.payload || fail("expected regenerate payload")
    {payload["code"].as_s, payload["expires_at"].as_s}
  end

  def active : ::Sebas::Platform::Store::DingtalkPairingRecord
    @pairing_store.active_for("main") || fail("expected active pairing record")
  end

  def close : Nil
    @db_store.close
    FileUtils.rm_rf(@root)
  end
end

private def dp_inbound(sender : String, content : String, group : Bool = false,
                       msg : String = "m1") : DpNorm
  data = {
    "msgId"            => ::JSON::Any.new(msg),
    "msgtype"          => ::JSON::Any.new("text"),
    "conversationType" => ::JSON::Any.new(group ? 2 : 1),
    "conversationId"   => ::JSON::Any.new(group ? "group-1" : "conv-1"),
    "senderStaffId"    => ::JSON::Any.new(sender),
    "text"             => ::JSON::Any.new({"content" => ::JSON::Any.new(content)}),
  } of String => ::JSON::Any
  data["isInAtList"] = ::JSON::Any.new(true) if group
  Sebas::Channels::Dingtalk.normalize_inbound("main", ::JSON::Any.new(data)) || fail("expected normalized inbound")
end

private def dp_wrong(code : String) : String
  wrong = "AAAA-AAAA"
  wrong = "BBBB-BBBB" if DpCode.normalize(wrong) == DpCode.normalize(code)
  wrong
end

describe "钉钉配对码纯函数（M10.3-WP4 #890）" do
  it "生成可读码、归一化容忍连字符/空白/小写并拒绝非法长度与字符" do
    codes = Array.new(20) { DpCode.generate }
    codes.uniq.size.should eq(20)
    codes.each do |code|
      code.size.should eq(DpCode::LENGTH)
      code.each_char { |char| DpCode::ALPHABET.includes?(char).should be_true }
      DpCode.normalize(DpCode.display(code)).should eq(code)
      DpCode.normalize(" #{code[0, 4].downcase}-#{code[4, 4]} ").should eq(code)
    end
    DpCode.normalize("short").should be_nil
    DpCode.normalize("ABCD-EFG0").should be_nil # 0 不在码表
    DpCode.normalize("A" * 65).should be_nil
  end

  it "哈希绑定盐且不可逆、常量时间比较判定一致" do
    salt = "salt-abc"
    code = "ABCD2345"
    hash = DpCode.hash(salt, code)
    hash.should_not contain(code)
    hash.should_not eq(DpCode.hash("salt-other", code))
    DpCode.secure_compare(hash, DpCode.hash(salt, code)).should be_true
    DpCode.secure_compare(hash, DpCode.hash(salt, "ABCD2346")).should be_false
    DpCode.secure_compare(hash, "short").should be_false
  end
end

describe DpSvc do
  it "regenerate 回执只含一次明文码；DB 只存哈希+盐；码/哈希不进日志" do
    env = DpEnv.new("regen")
    mem = Log::MemoryBackend.new
    Log.setup { |config| config.bind "sebas.dingtalk.pairing", :debug, mem }
    begin
      code, expires_at = env.issue
      code.should match(/\A[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}\z/)
      expires_at.should eq("2023-11-14T22:23:20Z")
      row = env.active
      normalized = DpCode.normalize(code) || fail("expected normalized code")
      row.code_hash.should eq(DpCode.hash(row.salt, normalized))
      row.code_hash.should_not eq(normalized)
      row.code_hash.should_not contain(normalized)
      row.agent_id.should eq("main")
      row.status.should eq("active")
      row.expires_at_ms.should eq(1_700_000_000_000_i64 + DpSvc::CODE_TTL_MS)
      logs = mem.entries.map(&.message.to_s).join("\n")
      [code, normalized, row.code_hash, row.salt].each { |secret| logs.should_not contain(secret) }
    ensure
      Log.builder.clear
      env.close
    end
  end

  it "每账号仅一条 active；重发后旧码失效且不影响新码绑定" do
    env = DpEnv.new("stale")
    old_code, _ = env.issue
    old_record = env.active
    env.clock.now += 1.second
    new_code, _ = env.issue
    env.active.id.should_not eq(old_record.id)
    env.pairing_store.find(old_record.id).try(&.status).should eq("superseded")

    env.service.handle_inbound("main", dp_inbound("staff-1", old_code, msg: "m-old")).should be_false
    env.calls.should be_empty
    env.active.failed_attempts.should eq(0)
    env.service.paired?("main").should be_false

    env.service.handle_inbound("main", dp_inbound("staff-2", new_code, msg: "m-new")).should be_false
    env.calls.should eq([{"main", "c2c:staff-2", "main"}])
    env.service.paired?("main").should be_true
    env.close
  end

  it "正确单聊码原子消费并写 exact-peer 绑定；同码不可二次绑定" do
    env = DpEnv.new("bind")
    code, _ = env.issue
    env.service.handle_inbound("main", dp_inbound("staff-1", code, msg: "m1")).should be_false
    env.calls.should eq([{"main", "c2c:staff-1", "main"}])
    env.bindings.size.should eq(1)
    env.bindings.first.peer.should eq("c2c:staff-1")
    env.bindings.first.account.should eq("main")
    env.bindings.first.agent.should eq("main")
    env.pairing_store.active_for("main").should be_nil
    used = env.pairing_store.records_for("main").first
    used.status.should eq("used")

    # 已配对：owner 普通消息放行；同码从任何发送者再来都在落库/Bus 前丢弃。
    env.calls.size.should eq(1)
    env.service.handle_inbound("main", dp_inbound("staff-1", code, msg: "m2")).should be_false
    env.calls.size.should eq(1)
    env.service.handle_inbound("main", dp_inbound("staff-9", code, msg: "m3")).should be_false
    env.calls.size.should eq(1)
    env.service.handle_inbound("main", dp_inbound("staff-1", "hello", msg: "m4")).should be_true
    env.service.handle_inbound("main", dp_inbound("staff-9", "hello", msg: "m5")).should be_false
    env.close
  end

  it "群聊永不参与配对且默认关闭（显式绑定后才放行群聊）" do
    env = DpEnv.new("group")
    code, _ = env.issue
    env.service.handle_inbound("main", dp_inbound("staff-1", code, group: true, msg: "g1")).should be_false
    env.calls.should be_empty
    env.active.failed_attempts.should eq(0)
    env.active.status.should eq("active")

    env.service.handle_inbound("main", dp_inbound("staff-1", code, msg: "p1")).should be_false
    env.calls.size.should eq(1)
    env.service.handle_inbound("main", dp_inbound("staff-1", "hi group", group: true, msg: "g2")).should be_false
    env.bindings << ::Sebas::Platform::Config::BindingConfig.from_yaml(
      "channel: dingtalk\naccount: main\npeer: \"group:group-1\"\nagent: main\n")
    env.service.handle_inbound("main", dp_inbound("staff-1", "hi group", group: true, msg: "g3")).should be_true
    env.close
  end

  it "错码限次且限速：窗口内第 4 次拒绝不计错次，窗口后继续计数直到 exhausted" do
    env = DpEnv.new("limit")
    mem = Log::MemoryBackend.new
    Log.setup { |config| config.bind "sebas.dingtalk.pairing", :debug, mem }
    begin
      code, _ = env.issue
      wrong = dp_wrong(code)
      3.times do |i|
        env.service.handle_inbound("main", dp_inbound("staff-1", wrong, msg: "w#{i}")).should be_false
      end
      row = env.active
      row.failed_attempts.should eq(3)
      row.rate_window_attempts.should eq(3)
      row.status.should eq("active")

      env.service.handle_inbound("main", dp_inbound("staff-1", wrong, msg: "w-rate")).should be_false
      row = env.active
      row.failed_attempts.should eq(3)
      row.rate_window_attempts.should eq(3)

      env.clock.now += 10.seconds
      env.service.handle_inbound("main", dp_inbound("staff-1", wrong, msg: "w4")).should be_false
      row = env.active
      row.failed_attempts.should eq(4)
      row.rate_window_attempts.should eq(1)
      row.status.should eq("active")

      env.service.handle_inbound("main", dp_inbound("staff-1", wrong, msg: "w5")).should be_false
      env.pairing_store.active_for("main").should be_nil
      exhausted = env.pairing_store.records_for("main").first
      exhausted.status.should eq("exhausted")
      exhausted.failed_attempts.should eq(5)
      env.calls.should be_empty

      # 超限失效后即使发正确码也不放行；必须管理面重发。
      env.service.handle_inbound("main", dp_inbound("staff-1", code, msg: "after-limit")).should be_false
      env.calls.should be_empty
      env.service.paired?("main").should be_false
      logs = mem.entries.map(&.message.to_s).join("\n")
      [code, DpCode.normalize(code).to_s, exhausted.code_hash].each { |secret| logs.should_not contain(secret) }
    ensure
      Log.builder.clear
      env.close
    end
  end

  it "超时即失效；重发新码后旧码/过期码均不可绑定" do
    env = DpEnv.new("expiry")
    expired_code, _ = env.issue
    env.clock.now += 10.minutes + 1.second
    env.service.handle_inbound("main", dp_inbound("staff-1", expired_code, msg: "late")).should be_false
    env.pairing_store.active_for("main").should be_nil
    expired = env.pairing_store.records_for("main").first
    expired.status.should eq("expired")
    env.calls.should be_empty

    fresh, _ = env.issue
    env.service.handle_inbound("main", dp_inbound("staff-2", expired_code, msg: "old")).should be_false
    env.calls.should be_empty
    env.service.handle_inbound("main", dp_inbound("staff-2", fresh, msg: "ok")).should be_false
    env.calls.should eq([{"main", "c2c:staff-2", "main"}])
    env.close
  end

  it "绑定写失败仍消耗码（不可重试），失败回执不含码" do
    env = DpEnv.new("bind-fail")
    env.fail_bind = true
    code, _ = env.issue
    env.service.handle_inbound("main", dp_inbound("staff-1", code, msg: "m1")).should be_false
    env.calls.size.should eq(1)
    env.bindings.should be_empty
    env.pairing_store.records_for("main").first.status.should eq("used")
    env.service.handle_inbound("main", dp_inbound("staff-1", code, msg: "m2")).should be_false
    env.calls.size.should eq(1)
    env.service.paired?("main").should be_false
    env.close
  end

  it "管理命令参数/状态校验：未知账号 404、未知 agent 400、已配对 409" do
    env = DpEnv.new("params")
    env.service.regenerate(::JSON::Any.new({"account_id" => ::JSON::Any.new("nope")})).status.should eq(404)
    env.service.regenerate(::JSON::Any.new({"account_id" => ::JSON::Any.new("main"), "agent_id" => ::JSON::Any.new("ghost")})).status.should eq(400)
    env.service.regenerate(::JSON::Any.new({"account_id" => ::JSON::Any.new(7)})).status.should eq(400)
    env.service.regenerate(::JSON::Any.new({"account_id" => ::JSON::Any.new("main")})).status.should eq(200)
    code, _ = env.issue
    env.service.handle_inbound("main", dp_inbound("staff-1", code, msg: "m1")).should be_false
    env.service.regenerate(::JSON::Any.new({"account_id" => ::JSON::Any.new("main")})).status.should eq(409)
    env.close
  end
end
