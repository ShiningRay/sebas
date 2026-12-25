# frozen_string_literal: true

# spec-external-ok: M12.2-WP5 故障注入，仅临时目录、临时 SQLite 与本地回环 HTTP，
# 不连接外部服务、真实渠道或公网。
require "spec"
require "file_utils"
require "http/client"
require "json"
require "log/spec"
require "../support/m12_2_acceptance_support"

module Sebas
  describe "M12.2-WP5 故障注入：webhook 入站安全（隔离实例）" do
    it "fault vault 不可读/缺失时 fail-closed 401 secret_unavailable，恢复后无需重启即 202" do
      STDOUT.puts "M122TRACE fault vault"
      STDOUT.flush
      dir = M122Acc.temp_dir("fault-vault")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "hmac.yaml",
        M122Acc.workflow_yaml("hmac-hook", "hmac",
          M122Acc.security_yaml("hmac", 120, 100.0, 200)))
      M122Acc.vault_store(dir).set("hmac", "vault-fault-secret")
      vault_path = dir / "secrets.vault"
      body = %({"fault":"vault"})
      begin
        M122Acc.with_http_token(nil) do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run
            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("vault-fault-secret", body, key: "v0"))
              .status_code.should eq(202)
            backup = File.read(vault_path)

            File.write(vault_path, "not-a-vault")
            corrupt_logs = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "hmac", body,
                M122Acc.signed_headers("vault-fault-secret", body, key: "v1"))
              res.status_code.should eq(401)
              JSON.parse(res.body)["error"].as_s.should eq("unauthorized")
            end
            corrupt_logs.should contain(
              "audit: hook ingress rejected hook=hmac reason=secret_unavailable status=401")
            gateway.store.intent_status("webhook:hmac:v1").should be_nil

            File.write(vault_path, backup)
            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("vault-fault-secret", body, key: "v2"))
              .status_code.should eq(202)

            File.delete(vault_path)
            missing_logs = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "hmac", body,
                M122Acc.signed_headers("vault-fault-secret", body, key: "v3"))
              res.status_code.should eq(401)
            end
            missing_logs.should contain(
              "audit: hook ingress rejected hook=hmac reason=secret_unavailable status=401")
            gateway.store.intent_status("webhook:hmac:v3").should be_nil

            File.write(vault_path, backup)
            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("vault-fault-secret", body, key: "v4"))
              .status_code.should eq(202)
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "fault secret 缺失/轮换竞态：仅 202/401、不崩不半更新，最终收敛到当前 secret" do
      STDOUT.puts "M122TRACE fault rotate-race"
      STDOUT.flush
      dir = M122Acc.temp_dir("fault-rotate-race")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "hmac.yaml",
        M122Acc.workflow_yaml("hmac-hook", "hmac",
          M122Acc.security_yaml("hmac", 300, 1000.0, 2000)))
      store = M122Acc.vault_store(dir)
      store.set("hmac", "old-secret")
      begin
        M122Acc.with_http_token(nil) do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run
            done = Channel(Tuple(Int32, String)).new(8)
            8.times do |index|
              spawn do
                sleep((index % 4).milliseconds * 5)
                secret = index.even? ? "old-secret" : "mid-secret"
                item = %({"race":#{index}})
                res = M122Acc.post(gateway, "hmac", item,
                  M122Acc.signed_headers(secret, item, key: "race#{index}"))
                done.send({res.status_code, res.body})
              end
            end
            store.rotate("hmac", "mid-secret")
            sleep 10.milliseconds
            store.rotate("hmac", "final-secret")
            results = Array.new(8) { done.receive }
            results.each do |status, body|
              [202, 401].should contain(status)
              if status == 401
                JSON.parse(body)["error"].as_s.should eq("unauthorized")
              end
            end

            old_body = %({"final":"old"})
            M122Acc.post(gateway, "hmac", old_body,
              M122Acc.signed_headers("old-secret", old_body, key: "final-old"))
              .status_code.should eq(401)
            M122Acc.post(gateway, "hmac", old_body,
              M122Acc.signed_headers("mid-secret", old_body, key: "final-mid"))
              .status_code.should eq(401)
            M122Acc.post(gateway, "hmac", old_body,
              M122Acc.signed_headers("final-secret", old_body, key: "final-new"))
              .status_code.should eq(202)

            done_final = Channel(Int32).new(6)
            6.times do |index|
              spawn do
                item = %({"final_ok":#{index}})
                res = M122Acc.post(gateway, "hmac", item,
                  M122Acc.signed_headers("final-secret", item, key: "final-ok-#{index}"))
                done_final.send(res.status_code)
              end
            end
            Array.new(6) { done_final.receive }.uniq.should eq([202])
            store.get("hmac").should eq("final-secret")
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "fault 时间戳边界：固定时钟下 ±tolerance 相等通过、±(tolerance+1) 立即拒绝" do
      STDOUT.puts "M122TRACE fault timestamp"
      STDOUT.flush
      base = 1_700_000_000_i64
      tolerance = 300
      body = %({"boundary":true})
      Platform::Keys::HookHmac.within_window?(base, base, tolerance).should be_true
      Platform::Keys::HookHmac.within_window?(base - tolerance, base, tolerance).should be_true
      Platform::Keys::HookHmac.within_window?(base + tolerance, base, tolerance).should be_true
      Platform::Keys::HookHmac.within_window?(base - tolerance - 1, base, tolerance).should be_false
      Platform::Keys::HookHmac.within_window?(base + tolerance + 1, base, tolerance).should be_false

      [-300, 300].each do |offset|
        ts = (base + offset).to_s
        sig = Platform::Keys::HookHmac.signature_for("fixed-secret", ts, body)
        result = Platform::Keys::HookHmac.verify("fixed-secret", ts, sig, body, tolerance, base)
        result.ok?.should be_true
      end
      [-301, 301].each do |offset|
        ts = (base + offset).to_s
        sig = Platform::Keys::HookHmac.signature_for("fixed-secret", ts, body)
        result = Platform::Keys::HookHmac.verify("fixed-secret", ts, sig, body, tolerance, base)
        result.ok?.should be_false
        result.reason.should eq("timestamp_out_of_window")
      end

      ts = base.to_s
      sig = Platform::Keys::HookHmac.signature_for("fixed-secret", ts, body)
      Platform::Keys::HookHmac.verify("fixed-secret", " 1700000000", sig, body, tolerance, base)
        .reason.should eq("invalid_timestamp")
      Platform::Keys::HookHmac.verify("fixed-secret", ts, sig, body, tolerance, base)
        .ok?.should be_true
      Platform::Keys::HookHmac.verify("fixed-secret", ts, sig, body + "!", tolerance, base)
        .reason.should eq("invalid_signature")
      Platform::Keys::HookHmac.verify(nil, ts, sig, body, tolerance, base)
        .reason.should eq("secret_unavailable")
      Platform::Keys::HookHmac.verify("", ts, sig, body, tolerance, base)
        .reason.should eq("secret_unavailable")
    end

    it "fault workflow 重载与请求并发：无 500、有效双凭据全 202，非法重载保留旧注册" do
      STDOUT.puts "M122TRACE fault reload"
      STDOUT.flush
      dir = M122Acc.temp_dir("fault-reload-concurrent")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "toggle.yaml",
        M122Acc.workflow_yaml("toggle-hook", "toggle",
          M122Acc.security_yaml("hmac", 300, 1000.0, 2000)))
      M122Acc.vault_store(dir).set("toggle", "toggle-secret")
      begin
        M122Acc.with_http_token("tok-fault") do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run
            done = Channel(Int32).new(12)
            4.times do |worker|
              spawn do
                3.times do |index|
                  item = %({"reload":"w#{worker}-#{index}"})
                  headers = M122Acc.signed_headers("toggle-secret", item,
                    key: "w#{worker}-#{index}", authorization: "Bearer tok-fault")
                  res = M122Acc.post(gateway, "toggle", item, headers)
                  done.send(res.status_code)
                end
              end
            end

            updates = [] of Int32
            4.times do |round|
              mode = round.even? ? "none" : "hmac"
              tolerance = round.even? ? 300 : 120
              source = M122Acc.workflow_yaml("toggle-hook", "toggle",
                M122Acc.security_yaml(mode, mode == "hmac" ? tolerance : nil, 1000.0, 2000),
                description: "round-#{round}")
              result = M122Acc.update_workflow(gateway, "toggle-hook", source)
              updates << result.status
              sleep 5.milliseconds
            end
            updates.uniq.should eq([200])

            invalid = M122Acc.update_workflow(gateway, "toggle-hook",
              M122Acc.workflow_yaml("toggle-hook", "toggle",
                M122Acc.security_yaml("hmac", 9999, 1000.0, 2000)))
            invalid.status.should eq(400)
            invalid.error.to_s.should contain("workflow.toggle-hook.trigger.security.timestamp_tolerance_seconds")

            statuses = Array.new(12) { done.receive }
            statuses.uniq.should eq([202])
            gateway.engine.workflows["toggle-hook"]?.should_not be_nil

            probe = %({"reload":"after-invalid"})
            M122Acc.post(gateway, "toggle", probe,
              M122Acc.signed_headers("toggle-secret", probe,
                key: "after-invalid", authorization: "Bearer tok-fault"))
              .status_code.should eq(202)
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "fault 桶满恢复、1 MiB 边界、容量满与 legacy 无审计" do
      STDOUT.puts "M122TRACE fault limits"
      STDOUT.flush
      dir = M122Acc.temp_dir("fault-limits")
      FileUtils.mkdir_p(dir / "workflows")
      batch = "batch:\n  batch_mode: debounce\n  debounce:\n    idle_ms: 10000\n    max_wait_ms: 60000\n  queue:\n    max_pending_batches: 1"
      File.write(dir / "workflows" / "refill.yaml",
        M122Acc.workflow_yaml("refill-hook", "refill",
          M122Acc.security_yaml("hmac", 120, 0.5, 1)))
      File.write(dir / "workflows" / "cap.yaml",
        M122Acc.workflow_yaml("cap-hook", "cap",
          M122Acc.security_yaml("hmac", 120, 100.0, 100), batch))
      File.write(dir / "workflows" / "big.yaml",
        M122Acc.workflow_yaml("big-hook", "big",
          M122Acc.security_yaml("hmac", 120, 100.0, 100)))
      File.write(dir / "workflows" / "legacy.yaml", M122Acc.workflow_yaml("legacy-hook", "legacy"))
      %w[refill cap big].each { |hook| M122Acc.vault_store(dir).set(hook, "fault-secret") }
      body = %({"fault":"limits"})
      begin
        M122Acc.with_http_token("tok-fault") do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run

            M122Acc.post(gateway, "refill", body,
              M122Acc.signed_headers("fault-secret", body, key: "r1")).status_code.should eq(202)
            M122Acc.post(gateway, "refill", body,
              M122Acc.signed_headers("fault-secret", body, key: "r2")).status_code.should eq(429)
            sleep 2100.milliseconds
            M122Acc.post(gateway, "refill", body,
              M122Acc.signed_headers("fault-secret", body, key: "r3")).status_code.should eq(202)

            M122Acc.post(gateway, "cap", body,
              M122Acc.signed_headers("fault-secret", body, key: "c1")).status_code.should eq(202)
            cap_logs = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "cap", body,
                M122Acc.signed_headers("fault-secret", body, key: "c2"))
              res.status_code.should eq(429)
              JSON.parse(res.body)["error"].as_s.should eq("capacity exceeded")
            end
            cap_logs.should contain(
              "audit: hook ingress rejected hook=cap reason=capacity_exceeded status=429")
            gateway.store.intent_status("webhook:cap:c2").should be_nil

            legacy_big = "x" * (M122Acc::LIMIT + 1)
            legacy_logs = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "legacy", legacy_big,
                HTTP::Headers{
                  "Authorization"   => "Bearer tok-fault",
                  "Idempotency-Key" => "legacy-big",
                })
              res.status_code.should eq(413)
            end
            legacy_logs.any?(&.starts_with?("audit: hook ingress rejected")).should be_false
            gateway.store.intent_status("webhook:legacy:legacy-big").should be_nil

            exact = "x" * M122Acc::LIMIT
            exact_logs = M122Acc.capture_messages do
              exact_res = M122Acc.post(gateway, "big", exact,
                M122Acc.signed_headers("fault-secret", exact, key: "exact"))
              # 1 MiB 是限读上限；默认 scheduling max_pending_bytes=262144，合法 1 MiB 请求
              # 在 admission 处按既有容量策略 429（不是 413），不进入 admission。
              exact_res.status_code.should eq(429)
              JSON.parse(exact_res.body)["error"].as_s.should eq("capacity exceeded")
            end
            exact_logs.should contain(
              "audit: hook ingress rejected hook=big reason=capacity_exceeded status=429")
            gateway.store.intent_status("webhook:big:exact").should be_nil
            over = "x" * (M122Acc::LIMIT + 1)
            over_logs = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "big", over,
                M122Acc.signed_headers("fault-secret", over, key: "over"))
              res.status_code.should eq(413)
            end
            over_logs.should contain(
              "audit: hook ingress rejected hook=big reason=payload_too_large status=413")
            gateway.store.intent_status("webhook:big:over").should be_nil
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "fault 请求内策略快照：每请求只解析一次 policy 并原样交给 verifier" do
      STDOUT.puts "M122TRACE fault snapshot"
      STDOUT.flush
      server = Admin::HTTP::Server.new(
        Channels::Registry.new,
        Admin::IPC::EventTap.new,
        "127.0.0.1", 0, "token", nil) do
        {} of String => JSON::Any
      end
      resolver_calls = 0
      policy_modes = [] of String
      server.hook_policy_resolver = ->(_name : String) : Admin::HTTP::HookPolicy? do
        resolver_calls += 1
        policy_modes << "hmac"
        Admin::HTTP::HookPolicy.new("hmac", 300, true)
      end
      server.hook_verifier = ->(_name : String, policy : Admin::HTTP::HookPolicy, _timestamp : String, _signature : String, _body : String) do
        policy.mode.should eq("hmac")
        policy.hmac?.should be_true
        Admin::HTTP::HookAuthOutcome.ok
      end
      server.hook_handler = ->(_name : String, _payload : String, _key : String?) do
        {202, %({"status":"accepted"})}
      end
      server.listen
      begin
        body = %({"snapshot":true})
        ts = Time.utc.to_unix.to_s
        sig = Platform::Keys::HookHmac.signature_for("unused", ts, body)
        response = HTTP::Client.post("http://127.0.0.1:#{server.port}/hooks/snap",
          headers: HTTP::Headers{
            "X-Sebas-Timestamp" => ts,
            "X-Sebas-Signature" => sig,
            "Idempotency-Key"   => "snap-1",
          }, body: body)
        response.status_code.should eq(202)
        resolver_calls.should eq(1)
        policy_modes.should eq(["hmac"])
      ensure
        server.close
      end
    end
  end
end
