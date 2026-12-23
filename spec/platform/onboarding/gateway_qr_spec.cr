# gateway 委托扫码（M10.2-WP7/WP8、M10.3-WP5）：AccountsQr 把 dingtalk/telegram
# 分流到 GatewayQr::Client，本 spec 用脚本化客户端覆盖状态机编排与呈现；
# 不连 gateway/IPC 网络。
require "spec"
require "file_utils"
require "json"
require "random"
require "../../../src/platform/onboarding/accounts_qr"
require "../../../src/platform/onboarding/gateway_qr"

alias GQr = Sebas::Platform::Onboarding::GatewayQr
alias GQrNS = Sebas::Platform::Onboarding

private def gqr_json(text : String) : Hash(String, JSON::Any)
  JSON.parse(text).as_h
end

private def gqr_begin_payload(
  url : String = "https://example.test/dingtalk/qr",
  attempt_id : String = "att-1",
  interval : Int32 = 2,
  expires_in : Int32 = 300,
) : Hash(String, JSON::Any)
  gqr_json(%({"attempt_id": "#{attempt_id}", "channel": "dingtalk", "platform": "dingtalk", "verification_url": #{url.to_json}, "interval": #{interval}, "expires_in": #{expires_in}}))
end

private def gqr_accepted_payload(
  message : String = "已写入并探测通过（钉钉）",
  reload : String = "applied",
  reload_errors : Array(String) = [] of String,
) : Hash(String, JSON::Any)
  gqr_json({
    "status"           => "accepted",
    "attempt_id"       => "att-1",
    "channel"          => "dingtalk",
    "account_id"       => "bot1",
    "ok"               => true,
    "message"          => message,
    "notes"            => ["钉钉账号 bot1 已落地；请用配对码完成绑定。"],
    "reload"           => reload,
    "reload_errors"    => reload_errors,
    "restart_required" => [] of String,
  }.to_json)
end

private def gqr_overwrite_payload : Hash(String, JSON::Any)
  gqr_json(%({"status": "overwrite_required", "attempt_id": "att-1", "channel": "dingtalk", "account_id": "bot1", "ok": false, "overwrite_required": true, "message": "账号 dingtalk/bot1 已存在且凭据不同；是否覆盖原有配置？"}))
end

# 记录调用并回放预置响应；begin/poll/verify 均可注入异常以测错误呈现。
class ScriptedGatewayQrClient < GQr::Client
  getter begin_calls = [] of Tuple(String, String, String)
  getter poll_calls = [] of String
  getter poll_overwrite_flags = [] of Bool
  getter verify_calls = [] of Tuple(String, String)
  getter cancel_calls = [] of String

  def initialize(@begin_payload : Hash(String, JSON::Any),
                 @poll_payloads : Array(Hash(String, JSON::Any)),
                 @verify_payloads : Array(Hash(String, JSON::Any)) = [] of Hash(String, JSON::Any),
                 @begin_error : String? = nil,
                 @poll_error : String? = nil)
  end

  def begin_session(channel : String, account_id : String, agent_id : String) : Hash(String, JSON::Any)
    @begin_calls << {channel, account_id, agent_id}
    if message = @begin_error
      raise GQr::Error.new(message)
    end
    @begin_payload
  end

  def poll(attempt_id : String, overwrite : Bool = false) : Hash(String, JSON::Any)
    @poll_calls << attempt_id
    @poll_overwrite_flags << overwrite
    if message = @poll_error
      raise GQr::Error.new(message)
    end
    @poll_payloads.shift? || gqr_json(%({"status": "waiting", "attempt_id": "att-1", "interval": 2, "expires_in": 300}))
  end

  def verify(attempt_id : String, code : String) : Hash(String, JSON::Any)
    @verify_calls << {attempt_id, code}
    @verify_payloads.shift? || gqr_json(%({"status": "polling", "attempt_id": "att-1", "interval": 2, "expires_in": 300}))
  end

  def cancel(attempt_id : String) : Hash(String, JSON::Any)
    @cancel_calls << attempt_id
    gqr_json(%({"status": "cancelled"}))
  end
end

private record GqrRun, code : Int32, output : String, sleeps : Array(Time::Span)

private def gqr_run(client : ScriptedGatewayQrClient?,
                    args : Array(String) = ["--qr", "dingtalk/bot1"],
                    stdin : String = "",
                    non_interactive : Bool = false) : GqrRun
  root = Path[Dir.tempdir, "sebas-gateway-qr-spec", Random::Secure.hex(6)]
  FileUtils.mkdir_p(root / "ipc")
  File.write(root / "ipc" / "discovery.json", "{}")
  stdout = IO::Memory.new
  sleeps = [] of Time::Span
  code = if client
           # 经 AccountsQr.run 验证分流（配置路径可为 nil：gateway 路径不读本地配置）。
           GQrNS::AccountsQr.run(args, root, nil, stdout: stdout, stdin: IO::Memory.new(stdin),
             gateway_client_factory: ->(_path : Path) { client.as(GQr::Client) },
             sleeper: ->(span : Time::Span) { sleeps << span; nil })
         else
           GQr.run("dingtalk", "bot1", "main", non_interactive, root, stdout: stdout,
             stdin: IO::Memory.new(stdin),
             client_factory: ->(_path : Path) { raise "client_factory 不应被调用" },
             sleeper: ->(span : Time::Span) { sleeps << span; nil })
         end
  GqrRun.new(code, stdout.to_s, sleeps)
end

describe GQr do
  it "缺 gateway discovery 文件：给出启动指引且不调用 IPC" do
    root = Path[Dir.tempdir, "sebas-gateway-qr-missing", Random::Secure.hex(6)]
    FileUtils.mkdir_p(root)
    stdout = IO::Memory.new
    code = GQr.run("dingtalk", "bot1", "main", false, root, stdout: stdout,
      stdin: IO::Memory.new(""),
      client_factory: ->(_path : Path) { raise "client_factory 不应被调用" })
    code.should eq(1)
    text = stdout.to_s
    text.should contain("钉钉 扫码创建需要 gateway 运行（onboarding IPC）")
    text.should contain("sebas gateway start")
    text.should contain("channels.dingtalk.accounts[].credential_refs.client_id/client_secret")
  end

  it "dingtalk：begin → 展示 URL/二维码 → poll waiting → accepted 回执成功" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload,
      [gqr_json(%({"status": "waiting", "attempt_id": "att-1", "interval": 2, "expires_in": 298})),
       gqr_accepted_payload])
    run = gqr_run(client)
    run.code.should eq(0)
    run.output.should contain("dingtalk 扫码创建（经 gateway）：请扫描二维码，或在浏览器打开：")
    run.output.should contain("https://example.test/dingtalk/qr")
    run.output.should contain("扫码落地 dingtalk/bot1：已写入并探测通过（钉钉）")
    run.output.should contain("配对码")
    (run.output.includes?('█') || run.output.includes?('▀') || run.output.includes?('▄')).should be_true
    client.begin_calls.should eq([{"dingtalk", "bot1", "main"}])
    client.poll_calls.should eq(["att-1", "att-1"])
    client.verify_calls.should be_empty
    client.cancel_calls.should be_empty
    run.sleeps.should eq([2.seconds, 2.seconds])
  end

  it "telegram 也经 GatewayQr 分流（选项与 agent 透传）" do
    tg_receipt = gqr_json(%({"status": "accepted", "attempt_id": "att-1", "channel": "telegram", "account_id": "tg-bot-1", "ok": true, "message": "已写入并探测通过（Telegram）", "notes": [], "reload": "applied", "reload_errors": [], "restart_required": []}))
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload(url: "https://example.test/telegram/deep-link"),
      [tg_receipt])
    root = Path[Dir.tempdir, "sebas-gateway-qr-tg", Random::Secure.hex(6)]
    FileUtils.mkdir_p(root / "ipc")
    File.write(root / "ipc" / "discovery.json", "{}")
    stdout = IO::Memory.new
    code = GQrNS::AccountsQr.run(["--qr", "telegram/tg-bot-1", "--agent", "helper"], root, nil,
      stdout: stdout, stdin: IO::Memory.new(""),
      gateway_client_factory: ->(_path : Path) { client.as(GQr::Client) },
      sleeper: ->(_span : Time::Span) { nil })
    code.should eq(0)
    stdout.to_s.should contain("扫码落地 telegram/tg-bot-1：已写入并探测通过（Telegram）")
    client.begin_calls.should eq([{"telegram", "tg-bot-1", "helper"}])
  end

  it "--non-interactive：只给 URL 不渲染二维码，poll 仍走 IPC" do
    client = ScriptedGatewayQrClient.new(gqr_begin_payload, [gqr_accepted_payload])
    stdout = IO::Memory.new
    root = Path[Dir.tempdir, "sebas-gateway-qr-nonint", Random::Secure.hex(6)]
    FileUtils.mkdir_p(root / "ipc")
    File.write(root / "ipc" / "discovery.json", "{}")
    code = GQrNS::AccountsQr.run(["--qr", "dingtalk/bot1", "--non-interactive"], root, nil,
      stdout: stdout, stdin: IO::Memory.new(""),
      gateway_client_factory: ->(_path : Path) { client.as(GQr::Client) },
      sleeper: ->(_span : Time::Span) { nil })
    code.should eq(0)
    text = stdout.to_s
    text.should contain("https://example.test/dingtalk/qr")
    (text.includes?('█') || text.includes?('▀') || text.includes?('▄')).should be_false
    # 非交互不再打印“请扫描二维码”的交互提示，改由 non_interactive_notice 说明。
    text.should_not contain("请扫描二维码，或在浏览器打开")
  end

  it "expired：退出码 1、不落地、不 verify" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload,
      [gqr_json(%({"status": "expired", "attempt_id": "att-1"}))])
    run = gqr_run(client)
    run.code.should eq(1)
    run.output.should contain("扫码未完成（expired），未写任何配置。")
    client.verify_calls.should be_empty
    client.poll_calls.should eq(["att-1"])
  end

  it "verification_required：从 stdin 读 4–8 位验证码，先重读非法输入，再 verify → polling → accepted" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload,
      [gqr_json(%({"status": "verification_required", "attempt_id": "att-1", "interval": 2, "verify_max": 3, "verify_window": 0, "verify_failure": 0})),
       gqr_json(%({"status": "verification_required", "attempt_id": "att-1", "interval": 2, "verify_max": 3, "verify_window": 0, "verify_failure": 0})),
       gqr_accepted_payload],
      [gqr_json(%({"status": "verification_required", "attempt_id": "att-1", "interval": 2, "verify_max": 3, "verify_window": 0, "verify_failure": 1})),
       gqr_json(%({"status": "polling", "attempt_id": "att-1", "interval": 2, "expires_in": 298}))])
    run = gqr_run(client, stdin: "abc\n1111\n2222\n")
    run.code.should eq(0)
    run.output.should contain("平台要求二次验证码（4-8 位数字），请输入：")
    run.output.should contain("验证码格式不合法（须为 4-8 位数字），请重新输入：")
    run.output.should contain("验证码被平台拒绝（第 1/3 次）")
    run.output.should contain("验证码已受理，继续轮询。")
    run.output.should contain("扫码落地 dingtalk/bot1：已写入并探测通过（钉钉）")
    client.verify_calls.should eq([{"att-1", "1111"}, {"att-1", "2222"}])
  end

  it "非交互遇到 verification_required：取消 gateway 会话并退出 1" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload,
      [gqr_json(%({"status": "verification_required", "attempt_id": "att-1", "interval": 2, "verify_max": 3, "verify_window": 0, "verify_failure": 0}))])
    stdout = IO::Memory.new
    root = Path[Dir.tempdir, "sebas-gateway-qr-verify-nonint", Random::Secure.hex(6)]
    FileUtils.mkdir_p(root / "ipc")
    File.write(root / "ipc" / "discovery.json", "{}")
    code = GQrNS::AccountsQr.run(["--qr", "dingtalk/bot1", "--non-interactive"], root, nil,
      stdout: stdout, stdin: IO::Memory.new(""),
      gateway_client_factory: ->(_path : Path) { client.as(GQr::Client) },
      sleeper: ->(_span : Time::Span) { nil })
    code.should eq(1)
    stdout.to_s.should contain("当前为 --non-interactive 无法输入")
    stdout.to_s.should contain("已取消本次扫码")
    client.cancel_calls.should eq(["att-1"])
    client.verify_calls.should be_empty
  end

  it "交互 verification_required 但 stdin EOF：取消 gateway 会话并退出 1" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload,
      [gqr_json(%({"status": "verification_required", "attempt_id": "att-1", "interval": 2, "verify_max": 3, "verify_window": 0, "verify_failure": 0}))])
    run = gqr_run(client, stdin: "")
    run.code.should eq(1)
    run.output.should contain("验证码输入中断（EOF）")
    client.cancel_calls.should eq(["att-1"])
    client.verify_calls.should be_empty
  end

  it "rejected 回执：打印落地行与 notes，退出 1" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload,
      [gqr_json(%({"status": "rejected", "attempt_id": "att-1", "channel": "dingtalk", "account_id": "bot1", "ok": false, "message": "凭据冲突：client_id 已被其它账号使用", "notes": ["请先检查 channels.dingtalk.accounts。"], "reload": "skipped", "reload_errors": []}))])
    run = gqr_run(client)
    run.code.should eq(1)
    run.output.should contain("扫码落地 dingtalk/bot1：凭据冲突：client_id 已被其它账号使用")
    run.output.should contain("    · 请先检查 channels.dingtalk.accounts。")
  end

  it "failed 无渠道的回执：按失败退出 1 并带 message" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload,
      [gqr_json(%({"status": "failed", "attempt_id": "att-1", "message": "钉钉 poll 返回 errcode=500"}))])
    run = gqr_run(client)
    run.code.should eq(1)
    run.output.should contain("扫码未完成（failed）：钉钉 poll 返回 errcode=500，未写任何配置。")
  end

  it "overwrite_required：交互确认后带 overwrite=true 再 poll，成功落地" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload, [gqr_overwrite_payload, gqr_accepted_payload])
    run = gqr_run(client, stdin: "y\n")
    run.code.should eq(0)
    run.output.should contain("是否覆盖原有配置？[y/N]")
    client.poll_calls.should eq(["att-1", "att-1"])
    client.poll_overwrite_flags.should eq([false, true])
    client.cancel_calls.should be_empty
  end

  it "overwrite_required：答 n 或 --non-interactive 无 --yes 时取消会话、退出 1" do
    declined = ScriptedGatewayQrClient.new(
      gqr_begin_payload, [gqr_overwrite_payload])
    run = gqr_run(declined, stdin: "n\n")
    run.code.should eq(1)
    run.output.should contain("已取消覆盖，原账号保持不变")
    declined.cancel_calls.should eq(["att-1"])
    declined.poll_overwrite_flags.should eq([false])

    nonint = ScriptedGatewayQrClient.new(
      gqr_begin_payload, [gqr_overwrite_payload])
    stdout = IO::Memory.new
    root = Path[Dir.tempdir, "sebas-gateway-qr-overwrite-nonint", Random::Secure.hex(6)]
    FileUtils.mkdir_p(root / "ipc")
    File.write(root / "ipc" / "discovery.json", "{}")
    code = GQrNS::AccountsQr.run(["--qr", "dingtalk/bot1", "--non-interactive"], root, nil,
      stdout: stdout, stdin: IO::Memory.new(""),
      gateway_client_factory: ->(_path : Path) { nonint.as(GQr::Client) },
      sleeper: ->(_span : Time::Span) { nil })
    code.should eq(1)
    stdout.to_s.should contain("--yes")
    nonint.cancel_calls.should eq(["att-1"])
  end

  it "overwrite_required：--yes 直接确认并覆盖" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload, [gqr_overwrite_payload, gqr_accepted_payload])
    run = gqr_run(client, args: ["--qr", "dingtalk/bot1", "--yes"], stdin: "")
    run.code.should eq(0)
    run.output.should_not contain("是否覆盖原有配置")
    client.poll_overwrite_flags.should eq([false, true])
  end

  it "reload=failed：配置已写入但运行态未生效，逐条打印错误并退出 1" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload,
      [gqr_accepted_payload(reload: "failed", reload_errors: ["bindings[0].agent references an undefined agent"])])
    run = gqr_run(client)
    run.code.should eq(1)
    run.output.should contain("扫码落地 dingtalk/bot1：已写入并探测通过（钉钉）")
    run.output.should contain("gateway 运行态未生效（配置已写入）：")
    run.output.should contain("        - bindings[0].agent references an undefined agent")
  end

  it "begin 失败（如服务端未装配/渠道不支持）：打印服务端错误，退出 1" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload, [] of Hash(String, JSON::Any), begin_error: "当前平台不支持 dingtalk 扫码创建")
    run = gqr_run(client)
    run.code.should eq(1)
    run.output.should contain("扫码创建失败：当前平台不支持 dingtalk 扫码创建")
    client.poll_calls.should be_empty
  end

  it "poll 阶段连接失败（gateway 中途退出）：提示启动 gateway，退出 1" do
    client = ScriptedGatewayQrClient.new(
      gqr_begin_payload, [] of Hash(String, JSON::Any), poll_error: "no response for onboarding.poll (gateway closed or timeout)")
    run = gqr_run(client)
    run.code.should eq(1)
    run.output.should contain("扫码创建失败：no response for onboarding.poll (gateway closed or timeout)")
    run.output.should_not contain("扫码落地")
  end

  it "handles?：仅 dingtalk/telegram 走 gateway，其它渠道不误分流" do
    GQr.handles?("dingtalk").should be_true
    GQr.handles?("telegram").should be_true
    GQr.handles?("lark").should be_false
    GQr.handles?("weixin").should be_false
    GQr.handles?("qqbot").should be_false
  end
end
