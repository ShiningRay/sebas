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

private def hook_hmac_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(<<-YAML
    gateway:
      http: { port: 0, auth: token }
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

private def hook_gateway(dir : Path) : ::Sebas::Platform::CLI::Gateway
  ::Sebas::Platform::CLI::Gateway.new(hook_hmac_config, dir) do |agent, _key|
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

private def hook_security_yaml(mode : String, tolerance : Int32? = nil) : String
  String.build do |io|
    io << "  security:\n"
    io << "    mode: #{mode}\n"
    io << "    timestamp_tolerance_seconds: #{tolerance}\n" if tolerance
  end
end

private def hook_workflow_yaml(id : String, source : String, security : String? = nil) : String
  <<-YAML
    id: #{id}
    description: hook hmac spec
    enabled: true
    trigger:
      type: webhook
      source: #{source}
    #{security || ""}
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
end
