# spec-external-ok: weixin 扫码回归构造 iLink 固定端点 ilinkai.weixin.qq.com 的账号元数据字面量，Provider 为脚本替身，零请求（#1110）
require "spec"
require "file_utils"
require "yaml"
require "../../../src/sebas"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/setup/session"
require "../../../src/platform/onboarding/accounts_qr"
require "../../../src/admin/ipc/server"

alias QrNS = Sebas::Platform::Onboarding

# 脚本化适配器：回放预置 begin/poll 响应，不联网；clock/sleeper 由测试注入
# （与 flow_spec 的 ScriptedFlowProvider 同款形状）。
class ScriptedQrProvider < QrNS::Provider
  getter device_code : String = "dev-qr-1"

  def initialize(@begin_result : QrNS::BeginResult,
                 @poll_outcomes : Array(QrNS::PollOutcome),
                 @credentials : Hash(String, String) = {"app_id" => "cli_qr", "app_secret" => "sec_qr"},
                 @creator : String? = "ou_scan",
                 @platform_value : String = "feishu.cn",
                 @account_fields : Hash(String, String) = {} of String => String)
  end

  def platform : String
    @platform_value
  end

  def platform_metadata : Hash(String, String)
    @account_fields.dup
  end

  def begin_authorization(now : Int64) : QrNS::BeginResult
    @begin_result
  end

  def poll(state : QrNS::PollState) : QrNS::PollOutcome
    @poll_outcomes.shift? || QrNS::PollOutcome.new(QrNS::PollStatus::Waiting)
  end

  def credentials : Hash(String, String)
    @credentials.dup
  end

  def creator : String?
    @creator
  end
end

# 本地 Flow 的二次验证码：weixin 经 accounts create --qr 时从 stdin 读码，
# 不因缺 verify_reader 直接 failed（M10.2-WP1/WP3 接线回归）。
class VerifyQrProvider < ScriptedQrProvider
  getter codes = [] of String

  def initialize(poll_outcomes : Array(QrNS::PollOutcome))
    super(
      QrNS::BeginResult.new("https://example.test/qr", 300, 5, "ilinkai.weixin.qq.com"),
      poll_outcomes,
      credentials: {"bot_token" => "sec_wx"},
      platform_value: "ilinkai.weixin.qq.com",
      account_fields: {"bot_id" => "wxbot@im.bot", "api_base_url" => "https://ilinkai.weixin.qq.com"})
  end

  def verify_capable? : Bool
    true
  end

  def verify(code : String, state : QrNS::PollState) : QrNS::PollOutcome
    @codes << code
    QrNS::PollOutcome.new(QrNS::PollStatus::Waiting)
  end
end

class FakeQrProber < QrNS::Prober
  getter calls = 0

  def initialize(@result : QrNS::ProbeResult)
  end

  def probe(channel : String, platform : String?, credentials : Hash(String, String)) : QrNS::ProbeResult
    @calls += 1
    @result
  end
end

private record QrEnv, root : Path, config_path : Path, data_dir : Path

# 用既有 Setup 事务建立一份合法的最小配置（provider+凭据+agent+tui binding），
# 与 landing_spec 同款基座。
private def qr_env(name : String) : QrEnv
  root = Path[Dir.tempdir, "sebas-accounts-qr", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  config_path = root / "cfg" / "config.yaml"
  data_dir = root / "data"
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(data_dir / "secrets.vault", nil)
  answers = ::Sebas::Platform::Setup::Answers.new(
    provider_id: "deepseek", model: "deepseek-chat",
    channels: [] of ::Sebas::Platform::Setup::ChannelAccount).with_credential("sk-provider")
  outcome = ::Sebas::Platform::Setup::Transaction.open(config_path, data_dir, vault).commit(answers)
  raise "base config commit failed: #{outcome.errors}" unless outcome.ready
  QrEnv.new(root, config_path, data_dir)
end

private def qr_begin(url : String = "https://example.test/qr") : QrNS::BeginResult
  QrNS::BeginResult.new(url, 300, 5, "feishu.cn")
end

private def qr_poll(status : QrNS::PollStatus) : QrNS::PollOutcome
  QrNS::PollOutcome.new(status)
end

private def qr_provider(outcomes : Array(QrNS::PollOutcome) = [qr_poll(QrNS::PollStatus::Authorized)],
                        credentials : Hash(String, String)? = nil,
                        creator : String? = "ou_scan") : ScriptedQrProvider
  ScriptedQrProvider.new(qr_begin, outcomes, credentials: credentials || {"app_id" => "cli_qr", "app_secret" => "sec_qr"},
    creator: creator)
end

# clock/sleeper 全部注入：不真等轮询间隔；keyring nil（主密钥走 master.key 文件）。
private def qr_run(env : QrEnv, args : Array(String), stdout : IO,
                   provider : QrNS::Provider? = nil,
                   prober : QrNS::Prober? = nil,
                   factory : Proc(String, QrNS::Provider?)? = nil,
                   keyring = nil, stdin : String = "") : Int32
  provider_factory = factory || (provider ? ->(_channel : String) { provider.as(QrNS::Provider) } : nil)
  QrNS::AccountsQr.run(args, env.data_dir, env.config_path, stdout: stdout,
    provider_factory: provider_factory,
    prober: prober, keyring: keyring,
    clock: -> { 1000_i64 }, sleeper: ->(_span : Time::Span) { nil },
    stdin: IO::Memory.new(stdin))
end

describe QrNS::AccountsQr do
  it "授权成功：经共享 Landing 写 vault+credential_refs+绑定，探测通过 Accepted，输出无 secret/设备码" do
    env = qr_env("ok")
    stdout = IO::Memory.new
    code = qr_run(env, ["--qr", "lark/team", "--agent", "main"], stdout,
      provider: qr_provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code.should eq(0)
    text = File.read(env.config_path)
    text.should contain("keyring:lark/team/app_id")
    text.should contain("keyring:lark/team/app_secret")
    text.should_not contain("sec_qr")
    doc = YAML.parse(File.read(env.config_path))
    doc["channels"]["lark"]["accounts"][0]["receive"].as_s.should eq("ws-longconn")
    bindings = doc["bindings"].as_a
    bindings.any? do |b|
      b["channel"].as_s == "lark" && b["account"].as_s == "team" &&
        b["peer"].as_s == "ou_scan" && b["agent"].as_s == "main"
    end.should be_true
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
    vault.reload!
    vault.get("lark", "team", "app_id").should eq("cli_qr")
    vault.get("lark", "team", "app_secret").should eq("sec_qr")
    output = stdout.to_s
    output.should contain("lark/team")
    output.should_not contain("sec_qr")
    output.should_not contain("dev-qr-1")
  end

  it "weixin 扫码：挂到 weixin/personal 的元数据 bot_id/api_base_url 经 Flow → Landing 落盘" do
    env = qr_env("weixin-meta")
    stdout = IO::Memory.new
    provider = ScriptedQrProvider.new(
      QrNS::BeginResult.new("https://example.test/qr", 300, 5, "ilinkai.weixin.qq.com"),
      [qr_poll(QrNS::PollStatus::Authorized)],
      credentials: {"bot_token" => "sec_wx"},
      creator: "wx-owner",
      platform_value: "ilinkai.weixin.qq.com",
      account_fields: {"bot_id" => "wxbot@im.bot", "api_base_url" => "https://ilinkai.weixin.qq.com"})
    code = qr_run(env, ["--qr", "weixin/personal"], stdout,
      provider: provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code.should eq(0)
    text = File.read(env.config_path)
    text.should contain("bot_id: wxbot@im.bot")
    text.should contain("api_base_url: https://ilinkai.weixin.qq.com")
    text.should contain("bot_token: keyring:weixin/personal/bot_token")
    text.should_not contain("sec_wx")
    doc = YAML.parse(text)
    account = doc["channels"]["weixin"]["accounts"][0]
    account["bot_id"].as_s.should eq("wxbot@im.bot")
    account["api_base_url"].as_s.should eq("https://ilinkai.weixin.qq.com")
    stdout.to_s.should contain("扫码落地 weixin/personal：accepted：账号已写入并探测通过")
  end

  it "探测失败标 Unverified（成功态）：账号已写入不回滚，回执可读" do
    env = qr_env("unverified")
    stdout = IO::Memory.new
    prober = FakeQrProber.new(QrNS::ProbeResult.failed("connection refused"))
    code = qr_run(env, ["--qr", "lark/team", "--agent", "main"], stdout,
      provider: qr_provider, prober: prober)
    code.should eq(0)
    prober.calls.should eq(1)
    File.read(env.config_path).should contain("keyring:lark/team/app_id")
    stdout.to_s.should contain("连接未验证")
  end

  it "Flow 非授权终态（denied）：退出码 1，配置与 vault 零写入" do
    env = qr_env("denied")
    stdout = IO::Memory.new
    before = File.read(env.config_path)
    code = qr_run(env, ["--qr", "lark/team", "--agent", "main"], stdout,
      provider: qr_provider([qr_poll(QrNS::PollStatus::Denied)]))
    code.should eq(1)
    File.read(env.config_path).should eq(before)
    ::File.exists?(File.join(env.data_dir, "secrets.vault")) && begin
      vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
      vault.reload!
      vault.get("lark", "team", "app_id").should be_nil
    end
    stdout.to_s.should contain("扫码未完成")
  end

  it "重复扫码同账号同凭据 Duplicate 幂等；同账号异凭据 Rejected 且原账号不动" do
    env = qr_env("dup")
    stdout1 = IO::Memory.new
    code1 = qr_run(env, ["--qr", "lark/team", "--agent", "main"], stdout1,
      provider: qr_provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code1.should eq(0)
    before = File.read(env.config_path)

    stdout2 = IO::Memory.new
    code2 = qr_run(env, ["--qr", "lark/team", "--agent", "main"], stdout2,
      provider: qr_provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code2.should eq(0)
    stdout2.to_s.should contain("已存在")
    File.read(env.config_path).should eq(before)

    stdout3 = IO::Memory.new
    code3 = qr_run(env, ["--qr", "lark/team", "--agent", "main"], stdout3,
      provider: qr_provider(credentials: {"app_id" => "cli_qr", "app_secret" => "sec_other"}),
      prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code3.should eq(1)
    stdout3.to_s.should contain("凭据不同")
    File.read(env.config_path).should eq(before)
  end

  it "同账号凭据不同：交互提示覆盖，确认后替换 config/vault 且不新增第二个账号" do
    env = qr_env("overwrite")
    stdout1 = IO::Memory.new
    code1 = qr_run(env, ["--qr", "qqbot/test3", "--agent", "main"], stdout1,
      provider: qr_provider(credentials: {"app_id" => "111", "app_secret" => "sec_old"},
        creator: "c2c:ou_old"),
      prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code1.should eq(0)

    stdout2 = IO::Memory.new
    code2 = qr_run(env, ["--qr", "qqbot/test3", "--agent", "main"], stdout2,
      provider: qr_provider(credentials: {"app_id" => "222", "app_secret" => "sec_new"},
        creator: "c2c:ou_new"),
      prober: FakeQrProber.new(QrNS::ProbeResult.ok), stdin: "y\n")
    code2.should eq(0)
    text = stdout2.to_s
    text.should contain("是否覆盖原有配置？[y/N]")
    text.should contain("已覆盖原有账号 qqbot/test3")

    doc = YAML.parse(File.read(env.config_path))
    accounts = doc["channels"]["qqbot"]["accounts"].as_a
    accounts.size.should eq(1)
    accounts.first["id"].as_s.should eq("test3")
    accounts.first["app_id"].as_s.should eq("222")
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
    vault.reload!
    vault.get("qqbot", "test3", "app_id").should eq("222")
    vault.get("qqbot", "test3", "app_secret").should eq("sec_new")
    text.should_not contain("sec_new")
  end

  it "覆盖冲突交互答 n：保持原配置；--non-interactive 须 --yes，--yes 可直接覆盖" do
    env = qr_env("overwrite-guards")
    qr_run(env, ["--qr", "qqbot/test3"], IO::Memory.new,
      provider: qr_provider(credentials: {"app_id" => "base", "app_secret" => "base_sec"},
        creator: "c2c:ou_base"),
      prober: FakeQrProber.new(QrNS::ProbeResult.ok)).should eq(0)
    before = File.read(env.config_path)

    declined = IO::Memory.new
    code_n = qr_run(env, ["--qr", "qqbot/test3"], declined,
      provider: qr_provider(credentials: {"app_id" => "next", "app_secret" => "next_sec"},
        creator: "c2c:ou_next"),
      prober: FakeQrProber.new(QrNS::ProbeResult.ok), stdin: "n\n")
    code_n.should eq(1)
    declined.to_s.should contain("已取消覆盖")
    File.read(env.config_path).should eq(before)

    nonint = IO::Memory.new
    code_nonint = qr_run(env, ["--qr", "qqbot/test3", "--non-interactive"], nonint,
      provider: qr_provider(credentials: {"app_id" => "next", "app_secret" => "next_sec"},
        creator: "c2c:ou_next"),
      prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code_nonint.should eq(1)
    nonint.to_s.should contain("--yes")
    File.read(env.config_path).should eq(before)

    forced = IO::Memory.new
    code_yes = qr_run(env, ["--qr", "qqbot/test3", "--non-interactive", "--yes"], forced,
      provider: qr_provider(credentials: {"app_id" => "next", "app_secret" => "next_sec"},
        creator: "c2c:ou_next"),
      prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code_yes.should eq(0)
    forced.to_s.should_not contain("是否覆盖原有配置")
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
    vault.reload!
    vault.get("qqbot", "test3", "app_secret").should eq("next_sec")
  end

  it "覆盖成功后同步调用 gateway config.reload；reload 失败明确退出 1" do
    env = qr_env("overwrite-reload")
    qr_run(env, ["--qr", "qqbot/test3"], IO::Memory.new,
      provider: qr_provider(credentials: {"app_id" => "base", "app_secret" => "base_sec"},
        creator: "c2c:ou_base"),
      prober: FakeQrProber.new(QrNS::ProbeResult.ok)).should eq(0)

    store = ::Sebas::Platform::Store::Store.new(env.data_dir / "sebas.db")
    calls = 0
    accepted = true
    server = ::Sebas::Admin::IPC::Server.new(store, env.data_dir, port: 0) do
      calls += 1
      {
        "accepted"         => JSON::Any.new(accepted),
        "errors"           => JSON::Any.new(accepted ? [] of JSON::Any : [JSON::Any.new("adapter rebuild failed")]),
        "restart_required" => JSON::Any.new([] of JSON::Any),
        "degraded"         => JSON::Any.new([] of JSON::Any),
      }
    end
    server.listen
    begin
      out1 = IO::Memory.new
      code1 = qr_run(env, ["--qr", "qqbot/test3", "--yes"], out1,
        provider: qr_provider(credentials: {"app_id" => "next", "app_secret" => "next_sec"},
          creator: "c2c:ou_next"),
        prober: FakeQrProber.new(QrNS::ProbeResult.ok))
      code1.should eq(0)
      calls.should eq(1)
      out1.to_s.should contain("gateway 已重载并应用新配置")

      accepted = false
      out2 = IO::Memory.new
      code2 = qr_run(env, ["--qr", "qqbot/test3", "--yes"], out2,
        provider: qr_provider(credentials: {"app_id" => "third", "app_secret" => "third_sec"},
          creator: "c2c:ou_third"),
        prober: FakeQrProber.new(QrNS::ProbeResult.ok))
      code2.should eq(1)
      calls.should eq(2)
      out2.to_s.should contain("gateway 重载失败")
      out2.to_s.should contain("adapter rebuild failed")
    ensure
      server.close
      store.close
    end
  end

  it "配置写失败：Failed 回执并回滚本次凭据，配置与 vault 无半态" do
    env = qr_env("writefail")
    # 跨平台写失败注入：POSIX 用只读父目录挡 write_atomic 的 tmp 写入；
    # Windows chmod 父目录无效，用文件只读位挡 rename 覆盖（#849 CI 实证）。
    File.chmod(env.config_path.parent, 0o555)
    File.chmod(env.config_path, 0o444)
    stdout = IO::Memory.new
    begin
      code = qr_run(env, ["--qr", "lark/team", "--agent", "main"], stdout,
        provider: qr_provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
      code.should eq(1)
      stdout.to_s.should contain("已回滚本次凭据")
      vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
      vault.reload!
      vault.get("lark", "team", "app_id").should be_nil
      File.read(env.config_path).should_not contain("lark:")
    ensure
      File.chmod(env.config_path.parent, 0o755)
      File.chmod(env.config_path, 0o644)
    end
  end

  it "--non-interactive 不渲染二维码只给 URL；平台不支持扫码给可读回执" do
    env = qr_env("nonint")
    stdout = IO::Memory.new
    code = qr_run(env, ["--qr", "lark/team", "--agent", "main", "--non-interactive"], stdout,
      provider: qr_provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code.should eq(0)
    output = stdout.to_s
    output.should contain("https://example.test/qr")
    (output.includes?('█') || output.includes?('▀') || output.includes?('▄')).should be_false

    stdout2 = IO::Memory.new
    code2 = qr_run(env, ["--qr", "email/mail", "--agent", "main"], stdout2,
      factory: ->(_channel : String) { nil.as(QrNS::Provider?) })
    code2.should eq(1)
    stdout2.to_s.should contain("不支持扫码创建")
  end

  it "缺 --agent 落缺省 main（与 setup 一致）：绑定写 main，探测通过 Accepted" do
    env = qr_env("agent-default")
    stdout = IO::Memory.new
    code = qr_run(env, ["--qr", "lark/team"], stdout,
      provider: qr_provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code.should eq(0)
    doc = YAML.parse(File.read(env.config_path))
    bindings = doc["bindings"].as_a
    bindings.any? do |b|
      b["channel"].as_s == "lark" && b["account"].as_s == "team" &&
        b["peer"].as_s == "ou_scan" && b["agent"].as_s == "main"
    end.should be_true
    stdout.to_s.should contain("lark/team")
  end

  it "solo 模式缺 --agent 落到唯一自定义 agent，显式 --agent main 冲突被拒且零写入" do
    env = qr_env("solo-agent-default")
    File.write(env.config_path, <<-YAML)
      mode: solo
      agents:
        assistant:
          model: fake/chat
      YAML
    stdout = IO::Memory.new
    code = qr_run(env, ["--qr", "lark/team"], stdout,
      provider: qr_provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code.should eq(0)
    doc = YAML.parse(File.read(env.config_path))
    doc["mode"].as_s.should eq("solo")
    doc["agents"].as_h.keys.map(&.as_s).should eq(["assistant"])
    doc["bindings"].as_a.any? do |b|
      b["channel"].as_s == "lark" && b["account"].as_s == "team" &&
        b["peer"].as_s == "ou_scan" && b["agent"].as_s == "assistant"
    end.should be_true

    before = File.read(env.config_path)
    stdout2 = IO::Memory.new
    code2 = qr_run(env, ["--qr", "lark/other", "--agent", "main"], stdout2,
      provider: qr_provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code2.should eq(1)
    File.read(env.config_path).should eq(before)
  end

  it "solo creator 缺失未写绑定时回执提示如实说明默认路由仍放行，不谎报全拒" do
    env = qr_env("solo-creator-nil")
    File.write(env.config_path, <<-YAML)
      mode: solo
      agents:
        assistant:
          model: fake/chat
      YAML
    stdout = IO::Memory.new
    code = qr_run(env, ["--qr", "lark/team"], stdout,
      provider: qr_provider(creator: nil), prober: FakeQrProber.new(QrNS::ProbeResult.ok))
    code.should eq(0)
    stdout.to_s.should contain("solo 模式默认路由仍放行入站到唯一 agent")
    stdout.to_s.should_not contain("当前不会放行任何发送者")
    loaded = ::Sebas::Platform::Config::Loader.load(env.config_path, config_dir: env.config_path.parent)
    loaded.bindings.should be_empty
    loaded.solo_agent_id.should eq("assistant")
  end

  it "参数与互斥：缺目标、未知渠道、setup 锁占用均 typed 拒绝且零写入" do
    env = qr_env("guards")
    before = File.read(env.config_path)

    stdout1 = IO::Memory.new
    qr_run(env, ["--qr"], stdout1).should eq(1)
    stdout1.to_s.should contain("usage")

    stdout2 = IO::Memory.new
    qr_run(env, ["--qr", "lark/team", "--agent", "main"], stdout2,
      factory: ->(_channel : String) { nil.as(QrNS::Provider?) }).should eq(1)

    lock = ::Sebas::Platform::Setup::Lock.acquire(env.data_dir,
      ::Sebas::Platform::Setup::Staging.marker_path(env.config_path.parent), wait: 0.seconds)
    begin
      stdout3 = IO::Memory.new
      code3 = qr_run(env, ["--qr", "lark/team", "--agent", "main"], stdout3,
        provider: qr_provider, prober: FakeQrProber.new(QrNS::ProbeResult.ok))
      code3.should eq(1)
      stdout3.to_s.should contain("setup 正在运行或残留锁")
      File.read(env.config_path).should eq(before)
    ensure
      lock.release(prune: true)
    end
  end

  it "weixin 本地 Flow 遇 verification_required：从 stdin 读验证码并继续到落盘" do
    env = qr_env("verify-stdin")
    provider = VerifyQrProvider.new([
      qr_poll(QrNS::PollStatus::VerificationRequired),
      qr_poll(QrNS::PollStatus::Waiting),
      qr_poll(QrNS::PollStatus::Authorized),
    ])
    stdout = IO::Memory.new
    now = 1000_i64
    code = QrNS::AccountsQr.run(["--qr", "weixin/personal"], env.data_dir, env.config_path,
      stdout: stdout,
      provider_factory: ->(_channel : String) { provider.as(QrNS::Provider) },
      prober: FakeQrProber.new(QrNS::ProbeResult.ok), keyring: nil,
      clock: -> { now += 10; now }, sleeper: ->(_span : Time::Span) { nil },
      stdin: IO::Memory.new("654321\n"))
    code.should eq(0)
    provider.codes.should eq(["654321"])
    text = stdout.to_s
    text.should contain("平台要求二次验证码（4-8 位数字），请输入：")
    text.should contain("扫码落地 weixin/personal：accepted")
    doc = YAML.parse(File.read(env.config_path))
    accounts = doc["channels"]["weixin"]["accounts"].as_a
    accounts.any? { |a| a["id"].as_s == "personal" && a["bot_id"].as_s == "wxbot@im.bot" }.should be_true
  end
end
