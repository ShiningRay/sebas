# spec-external-ok: FakeProvider 的 domain 返回真实平台域 accounts.feishu.cn，覆盖 onboarding 域语义（域切换/白名单形状），零请求（#855）
require "spec"
require "file_utils"
require "yaml"
require "../../src/platform/keys/win_credential_manager"
require "../../src/admin/service/onboarding"
require "../../src/platform/setup/transaction"

alias OSV = Sebas::Admin::Service::OnboardingService
alias ONB = Sebas::Platform::Onboarding
alias OPK = Sebas::Platform::Keys

# 脚本化适配器：回放预置 poll 结果，不联网（与 accounts_qr_spec 同款形状，
# 类名/别名区分避免 spec 全量编译时的重名冲突）。
class ScriptedOnboardProvider < ONB::Provider
  getter device_code : String = "dev-svc-1"

  def initialize(@poll_outcomes : Array(ONB::PollOutcome),
                 @credentials : Hash(String, String) = {"app_id" => "svc_qr", "app_secret" => "sec_svc"},
                 @creator : String? = "ou_scan")
  end

  def platform : String
    "feishu.cn"
  end

  def begin_authorization(now : Int64) : ONB::BeginResult
    ONB::BeginResult.new(verification_url: "https://example.test/qr", expires_in: 600,
      interval: 5, domain: "https://accounts.feishu.cn")
  end

  def poll(state : ONB::PollState) : ONB::PollOutcome
    @poll_outcomes.shift? || ONB::PollOutcome.new(ONB::PollStatus::Waiting)
  end

  def credentials : Hash(String, String)
    @credentials.dup
  end

  def creator : String?
    @creator
  end
end

# poll 即抛：验证服务层异常收会话语义（与 CLI Flow fail-fast 同口径）。
class ExplodingOnboardProvider < ScriptedOnboardProvider
  def poll(state : ONB::PollState) : ONB::PollOutcome
    raise ::Exception.new("boom from provider")
  end
end

class FakeOnboardProber < ONB::Prober
  def initialize(@result : ONB::ProbeResult)
  end

  def probe(channel : String, platform : String?, credentials : Hash(String, String)) : ONB::ProbeResult
    @result
  end
end

private record OSEnv, root : Path, config_path : Path, data_dir : Path

# 与 accounts_qr_spec 同款基座：Setup 事务建立合法最小配置（provider+凭据+agent）。
private def os_env(name : String) : OSEnv
  root = Path[Dir.tempdir, "sebas-onboarding-svc", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  config_path = root / "cfg" / "config.yaml"
  data_dir = root / "data"
  vault = OPK::EncryptedFileVault.open(data_dir / "secrets.vault", nil)
  answers = ::Sebas::Platform::Setup::Answers.new(
    provider_id: "deepseek", model: "deepseek-chat",
    channels: [] of ::Sebas::Platform::Setup::ChannelAccount).with_credential("sk-provider")
  outcome = ::Sebas::Platform::Setup::Transaction.open(config_path, data_dir, vault).commit(answers)
  raise "base config commit failed: #{outcome.errors}" unless outcome.ready
  OSEnv.new(root, config_path, data_dir)
end

private def os_params(hash : Hash(String, String)) : JSON::Any
  JSON.parse(hash.to_json)
end

# reload 记录器：记录每次收到的候选全文（断言落地后热生效被调用）。
private class ReloadRecorder
  getter calls = [] of String

  def call(text : String) : ::Sebas::Platform::Config::ReloadResult
    @calls << text
    ::Sebas::Platform::Config::ReloadResult.new(accepted: true, errors: [] of String,
      restart_required: [] of String, degraded: [] of String)
  end
end

private def os_service(env : OSEnv, provider : ONB::Provider,
                       prober : ONB::Prober? = FakeOnboardProber.new(ONB::ProbeResult.ok),
                       reload : (ReloadRecorder | ReloadRejector)? = nil, clock : Proc(Int64)? = nil) : OSV
  vault = OPK::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
  OSV.new(env.config_path, env.data_dir, vault,
    reload ? ->(text : String) { reload.call(text) } : nil,
    prober,
    ->(_c : String) { provider.as(ONB::Provider?) },
    clock,
    -> { "attempt-#{Random::Secure.hex(4)}" })
end

private def os_payload(result : ::Sebas::Admin::Service::Result) : Hash(String, JSON::Any)
  result.payload || raise "expected payload: #{result.error}"
end

private def begin_ok(service : OSV, channel : String = "lark",
                     account_id : String = "team") : Hash(String, JSON::Any)
  result = service.begin_session(os_params({
    "channel" => channel, "account_id" => account_id,
  }))
  result.ok?.should be_true
  os_payload(result)
end

class VerifyCapableOnboardProvider < ScriptedOnboardProvider
  getter verify_codes = [] of String
  getter verify_calls = 0
  getter _credentials : Hash(String, String)? = nil
  getter _metadata : Hash(String, String) = {} of String => String

  def initialize(poll_outcomes, @verify_outcomes : Array(ONB::PollOutcome))
    super(poll_outcomes)
  end

  @_platform : String? = nil

  def platform : String
    @_platform || "feishu.cn"
  end

  def _platform=(v : String)
    @_platform = v
  end

  def credentials : Hash(String, String)
    @_credentials || super
  end

  def _credentials=(v : Hash(String, String))
    @_credentials = v
  end

  def verify_capable? : Bool
    true
  end

  def platform_metadata : Hash(String, String)
    @_metadata
  end

  def _metadata=(v : Hash(String, String))
    @_metadata = v
  end

  def verify(code : String, state : ONB::PollState) : ONB::PollOutcome
    @verify_calls += 1
    @verify_codes << code
    @verify_outcomes.shift? || ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired)
  end
end

# 单活会话只有当前 id：begin 回执里的 attempt_id 即当前会话
# （复用既有 begin_ok 助手，别处无 attempt_id 来源）。
private def begin_attempt_id(service : OSV) : String
  begin_ok(service)["attempt_id"].as_s
end

private def vr_service(env : OSEnv, provider : VerifyCapableOnboardProvider, clock = nil) : OSV
  os_service(env, provider, clock: clock)
end

describe OSV do
  it "begin 回 URL/间隔/平台；device_code 与凭据不出现在载荷" do
    env = os_env("begin")
    service = os_service(env, ScriptedOnboardProvider.new([] of ONB::PollOutcome))
    payload = begin_ok(service)
    payload["verification_url"].as_s.should eq("https://example.test/qr")
    payload["platform"].as_s.should eq("feishu.cn")
    payload["interval"].as_i.should eq(5)
    payload["attempt_id"].as_s.should_not be_empty
    qr = payload["qr_matrix"].as_a
    qr.size.should be >= 21
    qr.all? { |row| row.as_s.size == qr[0].as_s.size && row.as_s.chars.all? { |char| char == '0' || char == '1' } }.should be_true
    payload.has_key?("device_code").should be_false
    payload.to_s.should_not contain("dev-svc-1")
    payload.to_s.should_not contain("sec_svc")
  end

  it "参数校验：未支持渠道、非法 account_id、缺字段均 invalid" do
    env = os_env("guards")
    service = os_service(env, ScriptedOnboardProvider.new([] of ONB::PollOutcome))
    service.begin_session(os_params({"channel" => "email", "account_id" => "mail"})).ok?.should be_false
    service.begin_session(os_params({"channel" => "lark", "account_id" => "BAD/ID"})).ok?.should be_false
    service.begin_session(os_params({"channel" => "lark"})).ok?.should be_false
  end

  it "同渠道单活：新 begin 使旧 attempt 失效" do
    env = os_env("single")
    service = os_service(env, ScriptedOnboardProvider.new([] of ONB::PollOutcome))
    first = begin_ok(service)
    second = begin_ok(service)
    service.poll(os_params({"attempt_id" => first["attempt_id"].as_s})).ok?.should be_false
    os_payload(service.poll(os_params({"attempt_id" => second["attempt_id"].as_s})))["status"].as_s.should eq("waiting")
  end

  it "solo 模式 onboarding.begin 省略 agent_id 时默认绑定唯一 agent" do
    env = os_env("solo-default-agent")
    File.write(env.config_path, <<-YAML)
      mode: solo
      agents:
        assistant:
          model: fake/chat
      YAML
    previous = ::Sebas::Platform::Config::CURRENT.get
    ::Sebas::Platform::Config::CURRENT.set(
      ::Sebas::Platform::Config::Loader.load(env.config_path, config_dir: env.config_path.parent))
    begin
      provider = ScriptedOnboardProvider.new([ONB::PollOutcome.new(ONB::PollStatus::Authorized)])
      service = os_service(env, provider)
      attempt = begin_ok(service)["attempt_id"].as_s
      payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
      payload["status"].as_s.should eq("accepted")
      payload["ok"].as_bool.should be_true

      doc = YAML.parse(File.read(env.config_path))
      doc["bindings"].as_a.any? do |b|
        b["channel"].as_s == "lark" && b["account"].as_s == "team" &&
          b["peer"].as_s == "ou_scan" && b["agent"].as_s == "assistant"
      end.should be_true
      loaded = ::Sebas::Platform::Config::Loader.load(env.config_path, config_dir: env.config_path.parent)
      loaded.solo_agent_id.should eq("assistant")
    ensure
      ::Sebas::Platform::Config::CURRENT.set(previous)
    end
  end

  it "poll slow_down 返回加宽后的间隔" do
    env = os_env("slow")
    provider = ScriptedOnboardProvider.new([ONB::PollOutcome.new(ONB::PollStatus::SlowDown, interval_delta: 5)])
    service = os_service(env, provider)
    attempt = begin_ok(service)["attempt_id"].as_s
    payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
    payload["status"].as_s.should eq("slow_down")
    payload["interval"].as_i.should eq(10)
  end

  it "poll denied 收会话；未知 attempt 404" do
    env = os_env("terminal")
    provider = ScriptedOnboardProvider.new([ONB::PollOutcome.new(ONB::PollStatus::Denied)])
    service = os_service(env, provider)
    attempt = begin_ok(service)["attempt_id"].as_s
    os_payload(service.poll(os_params({"attempt_id" => attempt})))["status"].as_s.should eq("denied")
    service.poll(os_params({"attempt_id" => attempt})).ok?.should be_false
    service.poll(os_params({"attempt_id" => "nope"})).ok?.should be_false
  end

  it "过期会话：poll 回 expired 且会话被收" do
    env = os_env("expired")
    t = 1000_i64
    service = os_service(env, ScriptedOnboardProvider.new([] of ONB::PollOutcome), clock: -> { t })
    attempt = begin_ok(service)["attempt_id"].as_s
    t = 2000_i64
    os_payload(service.poll(os_params({"attempt_id" => attempt})))["status"].as_s.should eq("expired")
    service.poll(os_params({"attempt_id" => attempt})).ok?.should be_false
  end

  it "authorized 全链落地：vault+credential_refs+绑定写盘，reload 被调，回 accepted" do
    env = os_env("accepted")
    reload = ReloadRecorder.new
    provider = ScriptedOnboardProvider.new([ONB::PollOutcome.new(ONB::PollStatus::Authorized)])
    service = os_service(env, provider, reload: reload)
    attempt = begin_ok(service)["attempt_id"].as_s
    payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
    payload["status"].as_s.should eq("accepted")
    payload["ok"].as_bool.should be_true
    payload["restart_required"].as_a.should be_empty

    text = File.read(env.config_path)
    text.should contain("keyring:lark/team/app_id")
    doc = YAML.parse(text)
    doc["bindings"].as_a.any? do |b|
      b["channel"].as_s == "lark" && b["account"].as_s == "team" &&
        b["peer"].as_s == "ou_scan" && b["agent"].as_s == "main"
    end.should be_true
    reload.calls.size.should eq(1)
    vault = OPK::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
    vault.reload!
    vault.get("lark", "team", "app_id").should eq("svc_qr")
    service.poll(os_params({"attempt_id" => attempt})).ok?.should be_false
  end

  it "同账号异凭据：先回 overwrite_required 保留授权，确认 overwrite 后才覆盖并 reload" do
    env = os_env("overwrite")
    reload = ReloadRecorder.new
    first = os_service(env, ScriptedOnboardProvider.new(
      [ONB::PollOutcome.new(ONB::PollStatus::Authorized)],
      credentials: {"app_id" => "svc_qr", "app_secret" => "sec_old"}), reload: reload)
    first_attempt = begin_ok(first)["attempt_id"].as_s
    os_payload(first.poll(os_params({"attempt_id" => first_attempt})))["status"].as_s.should eq("accepted")

    second = os_service(env, ScriptedOnboardProvider.new(
      [ONB::PollOutcome.new(ONB::PollStatus::Authorized)],
      credentials: {"app_id" => "svc_qr", "app_secret" => "sec_new"}), reload: reload)
    attempt = begin_ok(second)["attempt_id"].as_s
    pending = os_payload(second.poll(os_params({"attempt_id" => attempt})))
    pending["status"].as_s.should eq("overwrite_required")
    pending["overwrite_required"].as_bool.should be_true
    pending["ok"].as_bool.should be_false
    reload.calls.size.should eq(1)

    again = os_payload(second.poll(os_params({"attempt_id" => attempt})))
    again["status"].as_s.should eq("overwrite_required")
    confirmed = JSON.parse(%({"attempt_id": #{attempt.to_json}, "overwrite": true}))
    accepted = os_payload(second.poll(confirmed))
    accepted["status"].as_s.should eq("accepted")
    accepted["reload"].as_s.should eq("applied")
    reload.calls.size.should eq(2)

    vault = OPK::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
    vault.reload!
    vault.get("lark", "team", "app_secret").should eq("sec_new")
    second.poll(os_params({"attempt_id" => attempt})).ok?.should be_false
  end

  it "探测失败 → unverified 成功态，账号已写入不回滚" do
    env = os_env("unverified")
    provider = ScriptedOnboardProvider.new([ONB::PollOutcome.new(ONB::PollStatus::Authorized)])
    service = os_service(env, provider,
      prober: FakeOnboardProber.new(ONB::ProbeResult.failed("connection refused")), reload: ReloadRecorder.new)
    attempt = begin_ok(service)["attempt_id"].as_s
    payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
    payload["status"].as_s.should eq("unverified")
    payload["ok"].as_bool.should be_true
    File.read(env.config_path).should contain("keyring:lark/team/app_id")
  end

  it "setup 锁占用 → failed 回执可重试且会话保留，锁释放后重试成功" do
    env = os_env("lockheld")
    provider = ScriptedOnboardProvider.new(
      [ONB::PollOutcome.new(ONB::PollStatus::Authorized), ONB::PollOutcome.new(ONB::PollStatus::Authorized)])
    service = os_service(env, provider)
    attempt = begin_ok(service)["attempt_id"].as_s
    lock = ::Sebas::Platform::Setup::Lock.acquire(env.data_dir,
      ::Sebas::Platform::Setup::Staging.marker_path(env.config_path.parent), wait: 0.seconds)
    begin
      payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
      payload["status"].as_s.should eq("failed")
      payload["message"].as_s.should contain("setup")
      payload["retryable"].as_bool.should be_true
      File.read(env.config_path).should_not contain("lark:")

      lock.release(prune: true)
      payload2 = os_payload(service.poll(os_params({"attempt_id" => attempt})))
      payload2["status"].as_s.should eq("accepted")
    ensure
      lock.release(prune: true) unless lock.released?
    end
  end

  it "provider 异常 → failed 收会话" do
    env = os_env("raise")
    service = os_service(env, ExplodingOnboardProvider.new([] of ONB::PollOutcome))
    attempt = begin_ok(service)["attempt_id"].as_s
    payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
    payload["status"].as_s.should eq("failed")
    payload["message"].as_s.should contain("boom")
    service.poll(os_params({"attempt_id" => attempt})).ok?.should be_false
  end

  it "agent_id 缺省落 main 绑定；cancel 收在途会话" do
    env = os_env("cancel")
    reload = ReloadRecorder.new
    provider = ScriptedOnboardProvider.new(
      [ONB::PollOutcome.new(ONB::PollStatus::Authorized), ONB::PollOutcome.new(ONB::PollStatus::Waiting)])
    service = os_service(env, provider, reload: reload)
    attempt = begin_ok(service, account_id: "team2")["attempt_id"].as_s
    payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
    payload["status"].as_s.should eq("accepted")
    doc = YAML.parse(File.read(env.config_path))
    doc["bindings"].as_a.any? { |b| b["account"].as_s == "team2" && b["agent"].as_s == "main" }.should be_true

    # completed 会话已在落地时收掉；对在途会话 cancel 才有效
    service.poll(os_params({"attempt_id" => attempt})).ok?.should be_false
    waiting = begin_ok(service)["attempt_id"].as_s
    os_payload(service.cancel(os_params({"attempt_id" => waiting})))["status"].as_s.should eq("cancelled")
    service.poll(os_params({"attempt_id" => waiting})).ok?.should be_false
  end
end

# reload 拒绝记录器（#876 ReloadFailed）：返回 accepted=false + 错误摘要。
private class ReloadRejector
  getter calls = [] of String

  def call(text : String) : ::Sebas::Platform::Config::ReloadResult
    @calls << text
    ::Sebas::Platform::Config::ReloadResult.new(accepted: false,
      errors: ["config apply failed: account pump broke"], restart_required: [] of String,
      degraded: [] of String)
  end
end

describe OSV do
  it "reload 被拒 → 回执 reload=failed 且保留错误摘要，不被 ok? 吞掉（#876 ReloadFailed）" do
    env = os_env("reload-reject")
    reload = ReloadRejector.new
    provider = ScriptedOnboardProvider.new([ONB::PollOutcome.new(ONB::PollStatus::Authorized)])
    service = os_service(env, provider, reload: reload)
    attempt = begin_ok(service, "lark", "team-rr")["attempt_id"].as_s
    payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
    payload["ok"].as_bool.should be_true # 落地（写盘）成功
    # 回执三态：配置已写盘 ≠ 运行态已生效——reload=failed 且错误摘要保留
    payload["reload"].as_s.should eq("failed")
    payload["reload_errors"].as_a.map(&.as_s).should contain("config apply failed: account pump broke")
  end

  it "reload 抛异常 → 归一 failed ReloadResult，错误摘要随回执透出（#876）" do
    env = os_env("reload-raise")
    provider = ScriptedOnboardProvider.new([ONB::PollOutcome.new(ONB::PollStatus::Authorized)])
    vault = OPK::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
    raising = ->(_text : String) { raise "channel registry explode" }
    service = OSV.new(env.config_path, env.data_dir, vault, raising,
      FakeOnboardProber.new(ONB::ProbeResult.ok),
      ->(_c : String) { provider.as(ONB::Provider?) },
      nil, -> { "attempt-#{Random::Secure.hex(4)}" })
    attempt = begin_ok(service, "lark", "team-rx")["attempt_id"].as_s
    payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
    payload["reload"].as_s.should eq("failed")
    payload["reload_errors"].as_a.map(&.as_s).join.should contain("channel registry explode")
  end

  it "reload 通过 → 回执 reload=applied（#876 区分两态的对照面）" do
    env = os_env("reload-ok")
    reload = ReloadRecorder.new
    provider = ScriptedOnboardProvider.new([ONB::PollOutcome.new(ONB::PollStatus::Authorized)])
    service = os_service(env, provider, reload: reload)
    attempt = begin_ok(service, "lark", "team-ro")["attempt_id"].as_s
    payload = os_payload(service.poll(os_params({"attempt_id" => attempt})))
    payload["reload"].as_s.should eq("applied")
    payload["reload_errors"].as_a.should be_empty
  end

  describe "onboarding.verify（M10.2-WP1 #875）" do
    it "全链：verification_required → 错一次 → 受理 → 落地成功；验证码不落盘" do
      provider = VerifyCapableOnboardProvider.new(
        [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired),
         ONB::PollOutcome.new(ONB::PollStatus::Waiting),
         ONB::PollOutcome.new(ONB::PollStatus::Authorized)],
        [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired),
         ONB::PollOutcome.new(ONB::PollStatus::Waiting)])
      env = os_env("verify-a")
      config_before = File.read(env.config_path)
      now = 1_700_000_000_i64
      service = vr_service(env, provider, clock: -> { now })
      code = "135790"
      all_responses = [] of String

      attempt_id = begin_attempt_id(service)
      r1 = service.poll(os_params({"attempt_id" => attempt_id}))
      r1.ok?.should be_true
      p1 = os_payload(r1)
      p1["status"].as_s.should eq("verification_required")
      p1["verify_max"].as_i.should eq(3)
      all_responses << r1.payload.to_s

      r2 = service.verify(os_params({"attempt_id" => attempt_id, "code" => "24680"}))
      r2.ok?.should be_true
      os_payload(r2)["status"].as_s.should eq("verification_required")
      os_payload(r2)["verify_failure"].as_i.should eq(1)
      all_responses << r2.payload.to_s

      now += 30
      r3 = service.verify(os_params({"attempt_id" => attempt_id, "code" => code}))
      r3.ok?.should be_true
      os_payload(r3)["status"].as_s.should eq("polling")
      all_responses << r3.payload.to_s

      r4 = service.poll(os_params({"attempt_id" => attempt_id}))
      os_payload(r4)["status"].as_s.should eq("waiting")
      r5 = service.poll(os_params({"attempt_id" => attempt_id}))
      os_payload(r5)["status"].as_s.should eq("accepted") # 落地回执
      provider.verify_calls.should eq(2)
      provider.verify_codes.should eq(["24680", code])

      # 验证码不落盘：全部回执与配置都不含码文本；落地确实发生
      all_responses.join("\n").should_not contain(code)
      all_responses.join("\n").should_not contain("24680")
      File.read(env.config_path).should_not contain(code)
      config_before.should_not eq(File.read(env.config_path))
    end

    it "连错达上限转 failed 且不写凭据；会话收口后 verify 不再触平台" do
      provider = VerifyCapableOnboardProvider.new(
        [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired)],
        [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired)] * 5)
      env = os_env("verify-b")
      config_before = File.read(env.config_path)
      now = 1_800_000_000_i64
      service = vr_service(env, provider, clock: -> { now })
      attempt_id = begin_attempt_id(service)
      service.poll(os_params({"attempt_id" => attempt_id}))

      {"111111", "222222", "333333"}.each_with_index do |wrong, i|
        now += 30
        r = service.verify(os_params({"attempt_id" => attempt_id, "code" => wrong}))
        r.ok?.should be_true
        if i == 2
          os_payload(r)["status"].as_s.should eq("failed")
          os_payload(r)["message"].as_s.should contain("上限 3 次")
        else
          os_payload(r)["status"].as_s.should eq("verification_required")
        end
      end
      r4 = service.verify(os_params({"attempt_id" => attempt_id, "code" => "444444"}))
      r4.ok?.should be_false
      r4.error.to_s.should contain("not_found") # 会话已收口

      provider.verify_calls.should eq(3)                  # 上限后平台零调用
      File.read(env.config_path).should eq(config_before) # 未写凭据：配置零变化
    end

    it "跨 attempt 提交被拒（新 begin 顶掉旧会话后旧 id 404）" do
      provider = VerifyCapableOnboardProvider.new(
        [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired),
         ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired)],
        [ONB::PollOutcome.new(ONB::PollStatus::Waiting)])
      env = os_env("verify-c")
      service = vr_service(env, provider)
      old_id = begin_attempt_id(service)
      service.poll(os_params({"attempt_id" => old_id}))
      new_id = begin_attempt_id(service) # 同渠道单活：旧会话即刻失效
      new_id.should_not eq(old_id)
      r = service.verify(os_params({"attempt_id" => old_id, "code" => "999999"}))
      r.ok?.should be_false
      r.error.to_s.should contain("not_found")
    end

    it "并发/重复提交只有一次生效：受理后相位闸拒绝后续提交" do
      provider = VerifyCapableOnboardProvider.new(
        [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired)],
        [ONB::PollOutcome.new(ONB::PollStatus::Waiting),
         ONB::PollOutcome.new(ONB::PollStatus::Waiting)])
      env = os_env("verify-d")
      service = vr_service(env, provider)
      attempt_id = begin_attempt_id(service)
      service.poll(os_params({"attempt_id" => attempt_id}))

      r1 = service.verify(os_params({"attempt_id" => attempt_id, "code" => "111111"}))
      r1.ok?.should be_true
      os_payload(r1)["status"].as_s.should eq("polling")
      provider.verify_calls.should eq(1)

      r2 = service.verify(os_params({"attempt_id" => attempt_id, "code" => "222222"}))
      r2.ok?.should be_false
      r2.error.to_s.should contain("无待验证的验证码")
      provider.verify_calls.should eq(1) # 第二次未触平台：单次生效
    end

    it "限速：窗口内提交 429 不计数，过窗后可再提交" do
      provider = VerifyCapableOnboardProvider.new(
        [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired)],
        [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired),
         ONB::PollOutcome.new(ONB::PollStatus::Waiting)])
      env = os_env("verify-e")
      now = 1_000_000_i64
      service = vr_service(env, provider, clock: -> { now })
      attempt_id = begin_attempt_id(service)
      service.poll(os_params({"attempt_id" => attempt_id}))

      r1 = service.verify(os_params({"attempt_id" => attempt_id, "code" => "111111"}))
      r1.ok?.should be_true # 错误码：连错计数 1
      os_payload(r1)["verify_failure"].as_i.should eq(1)

      now += 2
      r2 = service.verify(os_params({"attempt_id" => attempt_id, "code" => "222222"}))
      r2.ok?.should be_false
      r2.error.to_s.should contain("rate limited")
      r2.status.should eq(429)

      now += 10
      r3 = service.verify(os_params({"attempt_id" => attempt_id, "code" => "333333"}))
      r3.ok?.should be_true
      os_payload(r3)["status"].as_s.should eq("polling")
      provider.verify_calls.should eq(2)
    end

    it "非 verify 渠道与格式非法：invalid 拒绝，不触平台" do
      provider = ScriptedOnboardProvider.new(
        [ONB::PollOutcome.new(ONB::PollStatus::Waiting)])
      env = os_env("verify-f")
      service = os_service(env, provider)
      attempt_id = begin_attempt_id(service)
      r = service.verify(os_params({"attempt_id" => attempt_id, "code" => "123456"}))
      r.ok?.should be_false
      r.error.to_s.should contain("不支持验证码验证")

      venv = os_env("verify-g")
      vprovider = VerifyCapableOnboardProvider.new(
        [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired)],
        [] of ONB::PollOutcome)
      vservice = vr_service(venv, vprovider)
      vid = begin_attempt_id(vservice)
      vservice.poll(os_params({"attempt_id" => vid}))
      bad1 = vservice.verify(os_params({"attempt_id" => vid, "code" => "abc"}))
      bad1.ok?.should be_false
      bad1.error.to_s.should contain("4-8 digits")
      bad2 = vservice.verify(os_params({"attempt_id" => vid, "code" => "123"}))
      bad2.ok?.should be_false
      vprovider.verify_calls.should eq(0) # 格式闸在平台调用之前
    end
  end

  it "weixin 渠道经 onboarding 面可达：begin/poll verification_required/verify 全链（#877）" do
    provider = VerifyCapableOnboardProvider.new(
      [ONB::PollOutcome.new(ONB::PollStatus::VerificationRequired),
       ONB::PollOutcome.new(ONB::PollStatus::Waiting),
       ONB::PollOutcome.new(ONB::PollStatus::Authorized)],
      [ONB::PollOutcome.new(ONB::PollStatus::Waiting)])
    provider._platform = "ilinkai.weixin.qq.com"
    provider._credentials = {"bot_token" => "sec_wx"}
    provider._metadata = {"bot_id" => "wxbot@im.bot", "api_base_url" => "https://ilinkai.weixin.qq.com"}
    env = os_env("verify-wx")
    now = 1_900_000_000_i64
    service = os_service(env, provider, clock: -> { now })
    result = service.begin_session(os_params({"channel" => "weixin", "account_id" => "personal"}))
    result.ok?.should be_true
    attempt_id = os_payload(result)["attempt_id"].as_s

    r1 = service.poll(os_params({"attempt_id" => attempt_id}))
    os_payload(r1)["status"].as_s.should eq("verification_required")

    now += 30
    r2 = service.verify(os_params({"attempt_id" => attempt_id, "code" => "654321"}))
    r2.ok?.should be_true
    os_payload(r2)["status"].as_s.should eq("polling")

    r3 = service.poll(os_params({"attempt_id" => attempt_id}))
    os_payload(r3)["status"].as_s.should eq("waiting")
    r4 = service.poll(os_params({"attempt_id" => attempt_id}))
    payload = os_payload(r4)
    payload["status"].as_s.should eq("accepted")
    payload["channel"].as_s.should eq("weixin")
    payload["account_id"].as_s.should eq("personal")
  end
end

# 钉钉账本只存在于 gateway 进程（M10.3-WP5 #891）：默认 provider 解析必须
# 真的构造 Dingtalk::Provider（而非“当前平台不支持”），并用假 transport 覆盖
# begin→poll→Landing 全链；不联网。
class SvcDingtalkTransport < ONB::Dingtalk::Transport
  getter calls = [] of String

  def post_json(url : String, body : Hash(String, JSON::Any),
                timeout_s : Int32) : ONB::Dingtalk::HttpResult
    @calls << url
    payload = if url.ends_with?("/app/registration/init")
                %({"errcode":0,"nonce":"nonce-dt-1"})
              elsif url.ends_with?("/app/registration/begin")
                %({"errcode":0,"device_code":"dt-device-1","verification_uri_complete":"https://example.test/dingtalk-qr","expires_in":300,"interval":5})
              elsif url.ends_with?("/app/registration/poll")
                %({"errcode":0,"status":"SUCCESS","client_id":"dt-client-1","client_secret":"dt-secret-1"})
              else
                %({"errcode":0})
              end
    ONB::Dingtalk::HttpResult.new(200, payload)
  end
end

describe OSV do
  it "dingtalk 走默认 provider（不再报不支持）：begin/poll 全链 → Landing 写盘与 reload" do
    env = os_env("dingtalk-service")
    reload = ReloadRecorder.new
    transport = SvcDingtalkTransport.new
    vault = OPK::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
    service = OSV.new(env.config_path, env.data_dir, vault,
      ->(text : String) { reload.call(text) },
      FakeOnboardProber.new(ONB::ProbeResult.ok),
      nil,
      nil,
      -> { "attempt-dt" },
      transport)

    begun = service.begin_session(os_params({"channel" => "dingtalk", "account_id" => "bot1"}))
    begun.ok?.should be_true
    begin_payload = os_payload(begun)
    begin_payload["attempt_id"].as_s.should eq("attempt-dt")
    begin_payload["verification_url"].as_s.should eq("https://example.test/dingtalk-qr")
    begin_payload["platform"].as_s.should eq("dingtalk")

    polled = service.poll(os_params({"attempt_id" => "attempt-dt"}))
    polled.ok?.should be_true
    payload = os_payload(polled)
    payload["status"].as_s.should eq("accepted")
    payload["channel"].as_s.should eq("dingtalk")
    payload["account_id"].as_s.should eq("bot1")
    payload["ok"].as_bool.should be_true
    payload["message"].as_s.should contain("accepted")
    transport.calls.size.should eq(3) # init + begin + poll

    text = File.read(env.config_path)
    text.should contain("keyring:dingtalk/bot1/client_id")
    text.should contain("keyring:dingtalk/bot1/client_secret")
    doc = YAML.parse(text)
    accounts = doc["channels"]["dingtalk"]["accounts"].as_a
    account = accounts.find! { |a| a["id"].as_s == "bot1" }
    account["client_id"].as_s.should eq("dt-client-1")
    reload.calls.size.should eq(1)

    vault.reload!
    vault.get("dingtalk", "bot1", "client_id").should eq("dt-client-1")
    vault.get("dingtalk", "bot1", "client_secret").should eq("dt-secret-1")

    # 会话已收：同 attempt 再 poll 不再落盘。
    again = service.poll(os_params({"attempt_id" => "attempt-dt"}))
    again.ok?.should be_false
  end
end
