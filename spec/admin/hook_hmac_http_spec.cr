require "spec"
require "http/client"
require "json"
require "../../src/sebas"

private def hook_http_server(token : String?) : ::Sebas::Admin::HTTP::Server
  server = ::Sebas::Admin::HTTP::Server.new(
    ::Sebas::Channels::Registry.new,
    ::Sebas::Admin::IPC::EventTap.new,
    "127.0.0.1", 0, "token", token) do
    {"accepted" => JSON::Any.new(true)} of String => JSON::Any
  end
  server.listen
  server
end

private def hook_http_post(server : ::Sebas::Admin::HTTP::Server, path : String, body : String,
                           headers : HTTP::Headers = HTTP::Headers.new)
  HTTP::Client.post("http://127.0.0.1:#{server.port}#{path}", headers: headers, body: body)
end

private def hook_hmac_headers(secret : String, body : String, timestamp : String? = nil,
                              key : String? = "k1", signature_override : String? = nil)
  ts = timestamp || ::Time.utc.to_unix.to_s
  signature = signature_override || ::Sebas::Platform::Keys::HookHmac.signature_for(secret, ts, body)
  headers = HTTP::Headers{
    "X-Sebas-Timestamp" => ts,
    "X-Sebas-Signature" => signature,
  }
  headers["Idempotency-Key"] = key if key
  headers
end

private def hook_auth_outcome(secret : String?, body : String, timestamp : String, signature : String,
                              tolerance : Int32 = 300) : ::Sebas::Admin::HTTP::HookAuthOutcome
  result = ::Sebas::Platform::Keys::HookHmac.verify(
    secret, timestamp, signature, body, tolerance, ::Time.utc.to_unix)
  ::Sebas::Admin::HTTP::HookAuthOutcome.new(result.ok?, result.reason)
end

private def hook_wire_test_server(server : ::Sebas::Admin::HTTP::Server,
                                  calls : Array(Tuple(String, String, String?)),
                                  audits : Array(Tuple(String, String, Int32)),
                                  secret : String? = "hmac-secret") : Nil
  server.hook_policy_resolver = ->(name : String) do
    case name
    when "hmac", "nokey" then ::Sebas::Admin::HTTP::HookPolicy.new("hmac", 300, true)
    when "plain", "none" then ::Sebas::Admin::HTTP::HookPolicy.new("none", 300, false)
    end
  end
  server.hook_verifier = ->(name : String, _policy : ::Sebas::Admin::HTTP::HookPolicy, timestamp : String, signature : String, body : String) do
    hook_auth_outcome(name == "nokey" ? nil : secret, body, timestamp, signature)
  end
  server.hook_audit = ->(name : String, reason : String, status : Int32) do
    audits << {name, reason, status}
    nil
  end
  server.hook_handler = ->(name : String, payload : String, key : String?) do
    calls << {name, payload, key}
    if name == "unknown"
      {404, %({"error": "unknown hook"})}
    else
      {202, {event_id: "webhook:#{name}:#{key}", status: "accepted"}.to_json}
    end
  end
end

module Sebas
  describe "Admin::HTTP /hooks hmac auth seam（M12.2-WP2 #1027 E4–E9/E15）" do
    it "verifies hmac without Bearer, rejects failure matrix with uniform 401, and enforces ordering" do
      calls = [] of Tuple(String, String, String?)
      audits = [] of Tuple(String, String, Int32)
      server = hook_http_server(nil)
      hook_wire_test_server(server, calls, audits)
      begin
        body = %({"action": "deploy", "text": "hello"})
        ok = hook_http_post(server, "/hooks/hmac", body, hook_hmac_headers("hmac-secret", body))
        ok.status_code.should eq(202)
        calls.size.should eq(1)
        calls.last.should eq({"hmac", body, "k1"})
        audits.should be_empty

        unauthorized_bodies = [] of String

        # 缺头 / 格式非法 / 签名错 / body 改字节 / 错 secret（由服务层映射） / 越窗
        cases = [
          {"missing signature", body, HTTP::Headers{"X-Sebas-Timestamp" => Time.utc.to_unix.to_s}},
          {"missing timestamp", body, HTTP::Headers{
            "X-Sebas-Signature" => Platform::Keys::HookHmac.signature_for("hmac-secret", Time.utc.to_unix.to_s, body),
          }},
          {"bad timestamp", body, hook_hmac_headers("hmac-secret", body, timestamp: " 1700000000")},
          {"bad signature shape", body, hook_hmac_headers("hmac-secret", body, signature_override: "sha256=abc")},
          {"uppercase signature", body, hook_hmac_headers("hmac-secret", body,
            signature_override: "sha256=" + ("A" * 64))},
          {"wrong signature", body, hook_hmac_headers("wrong-secret", body)},
          {"body changed", %({"action": "deploy!", "text": "hello"}), hook_hmac_headers("hmac-secret", body)},
          {"expired timestamp", body, hook_hmac_headers("hmac-secret", body,
            timestamp: (Time.utc.to_unix - 400).to_s)},
          {"future timestamp", body, hook_hmac_headers("hmac-secret", body,
            timestamp: (Time.utc.to_unix + 400).to_s)},
          {"missing key secret", body, hook_hmac_headers("hmac-secret", body)},
        ]
        cases.each do |label, request_body, headers|
          response = hook_http_post(server, "/hooks/#{label == "missing key secret" ? "nokey" : "hmac"}",
            request_body, headers)
          response.status_code.should eq(401), label
          unauthorized_bodies << response.body
        end
        unauthorized_bodies.uniq.should eq([%({"error": "unauthorized"})])
        calls.size.should eq(1) # 验签失败全部不进入 hook_handler/admission
        audits.map(&.[1]).should contain("invalid_timestamp")
        audits.map(&.[1]).should contain("invalid_signature")
        audits.map(&.[1]).should contain("timestamp_out_of_window")
        audits.map(&.[1]).should contain("secret_unavailable")
        audits.each { |(_, _, status)| status.should eq(401) }

        # 时间窗内（过去/未来）与边界余量正常通过
        inside_past = hook_hmac_headers("hmac-secret", body, timestamp: (Time.utc.to_unix - 200).to_s, key: "past")
        hook_http_post(server, "/hooks/hmac", body, inside_past).status_code.should eq(202)
        inside_future = hook_hmac_headers("hmac-secret", body, timestamp: (Time.utc.to_unix + 200).to_s, key: "future")
        hook_http_post(server, "/hooks/hmac", body, inside_future).status_code.should eq(202)

        # hmac 缺/空白 Idempotency-Key → 400（验签之后）
        missing_key = hook_hmac_headers("hmac-secret", body, key: nil)
        missing = hook_http_post(server, "/hooks/hmac", body, missing_key)
        missing.status_code.should eq(400)
        JSON.parse(missing.body)["error"].as_s.should eq("idempotency key required")
        blank_key = hook_hmac_headers("hmac-secret", body, key: "   ")
        blank = hook_http_post(server, "/hooks/hmac", body, blank_key)
        blank.status_code.should eq(400)
        JSON.parse(blank.body)["error"].as_s.should eq("idempotency key required")
        audits.last.should eq({"hmac", "missing_idempotency_key", 400})
        calls.size.should eq(3)

        # 动作顺序：头缺失 401 在读体之前；有效头 + 超限体 413 在验签/幂等之前
        big = "x" * 1_048_577
        missing_header_big = hook_http_post(server, "/hooks/hmac", big, HTTP::Headers.new)
        missing_header_big.status_code.should eq(401)
        valid_header_big = hook_http_post(server, "/hooks/hmac", big,
          hook_hmac_headers("hmac-secret", "{}"))
        valid_header_big.status_code.should eq(413)
        JSON.parse(valid_header_big.body)["error"].as_s.should eq("payload too large")
        audits.last.should eq({"hmac", "payload_too_large", 413})
        calls.size.should eq(3)
      ensure
        server.close
      end
    end

    it "keeps legacy/none/unknown Bearer order and 401/413/404/202 behavior unchanged" do
      calls = [] of Tuple(String, String, String?)
      audits = [] of Tuple(String, String, Int32)
      server = hook_http_server("tok-hooks")
      hook_wire_test_server(server, calls, audits)
      begin
        plain_body = %({"plain": true})
        no_token = hook_http_post(server, "/hooks/plain", plain_body)
        no_token.status_code.should eq(401)
        no_token.headers["WWW-Authenticate"].should eq("Bearer")
        wrong_token = hook_http_post(server, "/hooks/plain", plain_body,
          HTTP::Headers{"Authorization" => "Bearer nope"})
        wrong_token.status_code.should eq(401)
        audits.should be_empty

        good_headers = HTTP::Headers{
          "Authorization"   => "Bearer tok-hooks",
          "Idempotency-Key" => "legacy-1",
        }
        plain = hook_http_post(server, "/hooks/plain", plain_body, good_headers)
        plain.status_code.should eq(202)
        calls.last.should eq({"plain", plain_body, "legacy-1"})

        mode_none = hook_http_post(server, "/hooks/none", plain_body, good_headers)
        mode_none.status_code.should eq(202)
        none_no_token = hook_http_post(server, "/hooks/none", plain_body)
        none_no_token.status_code.should eq(401)

        unknown_no_token = hook_http_post(server, "/hooks/unknown", plain_body)
        unknown_no_token.status_code.should eq(401)
        unknown = hook_http_post(server, "/hooks/unknown", plain_body, good_headers)
        unknown.status_code.should eq(404)
        JSON.parse(unknown.body)["error"].as_s.should eq("unknown hook")
        calls.size.should eq(3) # plain + none + unknown (handler 收到未知 hook 后回 404)

        # 无 Bearer + 超限体仍是 401；正确 Bearer 超限体 413 且不进 handler
        big = "x" * 1_048_577
        token_less_big = hook_http_post(server, "/hooks/plain", big)
        token_less_big.status_code.should eq(401)
        big_response = hook_http_post(server, "/hooks/plain", big, good_headers)
        big_response.status_code.should eq(413)
        JSON.parse(big_response.body)["error"].as_s.should eq("payload too large")
        calls.size.should eq(3)
        audits.should be_empty
      ensure
        server.close
      end
    end

    it "hmac hook needs neither Bearer nor global token while none/legacy still require it" do
      calls = [] of Tuple(String, String, String?)
      audits = [] of Tuple(String, String, Int32)
      server = hook_http_server("tok-present")
      hook_wire_test_server(server, calls, audits)
      begin
        body = %({"hook": "hmac"})
        signed = hook_http_post(server, "/hooks/hmac", body, hook_hmac_headers("hmac-secret", body))
        signed.status_code.should eq(202)
        signed.headers["X-Sebas-Audit"]?.should be_nil
        calls.last[0].should eq("hmac")

        plain_no_bearer = hook_http_post(server, "/hooks/plain", body)
        plain_no_bearer.status_code.should eq(401)
        plain_with_bearer = hook_http_post(server, "/hooks/plain", body,
          HTTP::Headers{"Authorization" => "Bearer tok-present", "Idempotency-Key" => "p1"})
        plain_with_bearer.status_code.should eq(202)
      ensure
        server.close
      end
    end
  end
end
