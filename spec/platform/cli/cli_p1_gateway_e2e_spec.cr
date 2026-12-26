# frozen_string_literal: true

require "spec"
require "file_utils"
require "http/client"
require "json"
require "random/secure"
require "../../../src/sebas"

private class Cli1057TtyIO < IO
  getter buffer = IO::Memory.new

  def tty? : Bool
    true
  end

  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    @buffer.write(slice)
  end

  def output : String
    @buffer.to_s
  end
end

private def cli1057_gw_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-cli1057", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def cli1057_gw_cleanup(path : Path) : Nil
  5.times do
    begin
      FileUtils.rm_rf(path)
      return unless Dir.exists?(path)
    rescue
      nil
    end
    sleep 20.milliseconds
  end
end

private def cli1057_gw_settle : Nil
  Fiber.yield
  GC.collect
  sleep 30.milliseconds
end

private def cli1057_gw_config : String
  <<-YAML
    gateway:
      http: { port: 0, token: p1-http-token }
      ipc: { port: 0 }
    providers:
      fake:
        protocol: openai-compatible
        base_url: http://127.0.0.1:1/v1
        api_key: p1-provider-secret
    channels:
      email:
        accounts:
          - id: mail-main
            platform: imap
            receive: imap-idle
            allow_missing_credentials: true
            display_name: Mail Main
            credentials: { password: p1-mail-secret }
      slack:
        accounts:
          - id: team-a
            allow_missing_credentials: true
            display_name: Team A
            credentials: { bot_token: xoxb-p1-secret }
      lark:
        accounts:
          - id: feishu-main
            platform: feishu.cn
            receive: webhook
            allow_missing_credentials: true
            display_name: Feishu Main
            credentials: { app_secret: p1-lark-secret }
      wecom:
        accounts:
          - id: corp-main
            mode: app-callback
            callback_path: /msg
            allow_missing_credentials: true
            display_name: Corp Main
            credentials:
              token: p1-wecom-token
              secret: p1-wecom-secret
    agents:
      main: { model: chat, provider: fake, display_name: Main Agent, category: general, tags: [assistant, triage] }
      worker: { model: chat, provider: fake }
    YAML
end

private def cli1057_gw_secrets : Array(String)
  ["p1-provider-secret", "p1-mail-secret", "xapp-p1-secret", "xoxb-p1-secret",
   "p1-lark-secret", "p1-wecom-secret", "p1-wecom-token"]
end

private def cli1057_gw_with_gateway(name : String, &)
  root = cli1057_gw_dir(name)
  home = root / "home"
  Dir.mkdir_p(home)
  config_path = home / "config.yaml"
  yaml = cli1057_gw_config
  File.write(config_path, yaml)
  data_dir = home / "data"
  template_dir = data_dir / "templates" / "demo-tpl"
  Dir.mkdir_p(template_dir)
  File.write(template_dir / "SOUL.md", "You are the demo template.\n")
  previous_config = ::Sebas::Platform::Config::CURRENT.get
  previous_home = ENV["SEBAS_HOME"]?
  previous_token = ENV["SEBAS_TOKEN"]?
  previous_discovery = ENV["SEBAS_DISCOVERY"]?
  previous_no_color = ENV["NO_COLOR"]?
  ENV["SEBAS_HOME"] = home.to_s
  ENV.delete("SEBAS_TOKEN")
  ENV.delete("SEBAS_DISCOVERY")
  ENV.delete("NO_COLOR")
  config = ::Sebas::Platform::Config::Loader.from_content(yaml, home)
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, data_dir, config_path.to_s) do |agent, _key|
    ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"])
  end
  discovery = data_dir / "ipc" / "discovery.json"
  begin
    gateway.run
    deadline = Time.instant + 10.seconds
    until File.exists?(discovery)
      raise "gateway discovery timeout" if Time.instant > deadline
      sleep 10.milliseconds
    end
    meta = JSON.parse(File.read(discovery)).as_h
    token = meta["token"].as_s
    yield({
      gateway:     gateway,
      home:        home,
      root:        root,
      data_dir:    data_dir,
      config_path: config_path,
      discovery:   discovery,
      token:       token,
    })
  ensure
    gateway.shutdown rescue nil
    cli1057_gw_cleanup(root)
    if previous_home
      ENV["SEBAS_HOME"] = previous_home
    else
      ENV.delete("SEBAS_HOME")
    end
    if previous_token
      ENV["SEBAS_TOKEN"] = previous_token
    else
      ENV.delete("SEBAS_TOKEN")
    end
    if previous_discovery
      ENV["SEBAS_DISCOVERY"] = previous_discovery
    else
      ENV.delete("SEBAS_DISCOVERY")
    end
    if previous_no_color
      ENV["NO_COLOR"] = previous_no_color
    else
      ENV.delete("NO_COLOR")
    end
    ::Sebas::Platform::Config::CURRENT.set(previous_config)
    cli1057_gw_settle
  end
end

private def cli1057_gw_run(args : Array(String), stdin : String = "",
                           stdout : IO = IO::Memory.new, stderr : IO = IO::Memory.new) : Int32
  ::Sebas::Platform::CLI.run(args, IO::Memory.new(stdin), stdout, stderr)
end

private def cli1057_gw_capture(args : Array(String), stdin : String = "") : {Int32, String, String}
  output = IO::Memory.new
  error_text = IO::Memory.new
  code = cli1057_gw_run(args, stdin, output, error_text)
  {code, output.to_s, error_text.to_s}
end

private def cli1057_gw_ok(args : Array(String), stdin : String = "") : JSON::Any
  code, output, error_text = cli1057_gw_capture(args, stdin)
  code.should eq(0)
  error_text.should eq("")
  JSON.parse(output)
end

private def cli1057_gw_error(args : Array(String), expected : Int32, stdin : String = "") : JSON::Any
  code, output, error_text = cli1057_gw_capture(args, stdin)
  code.should eq(expected)
  output.should eq("")
  lines = error_text.lines
  lines.size.should eq(1)
  payload = JSON.parse(lines.first)
  payload["exit"].as_i.should eq(expected)
  payload["error"].as_s.should_not be_empty
  payload.as_h.has_key?("command").should be_true
  payload.as_h.has_key?("detail").should be_true
  payload
end

private def cli1057_gw_with_token(token : String?, &)
  previous = ENV["SEBAS_TOKEN"]?
  if token
    ENV["SEBAS_TOKEN"] = token
  else
    ENV.delete("SEBAS_TOKEN")
  end
  begin
    yield
  ensure
    if previous
      ENV["SEBAS_TOKEN"] = previous
    else
      ENV.delete("SEBAS_TOKEN")
    end
  end
end

private def cli1057_gw_discovery_without_token(path : Path) : Path
  data = JSON.parse(File.read(path)).as_h
  data.delete("token")
  copy = path.parent / "discovery-no-token.json"
  File.write(copy, JSON::Any.new(data).to_json)
  copy
end

private def cli1057_gw_with_discovery(path : String?, &)
  previous = ENV["SEBAS_DISCOVERY"]?
  if path
    ENV["SEBAS_DISCOVERY"] = path
  else
    ENV.delete("SEBAS_DISCOVERY")
  end
  begin
    yield
  ensure
    if previous
      ENV["SEBAS_DISCOVERY"] = previous
    else
      ENV.delete("SEBAS_DISCOVERY")
    end
  end
end

module Sebas
  module Platform
    module CLI
      describe "M12.5-WP3 P1 agents 真实隔离 Gateway e2e（#1057）" do
        it "E10 agents.get 与 list 单条一致、无凭据、未知/无 token 可判定、HTTP/IPC 同源" do
          cli1057_gw_with_gateway("get") do |env|
            list = cli1057_gw_ok(["agents", "list", "--json"])
            entries = list["agents"].as_a
            main_entry = entries.find { |entry| entry["id"].as_s == "main" } || raise "main missing"
            worker_entry = entries.find { |entry| entry["id"].as_s == "worker" } || raise "worker missing"

            get = cli1057_gw_ok(["agents", "get", "main", "--json"])
            get.should eq(main_entry)
            get.as_h.keys.should eq([
              "id", "origin", "display_name", "model", "category",
              "tags", "avatar", "avatar_kind", "persona", "skills",
            ])
            get["origin"].as_s.should eq("config")
            get["display_name"].as_s.should eq("Main Agent")
            get["persona"].raw.should be_nil
            get["skills"].raw.should be_nil

            cli1057_gw_ok(["--json", "agents", "get", "worker"]).should eq(worker_entry)
            cli1057_gw_ok(["agents", "get", "--agent-id", "main", "--json"]).should eq(main_entry)

            pretty_out = IO::Memory.new
            pretty_err = IO::Memory.new
            cli1057_gw_run(["agents", "get", "main", "--pretty"], "", pretty_out, pretty_err).should eq(0)
            pretty_err.to_s.should eq("")
            pretty_out.to_s.should contain("Main Agent")
            pretty_out.to_s.should_not start_with("{")

            ghost = cli1057_gw_error(["agents", "get", "ghost", "--json"], 5)
            ghost["command"].as_s.should eq("agents.get")
            ghost["error"].as_s.should contain("not_found")
            ghost["error"].as_s.should contain("ghost")
            cli1057_gw_error(["agents", "get"], 2)

            token_error = cli1057_gw_with_token("wrong-token") do
              cli1057_gw_error(["agents", "get", "main", "--json"], 4)
            end
            token_error["command"].as_s.should eq("agents.get")
            token_error["error"].as_s.should contain("authenticated")

            no_token_discovery = cli1057_gw_discovery_without_token(env[:discovery])
            no_token_code = cli1057_gw_with_discovery(no_token_discovery.to_s) do
              cli1057_gw_with_token(nil) do
                cli1057_gw_capture(["agents", "get", "main", "--json"])[0]
              end
            end
            no_token_code.should eq(4)

            headers = HTTP::Headers{"Authorization" => "Bearer p1-http-token"}
            http_ok = HTTP::Client.get("http://127.0.0.1:#{env[:gateway].http.port}/api/v1/agents.get?agent_id=main", headers: headers)
            http_ok.status_code.should eq(200)
            JSON.parse(http_ok.body).should eq(get)
            http_missing = HTTP::Client.get("http://127.0.0.1:#{env[:gateway].http.port}/api/v1/agents.get?agent_id=ghost", headers: headers)
            http_missing.status_code.should eq(404)
            JSON.parse(http_missing.body).as_h.keys.should eq(["error"])
            http_unauth = HTTP::Client.get("http://127.0.0.1:#{env[:gateway].http.port}/api/v1/agents.get?agent_id=main")
            http_unauth.status_code.should eq(401)

            output_text = [main_entry.to_json, worker_entry.to_json, get.to_json,
                           pretty_out.to_s, ghost.to_json, token_error.to_json].join("\n")
            cli1057_gw_secrets.each do |secret|
              output_text.should_not contain(secret)
              list.to_json.should_not contain(secret)
            end
          end
        end

        it "E10 agents.create CLI 复用 M10.5 事务/回滚：成功、校验失败、未知 flag、无 token、热更新失败不写半配置" do
          cli1057_gw_with_gateway("create") do |env|
            initial_config = File.read(env[:config_path])
            create_args = [
              "agents", "create", "fresh-one",
              "--display-name", "Fresh One",
              "--model", "chat",
              "--tags", "ops",
              "--tags", "cli,test",
              "--persona-patch", "Be concise.",
              "--avatar", "🤖",
              "--provider", "fake",
              "--memory-window", "12",
              "--tools-allow", "read",
              "--tools-allow", "write,edit",
              "--category", "ops",
              "--json",
            ]
            receipt = cli1057_gw_ok(create_args)
            receipt["agent_id"].as_s.should eq("fresh-one")
            receipt["template"].as_s.should eq("")
            receipt["display_name"].as_s.should eq("Fresh One")
            receipt["created_at"].as_s.should_not be_empty

            config_after = File.read(env[:config_path])
            config_after.should_not eq(initial_config)
            config_after.should contain("fresh-one")
            config_after.should contain("provider: fake")
            config_after.should contain("window: 12")
            config_after.should contain("- read")
            config_after.should contain("- write")
            config_after.should contain("- edit")
            config_after.should contain("- ops")
            File.read(env[:data_dir] / "agents" / "fresh-one" / "SOUL.md").should contain("Be concise.")

            got = cli1057_gw_ok(["agents", "get", "fresh-one", "--json"])
            got["display_name"].as_s.should eq("Fresh One")
            got["category"].as_s.should eq("ops")
            got["tags"].as_a.map(&.as_s).should eq(["ops", "cli", "test"])
            cli1057_gw_ok(["agents", "list", "--json"])["agents"].as_a.any? { |entry| entry["id"].as_s == "fresh-one" }.should be_true

            cloned = cli1057_gw_ok(["agents", "create", "clone-one", "--template", "demo-tpl", "--model", "chat", "--json"])
            cloned["template"].as_s.should eq("demo-tpl")
            File.read(env[:data_dir] / "agents" / "clone-one" / "SOUL.md").should contain("demo template")

            before_fail = File.read(env[:config_path])
            duplicate = cli1057_gw_error(["agents", "create", "main", "--display-name", "Dup", "--json"], 1)
            duplicate["command"].as_s.should eq("agents.create")
            duplicate["error"].as_s.should contain("agent")
            File.read(env[:config_path]).should eq(before_fail)

            raw_client = ::Sebas::Admin::TUI::Client.new(env[:discovery])
            raw_client.handshake.should_not be_nil
            begin
              raw_dup = raw_client.request("agents.create", {
                "agent_id" => ::JSON::Any.new("main"),
                "template" => ::JSON::Any.new(""),
              }) || raise "raw create response missing"
              raw_dup["ok"].as_bool.should be_false
              raw_dup["status"].as_i.should eq(400)
              raw_dup["code"].as_s.should eq("invalid_request")
              raw_dup["error"].as_s.should contain("agent")
            ensure
              raw_client.close
            end

            invalid_tag = cli1057_gw_error(["agents", "create", "bad-tag", "--tags", "BAD TAG", "--json"], 1)
            invalid_tag["error"].as_s.should contain("tag")
            File.read(env[:config_path]).should eq(before_fail)
            Dir.exists?(env[:data_dir] / "agents" / "bad-tag").should be_false

            invalid_avatar = cli1057_gw_error(["agents", "create", "bad-avatar", "--avatar", "relative/path.png", "--json"], 1)
            invalid_avatar["error"].as_s.should contain("avatar")
            File.read(env[:config_path]).should eq(before_fail)

            unknown_flag = cli1057_gw_error(["agents", "create", "no-persona-file", "--persona-file", "p.md", "--json"], 2)
            unknown_flag["error"].as_s.should contain("unknown option")
            cli1057_gw_error(["agents", "create", "--json"], 2)
            cli1057_gw_error(["agents", "create", "conflict", "--json", "--pretty"], 2)

            input_file = env[:root] / "create.json"
            File.write(input_file, %({"agent_id":"input-key","api_key":"p1-api-secret"}))
            api_error = cli1057_gw_error(["agents", "create", "--input", input_file.to_s, "--json"], 1)
            api_error["error"].as_s.should contain("api_key")
            File.read(env[:config_path]).should eq(before_fail)
            File.read(env[:config_path]).should_not contain("p1-api-secret")
            File.read(env[:config_path]).should_not contain("input-key")
            api_error.to_json.should_not contain("p1-api-secret")

            conflict_file = env[:root] / "conflict.json"
            File.write(conflict_file, %({"agent_id":"from-file"}))
            cli1057_gw_error(["agents", "create", "positional", "--input", conflict_file.to_s, "--json"], 2)
            File.read(env[:config_path]).should eq(before_fail)

            auth_error = cli1057_gw_with_token("wrong-token") do
              cli1057_gw_error(["agents", "create", "unauth-agent", "--display-name", "No Auth", "--json"], 4)
            end
            auth_error["error"].as_s.should contain("authenticated")
            File.read(env[:config_path]).should eq(before_fail)

            original_admin = env[:gateway].ipc.agent_admin
            original_admin.should_not be_nil
            custom = ::Sebas::Agents::AgentAdmin.new(
              env[:gateway].agent_registry,
              env[:gateway].store,
              env[:config_path],
              ::Sebas::Agents::TemplateLibrary.new(env[:data_dir] / "templates", env[:data_dir] / "agents"),
            ) do
              {
                "accepted" => ::JSON::Any.new(false),
                "errors"   => ::JSON::Any.new([::JSON::Any.new("simulated reload failure")]),
              } of String => ::JSON::Any
            end
            begin
              env[:gateway].ipc.agent_admin = custom
              reload_error = cli1057_gw_error(["agents", "create", "reload-fail", "--display-name", "Reload Fail", "--json"], 1)
              reload_error["error"].as_s.should contain("simulated reload failure")
              File.read(env[:config_path]).should eq(before_fail)
              Dir.exists?(env[:data_dir] / "agents" / "reload-fail").should be_false
              cli1057_gw_error(["agents", "get", "reload-fail", "--json"], 5)
            ensure
              env[:gateway].ipc.agent_admin = original_admin
            end

            File.read(env[:config_path]).should_not contain("p1-api-secret")
            output_all = [receipt.to_json, cloned.to_json, got.to_json, api_error.to_json].join("\n")
            cli1057_gw_secrets.each { |secret| output_all.should_not contain(secret) }
            ledger = env[:gateway].store.ledger_replay("agent-admin:fresh-one")
            ledger.size.should eq(1)
            ledger.first.kind.should eq("agent.created")
            cli1057_gw_secrets.each { |secret| ledger.first.payload.should_not contain(secret) }
            env[:gateway].store.ledger_replay("agent-admin:input-key").should be_empty
            env[:gateway].store.ledger_replay("agent-admin:reload-fail").should be_empty
          end
        end

        it "E10 accounts list 双模：人类 TSV/非 TTY JSON/--json/--pretty/管道一致且不输出凭据" do
          cli1057_gw_with_gateway("accounts") do |env|
            ipc_payload = cli1057_gw_ok(["ipc", "accounts.list", "--json"])
            accounts = ipc_payload["accounts"].as_a
            channels = accounts.map(&.["channel"].as_s)
            channels.uniq!
            channels.sort!
            channels.should eq(["email", "lark", "slack", "wecom"])
            expected_text = AccountsCommand.render_entries(accounts, probe: false)

            pipe_payload = cli1057_gw_ok(["accounts", "list"])
            pipe_payload.should eq(ipc_payload)
            cli1057_gw_ok(["accounts", "list", "--json"]).should eq(ipc_payload)
            cli1057_gw_ok(["--json", "accounts", "list"]).should eq(ipc_payload)

            tty = Cli1057TtyIO.new
            tty_err = IO::Memory.new
            cli1057_gw_run(["accounts", "list"], "", tty, tty_err).should eq(0)
            tty_err.to_s.should eq("")
            tty.output.chomp.should eq(expected_text)
            expected_text.should contain("email/mail-main")
            expected_text.should contain("slack/team-a")

            pretty_out = IO::Memory.new
            pretty_err = IO::Memory.new
            cli1057_gw_run(["accounts", "list", "--pretty"], "", pretty_out, pretty_err).should eq(0)
            pretty_err.to_s.should eq("")
            pretty_out.to_s.chomp.should eq(expected_text)
            pretty_out.to_s.should_not start_with("{")

            auth_error = cli1057_gw_with_token("wrong-token") do
              cli1057_gw_error(["accounts", "list", "--json"], 4)
            end
            auth_error["command"].as_s.should eq("accounts.list")
            auth_error["error"].as_s.should contain("authenticated")

            missing_discovery = env[:root] / "missing-discovery.json"
            no_discovery_code = cli1057_gw_with_discovery(missing_discovery.to_s) do
              cli1057_gw_run(["accounts", "list", "--json"], "", IO::Memory.new, IO::Memory.new)
            end
            # 无 discovery（此路径指向不存在文件）保留旧配置兜底，而不是连接错误。
            no_discovery_code.should eq(0)

            outputs = [ipc_payload.to_json, pipe_payload.to_json, tty.output, pretty_out.to_s, auth_error.to_json]
            cli1057_gw_secrets.each do |secret|
              outputs.each do |text|
                text.should_not contain(secret)
              end
            end
          end
        end

        it "E10 accounts list 无 gateway 配置兜底：JSON/TSV 保留 gateway-offline 且无凭据" do
          root = cli1057_gw_dir("accounts-fallback")
          home = root / "home"
          Dir.mkdir_p(home)
          config_path = home / "config.yaml"
          yaml = <<-YAML
            channels:
              email:
                accounts:
                  - id: offline-mail
                    platform: imap
                    receive: imap-idle
                    credentials: { user: user@example.com, password: p1-fallback-secret }
            agents:
              main: { model: chat }
            YAML
          File.write(config_path, yaml)
          previous_home = ENV["SEBAS_HOME"]?
          previous_token = ENV["SEBAS_TOKEN"]?
          previous_discovery = ENV["SEBAS_DISCOVERY"]?
          previous_config = ::Sebas::Platform::Config::CURRENT.get
          ENV["SEBAS_HOME"] = home.to_s
          ENV.delete("SEBAS_TOKEN")
          ENV.delete("SEBAS_DISCOVERY")
          begin
            payload = cli1057_gw_ok(["accounts", "list", "--json"])
            entries = payload["accounts"].as_a
            entries.size.should eq(1)
            entries.first["channel"].as_s.should eq("email")
            entries.first["account_id"].as_s.should eq("offline-mail")
            entries.first["health"].as_s.should eq("gateway-offline")
            payload.to_json.should_not contain("p1-fallback-secret")

            pretty_out = IO::Memory.new
            pretty_err = IO::Memory.new
            cli1057_gw_run(["accounts", "list", "--pretty"], "", pretty_out, pretty_err).should eq(0)
            pretty_err.to_s.should eq("")
            pretty_out.to_s.chomp.should eq("email/offline-mail\tunbound\tgateway-offline\t-")
            pretty_out.to_s.should_not contain("p1-fallback-secret")

            pipe_out = IO::Memory.new
            pipe_err = IO::Memory.new
            cli1057_gw_run(["accounts", "list"], "", pipe_out, pipe_err).should eq(0)
            JSON.parse(pipe_out.to_s).should eq(payload)
            pipe_out.to_s.should_not contain("p1-fallback-secret")

            default_out = IO::Memory.new
            default_err = IO::Memory.new
            cli1057_gw_run(["accounts"], "", default_out, default_err).should eq(0)
            JSON.parse(default_out.to_s).should eq(payload)
            default_out.to_s.should_not contain("p1-fallback-secret")

            code, out, err = cli1057_gw_capture(["accounts", "list", "--bogus"])
            code.should eq(2)
            out.should eq("")
            JSON.parse(err.lines.first)["exit"].as_i.should eq(2)
          ensure
            if previous_home
              ENV["SEBAS_HOME"] = previous_home
            else
              ENV.delete("SEBAS_HOME")
            end
            if previous_token
              ENV["SEBAS_TOKEN"] = previous_token
            else
              ENV.delete("SEBAS_TOKEN")
            end
            if previous_discovery
              ENV["SEBAS_DISCOVERY"] = previous_discovery
            else
              ENV.delete("SEBAS_DISCOVERY")
            end
            ::Sebas::Platform::Config::CURRENT.set(previous_config)
            cli1057_gw_cleanup(root)
            cli1057_gw_settle
          end
        end
      end
    end
  end
end
