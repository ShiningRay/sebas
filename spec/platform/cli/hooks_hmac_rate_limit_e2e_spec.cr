require "spec"
require "file_utils"
require "http/client"
require "json"
require "log/spec"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/keys/keys"
require "../../../src/platform/keys/hook_secret_store"
require "../../../src/platform/keys/hook_hmac"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"
require "../../../src/channels/email/adapter"

["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"].each do |key|
  ENV.delete(key)
end

private def wp3_config(bind : String = "127.0.0.1") : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(<<-YAML
    gateway:
      http: { port: 0, bind: #{bind.to_json}, auth: token }
      ipc: { port: 0 }
    channels:
      email:
        accounts:
          - id: test-acc
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: me@example.com, password: p }
    agents:
      main: { model: fake/chat }
    bindings:
      - { channel: email, account: test-acc, peer: "*", agent: main }
    YAML
  )
end

private def wp3_gateway(config : ::Sebas::Platform::Config::Config, dir : Path) : ::Sebas::Platform::CLI::Gateway
  ::Sebas::Platform::CLI::Gateway.new(config, dir) do |agent, _key|
    ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
  end
end

private def wp3_with_http_token(token : String?, &)
  previous = ENV["SEBAS_HTTP_TOKEN"]?
  if token
    ENV["SEBAS_HTTP_TOKEN"] = token
  else
    ENV.delete("SEBAS_HTTP_TOKEN")
  end
  begin
    yield
  ensure
    if previous
      ENV["SEBAS_HTTP_TOKEN"] = previous
    else
      ENV.delete("SEBAS_HTTP_TOKEN")
    end
  end
end

private def wp3_secret_store(dir : Path) : ::Sebas::Platform::Keys::HookSecretStore
  ::Sebas::Platform::Keys::HookSecretStore.new(
    ::Sebas::Platform::Keys::EncryptedFileVault.open(
      dir / "secrets.vault", ::Sebas::Platform::Keys.platform_keyring))
end

private def wp3_security_lines(mode : String, rps : Float64? = nil, burst : Int32? = nil,
                               tolerance : Int32? = nil) : Array(String)
  lines = ["  security:", "    mode: #{mode}"]
  lines << "    timestamp_tolerance_seconds: #{tolerance}" if tolerance
  if rps || burst
    lines << "    rate_limit:"
    lines << "      rps: #{rps}" if rps
    lines << "      burst: #{burst}" if burst
  end
  lines
end

private def wp3_batch_lines : Array(String)
  [
    "batch:",
    "  batch_mode: debounce",
    "  debounce:",
    "    idle_ms: 5000",
    "    max_wait_ms: 10000",
    "  queue:",
    "    max_pending_batches: 1",
  ]
end

private def wp3_workflow_yaml(id : String, source : String,
                              security : Array(String)? = nil,
                              batch : Array(String)? = nil) : String
  lines = [
    "id: #{id}",
    "description: wp3 e2e",
    "enabled: true",
    "trigger:",
    "  type: webhook",
    "  source: #{source}",
  ]
  lines.concat(security) if security
  lines.concat(batch) if batch
  lines.concat([
    "actions:",
    "  - id: remember",
    "    tool: memory.save",
    "    args:",
    "      key: \"hook-${trigger.event_id}\"",
    "      body: \"wp3 ok\"",
  ])
  lines.join("\n") + "\n"
end

private def wp3_write_workflow(dir : Path, id : String, source : String,
                               security : Array(String)? = nil,
                               batch : Array(String)? = nil) : Nil
  FileUtils.mkdir_p(dir / "workflows")
  File.write(dir / "workflows" / "#{id}.yaml", wp3_workflow_yaml(id, source, security, batch))
end

private def wp3_signed_headers(secret : String, body : String, timestamp : String? = nil,
                               key : String? = "k1", signature : String? = nil,
                               authorization : String? = nil) : HTTP::Headers
  ts = timestamp || Time.utc.to_unix.to_s
  headers = HTTP::Headers{
    "X-Sebas-Timestamp" => ts,
    "X-Sebas-Signature" => (signature || ::Sebas::Platform::Keys::HookHmac.signature_for(secret, ts, body)),
  }
  headers["Idempotency-Key"] = key if key
  headers["Authorization"] = authorization if authorization
  headers
end

private def wp3_post(gateway : ::Sebas::Platform::CLI::Gateway, hook : String, body : String,
                     headers : HTTP::Headers = HTTP::Headers.new) : HTTP::Client::Response
  HTTP::Client.post("http://127.0.0.1:#{gateway.http.port}/hooks/#{hook}", headers: headers, body: body)
end

private def wp3_http_metrics(gateway : ::Sebas::Platform::CLI::Gateway, token : String?) : HTTP::Client::Response
  headers = HTTP::Headers{"Accept" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  HTTP::Client.get("http://127.0.0.1:#{gateway.http.port}/api/v1/metrics.hooks", headers: headers)
end

private def wp3_hook_row(snapshot : JSON::Any, hook : String) : JSON::Any
  row = snapshot["hooks"].as_a.find { |entry| entry["hook"].as_s == hook }
  row || raise "missing hook row #{hook}"
end

private def wp3_update_workflow(gateway : ::Sebas::Platform::CLI::Gateway, id : String, source : String) : Nil
  result = gateway.ipc.commands.call("workflows.update", {
    "id"     => JSON::Any.new(id),
    "source" => JSON::Any.new(source),
  })
  result.should_not be_nil
  result.as(::Sebas::Admin::Service::Result).status.should eq(200)
end

describe "webhook rate limit / metrics.hooks / exposure warning / audit（M12.2-WP3 #1028）" do
  it "limits per-hook token buckets after auth+idempotency, isolates hooks, recovers/reloads and keeps legacy controls (E10/E15)" do
    dir = gateway_tmp_dir("wp3-rate")
    FileUtils.mkdir_p(dir / "workflows")
    wp3_write_workflow(dir, "hmac", "hmac", wp3_security_lines("hmac"))
    wp3_write_workflow(dir, "strict", "strict", wp3_security_lines("hmac", rps: 20.0, burst: 2))
    wp3_write_workflow(dir, "keycheck", "keycheck", wp3_security_lines("hmac", rps: 20.0, burst: 2))
    wp3_write_workflow(dir, "mode-none", "mode-none", wp3_security_lines("none", rps: 20.0, burst: 2))
    wp3_write_workflow(dir, "legacy", "legacy")
    wp3_write_workflow(dir, "plain", "plain")
    wp3_write_workflow(dir, "capacity", "capacity", batch: wp3_batch_lines)
    %w[hmac strict keycheck].each { |hook| wp3_secret_store(dir).set(hook, "wp3-secret") }
    begin
      wp3_with_http_token("tok-wp3") do
        gateway = wp3_gateway(wp3_config, dir)
        begin
          gateway.run
          body = %({"wp3": true})

          # 鉴权失败不消耗令牌：默认 5 rps/10 burst 先失败一次再发 10 个成功请求
          failed_auth = wp3_post(gateway, "hmac", body,
            wp3_signed_headers("wrong-secret", body, key: "bad-auth"))
          failed_auth.status_code.should eq(401)
          10.times do |i|
            wp3_post(gateway, "hmac", body, wp3_signed_headers("wp3-secret", body, key: "h#{i}"))
              .status_code.should eq(202)
          end
          limited = wp3_post(gateway, "hmac", body, wp3_signed_headers("wp3-secret", body, key: "h10"))
          limited.status_code.should eq(429)
          limited.body.should eq(%({"error":"rate limited","retryable":true}))
          gateway.store.session_input?("webhook:hmac:h10").should be_false

          # 其他 hook 的桶独立：strict 自定义 burst=2 仍可用
          2.times do |i|
            wp3_post(gateway, "strict", body, wp3_signed_headers("wp3-secret", body, key: "s#{i}")).status_code.should eq(202)
          end
          strict_limited = wp3_post(gateway, "strict", body, wp3_signed_headers("wp3-secret", body, key: "s2"))
          strict_limited.status_code.should eq(429)
          JSON.parse(strict_limited.body)["error"].as_s.should eq("rate limited")

          # missing/blank Idempotency-Key 400 与验签失败 401 均不消耗令牌
          wp3_post(gateway, "keycheck", body, wp3_signed_headers("wp3-secret", body, key: nil)).status_code.should eq(400)
          wp3_post(gateway, "keycheck", body, wp3_signed_headers("wp3-secret", body, key: "kc-bad",
            signature: "sha256=" + ("0" * 64))).status_code.should eq(401)
          2.times do |i|
            wp3_post(gateway, "keycheck", body, wp3_signed_headers("wp3-secret", body, key: "kc#{i}")).status_code.should eq(202)
          end
          wp3_post(gateway, "keycheck", body, wp3_signed_headers("wp3-secret", body, key: "kc2")).status_code.should eq(429)

          # 等待回填后恢复（strict rps=20，等 110ms 至少回填 1 个令牌）
          sleep 110.milliseconds
          wp3_post(gateway, "strict", body, wp3_signed_headers("wp3-secret", body, key: "s3")).status_code.should eq(202)

          # mode:none 显式 security 也限流；缺 Bearer 401 不消耗令牌，413 先于限流
          wp3_post(gateway, "mode-none", body).status_code.should eq(401)
          2.times do |i|
            wp3_post(gateway, "mode-none", body,
              HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "n#{i}"}).status_code.should eq(202)
          end
          none_limited = wp3_post(gateway, "mode-none", body,
            HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "n2"})
          none_limited.status_code.should eq(429)
          JSON.parse(none_limited.body)["error"].as_s.should eq("rate limited")

          # 无 security 的 hook 不建桶：高频全部通过；同一 key 重放 duplicate
          15.times do |i|
            wp3_post(gateway, "legacy", body,
              HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "l#{i}"}).status_code.should eq(202)
          end

          # 重载重建限流桶（旧桶清零）：strict 刚才已满，update 后下一请求直接 202
          wp3_update_workflow(gateway, "strict",
            wp3_workflow_yaml("strict", "strict", wp3_security_lines("hmac", rps: 20.0, burst: 2)))
          wp3_post(gateway, "strict", body, wp3_signed_headers("wp3-secret", body, key: "s4")).status_code.should eq(202)
          wp3_post(gateway, "strict", body, wp3_signed_headers("wp3-secret", body, key: "s5")).status_code.should eq(202)
          wp3_post(gateway, "strict", body, wp3_signed_headers("wp3-secret", body, key: "s6")).status_code.should eq(429)

          # E15 对照：无 security 的 Bearer/unknown/413/duplicate/容量 429 与 metrics.scheduling 不变
          plain_headers = HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "p1"}
          wp3_post(gateway, "plain", body).status_code.should eq(401)
          wp3_post(gateway, "plain", body, plain_headers).status_code.should eq(202)
          dup = wp3_post(gateway, "plain", body, plain_headers)
          dup.status_code.should eq(202)
          JSON.parse(dup.body)["status"].as_s.should eq("duplicate")
          wp3_post(gateway, "unknown", body, plain_headers).status_code.should eq(404)
          big = "x" * 1_048_577
          cap_one = wp3_post(gateway, "capacity", body,
            HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "cap1"})
          cap_one.status_code.should eq(202)
          ::Log.capture("sebas.gateway", :warn) do |logs|
            wp3_post(gateway, "plain", body).status_code.should eq(401)
            wp3_post(gateway, "plain", big,
              HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "big"}).status_code.should eq(413)
            cap = wp3_post(gateway, "capacity", body,
              HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "cap2"})
            cap.status_code.should eq(429)
            JSON.parse(cap.body)["error"].as_s.should eq("capacity exceeded")
            logs.empty
          end
          metrics = HTTP::Client.get("http://127.0.0.1:#{gateway.http.port}/api/v1/metrics.scheduling",
            headers: HTTP::Headers{"Authorization" => "Bearer tok-wp3"})
          metrics.status_code.should eq(200)
          parsed = JSON.parse(metrics.body)
          parsed["scheduler_counters"].as_a.should_not be_nil
          parsed["steer_by_status"].as_h.should_not be_nil
          parsed["recovery_batches"].as_i64.should be >= 0_i64
        ensure
          gateway.shutdown
        end
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "exposes metrics.hooks over HTTP/IPC, audits rate/capacity rejections, and zeroes counters on restart (E12/E13)" do
    dir = gateway_tmp_dir("wp3-metrics")
    FileUtils.mkdir_p(dir / "workflows")
    wp3_write_workflow(dir, "hmac", "hmac", wp3_security_lines("hmac", rps: 0.1, burst: 3, tolerance: 60))
    wp3_write_workflow(dir, "cap", "cap", wp3_security_lines("hmac", rps: 100.0, burst: 100), wp3_batch_lines)
    wp3_write_workflow(dir, "legacy", "legacy")
    %w[hmac cap].each { |hook| wp3_secret_store(dir).set(hook, "wp3-secret") }
    begin
      wp3_with_http_token("tok-metrics") do
        gateway = wp3_gateway(wp3_config, dir)
        begin
          gateway.run
          body = %({"metrics":true,"marker":"body-only-marker"})

          wp3_post(gateway, "hmac", body, wp3_signed_headers("wp3-secret", body, key: "a1")).status_code.should eq(202)
          wp3_post(gateway, "hmac", body, wp3_signed_headers("wp3-secret", body, key: "a1")).status_code.should eq(202)
          ::Log.capture("sebas.gateway", :warn) do |logs|
            resp = wp3_post(gateway, "hmac", body,
              wp3_signed_headers("wrong", body, key: "bad", authorization: "Bearer auth-only-marker"))
            resp.status_code.should eq(401)
            logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=invalid_signature status=401")
          end
          ::Log.capture("sebas.gateway", :warn) do |logs|
            resp = wp3_post(gateway, "hmac", body, wp3_signed_headers("wp3-secret", body, key: nil))
            resp.status_code.should eq(400)
            logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=missing_idempotency_key status=400")
          end
          big = "x" * 1_048_577
          ::Log.capture("sebas.gateway", :warn) do |logs|
            resp = wp3_post(gateway, "hmac", big, wp3_signed_headers("wp3-secret", big, key: "big"))
            resp.status_code.should eq(413)
            logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=payload_too_large status=413")
          end
          wp3_post(gateway, "hmac", body, wp3_signed_headers("wp3-secret", body, key: "a2")).status_code.should eq(202)
          ::Log.capture("sebas.gateway", :warn) do |logs|
            resp = wp3_post(gateway, "hmac", body, wp3_signed_headers("wp3-secret", body, key: "a3"))
            resp.status_code.should eq(429)
            logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=rate_limited status=429")
          end
          wp3_post(gateway, "cap", body, wp3_signed_headers("wp3-secret", body, key: "c1")).status_code.should eq(202)
          ::Log.capture("sebas.gateway", :warn) do |logs|
            resp = wp3_post(gateway, "cap", body, wp3_signed_headers("wp3-secret", body, key: "c2"))
            resp.status_code.should eq(429)
            logs.check(:warn, "audit: hook ingress rejected hook=cap reason=capacity_exceeded status=429")
          end
          wp3_post(gateway, "legacy", body,
            HTTP::Headers{"Authorization" => "Bearer tok-metrics", "Idempotency-Key" => "l1"}).status_code.should eq(202)

          # HTTP token 闸：无/错 token 401；正确 token 200
          wp3_http_metrics(gateway, nil).status_code.should eq(401)
          wp3_http_metrics(gateway, "wrong").status_code.should eq(401)
          response = wp3_http_metrics(gateway, "tok-metrics")
          response.status_code.should eq(200)
          snapshot = JSON.parse(response.body)
          hooks = snapshot["hooks"].as_a
          hooks.map(&.["hook"].as_s).should eq(["cap", "hmac", "legacy"])

          hmac_row = wp3_hook_row(snapshot, "hmac")
          hmac_row["mode"].as_s.should eq("hmac")
          hmac_row["rate_limit"]["rps"].as_f.should eq(0.1)
          hmac_row["rate_limit"]["burst"].as_i64.should eq(3_i64)
          hmac_counters = hmac_row["counters"].as_h
          hmac_counters.keys.sort!.should eq(::Sebas::Admin::HTTP::HookMetrics::COUNTER_KEYS.sort)
          hmac_counters["requests"].as_i64.should eq(7_i64)
          hmac_counters["accepted"].as_i64.should eq(2_i64)
          hmac_counters["duplicate"].as_i64.should eq(1_i64)
          hmac_counters["auth_rejected"].as_i64.should eq(1_i64)
          hmac_counters["missing_idempotency_key"].as_i64.should eq(1_i64)
          hmac_counters["rate_limited"].as_i64.should eq(1_i64)
          hmac_counters["payload_too_large"].as_i64.should eq(1_i64)
          hmac_counters["capacity_exceeded"].as_i64.should eq(0_i64)

          cap_row = wp3_hook_row(snapshot, "cap")
          cap_row["counters"]["requests"].as_i64.should eq(2_i64)
          cap_row["counters"]["accepted"].as_i64.should eq(1_i64)
          cap_row["counters"]["capacity_exceeded"].as_i64.should eq(1_i64)

          legacy_row = wp3_hook_row(snapshot, "legacy")
          legacy_row["mode"].as_s.should eq("none")
          legacy_row["rate_limit"].raw.should be_nil
          legacy_row["counters"]["requests"].as_i64.should eq(1_i64)
          legacy_row["counters"]["accepted"].as_i64.should eq(1_i64)

          # 查询无副作用：再次查询同形；不扣令牌（hmac 桶仍满）
          again = JSON.parse(wp3_http_metrics(gateway, "tok-metrics").body)
          again.should eq(snapshot)
          wp3_post(gateway, "hmac", body, wp3_signed_headers("wp3-secret", body, key: "a4")).status_code.should eq(429)

          # IPC REGISTRY 同源载荷 + 认证要求（真实 socket 分发由既有 registry socket spec 覆盖）
          ::Sebas::Admin::Service::Commands.auth_required?("metrics.hooks").should be_true
          ipc_result = gateway.ipc.commands.call("metrics.hooks", {} of String => JSON::Any)
          ipc_result.should_not be_nil
          ipc_result.try(&.status).should eq(200)
          ipc_result.try(&.payload).should eq(JSON.parse(wp3_http_metrics(gateway, "tok-metrics").body).as_h)
        ensure
          gateway.shutdown
        end

        # 重启后计数器清零
        restarted = wp3_gateway(wp3_config, dir)
        begin
          restarted.run
          zero = JSON.parse(wp3_http_metrics(restarted, "tok-metrics").body)
          zero["hooks"].as_a.map(&.["hook"].as_s).should eq(["cap", "hmac", "legacy"])
          zero["hooks"].as_a.each do |row|
            row["counters"].as_h.values.sum(&.as_i64).should eq(0_i64)
          end
        ensure
          restarted.shutdown
        end
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "warns on non-loopback bind only with effective mode:none hooks at startup and after workflow reload (E11)" do
    dir = gateway_tmp_dir("wp3-warn")
    FileUtils.mkdir_p(dir / "workflows")
    wp3_write_workflow(dir, "plain", "plain")
    wp3_write_workflow(dir, "none-sec", "none-sec", wp3_security_lines("none"))
    wp3_write_workflow(dir, "hmac", "hmac", wp3_security_lines("hmac"))
    begin
      wp3_with_http_token("tok-warn") do
        gateway = wp3_gateway(wp3_config("0.0.0.0"), dir)
        begin
          ::Log.capture("sebas.gateway", :warn) do |logs|
            gateway.run
            logs.check(:warn, "webhook exposure warning: non-loopback bind=0.0.0.0 hook_count=2 hooks=none-sec,plain effective_mode=none")
          end
          HTTP::Client.get("http://127.0.0.1:#{gateway.http.port}/api/v1/sessions.list").status_code.should eq(200)

          wp3_update_workflow(gateway, "plain",
            wp3_workflow_yaml("plain", "plain", wp3_security_lines("hmac")))
          ::Log.capture("sebas.gateway", :warn) do |logs|
            wp3_update_workflow(gateway, "none-sec",
              wp3_workflow_yaml("none-sec", "none-sec", wp3_security_lines("hmac")))
            logs.empty
          end
          ::Log.capture("sebas.gateway", :warn) do |logs|
            wp3_update_workflow(gateway, "none-sec",
              wp3_workflow_yaml("none-sec", "none-sec", wp3_security_lines("none")))
            logs.check(:warn, /webhook exposure warning: non-loopback bind=0\.0\.0\.0 hook_count=1 hooks=none-sec/)
          end
        ensure
          gateway.shutdown
        end
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
