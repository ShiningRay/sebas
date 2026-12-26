# frozen_string_literal: true

# spec-external-ok: M12.6-WP6 独立验收故障/负例/文档门禁，仅临时目录/真实本地 Gateway + store +
# 127.0.0.1 回环 IPC/HTTP；不访问外部网络、真实渠道或真实 provider。
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../support/m12_6_acceptance_support"

describe "M12.6-WP6 独立验收：故障与负例 E7–E13（隔离 Gateway）" do
  it "E8/E9 管理面负例：参数闭集 400、上限/目标越界、list 参数与 404、未注入 501 与双传输错误一致" do
    dir = M126Acc.tmp_dir("admin-negatives")
    previous = ::Sebas::Platform::Config::CURRENT.get
    token = "tok-m126-fault"
    config_path = dir / "config.yaml"
    yaml = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(max_targets: 2, max_body_bytes: 512),
      http_token: token
    )
    main = M126CaptureProvider.new(["main fault ok"])
    work = M126CaptureProvider.new(["work fault ok"])
    gateway = M126Acc.build_gateway(dir, yaml, config_path) do |agent, _key|
      agent.model == "fake/main" ? main.as(::Sebas::Providers::Provider) : work.as(::Sebas::Providers::Provider)
    end
    begin
      gateway.run
      invalid_payloads = [
        "{}",
        %({"body":null}),
        %({"body":123}),
        %({"body":""}),
        %({"body":"   "}),
        {"body" => "x" * 513}.to_json,
        {"body" => "ok", "severity" => "fatal"}.to_json,
        {"body" => "ok", "severity" => 5}.to_json,
        {"body" => "ok", "title" => "t" * 257}.to_json,
        {"body" => "ok", "title" => 5}.to_json,
        {"body" => "ok", "kind" => "Bad Kind"}.to_json,
        {"body" => "ok", "broadcast_id" => "bad id!"}.to_json,
        {"body" => "ok", "extra" => 1}.to_json,
        {"body" => "ok", "source" => "agent"}.to_json,
      ]
      invalid_payloads.each do |payload|
        response = M126Acc.http_post(gateway, "/api/v1/notices.broadcast", payload, token)
        response.status_code.should eq(400)
        body = ::JSON.parse(response.body)
        body["error"].as_s.should_not be_empty
      end
      ipc_bad = M126Acc.ipc_request(gateway, "notices.broadcast", {} of String => ::JSON::Any)
      ipc_bad["ok"].as_bool.should be_false
      ipc_bad["status"].as_i.should eq(400)
      gateway.store.broadcast_count.should eq(0_i64)
      gateway.store.delivery_count.should eq(0_i64)

      # 上界边界：body=512、title=256 恰好通过。
      boundary = {
        "body"         => "x" * 512,
        "title"        => "t" * 256,
        "severity"     => "warning",
        "kind"         => "operator",
        "broadcast_id" => "bcast:m126:boundary",
      }
      accepted = M126Acc.http_post(gateway, "/api/v1/notices.broadcast", boundary.to_json, token)
      accepted.status_code.should eq(200)
      accepted_receipt = ::JSON.parse(accepted.body)
      accepted_receipt["total"].as_i.should eq(2)
      accepted_receipt["accepted"].as_i.should eq(2)
      gateway.store.broadcast_count.should eq(1_i64)
      gateway.store.broadcast("bcast:m126:boundary").body.bytesize.should eq(512)
      gateway.store.broadcast("bcast:m126:boundary").title.try(&.bytesize).should eq(256)

      # 目标数超过 max_targets：400，不新增广播。
      reloader = gateway.reload_manager || raise "missing reload manager"
      narrowed = yaml.sub("max_targets: 2", "max_targets: 1")
      reloader.reload_from_content(narrowed).accepted.should be_true
      too_many = M126Acc.http_post(gateway, "/api/v1/notices.broadcast",
        {"body" => "ok", "broadcast_id" => "bcast:m126:too-many"}.to_json, token)
      too_many.status_code.should eq(400)
      ::JSON.parse(too_many.body)["error"].as_s.should contain("max_targets")
      gateway.store.broadcast_count.should eq(1_i64)

      # notices.list 参数/404/边界。
      invalid_list = [
        "/api/v1/notices.list?limit=0",
        "/api/v1/notices.list?limit=201",
        "/api/v1/notices.list?limit=abc",
        "/api/v1/notices.list?limit=true",
        "/api/v1/notices.list?bogus=1",
        "/api/v1/notices.list?broadcast_id=",
      ]
      invalid_list.each do |path|
        response = M126Acc.http_get(gateway, path, token)
        response.status_code.should eq(400)
      end
      unknown = M126Acc.http_get(gateway, "/api/v1/notices.list?broadcast_id=bcast:m126:missing", token)
      unknown.status_code.should eq(404)
      ::JSON.parse(unknown.body)["error"].as_s.should contain("not_found")
      limited = M126Acc.http_get(gateway, "/api/v1/notices.list?limit=1", token)
      limited.status_code.should eq(200)
      limited_summary = ::JSON.parse(limited.body)
      limited_summary["broadcasts"].as_a.size.should eq(1)
      max_limit = M126Acc.http_get(gateway, "/api/v1/notices.list?limit=200", token)
      max_limit.status_code.should eq(200)

      # 未注入 NoticesService 的 Commands：两命令 501 not wired；命令表/匿名口径不变。
      ::Sebas::Admin::Service::Commands.known?("notices.broadcast").should be_true
      ::Sebas::Admin::Service::Commands.known?("notices.list").should be_true
      ::Sebas::Admin::Service::Commands.auth_required?("notices.broadcast").should be_true
      ::Sebas::Admin::Service::Commands.auth_required?("notices.list").should be_true
      ::Sebas::Admin::Service::Commands.auth_required?("sessions.list").should be_false
      unwired = ::Sebas::Admin::Service::Commands.new(gateway.store, dir)
      %w[notices.broadcast notices.list].each do |command|
        result = unwired.call(command, {} of String => ::JSON::Any).should_not be_nil
        result.status.should eq(501)
        result.error.to_s.should contain("not wired")
      end
    ensure
      M126Acc.close_gateway(gateway, dir, previous)
    end
  end

  it "E10 配置默认值/边界/严格校验与真实 Gateway 热更新：非法候选保旧、enabled=false 仅停自动源" do
    default_config = ::Sebas::Platform::Config::Loader.from_content(
      "agents:\n  main:\n    model: fake/chat\n"
    )
    defaults = default_config.notices
    defaults.enabled?.should be_true
    defaults.health_window_ms.should eq(30_000)
    defaults.source_cooldown_ms.should eq(60_000)
    defaults.max_targets.should eq(100)
    defaults.max_body_bytes.should eq(4096)
    defaults.errors.should be_empty

    edge_config = ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
      notices:
        enabled: false
        health_window_ms: 1000
        source_cooldown_ms: 0
        max_targets: 1
        max_body_bytes: 256
      agents:
        main:
          model: fake/chat
      YAML
    edge_config.notices.enabled?.should be_false
    edge_config.notices.health_window_ms.should eq(1000)
    edge_config.notices.source_cooldown_ms.should eq(0)
    edge_config.notices.max_targets.should eq(1)
    edge_config.notices.max_body_bytes.should eq(256)

    strict_cases = [
      {"notices:\n  bogus: 1\n", "notices.bogus unknown key"},
      {"notices: true\n", "notices must be a mapping"},
      {"notices:\n  enabled: \"true\"\n", "notices.enabled must be a boolean"},
      {"notices:\n  health_window_ms: \"10\"\n", "notices.health_window_ms must be an integer"},
      {"notices:\n  health_window_ms: 999\n", "notices.health_window_ms must be in 1000..300000"},
      {"notices:\n  health_window_ms: 300001\n", "must be in 1000..300000"},
      {"notices:\n  source_cooldown_ms: -1\n", "must be in 0..3600000"},
      {"notices:\n  source_cooldown_ms: 3600001\n", "must be in 0..3600000"},
      {"notices:\n  max_targets: 0\n", "must be in 1..1000"},
      {"notices:\n  max_targets: 1001\n", "must be in 1..1000"},
      {"notices:\n  max_body_bytes: 255\n", "must be in 256..16384"},
      {"notices:\n  max_body_bytes: 16385\n", "must be in 256..16384"},
    ]
    strict_cases.each do |(fragment, expected)|
      yaml = fragment + "agents:\n  main:\n    model: fake/chat\n"
      ex = expect_raises(::Sebas::Platform::Config::ValidationError) do
        ::Sebas::Platform::Config::Loader.from_content(yaml)
      end
      ex.errors.join("\n").should contain(expected)
    end

    dir = M126Acc.tmp_dir("config-reload")
    previous = ::Sebas::Platform::Config::CURRENT.get
    token = "tok-m126-config"
    config_path = dir / "config.yaml"
    base = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(
        enabled: true, health_window_ms: 1000, source_cooldown_ms: 0,
        max_targets: 10, max_body_bytes: 512
      ),
      http_token: token
    )
    main = M126CaptureProvider.new(["main config ok"])
    work = M126CaptureProvider.new(["work config ok"])
    gateway = M126Acc.build_gateway(dir, base, config_path) do |agent, _key|
      agent.model == "fake/main" ? main.as(::Sebas::Providers::Provider) : work.as(::Sebas::Providers::Provider)
    end
    begin
      gateway.run
      over_before = M126Acc.http_post(gateway, "/api/v1/notices.broadcast",
        {"body" => "x" * 600, "broadcast_id" => "bcast:m126:before"}.to_json, token)
      over_before.status_code.should eq(400)
      gateway.store.broadcast_count.should eq(0_i64)

      reloader = gateway.reload_manager || raise "missing reload manager"
      bad_range = reloader.reload_from_content(base.sub("max_body_bytes: 512", "max_body_bytes: 255"))
      bad_range.accepted.should be_false
      bad_range.errors.join("\n").should contain("notices.max_body_bytes must be in 256..16384")
      bad_key = reloader.reload_from_content(base.sub("max_targets: 10", "mystery: 1"))
      bad_key.accepted.should be_false
      bad_key.errors.join("\n").should contain("notices.mystery unknown key")
      gateway.config.notices.max_body_bytes.should eq(512)
      gateway.config.notices.enabled?.should be_true

      valid_yaml = base.sub("max_body_bytes: 512", "max_body_bytes: 1024")
        .sub("enabled: true", "enabled: false")
      reloader.reload_from_content(valid_yaml).accepted.should be_true
      gateway.config.notices.max_body_bytes.should eq(1024)
      gateway.config.notices.enabled?.should be_false
      accepted = M126Acc.http_post(gateway, "/api/v1/notices.broadcast",
        {"body" => "x" * 600, "broadcast_id" => "bcast:m126:after"}.to_json, token)
      accepted.status_code.should eq(200)
      gateway.store.broadcast("bcast:m126:after").body.bytesize.should eq(600)

      # enabled=false 只停自动源；管理员命令仍可用。
      gateway.notice_health_clock = -> { ::Time.utc }
      gateway.observe_account_health_event(
        M126Acc.account_event("evt-m126-disabled", "health.online")
      ).should be_false
      gateway.flush_notice_health.should be_empty
      gateway.store.broadcast_count.should eq(1_i64)
      still_admin = M126Acc.http_post(gateway, "/api/v1/notices.broadcast",
        {"body" => "admin-while-disabled", "broadcast_id" => "bcast:m126:disabled-admin"}.to_json, token)
      still_admin.status_code.should eq(200)
      gateway.store.broadcast_count.should eq(2_i64)

      # 新上限 1024 生效：1200 拒绝；热更新到 2048 后下一发射接受 1200。
      over_1024 = M126Acc.http_post(gateway, "/api/v1/notices.broadcast",
        {"body" => "y" * 1200}.to_json, token)
      over_1024.status_code.should eq(400)
      newer_yaml = valid_yaml.sub("max_body_bytes: 1024", "max_body_bytes: 2048")
      reloader.reload_from_content(newer_yaml).accepted.should be_true
      gateway.config.notices.max_body_bytes.should eq(2048)
      over_old_new = M126Acc.http_post(gateway, "/api/v1/notices.broadcast",
        {"body" => "y" * 1200, "broadcast_id" => "bcast:m126:new-limit"}.to_json, token)
      over_old_new.status_code.should eq(200)
      gateway.store.broadcast("bcast:m126:new-limit").body.bytesize.should eq(1200)
    ensure
      M126Acc.close_gateway(gateway, dir, previous)
    end
  end

  it "E12 自动源上限/日志脱敏与 previous_kind 兼容：超限记 WARN 不落广播，日志不含正文" do
    dir = M126Acc.tmp_dir("health-limits")
    previous = ::Sebas::Platform::Config::CURRENT.get
    config_path = dir / "config.yaml"
    base = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(
        enabled: true, health_window_ms: 1000, source_cooldown_ms: 0,
        max_targets: 2, max_body_bytes: 256
      )
    )
    gateway = M126Acc.build_gateway(dir, base, config_path) do |_agent, _key|
      M126CaptureProvider.new(["unused"]).as(::Sebas::Providers::Provider)
    end
    begin
      fake_now = ::Time.utc
      gateway.notice_health_clock = -> { fake_now }
      captured = ""
      M126Acc.capture_log("sebas.gateway") do |backend|
        long_account = "acc-" + ("x" * 300)
        gateway.observe_account_health_event(
          M126Acc.account_event("evt-long", "health.online", account: long_account)
        ).should be_true
        fake_now = fake_now + 1000.milliseconds
        gateway.flush_notice_health.should be_empty
        gateway.store.broadcast_count.should eq(0_i64)

        reloader = gateway.reload_manager || raise "missing reload manager"
        reloader.reload_from_content(base.sub("max_targets: 2", "max_targets: 1")
          .sub("max_body_bytes: 256", "max_body_bytes: 4096")).accepted.should be_true
        fake_now = fake_now + 1000.milliseconds
        gateway.observe_account_health_event(
          M126Acc.account_event("evt-many", "health.online", account: "acc-small")
        ).should be_true
        fake_now = fake_now + 1000.milliseconds
        gateway.flush_notice_health.should be_empty
        gateway.store.broadcast_count.should eq(0_i64)
        captured = backend.entries.map(&.message).join("\n")
      end
      captured.should contain("account health notice rejected")
      captured.should contain("body_too_large")
      captured.should contain("too_many_targets")
      captured.should_not contain("old_health")
      captured.should_not contain("new_health")
      captured.should_not contain("acc-small")
      captured.should_not contain("token")
      captured.should_not contain("secret")
      captured.should_not contain("password")

      legacy = ::Sebas::Platform::Bus::AccountEvent.new("evt-old", "email", "acc-1", "health.online")
      legacy.previous_kind.should be_nil
      old_json = %({"event_id":"evt-legacy-json","channel_type":"email","account_id":"acc-1","kind":"health.backoff"})
      parsed_old = ::Sebas::Platform::Bus::AccountEvent.from_json(old_json)
      parsed_old.previous_kind.should be_nil
      parsed_old.kind.should eq("health.backoff")
      current = ::Sebas::Platform::Bus::AccountEvent.new(
        "evt-new", "email", "acc-1", "health.online", previous_kind: "offline"
      )
      round_trip = ::Sebas::Platform::Bus::AccountEvent.from_json(current.to_json)
      round_trip.previous_kind.should eq("offline")
      round_trip.kind.should eq("health.online")
    ensure
      M126Acc.close_gateway(gateway, dir, previous)
    end
  end

  it "E7 畸形 payload 容错：notice 批次解码失败只标记该项失败并记录错误，不阻断后续正常目标" do
    dir = M126Acc.tmp_dir("malformed-payload")
    previous = ::Sebas::Platform::Config::CURRENT.get
    yaml = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(max_targets: 10, max_body_bytes: 4096)
    )
    work = M126CaptureProvider.new(["valid after malformed"])
    main = M126CaptureProvider.new(["main unused"])
    gateway = M126Acc.build_gateway(dir, yaml) do |agent, _key|
      agent.model == "fake/main" ? main.as(::Sebas::Providers::Provider) : work.as(::Sebas::Providers::Provider)
    end
    begin
      gateway.run
      policy = ::Sebas::Sessions::Scheduling::Policy.resolve_session(
        gateway.config.gateway.session, gateway.config.agents["work"].session
      )
      malformed_event = "notice:m126:malformed"
      envelope = ::Sebas::Sessions::Scheduling::InputEnvelope.new(
        malformed_event, M126Acc.notice_key("work"), "notice", "system", 0_i64,
        ::Time.utc.to_rfc3339, nil, "{not-json", policy
      )
      logs = ""
      M126Acc.capture_log("sebas.gateway") do |backend|
        receipt = gateway.scheduling.admit(envelope)
        receipt.status.should eq("accepted")
        M126Acc.wait_until(10.seconds) do
          gateway.store.session_input?(malformed_event) &&
            gateway.store.db.scalar(
              "SELECT status FROM session_inputs WHERE event_id = ?", malformed_event
            ).as(String) == "failed"
        end.should be_true
        valid = M126Acc.delivery("bcast:m126:after-malformed", "work", title: "valid", body: "valid body")
        gateway.admit_notice(valid).status.should eq("accepted")
        M126Acc.wait_until(10.seconds) do
          gateway.store.intent_status(valid.delivery_id) == "done" &&
            gateway.store.transcripts(M126Acc.notice_key("work")).any? do |row|
              row.role == "agent" && row.content == "valid after malformed"
            end
        end.should be_true
        logs = backend.entries.map(&.message).join("\n")
      end
      logs.should contain("notice payload unparsable (event=#{malformed_event})")
      gateway.store.intent_status(malformed_event).should be_nil
      gateway.store.transcripts(M126Acc.notice_key("work")).any? do |row|
        row.content.includes?("{not-json")
      end.should be_false
      gateway.store.transcripts(M126Acc.notice_key("work")).count { |row| row.role == "agent" }.should eq(1)
    ensure
      M126Acc.close_gateway(gateway, dir, previous)
    end
  end

  it "E13 文档/示例/CHANGELOG 与实现同步（spec 08/09/10/11/13、config example、WP1–WP5 条目）" do
    root = Path[__DIR__, "../.."].normalize
    spec08 = File.read(root / "docs/design/spec/08-multi-agent.md")
    spec08.should contain("广播与系统通知模型")
    spec08.should contain("无 agent-facing 广播工具")
    spec08.should contain("agent:<to>:internal:notice:system")
    spec08.should contain("collab_hops=0")
    spec08.should contain("expect_reply=false")

    spec09 = File.read(root / "docs/design/spec/09-admin-protocol.md")
    spec09.should contain("`notices.broadcast`（POST `/api/v1/notices.broadcast`）")
    spec09.should contain("`notices.list`（GET `/api/v1/notices.list`）")
    spec09.should contain("需管理面 token")
    spec09.should contain("`limit`（1..200，缺省 50）")
    spec09.should contain("broadcast_id_conflict")
    spec09.should contain("broadcasts:[摘要],notices:[同摘要]")

    spec10 = File.read(root / "docs/design/spec/10-security.md")
    spec10.should contain("### 10.11 系统通知与公告广播安全边界")
    spec10.should contain("不提供 agent-facing 广播工具")
    spec10.should contain("命令日志只记")
    spec10.should contain("不混入主会话或 collaboration")
    spec10.should contain("不落广播行")

    spec11 = File.read(root / "docs/design/spec/11-hot-reload.md")
    spec11.should contain("`notices.*` 配置")
    spec11.should contain("只停自动源")
    spec11.should contain("max_targets")
    spec11.should contain("max_body_bytes")

    spec13 = File.read(root / "docs/design/spec/13-module-layout.md")
    spec13.should contain("gateway_notices.cr")
    spec13.should contain("gateway_notices_admin/notice_health.cr")
    spec13.should contain("notices_config.cr")
    spec13.should contain("公告广播核心")

    example = File.read(root / "examples/config.example.yaml")
    example.should contain("notices:")
    example.should contain("health_window_ms: 30000")
    example.should contain("source_cooldown_ms: 60000")
    example.should contain("max_targets: 100")
    example.should contain("max_body_bytes: 4096")

    changelog = File.read(root / "CHANGELOG.md")
    lines = changelog.lines
    [["WP1", "1065"], ["WP2", "1066"], ["WP3", "1067"], ["WP4", "1068"], ["WP5", "1069"]].each do |(wp, issue)|
      line = lines.find { |item| item.includes?("M12.6-#{wp}") && item.includes?("##{issue}") }
      line = line || raise "missing CHANGELOG M12.6-#{wp} ##{issue}"
      line.should match(/\(#\d+\)/)
    end
    wp5 = lines.find(&.includes?("M12.6-WP5 #1069")) || raise "missing WP5 changelog"
    wp5.should match(/\(#\d+\)\s*$/)
  end
end
