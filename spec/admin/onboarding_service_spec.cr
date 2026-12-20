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
end
