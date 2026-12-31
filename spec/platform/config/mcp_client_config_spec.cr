# spec-external-ok: URL 主机为静态校验负例与不可解析域名样本，不建立任何网络连接
require "spec"
require "file_utils"
require "../../../src/sebas"
require "../../../src/mcp/transport/stdio_client"

def mcp_indent_block(text : String, prefix : String = "    ") : String
  lines = text.lines(chomp: true).reject(&.strip.empty?)
  return "" if lines.empty?
  min_indent = lines.min_of { |line| line.size - line.lstrip.size }
  lines.map { |line| prefix + line[min_indent..] }.join("\n") + "\n"
end

def mcp_client_yaml(servers_body : String, extra : String = "") : String
  yaml = "agents:\n  main: { model: fake/chat }\nmcp:\n  servers:\n"
  yaml += mcp_indent_block(servers_body)
  yaml += mcp_indent_block(extra) unless extra.strip.empty?
  yaml
end

def mcp_client_servers(yaml : String, config_dir : Path? = nil) : Hash(String, Sebas::Platform::Config::McpClientServerConfig)
  config = Sebas::Platform::Config::Loader.from_content(yaml, config_dir: config_dir)
  config.mcp.servers
end

module Sebas
  describe "MCP Client 配置模型（M12-WP1 #1016）" do
    it "合法 stdio 样例：默认矩阵、argv/cwd/env 与配置快照" do
      dir = Path[Dir.tempdir, "sebas-mcp-client-config-#{Random::Secure.hex(4)}"]
      work = dir / "work"
      Dir.mkdir_p(work)
      begin
        yaml = mcp_client_yaml(<<-SERVERS, "    remote_http: { transport: streamable-http, url: \"https://mcp.example.com/mcp\" }")
            local_fs:
              transport: stdio
              command: mcp-server-filesystem
              args: ["/work", "--flag"]
              cwd: work
              env: { LANG: C.UTF-8, LC_ALL: C.UTF-8 }
              timeout_ms: 45000
              idle_timeout_ms: 120000
              max_concurrent_calls: 2
              max_response_bytes: 1048576
              tool_policy: default-deny
          SERVERS
        servers = mcp_client_servers(yaml, config_dir: dir)
        local = servers["local_fs"]
        local.enabled?.should be_true
        local.transport.should eq("stdio")
        local.command.should eq("mcp-server-filesystem")
        local.args.should eq(["/work", "--flag"])
        local.cwd.should eq(work.expand.to_s)
        local.env.should eq({"LANG" => "C.UTF-8", "LC_ALL" => "C.UTF-8"})
        local.timeout_ms.should eq(45_000_i64)
        local.idle_timeout_ms.should eq(120_000_i64)
        local.max_concurrent_calls.should eq(2_i64)
        local.max_response_bytes.should eq(1_048_576_i64)
        local.tool_policy.should eq("default-deny")
        local.url.should be_nil
        local.auth.should be_nil

        defaults = mcp_client_servers(mcp_client_yaml("    minimal: { transport: stdio, command: mcp-server }"))["minimal"]
        defaults.enabled?.should be_true
        defaults.args.should be_empty
        defaults.cwd.should be_nil
        defaults.env.should be_empty
        defaults.timeout_ms.should eq(30_000_i64)
        defaults.idle_timeout_ms.should eq(300_000_i64)
        defaults.max_concurrent_calls.should eq(4_i64)
        defaults.max_response_bytes.should eq(262_144_i64)
        defaults.tool_policy.should eq("default-deny")

        # cwd 必须固定为配置快照中的绝对路径，不随进程 cwd 漂移
        Path[local.cwd.to_s].absolute?.should be_true
        Path[local.cwd.to_s].expand.should eq(work.expand)
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "合法 Streamable HTTP 样例：URL/auth/token_ref 稳定别名，不访问网络" do
      yaml = mcp_client_yaml(<<-SERVERS)
          remote:
            enabled: true
            transport: streamable-http
            url: "https://mcp.example.com/mcp"
            auth:
              mode: oauth
              client_id: sebas
              scopes: ["tools:read", "tools:call"]
              token_ref: mcp/remote/token
            timeout_ms: 30000
            max_concurrent_calls: 4
            max_response_bytes: 1048576
            tool_policy: default-deny
          digest_alias:
            transport: streamable-http
            url: "https://mcp.invalid/mcp?tenant=a"
            auth:
              client_id: sebas
              token_ref: mcp/digest_alias/0123456789abcdef
        SERVERS
      servers = mcp_client_servers(yaml)
      remote = servers["remote"]
      remote.enabled?.should be_true
      remote.transport.should eq("streamable-http")
      remote.url.should eq("https://mcp.example.com/mcp")
      remote.timeout_ms.should eq(30_000_i64)
      remote.idle_timeout_ms.should eq(300_000_i64)
      remote.max_concurrent_calls.should eq(4_i64)
      remote.max_response_bytes.should eq(1_048_576_i64)
      remote.tool_policy.should eq("default-deny")
      auth = remote.auth
      auth.should_not be_nil
      auth.try(&.mode).should eq("oauth")
      auth.try(&.client_id).should eq("sebas")
      auth.try(&.scopes).should eq(["tools:read", "tools:call"])
      auth.try(&.token_ref).should eq("mcp/remote/token")
      servers["digest_alias"].auth.try(&.token_ref).should eq("mcp/digest_alias/0123456789abcdef")

      # 未声明 auth 的公开 HTTPS endpoint 合法；未知域名不做 DNS 解析
      public_servers = mcp_client_servers(mcp_client_yaml(
        "    public_http: { transport: streamable-http, url: \"https://mcp.unresolvable.invalid/mcp\" }"))
      public_servers["public_http"].auth.should be_nil
      public_servers["public_http"].url.should eq("https://mcp.unresolvable.invalid/mcp")
    end

    it "旧 mcp.server 形状与既有配置不回归" do
      yaml = [
        "agents:",
        "  main: { model: fake/chat }",
        "mcp:",
        "  server:",
        "    enabled: true",
        "    transport: streamable-http",
        "    http_path: /mcp",
        "    auth:",
        "      mode: token",
        "      token_ref: mcp/server/token",
        "    expose:",
        "      tools: [memory.search, session.read]",
        "      resources: []",
        "      prompts: []",
      ].join("\n") + "\n"
      config = Platform::Config::Loader.from_content(yaml)
      config.mcp.server.enabled?.should be_true
      config.mcp.server.http_path.should eq("/mcp")
      config.mcp.server.auth.token_ref.should eq("mcp/server/token")
      config.mcp.servers.should be_empty
      Platform::Config::Loader.validate(config).should be_empty

      invalid_old = yaml.sub("token_ref: mcp/server/token", "token_ref: \"\"")
      err = expect_raises(Platform::Config::ValidationError) { Platform::Config::Loader.from_content(invalid_old) }
      err.errors.join("; ").should contain("mcp.server.auth.token_ref 必须声明 vault 引用")
    end

    it "拒绝未知字段、非法 server_id、错误 transport 与非正预算" do
      cases = {
        mcp_client_yaml("    local: { transport: stdio, command: x, bogus: true }")                                               => "mcp.servers.local.bogus unknown key",
        mcp_client_yaml("    local: { transport: stdio, command: x, allow_private: true }")                                       => "mcp.servers.local.allow_private unknown key",
        mcp_client_yaml("    local: { transport: sse, command: x }")                                                              => "mcp.servers.local.transport",
        mcp_client_yaml("    local: { command: x }")                                                                              => "mcp.servers.local.transport is required",
        mcp_client_yaml("    local: { transport: stdio }")                                                                        => "mcp.servers.local.command is required",
        mcp_client_yaml("    local: { transport: stdio, command: \"\" }")                                                         => "mcp.servers.local.command 不能为空",
        mcp_client_yaml("    local: { transport: stdio, command: x, timeout_ms: 0 }")                                             => "mcp.servers.local.timeout_ms",
        mcp_client_yaml("    local: { transport: stdio, command: x, idle_timeout_ms: -1 }")                                       => "mcp.servers.local.idle_timeout_ms",
        mcp_client_yaml("    local: { transport: stdio, command: x, max_concurrent_calls: 0 }")                                   => "mcp.servers.local.max_concurrent_calls",
        mcp_client_yaml("    local: { transport: stdio, command: x, max_response_bytes: -5 }")                                    => "mcp.servers.local.max_response_bytes",
        mcp_client_yaml("    local: { transport: stdio, command: x, timeout_ms: 1.5 }")                                           => "mcp.servers.local.timeout_ms must be a positive integer",
        mcp_client_yaml("    local: { transport: stdio, command: x, tool_policy: allow-all }")                                    => "mcp.servers.local.tool_policy",
        mcp_client_yaml("    local: { transport: stdio, command: x, args: [1] }")                                                 => "mcp.servers.local.args[0] must be a string",
        mcp_client_yaml("    local: { transport: stdio, command: x, env: { OPENAI_API_KEY: sk-1 } }")                             => "mcp.servers.local.env.OPENAI_API_KEY",
        mcp_client_yaml("    local: { transport: stdio, command: x, env: { LANG: 123 } }")                                        => "mcp.servers.local.env.LANG must be a string",
        mcp_client_yaml("    local: { transport: stdio, command: x, url: \"https://mcp.example.com/mcp\" }")                      => "mcp.servers.local.url unknown key for transport",
        mcp_client_yaml("    local: { transport: stdio, command: x, auth: { client_id: a, token_ref: mcp/local/token } }")        => "mcp.servers.local.auth unknown key for transport",
        mcp_client_yaml("    local: { transport: streamable-http, url: \"https://mcp.example.com/mcp\", idle_timeout_ms: 1000 }") => "mcp.servers.local.idle_timeout_ms unknown key for transport",
        mcp_client_yaml("    local: { transport: streamable-http, url: \"https://mcp.example.com/mcp\", command: x }")            => "mcp.servers.local.command unknown key for transport",
        mcp_client_yaml("    local: { transport: streamable-http, url: \"https://mcp.example.com/mcp\", env: { LANG: C } }")      => "mcp.servers.local.env unknown key for transport",
        mcp_client_yaml("    local: { transport: streamable-http, url: \"https://mcp.example.com/mcp\", allow_private: true }")   => "mcp.servers.local.allow_private unknown key",
        "agents:\n  main: { model: fake/chat }\nmcp:\n  bogus: true\n"                                                            => "mcp.bogus unknown key",
      }
      cases.each do |yaml, fragment|
        err = expect_raises(Platform::Config::ValidationError) { Platform::Config::Loader.from_content(yaml) }
        err.errors.join("; ").should contain(fragment)
      end

      ["bad id", "-leading", "a.b", "a" * 129, "中文"].each do |bad_id|
        yaml = mcp_client_yaml("    #{bad_id.inspect}: { transport: stdio, command: x }")
        err = expect_raises(Platform::Config::ValidationError) { Platform::Config::Loader.from_content(yaml) }
        err.errors.join("; ").should contain("mcp.servers.#{bad_id}.id 非法")
      end

      non_mapping = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content("agents:\n  main: { model: fake/chat }\nmcp:\n  servers: [a, b]\n")
      end
      non_mapping.errors.join("; ").should contain("mcp.servers must be a mapping")
      bad_entry = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content("agents:\n  main: { model: fake/chat }\nmcp:\n  servers:\n    local: nope\n")
      end
      bad_entry.errors.join("; ").should contain("mcp.servers.local must be a mapping")

      disabled_invalid = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(
          mcp_client_yaml("    local: { enabled: false, transport: stdio, command: x, timeout_ms: 0 }"))
      end
      disabled_invalid.errors.join("; ").should contain("mcp.servers.local.timeout_ms")

      no_mcp = Platform::Config::Loader.from_content("agents:\n  main: { model: fake/chat }\n")
      no_mcp.mcp.servers.should be_empty
    end

    it "stdio cwd 必须存在且为目录；env 键闭集与既有 StdioClient 白名单一致" do
      Platform::Config::McpClientValidation::STDIO_ENV_WHITELIST.should eq(Mcp::Transport::StdioTransport::ENV_WHITELIST)
      dir = Path[Dir.tempdir, "sebas-mcp-client-cwd-#{Random::Secure.hex(4)}"]
      file = dir / "not-a-dir"
      Dir.mkdir_p(dir)
      File.write(file, "x")
      begin
        missing = expect_raises(Platform::Config::ValidationError) do
          Platform::Config::Loader.from_content(
            mcp_client_yaml("    local: { transport: stdio, command: x, cwd: missing-dir }"), config_dir: dir)
        end
        missing.errors.join("; ").should contain("mcp.servers.local.cwd 不存在或不是目录")

        not_dir = expect_raises(Platform::Config::ValidationError) do
          Platform::Config::Loader.from_content(
            mcp_client_yaml("    local: { transport: stdio, command: x, cwd: not-a-dir }"), config_dir: dir)
        end
        not_dir.errors.join("; ").should contain("mcp.servers.local.cwd 不存在或不是目录")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "拒绝 HTTP URL 负例：仅 HTTPS、无 userinfo/fragment、无回环私网链路本地与保留地址" do
      bad_urls = [
        "http://mcp.example.com/mcp",
        "ftp://mcp.example.com/mcp",
        "mcp.example.com/mcp",
        "https://",
        "https://user:pass@mcp.example.com/mcp",
        "https://user@mcp.example.com/mcp",
        "https://mcp.example.com/mcp#frag",
        "https://localhost/mcp",
        "https://api.localhost/mcp",
        "https://localhost./mcp",
        "https://0x7f000001/mcp",
        "https://127.0.0.1/mcp",
        "https://10.0.0.1/mcp",
        "https://172.16.0.1/mcp",
        "https://192.168.1.1/mcp",
        "https://169.254.169.254/mcp",
        "https://100.64.0.1/mcp",
        "https://0.0.0.0/mcp",
        "https://224.0.0.1/mcp",
        "https://[::1]/mcp",
        "https://[::]/mcp",
        "https://[fe80::1]/mcp",
        "https://[fc00::1]/mcp",
        "https://[fd12:3456::1]/mcp",
        "https://[fec0::1]/mcp",
        "https://[ff02::1]/mcp",
        "https://[2001:db8::1]/mcp",
        "https://[::ffff:127.0.0.1]/mcp",
        "https://[::ffff:10.0.0.1]/mcp",
        "https://[64:ff9b::192.168.1.1]/mcp",
        "https://mcp.example.com:99999/mcp",
      ]
      bad_urls.each do |url|
        yaml = mcp_client_yaml("    remote: { transport: streamable-http, url: #{url.inspect} }")
        err = expect_raises(Platform::Config::ValidationError) do
          Platform::Config::Loader.from_content(yaml)
        end
        err.errors.join("; ").should contain("mcp.servers.remote.url")
      end

      good_urls = [
        "https://mcp.example.com/mcp",
        "https://93.184.216.34/mcp",
        "https://[2606:4700:4700::1111]/mcp",
        "https://mcp.example.com/mcp?tenant=a&x=1",
      ]
      good_urls.each do |url|
        yaml = mcp_client_yaml("    remote: { transport: streamable-http, url: #{url.inspect} }")
        config = Platform::Config::Loader.from_content(yaml)
        config.mcp.servers["remote"].url.should eq(url)
      end
    end

    it "HTTP auth 静态校验：mode/client_id/scopes/token_ref 形状与 server 段" do
      base = ->(auth_yaml : String) do
        mcp_client_yaml("    remote:\n      transport: streamable-http\n      url: https://mcp.example.com/mcp\n      auth:\n#{auth_yaml}")
      end
      bad = {
        base.call("        mode: token\n        client_id: sebas\n        token_ref: mcp/remote/token\n")                                      => "mcp.servers.remote.auth.mode",
        base.call("        mode: oauth\n        token_ref: mcp/remote/token\n")                                                                => "mcp.servers.remote.auth.client_id is required",
        base.call("        mode: oauth\n        client_id: \"\"\n        token_ref: mcp/remote/token\n")                                       => "mcp.servers.remote.auth.client_id 不能为空",
        base.call("        mode: oauth\n        client_id: sebas\n")                                                                           => "mcp.servers.remote.auth.token_ref is required",
        base.call("        mode: oauth\n        client_id: sebas\n        token_ref: \"mcp:remote:0123456789abcdef\"\n")                       => "mcp.servers.remote.auth.token_ref 格式应为 mcp/<server>/<alias>",
        base.call("        mode: oauth\n        client_id: sebas\n        token_ref: mcp/other/token\n")                                       => "mcp.servers.remote.auth.token_ref",
        base.call("        mode: oauth\n        client_id: sebas\n        token_ref: mcp/remote/bad alias\n")                                  => "mcp.servers.remote.auth.token_ref",
        base.call("        mode: oauth\n        client_id: sebas\n        token_ref: mcp/remote/-token\n")                                     => "mcp.servers.remote.auth.token_ref",
        base.call("        mode: oauth\n        client_id: sebas\n        token_ref: mcp/remote/token/extra\n")                                => "mcp.servers.remote.auth.token_ref",
        base.call("        mode: oauth\n        client_id: sebas\n        scopes: [\"tools:read\", 1]\n        token_ref: mcp/remote/token\n") => "mcp.servers.remote.auth.scopes[1] must be a string",
        base.call("        mode: oauth\n        client_id: sebas\n        scopes: [\"\"]\n        token_ref: mcp/remote/token\n")              => "mcp.servers.remote.auth.scopes[0] 不能为空",
        base.call("        mode: oauth\n        client_id: sebas\n        token_ref: mcp/remote/token\n        token: secret-value\n")         => "mcp.servers.remote.auth.token unknown key",
        base.call("        mode: oauth\n        client_id: sebas\n        token_ref: \"\"\n")                                                  => "mcp.servers.remote.auth.token_ref 不能为空",
      }
      bad.each do |yaml, fragment|
        err = expect_raises(Platform::Config::ValidationError) { Platform::Config::Loader.from_content(yaml) }
        err.errors.join("; ").should contain(fragment)
      end
      secret_err = expect_raises(Platform::Config::ValidationError) do
        Platform::Config::Loader.from_content(base.call(
          "        mode: oauth\n        client_id: sebas\n        token_ref: mcp/remote/token\n        token: super-secret\n"))
      end
      secret_err.message.to_s.should_not contain("super-secret")

      ok = Platform::Config::Loader.from_content(base.call(
        "        mode: oauth\n        client_id: sebas\n        scopes: [\"tools:read\"]\n        token_ref: mcp/remote/0123456789abcdef\n"))
      ok.mcp.servers["remote"].auth.try(&.token_ref).should eq("mcp/remote/0123456789abcdef")
    end

    it "E2 失败原子性：任一 server 非法时整份候选被拒，旧配置与旧快照对象保持不变" do
      dir = Path[Dir.tempdir, "sebas-mcp-client-atomic-#{Random::Secure.hex(4)}"]
      Dir.mkdir_p(dir)
      path = dir / "config.yaml"
      valid_yaml = mcp_client_yaml([
        "local_fs: { transport: stdio, command: mcp-server-filesystem }",
        "remote:",
        "  transport: streamable-http",
        "  url: https://mcp.example.com/mcp",
        "  auth:",
        "    mode: oauth",
        "    client_id: sebas",
        "    scopes: [\"tools:read\"]",
        "    token_ref: mcp/remote/token",
      ].join("\n"))
      File.write(path, valid_yaml)
      manager = Platform::Config::ReloadManager.new(path.to_s) do |_config|
        Platform::Config::ApplyOutcome.new([] of String, [] of String)
      end
      old : Platform::Config::Config? = nil
      begin
        first = manager.reload_from_file
        first.accepted.should be_true
        old = Platform::Config::CURRENT.get
        old_local = old.mcp.servers["local_fs"]
        old_remote = old.mcp.servers["remote"]
        old_servers = old.mcp.servers

        candidates = [
          valid_yaml.sub("token_ref: mcp/remote/token", "token_ref: mcp/other/token"),
          valid_yaml.sub("command: mcp-server-filesystem", "command: mcp-server-filesystem\n      bogus: true"),
          valid_yaml.sub("url: https://mcp.example.com/mcp", "url: http://127.0.0.1/mcp"),
          valid_yaml.sub("    remote:\n", "    remote:\n      max_response_bytes: 0\n"),
        ]
        candidates.each do |candidate|
          result = manager.reload_from_content(candidate)
          result.accepted.should be_false
          result.errors.should_not be_empty
          current = Platform::Config::CURRENT.get
          current.same?(old).should be_true
          current.mcp.servers.same?(old_servers).should be_true
          current.mcp.servers["local_fs"].same?(old_local).should be_true
          current.mcp.servers["remote"].same?(old_remote).should be_true
          current.mcp.servers["remote"].auth.try(&.token_ref).should eq("mcp/remote/token")
        end

        # 合法候选仍能替换旧快照
        next_yaml = valid_yaml.sub("max_response_bytes", "max_response_bytes")
          .sub("    remote:\n", "    extra: { transport: stdio, command: mcp-extra }\n    remote:\n")
        result = manager.reload_from_content(next_yaml)
        result.accepted.should be_true
        Platform::Config::CURRENT.get.same?(old).should be_false
        Platform::Config::CURRENT.get.mcp.servers.has_key?("extra").should be_true
      ensure
        if previous = old
          Platform::Config::CURRENT.set(previous)
        end
        FileUtils.rm_rf(dir)
      end
    end
  end
end
