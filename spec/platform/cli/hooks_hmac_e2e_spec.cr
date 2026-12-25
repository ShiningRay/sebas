require "spec"
require "file_utils"
require "http/client"
require "json"
require "log/spec"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/keys/keys"
require "../../../src/platform/keys/hook_secret_store"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"
require "../../../src/channels/email/adapter"

["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"].each do |key|
  ENV.delete(key)
end

HOOK_AUDIT_UNAVAILABLE = "audit: hook ingress rejected hook=hmac-nosecret reason=secret_unavailable status=401"

private def hook_hmac_config(bind : String = "127.0.0.1") : ::Sebas::Platform::Config::Config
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

private def hook_gateway(dir : Path, bind : String = "127.0.0.1") : ::Sebas::Platform::CLI::Gateway
  ::Sebas::Platform::CLI::Gateway.new(hook_hmac_config(bind), dir) do |agent, _key|
    ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
  end
end

private def with_hook_http_token(token : String?, &)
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

private def hook_security_yaml(mode : String, tolerance : Int32? = nil,
                               rps : Float64? = nil, burst : Int32? = nil) : String
  String.build do |io|
    io << "  security:\n"
    io << "    mode: #{mode}\n"
    io << "    timestamp_tolerance_seconds: #{tolerance}\n" if tolerance
    if rps || burst
      io << "    rate_limit:\n"
      io << "      rps: #{rps}\n" if rps
      io << "      burst: #{burst}\n" if burst
    end
  end
end

private def hook_workflow_yaml(id : String, source : String, security : String? = nil,
                               batch : String? = nil) : String
  <<-YAML
    id: #{id}
    description: hook hmac spec
    enabled: true
    trigger:
      type: webhook
      source: #{source}
    #{security || ""}
    #{batch || ""}
    actions:
      - id: remember
        tool: memory.save
        args:
          key: "hook-${trigger.event_id}"
          body: "hmac ok"
    YAML
end

private def hook_secret_store(dir : Path) : ::Sebas::Platform::Keys::HookSecretStore
  ::Sebas::Platform::Keys::HookSecretStore.new(
    ::Sebas::Platform::Keys::EncryptedFileVault.open(
      dir / "secrets.vault", ::Sebas::Platform::Keys.platform_keyring))
end

private def hook_signed_headers(secret : String, body : String, timestamp : String? = nil,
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

private def wp3_update_workflow(gateway : ::Sebas::Platform::CLI::Gateway, id : String, source : String) : Nil
  result = gateway.ipc.commands.call("workflows.update", {
    "id"     => JSON::Any.new(id),
    "source" => JSON::Any.new(source),
  })
  result.should_not be_nil
  result.as(::Sebas::Admin::Service::Result).status.should eq(200)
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

module Sebas
  describe "webhook HMAC ingress（M12.2-WP2 #1027 E4–E9/E13–E15）" do
    it "accepts signed requests without Bearer, enforces raw body/timestamp/idempotency, and audits failures" do
      dir = gateway_tmp_dir("hooks-hmac-e2e")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "hmac.yaml",
        hook_workflow_yaml("hmac-hook", "hmac", hook_security_yaml("hmac", 60)))
      File.write(dir / "workflows" / "nosecret.yaml",
        hook_workflow_yaml("nosecret-hook", "hmac-nosecret", hook_security_yaml("hmac", 60)))
      hook_secret_store(dir).set("hmac", "secret-one")
      begin
        with_hook_http_token(nil) do
          gateway = hook_gateway(dir)
          begin
            gateway.run
            base = "http://127.0.0.1:#{gateway.http.port}"
            body = %({"action":"deploy","text":"hello 世界"})

            # E4/E7：正确签名 + key + 无 Bearer（全局 token 未配置）→ 202
            first = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", body, key: "k1"), body: body)
            first.status_code.should eq(202)
            JSON.parse(first.body)["event_id"].as_s.should eq("webhook:hmac:k1")
            JSON.parse(first.body)["status"].as_s.should eq("accepted")
            stale_auth = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", body, key: "stale-auth",
                authorization: "Bearer stale-token"),
              body: body)
            stale_auth.status_code.should eq(202)

            # E6：同 key 重放 → 202 duplicate，无新事件
            replay = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", body, key: "k1"), body: body)
            replay.status_code.should eq(202)
            JSON.parse(replay.body)["event_id"].as_s.should eq("webhook:hmac:k1")
            JSON.parse(replay.body)["status"].as_s.should eq("duplicate")

            # 原始请求体字节：空白/换行/多字节按收到字节签名；改任一字节 → 401
            raw = "{\n  \"a\": 1,\n  \"text\": \"世界\"\n}\n"
            raw_ok = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", raw, key: "raw"), body: raw)
            raw_ok.status_code.should eq(202)
            bad_body = raw + " "
            raw_bad = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", raw, key: "bad-body"), body: bad_body)
            raw_bad.status_code.should eq(401)
            gateway.store.intent_status("webhook:hmac:bad-body").should be_nil

            # 401 统一 body（缺头/格式错/签名错/越窗/secret 缺失）
            missing_headers = HTTP::Client.post("#{base}/hooks/hmac",
              headers: HTTP::Headers{"Idempotency-Key" => "no-headers"}, body: body)
            missing_headers.status_code.should eq(401)
            bad_shape = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", body, key: "bad-shape", signature: "sha256=abc"),
              body: body)
            bad_shape.status_code.should eq(401)
            wrong_secret = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("nope", body, key: "wrong-sig"), body: body)
            wrong_secret.status_code.should eq(401)
            expired_ts = (Time.utc.to_unix - 61).to_s
            expired = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", body, timestamp: expired_ts, key: "expired"),
              body: body)
            expired.status_code.should eq(401)
            future = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", body,
                timestamp: (Time.utc.to_unix + 61).to_s, key: "future"),
              body: body)
            future.status_code.should eq(401)

            # E5：容差内过去/未来通过
            inside_past = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", body,
                timestamp: (Time.utc.to_unix - 10).to_s, key: "inside-past"),
              body: body)
            inside_past.status_code.should eq(202)
            inside_future = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", body,
                timestamp: (Time.utc.to_unix + 10).to_s, key: "inside-future"),
              body: body)
            inside_future.status_code.should eq(202)

            # E13 审计：只含 hook/reason/status，不含 secret/body/签名/凭据
            ::Log.capture("sebas.gateway", :warn) do |logs|
              wrong_sig = HTTP::Client.post("#{base}/hooks/hmac",
                headers: hook_signed_headers("secret-one", body, key: "audit-sig",
                  signature: "sha256=" + ("0" * 64)),
                body: body)
              wrong_sig.status_code.should eq(401)
              logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=invalid_signature status=401")
            end
            ::Log.capture("sebas.gateway", :warn) do |logs|
              expired_audit = HTTP::Client.post("#{base}/hooks/hmac",
                headers: hook_signed_headers("secret-one", body, timestamp: expired_ts, key: "audit-ts"),
                body: body)
              expired_audit.status_code.should eq(401)
              logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=timestamp_out_of_window status=401")
            end
            ::Log.capture("sebas.gateway", :warn) do |logs|
              missing_key = HTTP::Client.post("#{base}/hooks/hmac",
                headers: hook_signed_headers("secret-one", body, key: nil), body: body)
              missing_key.status_code.should eq(400)
              JSON.parse(missing_key.body)["error"].as_s.should eq("idempotency key required")
              logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=missing_idempotency_key status=400")
            end
            blank_key = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("secret-one", body, key: "   "), body: body)
            blank_key.status_code.should eq(400)
            JSON.parse(blank_key.body)["error"].as_s.should eq("idempotency key required")
            gateway.store.intent_status("webhook:hmac:audit-sig").should be_nil

            # E8：secret 缺失 → 401 fail-closed + secret_unavailable 审计；写入后不重启即 202
            ::Log.capture("sebas.gateway", :warn) do |logs|
              no_secret = HTTP::Client.post("#{base}/hooks/hmac-nosecret",
                headers: hook_signed_headers("secret-one", body, key: "ns1"), body: body)
              no_secret.status_code.should eq(401)
              logs.check(:warn, HOOK_AUDIT_UNAVAILABLE)
            end
            gateway.store.intent_status("webhook:hmac-nosecret:ns1").should be_nil
            hook_secret_store(dir).set("hmac-nosecret", "fresh-secret")
            fresh_ok = HTTP::Client.post("#{base}/hooks/hmac-nosecret",
              headers: hook_signed_headers("fresh-secret", body, key: "ns2"), body: body)
            fresh_ok.status_code.should eq(202)

            # vault 读取失败（损坏 JSON）同样 fail-closed 401 + secret_unavailable
            File.write(dir / "secrets.vault", "not-json")
            ::Log.capture("sebas.gateway", :warn) do |logs|
              unreadable = HTTP::Client.post("#{base}/hooks/hmac-nosecret",
                headers: hook_signed_headers("fresh-secret", body, key: "ns3"), body: body)
              unreadable.status_code.should eq(401)
              logs.check(:warn, HOOK_AUDIT_UNAVAILABLE)
            end
            gateway.store.intent_status("webhook:hmac-nosecret:ns3").should be_nil

            # 401 响应体不区分失败原因
            [missing_headers.body, bad_shape.body, wrong_secret.body, expired.body, future.body].uniq
              .should eq([%({"error": "unauthorized"})])
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "rotates vault secret without restart and serves concurrent signed requests (E8/E9)" do
      dir = gateway_tmp_dir("hooks-hmac-rotate")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "hmac.yaml",
        hook_workflow_yaml("hmac-hook", "hmac", hook_security_yaml("hmac", 120)))
      hook_secret_store(dir).set("hmac", "old-secret")
      begin
        with_hook_http_token(nil) do
          gateway = hook_gateway(dir)
          begin
            gateway.run
            base = "http://127.0.0.1:#{gateway.http.port}"
            body = %({"rotate": true})
            old_ok = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("old-secret", body, key: "old-1"), body: body)
            old_ok.status_code.should eq(202)

            # 独立 vault 实例覆盖，模拟 CLI rotate；gateway 不重启
            hook_secret_store(dir).rotate("hmac", "new-secret")
            old_rejected = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("old-secret", body, key: "old-2"), body: body)
            old_rejected.status_code.should eq(401)
            new_ok = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("new-secret", body, key: "new-1"), body: body)
            new_ok.status_code.should eq(202)

            # 并发请求共享同一 vault 串行读：不崩、无半更新、均 202
            done = Channel(Int32).new(6)
            6.times do |index|
              spawn do
                item = %({"rotate": #{index}})
                response = HTTP::Client.post("#{base}/hooks/hmac",
                  headers: hook_signed_headers("new-secret", item, key: "c#{index}"), body: item)
                done.send(response.status_code)
              end
            end
            statuses = Array.new(6) { done.receive }
            statuses.uniq.should eq([202])

            after_old = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("old-secret", body, key: "old-3"), body: body)
            after_old.status_code.should eq(401)
            after_new = HTTP::Client.post("#{base}/hooks/hmac",
              headers: hook_signed_headers("new-secret", body, key: "new-2"), body: body)
            after_new.status_code.should eq(202)
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "applies mode/tolerance changes on the next request and keeps old registration on invalid reload (E14)" do
      dir = gateway_tmp_dir("hooks-hmac-reload")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "reload.yaml",
        hook_workflow_yaml("reload-hook", "reload", hook_security_yaml("hmac", 60)))
      hook_secret_store(dir).set("reload", "reload-secret")
      begin
        with_hook_http_token("tok-reload") do
          gateway = hook_gateway(dir)
          begin
            gateway.run
            base = "http://127.0.0.1:#{gateway.http.port}"
            body = %({"reload": true})

            first = HTTP::Client.post("#{base}/hooks/reload",
              headers: hook_signed_headers("reload-secret", body, key: "r1"), body: body)
            first.status_code.should eq(202)

            # hmac → none：下一请求回到 Bearer；签名头被忽略
            none_source = hook_workflow_yaml("reload-hook", "reload", hook_security_yaml("none"))
            result = gateway.ipc.commands.call("workflows.update", {
              "id" => JSON::Any.new("reload-hook"), "source" => JSON::Any.new(none_source),
            })
            result.should_not be_nil
            result.as(Admin::Service::Result).status.should eq(200)
            signed_no_bearer = HTTP::Client.post("#{base}/hooks/reload",
              headers: hook_signed_headers("reload-secret", body, key: "r2"), body: body)
            signed_no_bearer.status_code.should eq(401)
            bearer = HTTP::Headers{
              "Authorization"   => "Bearer tok-reload",
              "Idempotency-Key" => "r3",
            }
            bearer_ok = HTTP::Client.post("#{base}/hooks/reload", headers: bearer, body: body)
            bearer_ok.status_code.should eq(202)
            bearer_bad_sig = HTTP::Headers{
              "Authorization"     => "Bearer tok-reload",
              "Idempotency-Key"   => "r4",
              "X-Sebas-Timestamp" => "1",
              "X-Sebas-Signature" => "sha256=" + ("0" * 64),
            }
            ignored_sig = HTTP::Client.post("#{base}/hooks/reload", headers: bearer_bad_sig, body: body)
            ignored_sig.status_code.should eq(202)

            # none → hmac，容差从 60 改 120：下一次请求即生效
            hmac_source = hook_workflow_yaml("reload-hook", "reload", hook_security_yaml("hmac", 120))
            result2 = gateway.ipc.commands.call("workflows.update", {
              "id" => JSON::Any.new("reload-hook"), "source" => JSON::Any.new(hmac_source),
            })
            result2.should_not be_nil
            result2.as(Admin::Service::Result).status.should eq(200)
            now_signed = HTTP::Client.post("#{base}/hooks/reload",
              headers: hook_signed_headers("reload-secret", body, key: "r5"), body: body)
            now_signed.status_code.should eq(202)
            within_new = HTTP::Client.post("#{base}/hooks/reload",
              headers: hook_signed_headers("reload-secret", body,
                timestamp: (Time.utc.to_unix - 100).to_s, key: "r6"),
              body: body)
            within_new.status_code.should eq(202)
            beyond_new = HTTP::Client.post("#{base}/hooks/reload",
              headers: hook_signed_headers("reload-secret", body,
                timestamp: (Time.utc.to_unix - 130).to_s, key: "r7"),
              body: body)
            beyond_new.status_code.should eq(401)

            # 非法 security reload：拒绝并保留旧注册（仍为 hmac 容差 120）
            bad_source = hook_workflow_yaml("reload-hook", "reload",
              hook_security_yaml("hmac", 9999))
            bad_result = gateway.ipc.commands.call("workflows.update", {
              "id" => JSON::Any.new("reload-hook"), "source" => JSON::Any.new(bad_source),
            })
            bad_result.should_not be_nil
            bad = bad_result.as(Admin::Service::Result)
            bad.status.should eq(400)
            bad.error.to_s.should contain("workflow.reload-hook.trigger.security.timestamp_tolerance_seconds")
            kept_ok = HTTP::Client.post("#{base}/hooks/reload",
              headers: hook_signed_headers("reload-secret", body,
                timestamp: (Time.utc.to_unix - 100).to_s, key: "r8"),
              body: body)
            kept_ok.status_code.should eq(202)
            kept_still_hmac = HTTP::Client.post("#{base}/hooks/reload",
              headers: hook_signed_headers("reload-secret", body, key: "r9"), body: body)
            kept_still_hmac.status_code.should eq(202)
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "keeps no-security/mode:none Bearer, unknown 404, 413 and duplicate behavior unchanged" do
      dir = gateway_tmp_dir("hooks-hmac-control")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "plain.yaml", hook_workflow_yaml("plain-hook", "plain"))
      File.write(dir / "workflows" / "none.yaml",
        hook_workflow_yaml("none-hook", "none-sec", hook_security_yaml("none")))
      File.write(dir / "workflows" / "capacity.yaml", <<-YAML)
        id: capacity-hook
        description: hook capacity control
        enabled: true
        trigger:
          type: webhook
          source: capacity
          security:
            mode: none
        batch:
          batch_mode: debounce
          debounce:
            idle_ms: 5000
            max_wait_ms: 10000
          queue:
            max_pending_batches: 1
        actions:
          - id: remember
            tool: memory.save
            args:
              key: "hook-${trigger.event_id}"
              body: "capacity"
        YAML
      begin
        with_hook_http_token("tok-control") do
          gateway = hook_gateway(dir)
          begin
            gateway.run
            base = "http://127.0.0.1:#{gateway.http.port}"
            body = %({"control": true})
            no_bearer = HTTP::Client.post("#{base}/hooks/plain",
              headers: HTTP::Headers{"Idempotency-Key" => "p0"}, body: body)
            no_bearer.status_code.should eq(401)
            wrong_bearer = HTTP::Client.post("#{base}/hooks/plain",
              headers: HTTP::Headers{"Authorization" => "Bearer nope", "Idempotency-Key" => "p0"}, body: body)
            wrong_bearer.status_code.should eq(401)

            auth = HTTP::Headers{
              "Authorization"   => "Bearer tok-control",
              "Idempotency-Key" => "p1",
            }
            accepted = HTTP::Client.post("#{base}/hooks/plain", headers: auth, body: body)
            accepted.status_code.should eq(202)
            JSON.parse(accepted.body)["status"].as_s.should eq("accepted")
            dup = HTTP::Client.post("#{base}/hooks/plain", headers: auth, body: body)
            dup.status_code.should eq(202)
            JSON.parse(dup.body)["status"].as_s.should eq("duplicate")

            unknown_no_auth = HTTP::Client.post("#{base}/hooks/unknown",
              headers: HTTP::Headers{"Idempotency-Key" => "u0"}, body: body)
            unknown_no_auth.status_code.should eq(401)
            unknown = HTTP::Client.post("#{base}/hooks/unknown",
              headers: HTTP::Headers{"Authorization" => "Bearer tok-control", "Idempotency-Key" => "u1"},
              body: body)
            unknown.status_code.should eq(404)
            JSON.parse(unknown.body)["error"].as_s.should eq("unknown hook")

            none_no_bearer = HTTP::Client.post("#{base}/hooks/none-sec",
              headers: HTTP::Headers{"Idempotency-Key" => "n0"}, body: body)
            none_no_bearer.status_code.should eq(401)
            none_ok = HTTP::Client.post("#{base}/hooks/none-sec",
              headers: HTTP::Headers{"Authorization" => "Bearer tok-control", "Idempotency-Key" => "n1"},
              body: body)
            none_ok.status_code.should eq(202)

            big = "x" * 1_048_577
            big_response = HTTP::Client.post("#{base}/hooks/plain",
              headers: HTTP::Headers{"Authorization" => "Bearer tok-control", "Idempotency-Key" => "big"},
              body: big)
            big_response.status_code.should eq(413)
            JSON.parse(big_response.body)["error"].as_s.should eq("payload too large")
            gateway.store.intent_status("webhook:plain:big").should be_nil

            # 既有容量满 429 capacity exceeded 不变（debounce 收集占 1 批，max_pending_batches=1）
            cap_first = HTTP::Client.post("#{base}/hooks/capacity",
              headers: HTTP::Headers{"Authorization" => "Bearer tok-control", "Idempotency-Key" => "cap1"},
              body: body)
            cap_first.status_code.should eq(202)
            cap_full = HTTP::Client.post("#{base}/hooks/capacity",
              headers: HTTP::Headers{"Authorization" => "Bearer tok-control", "Idempotency-Key" => "cap2"},
              body: body)
            cap_full.status_code.should eq(429)
            cap_json = JSON.parse(cap_full.body)
            cap_json["error"].as_s.should eq("capacity exceeded")
            cap_json["retryable"].as_bool.should be_true
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "webhook per-hook rate limit, exposure warning and metrics.hooks（M12.2-WP3 #1028）" do
    it "limits per-hook token buckets after auth+idempotency and rebuilds buckets on workflow reload (E10)" do
      STDERR.puts "[wp3-debug] E10 start"
      dir = gateway_tmp_dir("wp3-rate")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "hmac.yaml",
        hook_workflow_yaml("hmac", "hmac", hook_security_yaml("hmac")))
      File.write(dir / "workflows" / "strict.yaml",
        hook_workflow_yaml("strict", "strict", hook_security_yaml("hmac", rps: 20.0, burst: 2)))
      File.write(dir / "workflows" / "keycheck.yaml",
        hook_workflow_yaml("keycheck", "keycheck", hook_security_yaml("hmac", rps: 20.0, burst: 2)))
      File.write(dir / "workflows" / "mode-none.yaml",
        hook_workflow_yaml("mode-none", "mode-none", hook_security_yaml("none", rps: 20.0, burst: 2)))
      File.write(dir / "workflows" / "legacy.yaml", hook_workflow_yaml("legacy", "legacy"))
      %w[hmac strict keycheck].each { |hook| hook_secret_store(dir).set(hook, "wp3-secret") }
      STDERR.puts "[wp3-debug] E10 setup done"
      begin
        with_hook_http_token("tok-wp3") do
          gateway = hook_gateway(dir)
          STDERR.puts "[wp3-debug] E10 gateway new"
          begin
            gateway.run
            STDERR.puts "[wp3-debug] E10 gateway run"
            body = %({"wp3": true})
            bad_auth = wp3_post(gateway, "hmac", body,
              hook_signed_headers("wrong-secret", body, key: "bad-auth"))
            bad_auth.status_code.should eq(401)
            STDERR.puts "[wp3-debug] E10 bad auth done"
            10.times do |i|
              wp3_post(gateway, "hmac", body, hook_signed_headers("wp3-secret", body, key: "h#{i}"))
                .status_code.should eq(202)
            end
            STDERR.puts "[wp3-debug] E10 10 accepted done"
            limited = wp3_post(gateway, "hmac", body, hook_signed_headers("wp3-secret", body, key: "h10"))
            limited.status_code.should eq(429)
            limited.body.should eq(%({"error":"rate limited","retryable":true}))
            gateway.store.intent_status("webhook:hmac:h10").should be_nil
            STDERR.puts "[wp3-debug] E10 first rate limit done"

            2.times do |i|
              wp3_post(gateway, "strict", body, hook_signed_headers("wp3-secret", body, key: "s#{i}")).status_code.should eq(202)
              STDERR.puts "[wp3-debug] E10 strict accept #{i} done"
            end
            STDERR.puts "[wp3-debug] E10 strict before limited"
            strict_limited = wp3_post(gateway, "strict", body,
              hook_signed_headers("wp3-secret", body, key: "s2"))
            STDERR.puts "[wp3-debug] E10 strict limited response"
            strict_limited.status_code.should eq(429)
            STDERR.puts "[wp3-debug] E10 strict status checked"
            JSON.parse(strict_limited.body)["error"].as_s.should eq("rate limited")
            STDERR.puts "[wp3-debug] E10 strict json checked"
            STDERR.puts "[wp3-debug] E10 strict done"

            wp3_post(gateway, "keycheck", body, hook_signed_headers("wp3-secret", body, key: nil)).status_code.should eq(400)
            wp3_post(gateway, "keycheck", body, hook_signed_headers("wp3-secret", body, key: "kc-bad",
              signature: "sha256=" + ("0" * 64))).status_code.should eq(401)
            2.times do |i|
              wp3_post(gateway, "keycheck", body, hook_signed_headers("wp3-secret", body, key: "kc#{i}")).status_code.should eq(202)
            end
            wp3_post(gateway, "keycheck", body, hook_signed_headers("wp3-secret", body, key: "kc2")).status_code.should eq(429)
            sleep 110.milliseconds
            wp3_post(gateway, "strict", body, hook_signed_headers("wp3-secret", body, key: "s3")).status_code.should eq(202)
            STDERR.puts "[wp3-debug] E10 keycheck done"

            wp3_post(gateway, "mode-none", body).status_code.should eq(401)
            2.times do |i|
              wp3_post(gateway, "mode-none", body,
                HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "n#{i}"}).status_code.should eq(202)
            end
            wp3_post(gateway, "mode-none", body,
              HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "n2"}).status_code.should eq(429)
            STDERR.puts "[wp3-debug] E10 mode none done"

            15.times do |i|
              wp3_post(gateway, "legacy", body,
                HTTP::Headers{"Authorization" => "Bearer tok-wp3", "Idempotency-Key" => "l#{i}"}).status_code.should eq(202)
            end
            STDERR.puts "[wp3-debug] E10 legacy done"

            wp3_update_workflow(gateway, "strict",
              hook_workflow_yaml("strict", "strict", hook_security_yaml("hmac", rps: 20.0, burst: 2)))
            STDERR.puts "[wp3-debug] E10 reload done"
            wp3_post(gateway, "strict", body, hook_signed_headers("wp3-secret", body, key: "s4")).status_code.should eq(202)
            wp3_post(gateway, "strict", body, hook_signed_headers("wp3-secret", body, key: "s5")).status_code.should eq(202)
            wp3_post(gateway, "strict", body, hook_signed_headers("wp3-secret", body, key: "s6")).status_code.should eq(429)

            scheduling = HTTP::Client.get("http://127.0.0.1:#{gateway.http.port}/api/v1/metrics.scheduling",
              headers: HTTP::Headers{"Authorization" => "Bearer tok-wp3"})
            scheduling.status_code.should eq(200)
            JSON.parse(scheduling.body)["recovery_batches"].as_i64.should be >= 0_i64
            STDERR.puts "[wp3-debug] E10 scheduling done"
            STDERR.puts "[wp3-debug] E10 end"
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "exposes HTTP/IPC metrics.hooks, audits rate/capacity rejections and zeroes counters on restart (E12/E13)" do
      STDERR.puts "[wp3-debug] E12 start"
      dir = gateway_tmp_dir("wp3-metrics")
      FileUtils.mkdir_p(dir / "workflows")
      batch = "batch:\n  batch_mode: debounce\n  debounce:\n    idle_ms: 5000\n    max_wait_ms: 10000\n  queue:\n    max_pending_batches: 1"
      File.write(dir / "workflows" / "hmac.yaml",
        hook_workflow_yaml("hmac", "hmac", hook_security_yaml("hmac", tolerance: 60, rps: 0.1, burst: 3)))
      File.write(dir / "workflows" / "cap.yaml",
        hook_workflow_yaml("cap", "cap", hook_security_yaml("hmac", rps: 100.0, burst: 100), batch))
      File.write(dir / "workflows" / "legacy.yaml", hook_workflow_yaml("legacy", "legacy"))
      %w[hmac cap].each { |hook| hook_secret_store(dir).set(hook, "wp3-secret") }
      begin
        with_hook_http_token("tok-metrics") do
          gateway = hook_gateway(dir)
          begin
            gateway.run
            body = %({"metrics":true,"marker":"body-only-marker"})
            wp3_post(gateway, "hmac", body, hook_signed_headers("wp3-secret", body, key: "a1")).status_code.should eq(202)
            wp3_post(gateway, "hmac", body, hook_signed_headers("wp3-secret", body, key: "a1")).status_code.should eq(202)
            ::Log.capture("sebas.gateway", :warn) do |logs|
              wrong = wp3_post(gateway, "hmac", body,
                hook_signed_headers("wrong", body, key: "bad", authorization: "Bearer auth-only-marker"))
              wrong.status_code.should eq(401)
              logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=invalid_signature status=401")
            end
            ::Log.capture("sebas.gateway", :warn) do |logs|
              missing = wp3_post(gateway, "hmac", body, hook_signed_headers("wp3-secret", body, key: nil))
              missing.status_code.should eq(400)
              logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=missing_idempotency_key status=400")
            end
            big = "x" * 1_048_577
            ::Log.capture("sebas.gateway", :warn) do |logs|
              too_big = wp3_post(gateway, "hmac", big, hook_signed_headers("wp3-secret", big, key: "big"))
              too_big.status_code.should eq(413)
              logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=payload_too_large status=413")
            end
            wp3_post(gateway, "hmac", body, hook_signed_headers("wp3-secret", body, key: "a2")).status_code.should eq(202)
            ::Log.capture("sebas.gateway", :warn) do |logs|
              limited = wp3_post(gateway, "hmac", body, hook_signed_headers("wp3-secret", body, key: "a3"))
              limited.status_code.should eq(429)
              logs.check(:warn, "audit: hook ingress rejected hook=hmac reason=rate_limited status=429")
            end
            wp3_post(gateway, "cap", body, hook_signed_headers("wp3-secret", body, key: "c1")).status_code.should eq(202)
            ::Log.capture("sebas.gateway", :warn) do |logs|
              cap_full = wp3_post(gateway, "cap", body, hook_signed_headers("wp3-secret", body, key: "c2"))
              cap_full.status_code.should eq(429)
              logs.check(:warn, "audit: hook ingress rejected hook=cap reason=capacity_exceeded status=429")
            end
            wp3_post(gateway, "legacy", body,
              HTTP::Headers{"Authorization" => "Bearer tok-metrics", "Idempotency-Key" => "l1"}).status_code.should eq(202)

            wp3_http_metrics(gateway, nil).status_code.should eq(401)
            wp3_http_metrics(gateway, "wrong").status_code.should eq(401)
            response = wp3_http_metrics(gateway, "tok-metrics")
            response.status_code.should eq(200)
            snapshot = JSON.parse(response.body)
            snapshot["hooks"].as_a.map(&.["hook"].as_s).should eq(["cap", "hmac", "legacy"])
            hmac_row = wp3_hook_row(snapshot, "hmac")
            hmac_row["mode"].as_s.should eq("hmac")
            hmac_row["rate_limit"]["rps"].as_f.should eq(0.1)
            hmac_row["rate_limit"]["burst"].as_i64.should eq(3_i64)
            counters = hmac_row["counters"].as_h
            counters.keys.sort!.should eq(::Sebas::Admin::HTTP::HookMetrics::COUNTER_KEYS.sort)
            {"requests" => 7, "accepted" => 2, "duplicate" => 1, "auth_rejected" => 1,
             "missing_idempotency_key" => 1, "rate_limited" => 1, "payload_too_large" => 1,
             "capacity_exceeded" => 0}.each do |name, expected|
              counters[name].as_i64.should eq(expected.to_i64)
            end
            cap_row = wp3_hook_row(snapshot, "cap")
            cap_row["counters"]["requests"].as_i64.should eq(2_i64)
            cap_row["counters"]["accepted"].as_i64.should eq(1_i64)
            cap_row["counters"]["capacity_exceeded"].as_i64.should eq(1_i64)
            legacy_row = wp3_hook_row(snapshot, "legacy")
            legacy_row["mode"].as_s.should eq("none")
            legacy_row["rate_limit"].raw.should be_nil
            legacy_row["counters"]["requests"].as_i64.should eq(1_i64)
            legacy_row["counters"]["accepted"].as_i64.should eq(1_i64)

            JSON.parse(wp3_http_metrics(gateway, "tok-metrics").body).should eq(snapshot)
            wp3_post(gateway, "hmac", body, hook_signed_headers("wp3-secret", body, key: "a4")).status_code.should eq(429)
            ::Sebas::Admin::Service::Commands.auth_required?("metrics.hooks").should be_true
            ipc = gateway.ipc.commands.call("metrics.hooks", {} of String => JSON::Any)
            ipc.should_not be_nil
            ipc.try(&.status).should eq(200)
            ipc.try(&.payload).should eq(JSON.parse(wp3_http_metrics(gateway, "tok-metrics").body).as_h)
          ensure
            gateway.shutdown
          end

          restarted = hook_gateway(dir)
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
      STDERR.puts "[wp3-debug] E12 end"
    end

    it "warns on non-loopback bind only with effective mode:none hooks at startup and after reload (E11)" do
      STDERR.puts "[wp3-debug] E11 start"
      dir = gateway_tmp_dir("wp3-warn")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "plain.yaml", hook_workflow_yaml("plain", "plain"))
      File.write(dir / "workflows" / "none-sec.yaml",
        hook_workflow_yaml("none-sec", "none-sec", hook_security_yaml("none")))
      File.write(dir / "workflows" / "hmac.yaml",
        hook_workflow_yaml("hmac", "hmac", hook_security_yaml("hmac")))
      begin
        with_hook_http_token("tok-warn") do
          gateway = hook_gateway(dir, "0.0.0.0")
          begin
            ::Log.capture("sebas.gateway", :warn) do |logs|
              gateway.warn_hook_exposure
              logs.check(:warn, "webhook exposure warning: non-loopback bind=0.0.0.0 hook_count=2 hooks=none-sec,plain effective_mode=none")
            end

            wp3_update_workflow(gateway, "plain",
              hook_workflow_yaml("plain", "plain", hook_security_yaml("hmac")))
            ::Log.capture("sebas.gateway", :warn) do |logs|
              wp3_update_workflow(gateway, "none-sec",
                hook_workflow_yaml("none-sec", "none-sec", hook_security_yaml("hmac")))
              logs.empty
            end
            ::Log.capture("sebas.gateway", :warn) do |logs|
              wp3_update_workflow(gateway, "none-sec",
                hook_workflow_yaml("none-sec", "none-sec", hook_security_yaml("none")))
              logs.check(:warn, /webhook exposure warning: non-loopback bind=0\.0\.0\.0 hook_count=1 hooks=none-sec/)
            end
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
      STDERR.puts "[wp3-debug] E11 end"
    end
  end
end
