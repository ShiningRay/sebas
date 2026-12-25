# frozen_string_literal: true

# M12.2-WP5 独立验收公共夹具（#1030）：隔离临时目录、临时 SQLite、回环 HTTP、
# 真实 Gateway 装配、真实 vault/CLI 与 IPC client；只在本地环回与临时目录运行，
# 不访问外部网络或真实渠道。
require "file_utils"
require "http/client"
require "json"
require "log/spec"
require "random/secure"
require "../../src/sebas"
require "../../src/platform/cli/gateway"
require "../../src/platform/cli/hooks_command"
require "../../src/platform/keys/keys"
require "../../src/platform/keys/hook_secret_store"
require "../../src/platform/keys/hook_hmac"
require "../../src/admin/http/hook_observability"
require "../../src/admin/http/hook_auth"
require "../../src/admin/http/server"
require "../../src/admin/tui/client"
require "../../src/orchestration/workflow_directory"
require "../../src/orchestration/dsl/trigger_security"
require "../../src/providers/fake_provider"
require "./gateway_spec_helper"

# Linux spec 二进制链接属性：同 M11.3/M11.4/M11.7 验收夹具，取消默认 -rdynamic 导出，
# 避免验收 spec 增大后 ld.so 版本表越界报 xmlFree 假性链接错误。
@[Link(ldflags: "-Wl,--no-export-dynamic")]
lib M122NoExportDynamic
  fun getenv(name : UInt8*) : UInt8*
end

module M122Acc
  extend self

  PROXY_KEYS = ["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"]
  LIMIT      = 1_048_576

  def clear_proxy_env : Nil
    PROXY_KEYS.each { |key| ENV.delete(key) }
  end

  def temp_dir(name : String) : Path
    dir = Path[Dir.tempdir, "sebas-m122-#{name}-#{Random::Secure.hex(5)}"]
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir)
    dir
  end

  def config(bind : String = "127.0.0.1") : ::Sebas::Platform::Config::Config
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

  def gateway(dir : Path, bind : String = "127.0.0.1") : ::Sebas::Platform::CLI::Gateway
    ::Sebas::Platform::CLI::Gateway.new(config(bind), dir) do |agent, _key|
      ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
    end
  end

  def with_http_token(token : String?, &)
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

  def security_yaml(mode : String, tolerance : Int32? = nil,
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

  def workflow_yaml(id : String, source : String, security : String? = nil,
                    batch : String? = nil, description : String = "M12.2 acceptance") : String
    <<-YAML
      id: #{id}
      description: #{description}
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
            key: "m122-${trigger.event_id}"
            body: "m122 accepted"
      YAML
  end

  def vault_store(dir : Path) : ::Sebas::Platform::Keys::HookSecretStore
    ::Sebas::Platform::Keys::HookSecretStore.new(
      ::Sebas::Platform::Keys::EncryptedFileVault.open(
        dir / "secrets.vault", ::Sebas::Platform::Keys.platform_keyring))
  end

  def cli_secret(args : Array(String), dir : Path, stdin_text : String,
                 vault : ::Sebas::Platform::Keys::Vault? = nil)
    input = IO::Memory.new(stdin_text)
    output = IO::Memory.new
    error = IO::Memory.new
    status = ::Sebas::Platform::CLI::HooksCommand.run(args, dir, vault, input, output, error)
    {status: status, stdout: output.to_s, stderr: error.to_s}
  end

  def signed_headers(secret : String, body : String, timestamp : String? = nil,
                     key : String? = "k1", signature : String? = nil,
                     authorization : String? = nil) : HTTP::Headers
    ts = timestamp || Time.utc.to_unix.to_s
    sig = signature || ::Sebas::Platform::Keys::HookHmac.signature_for(secret, ts, body)
    headers = HTTP::Headers{
      "X-Sebas-Timestamp" => ts,
      "X-Sebas-Signature" => sig,
    }
    headers["Idempotency-Key"] = key if key
    headers["Authorization"] = authorization if authorization
    headers
  end

  def post(gateway : ::Sebas::Platform::CLI::Gateway, hook : String, body : String,
           headers : HTTP::Headers = HTTP::Headers.new) : HTTP::Client::Response
    HTTP::Client.post("http://127.0.0.1:#{gateway.http.port}/hooks/#{hook}",
      headers: headers, body: body)
  end

  def http_get(gateway : ::Sebas::Platform::CLI::Gateway, path : String,
               token : String? = nil) : HTTP::Client::Response
    headers = HTTP::Headers{"Accept" => "application/json"}
    headers["Authorization"] = "Bearer #{token}" if token
    HTTP::Client.get("http://127.0.0.1:#{gateway.http.port}#{path}", headers: headers)
  end

  def http_metrics(gateway : ::Sebas::Platform::CLI::Gateway, token : String?) : HTTP::Client::Response
    http_get(gateway, "/api/v1/metrics.hooks", token)
  end

  def ipc_request(gateway : ::Sebas::Platform::CLI::Gateway, command : String,
                  params : Hash(String, ::JSON::Any) = {} of String => ::JSON::Any) : Hash(String, ::JSON::Any)
    client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
    begin
      raise "IPC handshake failed" if client.handshake.nil?
      response = client.request(command, params)
      raise "IPC no response for #{command}" if response.nil?
      response
    ensure
      client.close
    end
  end

  def update_workflow(gateway : ::Sebas::Platform::CLI::Gateway, id : String,
                      source : String) : ::Sebas::Admin::Service::Result
    result = gateway.ipc.commands.call("workflows.update", {
      "id"     => ::JSON::Any.new(id),
      "source" => ::JSON::Any.new(source),
    })
    raise "workflows.update returned nil" if result.nil?
    result.as(::Sebas::Admin::Service::Result)
  end

  def hook_row(snapshot : ::JSON::Any, hook : String) : ::JSON::Any
    row = snapshot["hooks"].as_a.find { |entry| entry["hook"].as_s == hook }
    row || raise "missing hook row #{hook}"
  end

  def table_names(store : ::Sebas::Platform::Store::Store) : Array(String)
    store.db.query_all("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name", as: String)
  end

  def ledger_count(store : ::Sebas::Platform::Store::Store) : Int64
    store.db.query_one("SELECT COUNT(*) FROM ledger", as: Int64)
  end

  def ledger_rows_for(store : ::Sebas::Platform::Store::Store, event_id : String) : Int64
    store.db.query_one("SELECT COUNT(*) FROM ledger WHERE run_id LIKE ?", "%#{event_id}%", as: Int64)
  end

  def wait_until(seconds : Time::Span = 5.seconds, &block : -> Bool) : Bool
    deadline = Time.instant + seconds
    until Time.instant > deadline
      return true if block.call
      sleep 10.milliseconds
    end
    block.call
  end

  def stable_ledger_count(store : ::Sebas::Platform::Store::Store,
                          quiet : Time::Span = 120.milliseconds,
                          timeout : Time::Span = 3.seconds) : Int64
    deadline = Time.instant + timeout
    last = ledger_count(store)
    stable_since = Time.instant
    while Time.instant < deadline
      sleep 40.milliseconds
      current = ledger_count(store)
      if current == last
        return current if Time.instant - stable_since >= quiet
      else
        last = current
        stable_since = Time.instant
      end
    end
    last
  end

  def capture_messages(&block : ->) : Array(String)
    backend = ::Log::MemoryBackend.new
    ::Log.builder.bind("*", ::Log::Severity::Trace, backend)
    begin
      block.call
    ensure
      ::Log.builder.unbind("*", ::Log::Severity::Trace, backend)
    end
    backend.entries.map(&.message)
  end
end

M122Acc.clear_proxy_env

# 临时 CI 诊断：打印 M12.2 验收之后每个 example 的开始/结果，定位 Windows CI 异常终止点。
class M122TraceFormatter < Spec::Formatter
  @@after = false

  def before_example(description)
    if @@after
      STDOUT.puts "M122_NEXT #{description}"
      STDOUT.flush
    end
  end

  def report(result)
    @@after = true if result.file.includes?("m12_2_webhook")
    if @@after
      STDOUT.puts "M122_DONE #{File.basename(result.file)}:#{result.line} #{result.kind} #{result.description}"
      STDOUT.flush
    end
  end
end

Spec.add_formatter(M122TraceFormatter.new(Spec.cli))
