require "spec"
require "http/client"
require "file_utils"
require "../../src/admin/service/commands"
require "../../src/admin/ipc/server"
require "../../src/admin/http/server"
require "../../src/admin/tui/client"
require "../../src/platform/store/store"
require "../../src/platform/config/loader"
require "../../src/platform/config/reload"
require "../../src/channels/registry"
require "../../src/sessions/compaction/compactor"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/sessions/scheduling/steer"
require "../../src/agents/agents"
require "../../src/orchestration/approvals/approvals"

# M9.1-WP3（#679）：avatar 经 agents.list 双传输暴露，kind 现算不进实例。
# 数据源是 Config::CURRENT（配置真相源），故热更新换根后读出值必须立即跟随。
def with_avatar_transports(&block : ::Sebas::Admin::IPC::Server, ::Sebas::Admin::HTTP::Server -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-avatar-spec", Random::Secure.hex(4)]
  Dir.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  ipc = ::Sebas::Admin::IPC::Server.new(store, dir, port: 0, token: "tok-avatar") { {} of String => JSON::Any }
  channels = ::Sebas::Channels::Registry.new
  http = ::Sebas::Admin::HTTP::Server.new(channels, ::Sebas::Admin::IPC::EventTap.new,
    "127.0.0.1", 0, "token", "tok-avatar") { {} of String => JSON::Any }
  http.commands = ipc.commands
  ipc.listen
  http.listen
  begin
    block.call(ipc, http)
  ensure
    http.close
    ipc.close
    store.close
  end
end

def exposure_config(avatar : String?) : ::Sebas::Platform::Config::Config
  line = avatar ? %(avatar: #{avatar.inspect}) : ""
  yaml = String.build do |io|
    io << "agents:\n"
    io << "  main:\n"
    io << "    model: openai/gpt-4o-mini\n"
    io << "    display_name: Main\n"
    io << "    " << line << "\n" unless line.empty?
    io << "  other:\n"
    io << "    model: openai/gpt-4o-mini\n"
  end
  ::Sebas::Platform::Config::Loader.from_content(yaml, nil)
end

module Sebas
  describe "avatar exposure over agents.list (M9.1-WP3 #679)" do
    it "未设置时 avatar 与 avatar_kind 都是 JSON null（两种传输）" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      ::Sebas::Platform::Config::CURRENT.set(exposure_config(nil))
      begin
        with_avatar_transports do |ipc, http|
          client = Admin::TUI::Client.new(ipc.discovery_path)
          client.handshake.should_not be_nil
          ipc_payload = (client.request("agents.list") || raise "no agents.list reply")["payload"]
          ipc_entries = ipc_payload["agents"].as_a
          ipc_entries.each do |entry|
            entry["avatar"].raw.should be_nil
            entry["avatar_kind"].raw.should be_nil
          end

          response = HTTP::Client.get("http://127.0.0.1:#{http.port}/api/v1/agents.list", headers: HTTP::Headers{"Authorization" => "Bearer tok-avatar"})
          response.status_code.should eq 200
          JSON.parse(response.body).should eq ipc_payload
          client.close
        end
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "emoji 与 URL 分别给出 emoji / url kind（双传输一致）" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      config = exposure_config("🦊")
      ::Sebas::Platform::Config::CURRENT.set(config)
      begin
        with_avatar_transports do |ipc, http|
          client = Admin::TUI::Client.new(ipc.discovery_path)
          client.handshake.should_not be_nil
          payload = (client.request("agents.list") || raise "no agents.list reply")["payload"]
          main = payload["agents"].as_a.find! { |entry| entry["id"].as_s == "main" }
          main["avatar"].as_s.should eq "🦊"
          main["avatar_kind"].as_s.should eq "emoji"

          other = payload["agents"].as_a.find! { |entry| entry["id"].as_s == "other" }
          other["avatar"].raw.should be_nil

          response = HTTP::Client.get("http://127.0.0.1:#{http.port}/api/v1/agents.list", headers: HTTP::Headers{"Authorization" => "Bearer tok-avatar"})
          JSON.parse(response.body).should eq payload
          client.close
        end
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end

    it "热更新换根后读出立即跟随，不残留旧 avatar" do
      previous = ::Sebas::Platform::Config::CURRENT.get
      begin
        ::Sebas::Platform::Config::CURRENT.set(exposure_config("https://example.com/fox.png"))
        with_avatar_transports do |ipc, _http|
          client = Admin::TUI::Client.new(ipc.discovery_path)
          client.handshake.should_not be_nil
          first = (client.request("agents.list") || raise "no reply")["payload"]
          first_main = first["agents"].as_a.find! { |entry| entry["id"].as_s == "main" }
          first_main["avatar_kind"].as_s.should eq "url"

          ::Sebas::Platform::Config::CURRENT.set(exposure_config("✅"))
          second = (client.request("agents.list") || raise "no reply")["payload"]
          second_main = second["agents"].as_a.find! { |entry| entry["id"].as_s == "main" }
          second_main["avatar"].as_s.should eq "✅"
          second_main["avatar_kind"].as_s.should eq "emoji"

          ::Sebas::Platform::Config::CURRENT.set(exposure_config(nil))
          third = (client.request("agents.list") || raise "no reply")["payload"]
          third_main = third["agents"].as_a.find! { |entry| entry["id"].as_s == "main" }
          third_main["avatar"].raw.should be_nil
          client.close
        end
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
    end
  end
end
