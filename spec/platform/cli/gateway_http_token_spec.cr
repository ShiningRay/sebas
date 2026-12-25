require "spec"
require "file_utils"
require "http/client"
require "json"
require "../../../src/sebas"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/env"

private def http_token_tmp_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-http-token-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

private def http_token_config_yaml(token_line : String? = nil) : String
  lines = [
    "gateway:",
    "  http:",
    "    port: 0",
    "    bind: 127.0.0.1",
  ]
  lines << "    token: #{token_line}" if token_line
  lines.concat([
    "  ipc: { port: 0 }",
    "agents:",
    "  main: { model: fake/chat }",
  ])
  lines.join("\n") + "\n"
end

private def write_http_token_env(path : Path, content : String) : Nil
  File.write(path, content)
  {% if flag?(:unix) %}
    File.chmod(path, 0o600)
  {% end %}
end

private def http_token_status(port : Int32, token : String? = nil) : Int32
  headers = HTTP::Headers.new
  headers["Authorization"] = "Bearer #{token}" if token
  HTTP::Client.get("http://127.0.0.1:#{port}/api/v1/system.health", headers: headers).status_code
end

private def with_clean_http_token_env(&)
  previous_env = ENV["SEBAS_HTTP_TOKEN"]?
  previous_current = ::Sebas::Platform::Config::CURRENT.get
  ENV.delete("SEBAS_HTTP_TOKEN")
  begin
    yield
  ensure
    ::Sebas::Platform::Config::CURRENT.set(previous_current)
    if previous_env
      ENV["SEBAS_HTTP_TOKEN"] = previous_env
    else
      ENV.delete("SEBAS_HTTP_TOKEN")
    end
  end
end

module Sebas
  describe "Gateway HTTP token resolution and hot reload" do
    it "resolves precedence: gateway.http.token > process ENV > .env SEBAS_HTTP_TOKEN" do
      with_clean_http_token_env do
        Platform::CLI::Gateway.resolve_http_token(nil).should be_nil
        Platform::CLI::Gateway.resolve_http_token(Platform::Config::HttpConfig.new(port: 0)).should be_nil

        ENV["SEBAS_HTTP_TOKEN"] = "from-shell"
        Platform::CLI::Gateway.resolve_http_token(Platform::Config::HttpConfig.new(port: 0)).should eq("from-shell")
        Platform::CLI::Gateway.resolve_http_token(Platform::Config::HttpConfig.new(port: 0, token: "   ")).should eq("from-shell")
        Platform::CLI::Gateway.resolve_http_token(Platform::Config::HttpConfig.new(port: 0, token: "from-config")).should eq("from-config")
      end
    end

    it "reads SEBAS_HTTP_TOKEN from .env, prefers real ENV over .env, and hot-reloads token changes" do
      with_clean_http_token_env do
        dir = http_token_tmp_dir("dotenv")
        env_path = dir / ".env"
        config_path = dir / "config.yaml"
        write_http_token_env(env_path, "SEBAS_HTTP_TOKEN=dotenv-token-v1\n")
        File.write(config_path, http_token_config_yaml)

        overlay, warnings = Platform::Config::Env.load_path(env_path)
        warnings.should be_empty
        ENV["SEBAS_HTTP_TOKEN"].should eq("dotenv-token-v1")

        config = Platform::Config::Loader.load(config_path)
        gateway = Platform::CLI::Gateway.new(config, dir, config_path.to_s,
          env_file: env_path.to_s, env_overlay: overlay) do |agent, _key|
          Providers::FakeProvider.new(agent.model, ["ok"]).as(Providers::Provider)
        end
        begin
          gateway.run
          port = gateway.http.port
          http_token_status(port).should eq(401)
          http_token_status(port, "wrong-token").should eq(401)
          http_token_status(port, "dotenv-token-v1").should eq(200)

          # .env 改 token → 热更新生效（旧 token 立即失效）
          write_http_token_env(env_path, "SEBAS_HTTP_TOKEN=dotenv-token-v2\n")
          reload = gateway.trigger_reload
          reload["accepted"].as_bool.should be_true
          http_token_status(port, "dotenv-token-v1").should eq(401)
          http_token_status(port, "dotenv-token-v2").should eq(200)

          # config.yaml 显式 token 覆盖 .env / 进程 ENV，也支持 ${VAR} 引用
          File.write(config_path, http_token_config_yaml("cfg-token-v3"))
          gateway.trigger_reload["accepted"].as_bool.should be_true
          http_token_status(port, "dotenv-token-v2").should eq(401)
          http_token_status(port, "cfg-token-v3").should eq(200)

          # 非法空 token 拒载并保旧
          File.write(config_path, http_token_config_yaml("\"\""))
          rejected = gateway.trigger_reload
          rejected["accepted"].as_bool.should be_false
          rejected["errors"].to_s.should_not contain("cfg-token-v3")
          http_token_status(port, "cfg-token-v3").should eq(200)

          # 撤掉 config token 后回退到当前 .env / 环境层
          File.write(config_path, http_token_config_yaml)
          gateway.trigger_reload["accepted"].as_bool.should be_true
          http_token_status(port, "cfg-token-v3").should eq(401)
          http_token_status(port, "dotenv-token-v2").should eq(200)

          # .env 删掉 SEBAS_HTTP_TOKEN → 无 token 来源，立即 fail-closed 401
          write_http_token_env(env_path, "# no token here\n")
          gateway.trigger_reload["accepted"].as_bool.should be_true
          http_token_status(port, "dotenv-token-v2").should eq(401)
        ensure
          gateway.shutdown
        end
        FileUtils.rm_rf(dir)
      end
    end

    it "prefers real process ENV SEBAS_HTTP_TOKEN over .env" do
      with_clean_http_token_env do
        dir = http_token_tmp_dir("shell-priority")
        env_path = dir / ".env"
        write_http_token_env(env_path, "SEBAS_HTTP_TOKEN=dotenv-token\n")
        ENV["SEBAS_HTTP_TOKEN"] = "shell-env-token"
        overlay = Platform::Config::Env.load_path(env_path)[0]
        ENV["SEBAS_HTTP_TOKEN"].should eq("shell-env-token")
        Platform::CLI::Gateway.resolve_http_token(nil).should eq("shell-env-token")
        # shell ENV 不被 .env 撤键影响
        overlay.swap({} of String => String)
        ENV["SEBAS_HTTP_TOKEN"].should eq("shell-env-token")
        FileUtils.rm_rf(dir)
      end
    end
  end
end
