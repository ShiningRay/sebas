# frozen_string_literal: true

# spec-external-ok: M12.2-WP5 独立验收，仅临时目录、临时 SQLite 与本地回环 HTTP，
# 不连接外部服务、真实渠道或公网。
require "spec"
require "file_utils"
require "http/client"
require "json"
require "log/spec"
require "../support/m12_2_acceptance_support"

module Sebas
  describe "M12.2-WP5 独立验收：webhook 入站安全 E1–E16（隔离实例）" do
    it "E1/E7/E15 无 security 的 legacy 行为、unknown 路由与 mode:none Bearer 保持" do
      STDOUT.puts "M122TRACE e2e E1"
      STDOUT.flush
      dir = M122Acc.temp_dir("e1-control")
      FileUtils.mkdir_p(dir / "workflows")
      batch = "batch:\n  batch_mode: debounce\n  debounce:\n    idle_ms: 10000\n    max_wait_ms: 60000\n  queue:\n    max_pending_batches: 1"
      File.write(dir / "workflows" / "legacy.yaml", M122Acc.workflow_yaml("legacy-hook", "legacy"))
      File.write(dir / "workflows" / "none-sec.yaml",
        M122Acc.workflow_yaml("none-sec-hook", "none-sec", M122Acc.security_yaml("none")))
      File.write(dir / "workflows" / "legacy-cap.yaml",
        M122Acc.workflow_yaml("legacy-cap-hook", "legacy-cap", batch: batch))
      body = %({"e1":"control"})
      begin
        M122Acc.with_http_token("tok-e1") do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run
            base = HTTP::Headers{"Authorization" => "Bearer tok-e1"}

            M122Acc.post(gateway, "legacy", body, HTTP::Headers{"Idempotency-Key" => "p0"})
              .status_code.should eq(401)
            M122Acc.post(gateway, "legacy", body,
              HTTP::Headers{"Authorization" => "Bearer wrong", "Idempotency-Key" => "p0"})
              .status_code.should eq(401)

            accepted = M122Acc.post(gateway, "legacy", body,
              HTTP::Headers{"Authorization" => "Bearer tok-e1", "Idempotency-Key" => "p1"})
            accepted.status_code.should eq(202)
            first = JSON.parse(accepted.body)
            first["event_id"].as_s.should eq("webhook:legacy:p1")
            first["status"].as_s.should eq("accepted")
            duplicate = M122Acc.post(gateway, "legacy", body,
              HTTP::Headers{"Authorization" => "Bearer tok-e1", "Idempotency-Key" => "p1"})
            duplicate.status_code.should eq(202)
            dup = JSON.parse(duplicate.body)
            dup["event_id"].as_s.should eq("webhook:legacy:p1")
            dup["status"].as_s.should eq("duplicate")

            no_key_a = M122Acc.post(gateway, "legacy", body, base)
            no_key_b = M122Acc.post(gateway, "legacy", body, base)
            no_key_a.status_code.should eq(202)
            no_key_b.status_code.should eq(202)
            id_a = JSON.parse(no_key_a.body)["event_id"].as_s
            id_b = JSON.parse(no_key_b.body)["event_id"].as_s
            id_a.should start_with("webhook:legacy:recv-")
            id_b.should start_with("webhook:legacy:recv-")
            id_a.should_not eq(id_b)

            unknown_no_auth = M122Acc.post(gateway, "unknown", body,
              HTTP::Headers{"Idempotency-Key" => "u0"})
            unknown_no_auth.status_code.should eq(401)
            unknown_auth = M122Acc.post(gateway, "unknown", body,
              HTTP::Headers{"Authorization" => "Bearer tok-e1", "Idempotency-Key" => "u1"})
            unknown_auth.status_code.should eq(404)
            JSON.parse(unknown_auth.body)["error"].as_s.should eq("unknown hook")

            big = "x" * (M122Acc::LIMIT + 1)
            too_big = M122Acc.post(gateway, "legacy", big,
              HTTP::Headers{"Authorization" => "Bearer tok-e1", "Idempotency-Key" => "big"})
            too_big.status_code.should eq(413)
            JSON.parse(too_big.body)["error"].as_s.should eq("payload too large")
            gateway.store.intent_status("webhook:legacy:big").should be_nil
            too_big_no_auth = M122Acc.post(gateway, "legacy", big,
              HTTP::Headers{"Idempotency-Key" => "big-no-auth"})
            too_big_no_auth.status_code.should eq(401)
            too_big_none = M122Acc.post(gateway, "none-sec", big,
              HTTP::Headers{"Idempotency-Key" => "big-none"})
            too_big_none.status_code.should eq(401)

            cap_headers = HTTP::Headers{"Authorization" => "Bearer tok-e1"}
            cap_headers["Idempotency-Key"] = "c1"
            cap_one = M122Acc.post(gateway, "legacy-cap", body, cap_headers)
            cap_one.status_code.should eq(202)
            cap_headers["Idempotency-Key"] = "c2"
            cap_two = M122Acc.post(gateway, "legacy-cap", body, cap_headers)
            cap_two.status_code.should eq(429)
            cap_json = JSON.parse(cap_two.body)
            cap_json["error"].as_s.should eq("capacity exceeded")
            cap_json["retryable"].as_bool.should be_true

            # 无 security 的 hook 无桶：高频请求不新增 429。
            statuses = [] of Int32
            20.times do |index|
              res = M122Acc.post(gateway, "legacy", body,
                HTTP::Headers{
                  "Authorization"   => "Bearer tok-e1",
                  "Idempotency-Key" => "hf#{index}",
                })
              statuses << res.status_code
            end
            statuses.uniq.should eq([202])

            M122Acc.post(gateway, "none-sec", body,
              HTTP::Headers{"Idempotency-Key" => "n0"}).status_code.should eq(401)
            M122Acc.post(gateway, "none-sec", body,
              HTTP::Headers{
                "Authorization"   => "Bearer tok-e1",
                "Idempotency-Key" => "n1",
              }).status_code.should eq(202)
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E2 security 解析校验、装载/写命令同拒并定位字段" do
      STDOUT.puts "M122TRACE e2e E2"
      STDOUT.flush
      valid_default = Orchestration::DSL::Parser.parse_workflow(
        M122Acc.workflow_yaml("v-default", "default-source"))
      valid_default.trigger.security.should be_nil

      valid_none = Orchestration::DSL::Parser.parse_workflow(
        M122Acc.workflow_yaml("v-none", "none-source", M122Acc.security_yaml("none")))
      sec_none = valid_none.trigger.security || raise "missing security"
      sec_none.mode.should eq("none")
      sec_none.timestamp_tolerance_seconds.should eq(300)
      sec_none.rate_limit.rps.should eq(5.0)
      sec_none.rate_limit.burst.should eq(10)

      valid_hmac = Orchestration::DSL::Parser.parse_workflow(
        M122Acc.workflow_yaml("v-hmac", "hmac-source",
          M122Acc.security_yaml("hmac", 1, 0.01, 1)))
      sec_hmac = valid_hmac.trigger.security || raise "missing security"
      sec_hmac.mode.should eq("hmac")
      sec_hmac.timestamp_tolerance_seconds.should eq(1)
      sec_hmac.rate_limit.rps.should eq(0.01)
      sec_hmac.rate_limit.burst.should eq(1)

      valid_edges = Orchestration::DSL::Parser.parse_workflow(
        M122Acc.workflow_yaml("v-edge", "edge-source",
          M122Acc.security_yaml("hmac", 3600, 1000.0, 500)))
      valid_edges.trigger.security.try(&.timestamp_tolerance_seconds).should eq(3600)
      [valid_default, valid_none, valid_hmac, valid_edges].each do |item|
        Orchestration::DSL::Validator.validate(item, ["main"], ->(_channel : String) { [] of String }).should be_empty
      end

      def_bad = [
        {"invalid mode",
         M122Acc.workflow_yaml("bad-mode", "bad", M122Acc.security_yaml("bogus")),
         "workflow.bad-mode.trigger.security.mode"},
        {"non-int tolerance",
         M122Acc.workflow_yaml("bad-tol-type", "bad",
           "  security:\n    mode: hmac\n    timestamp_tolerance_seconds: \"60\"\n"),
         "workflow.bad-tol-type.trigger.security.timestamp_tolerance_seconds"},
        {"tolerance 0",
         M122Acc.workflow_yaml("bad-tol-zero", "bad", M122Acc.security_yaml("hmac", 0)),
         "workflow.bad-tol-zero.trigger.security.timestamp_tolerance_seconds"},
        {"tolerance 3601",
         M122Acc.workflow_yaml("bad-tol-max", "bad", M122Acc.security_yaml("hmac", 3601)),
         "workflow.bad-tol-max.trigger.security.timestamp_tolerance_seconds"},
        {"rps 0",
         M122Acc.workflow_yaml("bad-rps-zero", "bad",
           "  security:\n    mode: hmac\n    rate_limit:\n      rps: 0\n"),
         "workflow.bad-rps-zero.trigger.security.rate_limit.rps"},
        {"rps negative",
         M122Acc.workflow_yaml("bad-rps-neg", "bad",
           "  security:\n    mode: hmac\n    rate_limit:\n      rps: -1.5\n"),
         "workflow.bad-rps-neg.trigger.security.rate_limit.rps"},
        {"burst 0",
         M122Acc.workflow_yaml("bad-burst", "bad",
           "  security:\n    mode: hmac\n    rate_limit:\n      burst: 0\n"),
         "workflow.bad-burst.trigger.security.rate_limit.burst"},
        {"burst string",
         M122Acc.workflow_yaml("bad-burst-type", "bad",
           "  security:\n    mode: hmac\n    rate_limit:\n      burst: \"2\"\n"),
         "workflow.bad-burst-type.trigger.security.rate_limit.burst"},
        {"unknown security key",
         M122Acc.workflow_yaml("bad-key", "bad",
           "  security:\n    mode: hmac\n    unexpected: 1\n"),
         "workflow.bad-key.trigger.security.unexpected"},
        {"unknown rate_limit key",
         M122Acc.workflow_yaml("bad-rl-key", "bad",
           "  security:\n    mode: hmac\n    rate_limit:\n      unexpected: 1\n"),
         "workflow.bad-rl-key.trigger.security.rate_limit.unexpected"},
        {"non-mapping security",
         M122Acc.workflow_yaml("bad-map", "bad", "  security: hmac\n"),
         "workflow.bad-map.trigger.security: must be a mapping"},
        {"mode none explicit tolerance",
         M122Acc.workflow_yaml("bad-none-tol", "bad", M122Acc.security_yaml("none", 60)),
         "workflow.bad-none-tol.trigger.security.timestamp_tolerance_seconds"},
        {"non-webhook security",
         M122Acc.workflow_yaml("bad-cron", "bad", M122Acc.security_yaml("hmac"))
           .sub("  type: webhook\n", "  type: cron\n  schedule: \"* * * * *\"\n"),
         "workflow.bad-cron.trigger.security"},
      ]
      def_bad.each do |label, bad_source, path|
        ex = expect_raises(Orchestration::DSL::DSLError) do
          Orchestration::DSL::Parser.parse_workflow(bad_source)
        end
        ex.message.to_s.should contain(path), label
      end

      # 纯 Validator 校验（不经 Parser）：错误路径同样定位字段。
      pure_errors = Orchestration::DSL::TriggerSecurityConfig.validate_security(
        Orchestration::DSL::TriggerSecurity.new("none", 60, Orchestration::DSL::TriggerRateLimit.new),
        "webhook", "pure")
      pure_errors.join("; ").should contain("workflow.pure.trigger.security.timestamp_tolerance_seconds")
      limit_errors = Orchestration::DSL::TriggerSecurityConfig.validate_security(
        Orchestration::DSL::TriggerSecurity.new("hmac", 60, Orchestration::DSL::TriggerRateLimit.new(-1.0, 0)),
        "webhook", "pure-limit")
      limit_errors.join("; ").should contain("workflow.pure-limit.trigger.security.rate_limit.rps")
      limit_errors.join("; ").should contain("workflow.pure-limit.trigger.security.rate_limit.burst")
      cron_errors = Orchestration::DSL::TriggerSecurityConfig.validate_security(
        Orchestration::DSL::TriggerSecurity.new, "cron", "pure-cron")
      cron_errors.join("; ").should contain("only allowed for webhook trigger")

      # 装载 classify：坏配置不落到 Loaded，并保留字段路径错误。
      bad_raw = M122Acc.workflow_yaml("load-bad", "bad", M122Acc.security_yaml("bogus"))
      entry = Orchestration::WorkflowDirectory.classify(
        bad_raw, "load-bad.yaml", ["main"], ->(_channel : String) { [] of String })
      entry.status.should eq(Orchestration::WorkflowDirectory::Status::ParseError)
      entry.errors.join("; ").should contain("workflow.load-bad.trigger.security.mode")

      # 写命令与热重载同路径拒绝；旧注册保留。
      dir = M122Acc.temp_dir("e2-write")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "w-ok.yaml",
        M122Acc.workflow_yaml("w-ok", "w-ok", M122Acc.security_yaml("hmac", 60)))
      begin
        M122Acc.with_http_token("tok-e2") do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run
            bad_update = M122Acc.update_workflow(gateway, "w-ok",
              M122Acc.workflow_yaml("w-ok", "w-ok", M122Acc.security_yaml("hmac", 9999)))
            bad_update.status.should eq(400)
            bad_update.error.to_s.should contain(
              "workflow.w-ok.trigger.security.timestamp_tolerance_seconds")
            kept = gateway.engine.workflows["w-ok"]?
            kept.should_not be_nil
            kept.try(&.trigger.security.try(&.timestamp_tolerance_seconds)).should eq(60)
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E3 CLI secret set/delete/rotate、vault 命名空间与不回显" do
      STDOUT.puts "M122TRACE e2e E3"
      STDOUT.flush
      dir = M122Acc.temp_dir("e3-cli")
      secret = "m122-cli-secret-#{Random::Secure.hex(6)}"
      rotated = "m122-cli-rotated-#{Random::Secure.hex(6)}"
      slash_secret = "m122-cli-slash-#{Random::Secure.hex(6)}"
      begin
        messages = M122Acc.capture_messages do
          set_res = M122Acc.cli_secret(["secret", "set", "github"], dir, "#{secret}\n")
          set_res[:status].should eq(0)
          set_res[:stdout].should eq("ok: hooks secret set github\n")
          set_res[:stderr].should eq("")
          set_res[:stdout].should_not contain(secret)
          set_res[:stderr].should_not contain(secret)
          M122Acc.vault_store(dir).get("github").should eq(secret)
          M122Acc.vault_store(dir).key("github").should eq("hooks/github/secret")
          File.read(dir / "secrets.vault").should_not contain(secret)

          dup = M122Acc.cli_secret(["secret", "set", "github"], dir, "other-secret\n")
          dup[:status].should eq(1)
          dup[:stderr].should contain("already exists")
          dup[:stderr].should_not contain("other-secret")
          M122Acc.vault_store(dir).get("github").should eq(secret)

          empty = M122Acc.cli_secret(["secret", "set", "empty-hook"], dir, "\n")
          empty[:status].should eq(1)
          empty[:stderr].should contain("empty")
          M122Acc.vault_store(dir).get("empty-hook").should be_nil

          missing = M122Acc.cli_secret(["secret", "rotate", "missing-hook"], dir, "#{rotated}\n")
          missing[:status].should eq(1)
          missing[:stderr].should contain("not found")
          missing[:stderr].should_not contain(rotated)

          rot = M122Acc.cli_secret(["secret", "rotate", "github"], dir, "#{rotated}\n")
          rot[:status].should eq(0)
          rot[:stdout].should eq("ok: hooks secret rotate github\n")
          rot[:stdout].should_not contain(rotated)
          rot[:stderr].should_not contain(rotated)
          M122Acc.vault_store(dir).get("github").should eq(rotated)
          File.read(dir / "secrets.vault").should_not contain(rotated)

          rot_empty = M122Acc.cli_secret(["secret", "rotate", "github"], dir, "   \n")
          rot_empty[:status].should eq(1)
          rot_empty[:stderr].should contain("empty")
          M122Acc.vault_store(dir).get("github").should eq(rotated)

          slash = M122Acc.cli_secret(["secret", "set", "team/ops"], dir, "#{slash_secret}\n")
          slash[:status].should eq(0)
          M122Acc.vault_store(dir).get("team/ops").should eq(slash_secret)
          M122Acc.vault_store(dir).key("team/ops").should eq("hooks/team/ops/secret")

          del = M122Acc.cli_secret(["secret", "delete", "github"], dir, "")
          del[:status].should eq(0)
          del[:stdout].should contain("delete github")
          M122Acc.vault_store(dir).get("github").should be_nil
          del_again = M122Acc.cli_secret(["secret", "delete", "github"], dir, "")
          del_again[:status].should eq(0)
          M122Acc.vault_store(dir).get("team/ops").should eq(slash_secret)
        end
        messages.any?(&.includes?(secret)).should be_false
        messages.any?(&.includes?(rotated)).should be_false
        messages.any?(&.includes?(slash_secret)).should be_false
        File.read(dir / "secrets.vault").should_not contain(slash_secret)
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E4/E5/E7 hmac 无 Bearer 正向、原始 body、头/时间窗拒签与时间容差热更新" do
      STDOUT.puts "M122TRACE e2e E4E5E7"
      STDOUT.flush
      dir = M122Acc.temp_dir("e4-hmac")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "hmac.yaml",
        M122Acc.workflow_yaml("hmac-hook", "hmac",
          M122Acc.security_yaml("hmac", 60, 100.0, 1000)))
      File.write(dir / "workflows" / "none-sec.yaml",
        M122Acc.workflow_yaml("none-sec-hook", "none-sec", M122Acc.security_yaml("none")))
      File.write(dir / "workflows" / "legacy.yaml", M122Acc.workflow_yaml("legacy-hook", "legacy"))
      M122Acc.vault_store(dir).set("hmac", "hmac-secret")
      body = %({"action":"deploy","text":"hello 世界"})
      begin
        M122Acc.with_http_token(nil) do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run

            # E4/E7：正确签名、无 Bearer、全局 token 未配置 → 202；伪造/陈旧 Authorization 被忽略。
            first = M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("hmac-secret", body, key: "no-bearer"))
            first.status_code.should eq(202)
            JSON.parse(first.body)["event_id"].as_s.should eq("webhook:hmac:no-bearer")
            stale = M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("hmac-secret", body, key: "stale-auth",
                authorization: "Bearer stale-token"))
            stale.status_code.should eq(202)

            # E7：无 token 时 mode none / 无 security 一律 401（即使带了任意 Bearer）。
            ["none-sec", "legacy"].each do |hook|
              M122Acc.post(gateway, hook, body, HTTP::Headers{"Idempotency-Key" => "x"})
                .status_code.should eq(401)
              M122Acc.post(gateway, hook, body,
                HTTP::Headers{"Authorization" => "Bearer anything", "Idempotency-Key" => "y"})
                .status_code.should eq(401)
            end

            # E4：改 body/时间戳/错 secret 均 401 且不进入 admission。
            failures = [
              {"body", body + " ", M122Acc.signed_headers("hmac-secret", body, key: "bad-body")},
              {"wrong-secret",
               body,
               M122Acc.signed_headers("wrong-secret", body, key: "bad-secret")},
              {"wrong-timestamp",
               body,
               begin
                 ts = Time.utc.to_unix.to_s
                 sig = Platform::Keys::HookHmac.signature_for("hmac-secret", ts, body)
                 HTTP::Headers{
                   "X-Sebas-Timestamp" => (ts.to_i + 5).to_s,
                   "X-Sebas-Signature" => sig,
                   "Idempotency-Key"   => "bad-ts",
                 }
               end},
            ]
            failures.each do |_label, req_body, headers|
              res = M122Acc.post(gateway, "hmac", req_body, headers)
              res.status_code.should eq(401)
              JSON.parse(res.body)["error"].as_s.should eq("unauthorized")
            end
            gateway.store.intent_status("webhook:hmac:bad-body").should be_nil
            gateway.store.intent_status("webhook:hmac:bad-secret").should be_nil
            gateway.store.intent_status("webhook:hmac:bad-ts").should be_nil

            # E5：头缺失/形态错 → 401。
            ts_ok = Time.utc.to_unix.to_s
            sig_ok = Platform::Keys::HookHmac.signature_for("hmac-secret", ts_ok, body)
            bad_headers = [
              HTTP::Headers{"X-Sebas-Timestamp" => ts_ok, "Idempotency-Key" => "h1"},
              HTTP::Headers{"X-Sebas-Signature" => sig_ok, "Idempotency-Key" => "h2"},
              M122Acc.signed_headers("hmac-secret", body, timestamp: " 1700000000", key: "h3"),
              M122Acc.signed_headers("hmac-secret", body, timestamp: "+1700000000", key: "h4"),
              M122Acc.signed_headers("hmac-secret", body, timestamp: "abc", key: "h5"),
              M122Acc.signed_headers("hmac-secret", body, timestamp: "1.5", key: "h6"),
              M122Acc.signed_headers("hmac-secret", body, signature: "sha256=abc", key: "h7"),
              M122Acc.signed_headers("hmac-secret", body,
                signature: "sha256=" + ("A" * 64), key: "h8"),
            ]
            bad_headers.each_with_index do |headers, index|
              res = M122Acc.post(gateway, "hmac", body, headers)
              res.status_code.should eq(401), "bad header #{index}"
              JSON.parse(res.body)["error"].as_s.should eq("unauthorized")
            end
            header_before_body = M122Acc.post(gateway, "hmac", "x" * (M122Acc::LIMIT + 1),
              HTTP::Headers{"Idempotency-Key" => "header-first"})
            header_before_body.status_code.should eq(401)

            now = Time.utc.to_unix
            inside_past = M122Acc.signed_headers("hmac-secret", body,
              timestamp: (now - 30).to_s, key: "win-past")
            inside_future = M122Acc.signed_headers("hmac-secret", body,
              timestamp: (now + 30).to_s, key: "win-future")
            M122Acc.post(gateway, "hmac", body, inside_past).status_code.should eq(202)
            M122Acc.post(gateway, "hmac", body, inside_future).status_code.should eq(202)
            outside_past = M122Acc.signed_headers("hmac-secret", body,
              timestamp: (now - 90).to_s, key: "out-past")
            outside_future = M122Acc.signed_headers("hmac-secret", body,
              timestamp: (now + 90).to_s, key: "out-future")
            M122Acc.post(gateway, "hmac", body, outside_past).status_code.should eq(401)
            M122Acc.post(gateway, "hmac", body, outside_future).status_code.should eq(401)

            # 时间窗边界相等通过；固定 now 直接核对原语边界。
            base = 1_700_000_000_i64
            Platform::Keys::HookHmac.within_window?(base, base, 300).should be_true
            Platform::Keys::HookHmac.within_window?(base - 300, base, 300).should be_true
            Platform::Keys::HookHmac.within_window?(base + 300, base, 300).should be_true
            Platform::Keys::HookHmac.within_window?(base - 301, base, 300).should be_false
            Platform::Keys::HookHmac.within_window?(base + 301, base, 300).should be_false
            fixed_sig = Platform::Keys::HookHmac.signature_for("hmac-secret", base.to_s, body)
            Platform::Keys::HookHmac.verify("hmac-secret", base.to_s, fixed_sig, body, 300, base)
              .ok?.should be_true
            Platform::Keys::HookHmac.verify("hmac-secret", (base - 300).to_s,
              Platform::Keys::HookHmac.signature_for("hmac-secret", (base - 300).to_s, body),
              body, 300, base).ok?.should be_true
            Platform::Keys::HookHmac.verify("hmac-secret", (base + 300).to_s,
              Platform::Keys::HookHmac.signature_for("hmac-secret", (base + 300).to_s, body),
              body, 300, base).ok?.should be_true
            Platform::Keys::HookHmac.verify("hmac-secret", (base - 301).to_s,
              Platform::Keys::HookHmac.signature_for("hmac-secret", (base - 301).to_s, body),
              body, 300, base).ok?.should be_false

            # E5/E14：容差 60 → 120 下一次请求生效。
            update = M122Acc.update_workflow(gateway, "hmac-hook",
              M122Acc.workflow_yaml("hmac-hook", "hmac",
                M122Acc.security_yaml("hmac", 120, 100.0, 1000)))
            update.status.should eq(200)
            now2 = Time.utc.to_unix
            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("hmac-secret", body,
                timestamp: (now2 - 90).to_s, key: "tol-pass")).status_code.should eq(202)
            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("hmac-secret", body,
                timestamp: (now2 - 130).to_s, key: "tol-fail")).status_code.should eq(401)
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E6/E8 hmac 强制 Idempotency-Key、重放去重与 secret 缺失 fail-closed 后 CLI set 即生效" do
      STDOUT.puts "M122TRACE e2e E6E8"
      STDOUT.flush
      dir = M122Acc.temp_dir("e6-idem")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "idem.yaml",
        M122Acc.workflow_yaml("idem-hook", "hmac-idem",
          M122Acc.security_yaml("hmac", 120, 100.0, 1000)))
      File.write(dir / "workflows" / "nosecret.yaml",
        M122Acc.workflow_yaml("nosecret-hook", "hmac-nosecret",
          M122Acc.security_yaml("hmac", 120, 100.0, 1000)))
      M122Acc.vault_store(dir).set("hmac-idem", "idem-secret")
      body = %({"idem":"m122"})
      begin
        M122Acc.with_http_token(nil) do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run
            missing = M122Acc.post(gateway, "hmac-idem", body,
              M122Acc.signed_headers("idem-secret", body, key: nil))
            missing.status_code.should eq(400)
            JSON.parse(missing.body)["error"].as_s.should eq("idempotency key required")
            blank = M122Acc.post(gateway, "hmac-idem", body,
              M122Acc.signed_headers("idem-secret", body, key: "   "))
            blank.status_code.should eq(400)
            JSON.parse(blank.body)["error"].as_s.should eq("idempotency key required")
            gateway.store.intents_with_prefix("webhook:hmac-idem:").should be_empty

            first = M122Acc.post(gateway, "hmac-idem", body,
              M122Acc.signed_headers("idem-secret", body, key: "idem-1"))
            first.status_code.should eq(202)
            first_json = JSON.parse(first.body)
            first_json["event_id"].as_s.should eq("webhook:hmac-idem:idem-1")
            first_json["status"].as_s.should eq("accepted")
            replay = M122Acc.post(gateway, "hmac-idem", body,
              M122Acc.signed_headers("idem-secret", body, key: "idem-1"))
            replay.status_code.should eq(202)
            replay_json = JSON.parse(replay.body)
            replay_json["event_id"].as_s.should eq("webhook:hmac-idem:idem-1")
            replay_json["status"].as_s.should eq("duplicate")
            changed = %({"idem":"changed-body"})
            replay_changed = M122Acc.post(gateway, "hmac-idem", changed,
              M122Acc.signed_headers("idem-secret", changed, key: "idem-1"))
            replay_changed.status_code.should eq(202)
            JSON.parse(replay_changed.body)["status"].as_s.should eq("duplicate")
            gateway.store.intents_with_prefix("webhook:hmac-idem:").size.should eq(1)

            # E8：无 secret → 401 secret_unavailable；CLI set 后无需重启下一请求 202。
            messages = M122Acc.capture_messages do
              rejected = M122Acc.post(gateway, "hmac-nosecret", body,
                M122Acc.signed_headers("whatever-secret", body, key: "ns1"))
              rejected.status_code.should eq(401)
            end
            messages.should contain(
              "audit: hook ingress rejected hook=hmac-nosecret reason=secret_unavailable status=401")
            gateway.store.intent_status("webhook:hmac-nosecret:ns1").should be_nil

            late_secret = "late-secret-#{Random::Secure.hex(4)}"
            cli = M122Acc.cli_secret(["secret", "set", "hmac-nosecret"], dir, "#{late_secret}\n")
            cli[:status].should eq(0)
            cli[:stdout].should_not contain(late_secret)
            cli[:stderr].should_not contain(late_secret)
            accepted = M122Acc.post(gateway, "hmac-nosecret", body,
              M122Acc.signed_headers(late_secret, body, key: "ns2"))
            accepted.status_code.should eq(202)
            JSON.parse(accepted.body)["event_id"].as_s.should eq("webhook:hmac-nosecret:ns2")
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E9 rotate 后旧 secret 立即 401、新 secret 202，无需重启且并发读 vault 稳定" do
      STDOUT.puts "M122TRACE e2e E9"
      STDOUT.flush
      dir = M122Acc.temp_dir("e9-rotate")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "rotate.yaml",
        M122Acc.workflow_yaml("rotate-hook", "hmac",
          M122Acc.security_yaml("hmac", 120, 100.0, 1000)))
      M122Acc.vault_store(dir).set("hmac", "old-secret")
      body = %({"rotate":"m122"})
      begin
        M122Acc.with_http_token(nil) do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run
            old_ok = M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("old-secret", body, key: "old-1"))
            old_ok.status_code.should eq(202)

            new_secret = "rotated-secret-#{Random::Secure.hex(4)}"
            cli = M122Acc.cli_secret(["secret", "rotate", "hmac"], dir, "#{new_secret}\n")
            cli[:status].should eq(0)
            cli[:stdout].should eq("ok: hooks secret rotate hmac\n")
            cli[:stdout].should_not contain(new_secret)
            cli[:stderr].should_not contain(new_secret)

            messages = M122Acc.capture_messages do
              old_rejected = M122Acc.post(gateway, "hmac", body,
                M122Acc.signed_headers("old-secret", body, key: "old-2"))
              old_rejected.status_code.should eq(401)
            end
            messages.should contain(
              "audit: hook ingress rejected hook=hmac reason=invalid_signature status=401")
            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers(new_secret, body, key: "new-1")).status_code.should eq(202)

            done = Channel(Int32).new(6)
            6.times do |index|
              spawn do
                item = %({"rotate":"concurrent-#{index}"})
                res = M122Acc.post(gateway, "hmac", item,
                  M122Acc.signed_headers(new_secret, item, key: "c#{index}"))
                done.send(res.status_code)
              end
            end
            statuses = Array.new(6) { done.receive }
            statuses.uniq.should eq([202])

            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("old-secret", body, key: "old-3")).status_code.should eq(401)
            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers(new_secret, body, key: "new-2")).status_code.should eq(202)
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E12/E13 metrics.hooks IPC/HTTP 同形、计数、审计精确行、无副作用/重启清零与 scheduling 对照" do
      STDOUT.puts "M122TRACE e2e E12E13"
      STDOUT.flush
      dir = M122Acc.temp_dir("e12-metrics")
      FileUtils.mkdir_p(dir / "workflows")
      batch = "batch:\n  batch_mode: debounce\n  debounce:\n    idle_ms: 10000\n    max_wait_ms: 60000\n  queue:\n    max_pending_batches: 1"
      File.write(dir / "workflows" / "hmac.yaml",
        M122Acc.workflow_yaml("hmac-hook", "hmac",
          M122Acc.security_yaml("hmac", 60, 0.01, 5)))
      File.write(dir / "workflows" / "cap.yaml",
        M122Acc.workflow_yaml("cap-hook", "cap",
          M122Acc.security_yaml("hmac", 120, 100.0, 100), batch))
      File.write(dir / "workflows" / "legacy.yaml", M122Acc.workflow_yaml("legacy-hook", "legacy"))
      M122Acc.vault_store(dir).set("hmac", "metrics-secret")
      M122Acc.vault_store(dir).set("cap", "metrics-secret")
      body = %({"metrics":true,"marker":"body-only-marker"})
      begin
        M122Acc.with_http_token("tok-metrics") do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run
            # 先在桶内消耗 5 个令牌（accepted/duplicate 计入），之后拒绝请求不再消耗令牌。
            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("metrics-secret", body, key: "a1")).status_code.should eq(202)
            M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("metrics-secret", body, key: "a1")).status_code.should eq(202)
            %w[a2 a3 a4].each do |key|
              M122Acc.post(gateway, "hmac", body,
                M122Acc.signed_headers("metrics-secret", body, key: key)).status_code.should eq(202)
            end
            M122Acc.post(gateway, "cap", body,
              M122Acc.signed_headers("metrics-secret", body, key: "c1")).status_code.should eq(202)
            cap_full = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "cap", body,
                M122Acc.signed_headers("metrics-secret", body, key: "c2"))
              res.status_code.should eq(429)
              JSON.parse(res.body)["error"].as_s.should eq("capacity exceeded")
            end
            cap_full.should contain(
              "audit: hook ingress rejected hook=cap reason=capacity_exceeded status=429")
            gateway.store.intent_status("webhook:cap:c2").should be_nil
            M122Acc.post(gateway, "legacy", body,
              HTTP::Headers{
                "Authorization"   => "Bearer tok-metrics",
                "Idempotency-Key" => "l1",
              }).status_code.should eq(202)

            ledger_before = M122Acc.stable_ledger_count(gateway.store)
            tables_before = M122Acc.table_names(gateway.store)

            wrong = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "hmac", body,
                M122Acc.signed_headers("wrong-secret-marker", body, key: "bad",
                  authorization: "Bearer auth-only-marker"))
              res.status_code.should eq(401)
            end
            wrong.should contain(
              "audit: hook ingress rejected hook=hmac reason=invalid_signature status=401")
            wrong.none?(&.includes?("body-only-marker")).should be_true
            wrong.none?(&.includes?("wrong-secret-marker")).should be_true
            wrong.none?(&.includes?("Bearer")).should be_true
            gateway.store.intent_status("webhook:hmac:bad").should be_nil

            no_key = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "hmac", body,
                M122Acc.signed_headers("metrics-secret", body, key: nil))
              res.status_code.should eq(400)
            end
            no_key.should contain(
              "audit: hook ingress rejected hook=hmac reason=missing_idempotency_key status=400")
            no_key.none?(&.includes?("body-only-marker")).should be_true

            big = "x" * (M122Acc::LIMIT + 1)
            too_big = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "hmac", big,
                M122Acc.signed_headers("metrics-secret", big, key: "big"))
              res.status_code.should eq(413)
            end
            too_big.should contain(
              "audit: hook ingress rejected hook=hmac reason=payload_too_large status=413")
            gateway.store.intent_status("webhook:hmac:big").should be_nil

            limited = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "hmac", body,
                M122Acc.signed_headers("metrics-secret", body, key: "a5"))
              res.status_code.should eq(429)
              JSON.parse(res.body)["error"].as_s.should eq("rate limited")
              JSON.parse(res.body)["retryable"].as_bool.should be_true
            end
            limited.should contain(
              "audit: hook ingress rejected hook=hmac reason=rate_limited status=429")
            gateway.store.intent_status("webhook:hmac:a5").should be_nil

            legacy_big = M122Acc.capture_messages do
              res = M122Acc.post(gateway, "legacy", big,
                HTTP::Headers{
                  "Authorization"   => "Bearer tok-metrics",
                  "Idempotency-Key" => "legacy-big",
                })
              res.status_code.should eq(413)
            end
            legacy_big.any?(&.starts_with?("audit: hook ingress rejected")).should be_false
            gateway.store.intent_status("webhook:legacy:legacy-big").should be_nil

            # 拒绝路径不新增 ledger 行，不新增表。
            M122Acc.ledger_count(gateway.store).should eq(ledger_before)
            M122Acc.table_names(gateway.store).should eq(tables_before)

            M122Acc.http_metrics(gateway, nil).status_code.should eq(401)
            M122Acc.http_metrics(gateway, "wrong").status_code.should eq(401)
            response = M122Acc.http_metrics(gateway, "tok-metrics")
            response.status_code.should eq(200)
            snapshot = JSON.parse(response.body)
            snapshot["hooks"].as_a.map(&.["hook"].as_s).should eq(["cap", "hmac", "legacy"])

            hmac_row = M122Acc.hook_row(snapshot, "hmac")
            hmac_row["mode"].as_s.should eq("hmac")
            hmac_row["rate_limit"]["rps"].as_f.should be_close(0.01, 1e-9)
            hmac_row["rate_limit"]["burst"].as_i64.should eq(5_i64)
            hmac_counters = hmac_row["counters"].as_h
            hmac_counters.keys.sort!.should eq(Admin::HTTP::HookMetrics::COUNTER_KEYS.sort)
            {"requests" => 9, "accepted" => 4, "duplicate" => 1, "auth_rejected" => 1,
             "missing_idempotency_key" => 1, "rate_limited" => 1, "payload_too_large" => 1,
             "capacity_exceeded" => 0}.each do |name, expected|
              hmac_counters[name].as_i64.should eq(expected.to_i64), "hmac #{name}"
            end

            cap_row = M122Acc.hook_row(snapshot, "cap")
            cap_row["mode"].as_s.should eq("hmac")
            cap_row["rate_limit"]["rps"].as_f.should be_close(100.0, 1e-9)
            cap_row["rate_limit"]["burst"].as_i64.should eq(100_i64)
            {"requests" => 2, "accepted" => 1, "auth_rejected" => 0,
             "missing_idempotency_key" => 0, "rate_limited" => 0, "payload_too_large" => 0,
             "capacity_exceeded" => 1}.each do |name, expected|
              cap_row["counters"][name].as_i64.should eq(expected.to_i64), "cap #{name}"
            end

            legacy_row = M122Acc.hook_row(snapshot, "legacy")
            legacy_row["mode"].as_s.should eq("none")
            legacy_row["rate_limit"].raw.should be_nil
            {"requests" => 2, "accepted" => 1, "duplicate" => 0, "auth_rejected" => 0,
             "missing_idempotency_key" => 0, "rate_limited" => 0, "payload_too_large" => 1,
             "capacity_exceeded" => 0}.each do |name, expected|
              legacy_row["counters"][name].as_i64.should eq(expected.to_i64), "legacy #{name}"
            end

            # 读无副作用：重复 GET 同形，且不消耗/回填桶；metrics.scheduling 形状仍在。
            snapshot_again = JSON.parse(M122Acc.http_metrics(gateway, "tok-metrics").body)
            snapshot_again.should eq(snapshot)

            ipc_response = M122Acc.ipc_request(gateway, "metrics.hooks")
            ipc_response["ok"].as_bool.should be_true
            ipc_response["payload"].should eq(snapshot)
            Admin::Service::Commands.auth_required?("metrics.hooks").should be_true
            Admin::Service::Commands.known?("metrics.hooks").should be_true
            Admin::Service::Commands::REGISTRY.route_table["metrics.hooks"]
              .should eq(["GET", "/api/v1/metrics.hooks"])

            after_read = M122Acc.post(gateway, "hmac", body,
              M122Acc.signed_headers("metrics-secret", body, key: "a6"))
            after_read.status_code.should eq(429)

            scheduling = M122Acc.http_get(gateway, "/api/v1/metrics.scheduling", "tok-metrics")
            scheduling.status_code.should eq(200)
            JSON.parse(scheduling.body)["recovery_batches"].as_i64.should be >= 0_i64
          ensure
            gateway.shutdown
          end

          restarted = M122Acc.gateway(dir)
          begin
            restarted.run
            zero_resp = M122Acc.http_metrics(restarted, "tok-metrics")
            zero_resp.status_code.should eq(200)
            zero = JSON.parse(zero_resp.body)
            zero["hooks"].as_a.map(&.["hook"].as_s).should eq(["cap", "hmac", "legacy"])
            zero["hooks"].as_a.each do |row|
              row["counters"].as_h.values.sum(&.as_i64).should eq(0_i64)
            end
            zero_hmac = M122Acc.hook_row(zero, "hmac")
            zero_hmac["rate_limit"]["rps"].as_f.should be_close(0.01, 1e-9)
            zero_hmac["rate_limit"]["burst"].as_i64.should eq(5_i64)
          ensure
            restarted.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E10 per-hook 限流默认/覆盖/隔离/鉴权失败不扣令牌/回填/重载重建与无 security 不建桶" do
      STDOUT.puts "M122TRACE e2e E10"
      STDOUT.flush
      dir = M122Acc.temp_dir("e10-limit")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "default.yaml",
        M122Acc.workflow_yaml("default-hook", "default-lim",
          M122Acc.security_yaml("hmac")))
      File.write(dir / "workflows" / "limited.yaml",
        M122Acc.workflow_yaml("limited-hook", "limited",
          M122Acc.security_yaml("hmac", 120, 0.01, 2)))
      File.write(dir / "workflows" / "isolated.yaml",
        M122Acc.workflow_yaml("isolated-hook", "isolated",
          M122Acc.security_yaml("hmac", 120, 0.01, 2)))
      File.write(dir / "workflows" / "auth.yaml",
        M122Acc.workflow_yaml("auth-hook", "auth-no-token",
          M122Acc.security_yaml("hmac", 120, 0.01, 2)))
      File.write(dir / "workflows" / "refill.yaml",
        M122Acc.workflow_yaml("refill-hook", "refill",
          M122Acc.security_yaml("hmac", 120, 0.5, 1)))
      File.write(dir / "workflows" / "legacy.yaml", M122Acc.workflow_yaml("legacy-hook", "legacy"))
      %w[default-lim limited isolated auth-no-token refill].each do |hook|
        M122Acc.vault_store(dir).set(hook, "e10-secret")
      end
      body = %({"limit":"m122"})
      begin
        M122Acc.with_http_token("tok-e10") do
          gateway = M122Acc.gateway(dir)
          begin
            gateway.run

            # 默认值 5.0/10：metrics 配置为默认，且 10 个连续请求被接受、不会提前 429。
            default_statuses = [] of Int32
            10.times do |index|
              res = M122Acc.post(gateway, "default-lim", body,
                M122Acc.signed_headers("e10-secret", body, key: "d#{index}"))
              default_statuses << res.status_code
            end
            default_statuses.uniq.should eq([202])
            default_metrics = Admin::HTTP::HookMetrics.new
            default_metrics.configure([
              Admin::HTTP::HookDescriptor.new("default", "hmac",
                Admin::HTTP::HookRateLimit.new(5.0, 10)),
            ])
            10.times { default_metrics.allow?("default").should be_true }
            default_metrics.allow?("default").should be_false

            # 自定义低回填桶：burst 2 用尽后 429；错误体固定。
            %w[lim-1 lim-2].each do |key|
              M122Acc.post(gateway, "limited", body,
                M122Acc.signed_headers("e10-secret", body, key: key)).status_code.should eq(202)
            end
            limited = M122Acc.post(gateway, "limited", body,
              M122Acc.signed_headers("e10-secret", body, key: "lim-3"))
            limited.status_code.should eq(429)
            limited.body.should eq(%({"error":"rate limited","retryable":true}))
            gateway.store.intent_status("webhook:limited:lim-3").should be_nil

            # 桶按 hook 隔离：limited 已满不影响 isolated。
            M122Acc.post(gateway, "isolated", body,
              M122Acc.signed_headers("e10-secret", body, key: "iso-1")).status_code.should eq(202)
            M122Acc.post(gateway, "isolated", body,
              M122Acc.signed_headers("e10-secret", body, key: "iso-2")).status_code.should eq(202)
            M122Acc.post(gateway, "isolated", body,
              M122Acc.signed_headers("e10-secret", body, key: "iso-3")).status_code.should eq(429)

            # 鉴权失败不扣令牌：两次错签 401 后仍能用满 2 个令牌。
            2.times do |index|
              M122Acc.post(gateway, "auth-no-token", body,
                M122Acc.signed_headers("wrong-secret", body, key: "bad#{index}"))
                .status_code.should eq(401)
            end
            %w[auth-1 auth-2].each do |key|
              M122Acc.post(gateway, "auth-no-token", body,
                M122Acc.signed_headers("e10-secret", body, key: key)).status_code.should eq(202)
            end
            M122Acc.post(gateway, "auth-no-token", body,
              M122Acc.signed_headers("e10-secret", body, key: "auth-3"))
              .status_code.should eq(429)

            # 回填恢复：burst 1/rps 2，用尽后等待 0.7s 恢复。
            M122Acc.post(gateway, "refill", body,
              M122Acc.signed_headers("e10-secret", body, key: "refill-1"))
              .status_code.should eq(202)
            M122Acc.post(gateway, "refill", body,
              M122Acc.signed_headers("e10-secret", body, key: "refill-2"))
              .status_code.should eq(429)
            sleep 2100.milliseconds
            M122Acc.post(gateway, "refill", body,
              M122Acc.signed_headers("e10-secret", body, key: "refill-3"))
              .status_code.should eq(202)

            # 重载重建桶：limited 已用尽，更新后下一请求恢复 202。
            update = M122Acc.update_workflow(gateway, "limited-hook",
              M122Acc.workflow_yaml("limited-hook", "limited",
                M122Acc.security_yaml("hmac", 120, 0.01, 2), description: "reloaded"))
            update.status.should eq(200)
            M122Acc.post(gateway, "limited", body,
              M122Acc.signed_headers("e10-secret", body, key: "lim-4"))
              .status_code.should eq(202)

            # 无 security 不建桶：高频请求全部 202，不新增 429。
            legacy_statuses = [] of Int32
            12.times do |index|
              res = M122Acc.post(gateway, "legacy", body,
                HTTP::Headers{
                  "Authorization"   => "Bearer tok-e10",
                  "Idempotency-Key" => "legacy-hf-#{index}",
                })
              legacy_statuses << res.status_code
            end
            legacy_statuses.uniq.should eq([202])

            snapshot = JSON.parse(M122Acc.http_metrics(gateway, "tok-e10").body)
            default_row = M122Acc.hook_row(snapshot, "default-lim")
            default_row["rate_limit"]["rps"].as_f.should be_close(5.0, 1e-9)
            default_row["rate_limit"]["burst"].as_i64.should eq(10_i64)
            M122Acc.hook_row(snapshot, "limited")["rate_limit"]["burst"].as_i64.should eq(2_i64)
            M122Acc.hook_row(snapshot, "legacy")["rate_limit"].raw.should be_nil
            M122Acc.hook_row(snapshot, "limited")["counters"]["requests"].as_i64.should eq(4_i64)
            M122Acc.hook_row(snapshot, "limited")["counters"]["accepted"].as_i64.should eq(3_i64)
            M122Acc.hook_row(snapshot, "limited")["counters"]["rate_limited"].as_i64.should eq(1_i64)
          ensure
            gateway.shutdown
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E11 非回环 bind 仅存在 effective mode:none hook 时启动/重载告警，回环与全 hmac 不告警" do
      STDOUT.puts "M122TRACE e2e E11"
      STDOUT.flush
      dir = M122Acc.temp_dir("e11-warn")
      FileUtils.mkdir_p(dir / "workflows")
      File.write(dir / "workflows" / "legacy.yaml", M122Acc.workflow_yaml("legacy-hook", "legacy"))
      File.write(dir / "workflows" / "none-sec.yaml",
        M122Acc.workflow_yaml("none-sec-hook", "none-sec", M122Acc.security_yaml("none")))
      File.write(dir / "workflows" / "hmac.yaml",
        M122Acc.workflow_yaml("hmac-hook", "hmac", M122Acc.security_yaml("hmac")))
      begin
        M122Acc.with_http_token("tok-e11") do
          gateway = M122Acc.gateway(dir, "0.0.0.0")
          begin
            startup = M122Acc.capture_messages { gateway.run }
            startup.select(&.includes?("webhook exposure warning")).should eq([
              "webhook exposure warning: non-loopback bind=0.0.0.0 hook_count=2 hooks=legacy,none-sec effective_mode=none",
            ])

            to_hmac = M122Acc.capture_messages do
              res = M122Acc.update_workflow(gateway, "none-sec-hook",
                M122Acc.workflow_yaml("none-sec-hook", "none-sec", M122Acc.security_yaml("hmac")))
              res.status.should eq(200)
            end
            to_hmac.select(&.includes?("webhook exposure warning")).should eq([
              "webhook exposure warning: non-loopback bind=0.0.0.0 hook_count=1 hooks=legacy effective_mode=none",
            ])

            all_hmac = M122Acc.capture_messages do
              res = M122Acc.update_workflow(gateway, "legacy-hook",
                M122Acc.workflow_yaml("legacy-hook", "legacy", M122Acc.security_yaml("hmac")))
              res.status.should eq(200)
            end
            all_hmac.select(&.includes?("webhook exposure warning")).should be_empty

            back_none = M122Acc.capture_messages do
              res = M122Acc.update_workflow(gateway, "none-sec-hook",
                M122Acc.workflow_yaml("none-sec-hook", "none-sec", M122Acc.security_yaml("none")))
              res.status.should eq(200)
            end
            back_none.select(&.includes?("webhook exposure warning")).should eq([
              "webhook exposure warning: non-loopback bind=0.0.0.0 hook_count=1 hooks=none-sec effective_mode=none",
            ])
          ensure
            gateway.shutdown
          end

          # 回环 bind：即使存在 mode none/无 security 也不告警。
          loop_dir = M122Acc.temp_dir("e11-loop")
          FileUtils.mkdir_p(loop_dir / "workflows")
          File.write(loop_dir / "workflows" / "none-sec.yaml",
            M122Acc.workflow_yaml("none-sec-hook", "none-sec", M122Acc.security_yaml("none")))
          File.write(loop_dir / "workflows" / "legacy.yaml",
            M122Acc.workflow_yaml("legacy-hook", "legacy"))
          begin
            loop_gw = M122Acc.gateway(loop_dir, "127.0.0.1")
            begin
              loop_logs = M122Acc.capture_messages { loop_gw.run }
              loop_logs.select(&.includes?("webhook exposure warning")).should be_empty
            ensure
              loop_gw.shutdown
            end
          ensure
            FileUtils.rm_rf(loop_dir)
          end

          # 非回环但全 hmac：不告警。
          hmac_dir = M122Acc.temp_dir("e11-hmac-only")
          FileUtils.mkdir_p(hmac_dir / "workflows")
          File.write(hmac_dir / "workflows" / "hmac.yaml",
            M122Acc.workflow_yaml("hmac-hook", "hmac", M122Acc.security_yaml("hmac")))
          begin
            hmac_gw = M122Acc.gateway(hmac_dir, "0.0.0.0")
            begin
              hmac_logs = M122Acc.capture_messages { hmac_gw.run }
              hmac_logs.select(&.includes?("webhook exposure warning")).should be_empty
            ensure
              hmac_gw.shutdown
            end
          ensure
            FileUtils.rm_rf(hmac_dir)
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E16 spec 07/09/10/11、可装载示例、m12-gate 与 CHANGELOG 同步" do
      STDOUT.puts "M122TRACE e2e E16"
      STDOUT.flush
      root = Path[File.expand_path("../../", __DIR__)]
      spec07 = File.read(root / "docs/design/spec/07-orchestration.md")
      ["trigger.security", "rate_limit", "timestamp_tolerance_seconds", "401", "400", "413", "429",
       "examples/workflows/webhook-hmac.yaml"].each do |needle|
        spec07.should contain(needle)
      end
      spec09 = File.read(root / "docs/design/spec/09-admin-protocol.md")
      ["metrics.hooks", "GET /api/v1/metrics.hooks", "missing_idempotency_key", "rate_limit",
       "503"].each do |needle|
        spec09.should contain(needle)
      end
      spec10 = File.read(root / "docs/design/spec/10-security.md")
      ["10.8", "HMAC", "Idempotency-Key", "secret_unavailable", "rate limited",
       "webhook exposure warning", "无 security"].each do |needle|
        spec10.should contain(needle)
      end
      spec11 = File.read(root / "docs/design/spec/11-hot-reload.md")
      ["rate_limit", "无需重启", "workflow"].each do |needle|
        spec11.should contain(needle)
      end

      example = root / "examples/workflows/webhook-hmac.yaml"
      File.exists?(example).should be_true
      raw = File.read(example)
      wf = Orchestration::DSL::Parser.parse_workflow(raw)
      Orchestration::DSL::Validator.validate(wf, ["main"], ->(_channel : String) { [] of String })
        .should be_empty
      sec = wf.trigger.security || raise "missing security"
      sec.mode.should eq("hmac")
      sec.timestamp_tolerance_seconds.should eq(300)
      sec.rate_limit.rps.should eq(5.0)
      sec.rate_limit.burst.should eq(10)
      entry = Orchestration::WorkflowDirectory.classify(
        raw, "webhook-hmac.yaml", ["main"], ->(_channel : String) { [] of String })
      entry.status.should eq(Orchestration::WorkflowDirectory::Status::Loaded)

      gate = File.read(root / "docs/design/review/m12-gate.md")
      gate.should contain("M12.2-WP5")
      gate.should contain("E16")
      gate.should contain("故障注入")
      gate.should contain("No-Go")
      changelog = File.read(root / "CHANGELOG.md")
      changelog.lines.any? do |line|
        line.includes?("M12.2-WP5") && line.includes?("故障注入") && line.includes?("m12-gate.md")
      end.should be_true
    end
  end
end
