require "spec"
require "http/client"
require "../../src/admin/http/server"
require "../../src/admin/ipc/server"
require "../../src/admin/service/commands"
require "../../src/admin/commitment_admin"
require "../../src/admin/projection_admin"
require "../../src/orchestration/runs_view"
require "../../src/sessions/compaction/compactor"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/sessions/scheduling/steer"
require "../../src/agents/agents"
require "../../src/admin/web/assets"
require "../../src/channels/registry"
require "../../src/platform/bus/bus"

# M9.1-WP2（#678）：静态资产编译期嵌入、安全头、token 边界与前端骨架不变量。
# 真实 HTTP 往返，不 mock 路由层；资产取自编译期嵌入表，与 release 产物同一份字节。
private def boot_static_server
  channels = ::Sebas::Channels::Registry.new
  tap = ::Sebas::Admin::IPC::EventTap.new
  server = ::Sebas::Admin::HTTP::Server.new(channels, tap, "127.0.0.1", 0, "token", "tok-static") do
    {"accepted" => JSON::Any.new(true)} of String => JSON::Any
  end
  server.listen
  server
end

private def get(server : ::Sebas::Admin::HTTP::Server, path : String) : ::HTTP::Client::Response
  ::HTTP::Client.get("http://127.0.0.1:#{server.port}#{path}")
end

private def csp(response : ::HTTP::Client::Response) : String
  response.headers["Content-Security-Policy"]? || ""
end

module Sebas
  describe "Web console static assets (M9.1-WP2 #678)" do
    it "静态页免 token 可开，且脚本外链、无内联脚本（CSP 禁内联）" do
      server = boot_static_server
      begin
        response = get(server, "/")
        response.status_code.should eq 200
        response.content_type.should eq "text/html"
        response.charset.should eq "utf-8"
        body = response.body
        body.should contain(%(<script type="module" src="/assets/app.js">))
        body.matches?(/<script(?![^>]*src=)/).should be_false
        body.matches?(/<style/).should be_false
        body.matches?(/<link[^>]+href="https?:/).should be_false
      ensure
        server.close
      end
    end

    it "三个静态入口都带 CSP / nosniff / no-referrer，CSP 不含 unsafe-inline" do
      server = boot_static_server
      begin
        {"/", "/index.html", "/assets/app.js", "/assets/app.css"}.each do |path|
          response = get(server, path)
          response.status_code.should eq 200
          headers = response.headers
          headers["X-Content-Type-Options"].should eq "nosniff"
          headers["Referrer-Policy"].should eq "no-referrer"
          headers["X-Frame-Options"].should eq "DENY"
          headers["Cache-Control"].should eq "no-store"
          policy = csp(response)
          policy.should contain("default-src 'self'")
          policy.should contain("script-src 'self'")
          policy.should contain("connect-src 'self'")
          policy.should contain("frame-ancestors 'none'")
          policy.should_not contain("unsafe-inline")
          policy.should_not contain("unsafe-eval")
          policy.should_not contain("http://")
          policy.should_not contain("https://")
        end
      ensure
        server.close
      end
    end

    it "静态响应内容类型正确，HEAD 不返包体，非 GET/HEAD 405" do
      server = boot_static_server
      begin
        js = get(server, "/assets/app.js")
        js.content_type.should eq "text/javascript"
        js.charset.should eq "utf-8"
        js.body.should contain("backoffDelay")
        css = get(server, "/assets/app.css")
        css.content_type.should eq "text/css"
        css.charset.should eq "utf-8"

        head = ::HTTP::Client.exec("HEAD", "http://127.0.0.1:#{server.port}/")
        head.status_code.should eq 200
        head.body.should eq ""

        post = ::HTTP::Client.post("http://127.0.0.1:#{server.port}/", body: "{}")
        post.status_code.should eq 405
        post.headers["Allow"].should eq "GET, HEAD"
      ensure
        server.close
      end
    end

    it "路径白名单：未知资产与目录穿越都是 404，不回落到文件系统" do
      server = boot_static_server
      begin
        ["/assets/nope.js", "/src/main.cr", "/assets/../src/main.cr", "/static/index.html"].each do |path|
          get(server, path).status_code.should eq 404
        end
      ensure
        server.close
      end
    end

    it "API 边界不因静态路由放宽：无 token 401，静态页不消耗 API 鉴权" do
      server = boot_static_server
      begin
        get(server, "/api/v1/system.health").status_code.should eq 401
        ::HTTP::Client.post("http://127.0.0.1:#{server.port}/api/v1/tui.input", body: "{}").status_code.should eq 401
        get(server, "/api/v1/sessions.list").status_code.should eq 501 # 匿名读照旧，但服务未装配
        get(server, "/").status_code.should eq 200
      ensure
        server.close
      end
    end

    it "资产不变量：无外部 URL、token 不进 URL/本地存储、SSE 走 fetch 而非 EventSource" do
      assets = ::Sebas::Admin::Web::Assets
      total = assets.total_bytes
      total.should be > 0
      sizes = assets.sizes
      sizes.keys.sort!.should eq ["/", "/assets/app.css", "/assets/app.js", "/index.html"].sort

      ::Sebas::Admin::Web::Assets::FILES.each do |_path, entry|
        entry.body.should_not contain("http://")
        entry.body.should_not contain("https://")
        entry.body.should_not contain("//cdn.")
        entry.body.should_not contain("unsafe-inline")
      end
      js = ::Sebas::Admin::Web::Assets::FILES["/assets/app.js"].body
      js.should_not contain("localStorage")
      js.should_not contain("EventSource")
      # M9.1-WP5 #681：待决提交快照存 sessionStorage（关标签即清），
      # 只允许幂等键/正文/状态；token 仍只存内存，任何 storage 写入都不得带 token。
      js.should contain("sebas.pending.")
      js.matches?(/sessionStorage\.[a-zA-Z]+\([^)]*token/i).should be_false
      js.should contain("after_cursor")
      js.should contain("parseSseChunk")
      js.should contain("ReconnectSkeleton")
      js.should contain("Authorization")
    end

    it "solo onboarding 资产：agent_id 留空省略键而不硬编码 main，placeholder 说明双模式默认" do
      js = ::Sebas::Admin::Web::Assets::FILES["/assets/app.js"].body
      html = ::Sebas::Admin::Web::Assets::FILES["/"].body
      js.should contain("export function onboardingBeginBody(channel, accountId, agentInput)")
      js.should contain("if (agentInput) body.agent_id = agentInput;")
      js.should contain("body: onboardingBeginBody(channel, accountId, agentInput),")
      js.should_not contain(%(getElementById("onb-agent").value.trim() || "main"))
      html.should contain(%(id="onb-agent"))
      html.should_not contain(%(id="onb-agent" name="agent_id" type="text" placeholder="默认 main"))
      html.should contain("留空：solo 取唯一 agent；multi 默认 main")
    end
  end
end
