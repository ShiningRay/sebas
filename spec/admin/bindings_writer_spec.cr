require "spec"
require "file_utils"
require "../../src/sebas"

# 绑定管理写管线（M9.5 扩展：概览画布连线落盘）：create 校验/去重 409、
# remove 三元组匹配删除，同一 reload 先验后换通道（规则热换无需重启）。
def bw_base_yaml : String
  <<-YAML
    channels:
      email:
        accounts:
          - id: acc-a
            platform: h1
            receive: imap-idle
            credentials: { user: u, password: p }
      tui:
        accounts: [{ id: local }]
    agents:
      main: { model: fake/chat }
    bindings:
      - { channel: email, account: acc-a, peer: "*", agent: main }
    providers:
      deepseek: { protocol: openai-compatible }
    gateway:
      http: { bind: 127.0.0.1, port: 18790 }
    YAML
end

def bw_env(name : String, yaml : String = bw_base_yaml)
  dir = Path[Dir.tempdir, "sebas-bindings-writer", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  path = dir / "config.yaml"
  File.write(path, yaml)
  manager = ::Sebas::Platform::Config::ReloadManager.new(path.to_s) do |_config|
    ::Sebas::Platform::Config::ApplyOutcome.new([] of String, [] of String)
  end
  manager.reload_from_file.accepted.should be_true
  writer = ::Sebas::Admin::Service::BindingsWriter.new(
    path,
    ->(text : String) { manager.reload_from_content(text) },
    -> { ::Sebas::Platform::Config::CURRENT.get.bindings },
    -> { ::Sebas::Platform::Config::CURRENT.get.channels },
    -> { ::Sebas::Platform::Config::CURRENT.get.agents }
  )
  {dir: dir, path: path, writer: writer}
end

def bw_dingtalk_yaml : String
  <<-YAML
    channels:
      dingtalk:
        accounts:
          - id: main
            client_id: ding-client-1
            credential_refs:
              client_id: keyring:dingtalk/main/client_id
              client_secret: keyring:dingtalk/main/client_secret
      tui:
        accounts: [{ id: local }]
    agents:
      main: { model: fake/chat }
    providers:
      deepseek: { protocol: openai-compatible }
    gateway:
      http: { bind: 127.0.0.1, port: 18790 }
    YAML
end

module Sebas
  describe "bindings 写命令 (M9.5 扩展)" do
    it "list 读 CURRENT bindings 段" do
      env = bw_env("list")
      result = env[:writer].list
      result.status.should eq(200)
      rows = (result.payload || raise "expected payload")["bindings"].as_a
      rows.size.should eq(1)
      rows[0]["channel"].as_s.should eq("email")
      rows[0]["account"].as_s.should eq("acc-a")
      rows[0]["agent"].as_s.should eq("main")
      FileUtils.rm_rf(env[:dir])
    end

    it "create 追加绑定并落盘（agent 未定义 400、重复 409）" do
      env = bw_env("create")
      writer = env[:writer]

      unknown_agent = writer.create(JSON.parse(%({"channel": "email", "account": "acc-a", "agent": "ghost"})))
      unknown_agent.status.should eq(400)

      result = writer.create(JSON.parse(%({"channel": "tui", "account": "local", "agent": "main"})))
      result.status.should eq(200)
      pw = result.payload || raise "expected payload"
      pw["applied"].as_bool.should be_true
      pw["total"].as_i64.should eq(2)
      ::Sebas::Platform::Config::CURRENT.get.bindings.size.should eq(2)
      File.read(env[:path]).should contain("channel: tui")

      duplicate = writer.create(JSON.parse(%({"channel": "email", "account": "acc-a", "agent": "main"})))
      duplicate.status.should eq(409)
      FileUtils.rm_rf(env[:dir])
    end

    it "create 未知渠道或账号按 400 拒绝" do
      env = bw_env("create-bad")
      writer = env[:writer]

      writer.create(JSON.parse(%({"channel": "pigeon", "agent": "main"}))).status.should eq(400)
      writer.create(JSON.parse(%({"channel": "email", "account": "nope", "agent": "main"}))).status.should eq(400)
      FileUtils.rm_rf(env[:dir])
    end

    it "remove 按三元组删第一条匹配，未命中 404" do
      env = bw_env("remove")
      writer = env[:writer]

      miss = writer.remove(JSON.parse(%({"channel": "tui", "account": "local", "agent": "main"})))
      miss.status.should eq(404)

      result = writer.remove(JSON.parse(%({"channel": "email", "account": "acc-a", "agent": "main"})))
      result.status.should eq(200)
      ::Sebas::Platform::Config::CURRENT.get.bindings.should be_empty
      FileUtils.rm_rf(env[:dir])
    end

    it "ensure_exact 支持 dingtalk 且 exact-peer 幂等；同账号不同 peer 不误伤（#890）" do
      env = bw_env("exact-peer", bw_dingtalk_yaml)
      writer = env[:writer]

      first = writer.ensure_exact("dingtalk", "main", "c2c:staff-1", "main")
      first.status.should eq(200)
      first.payload.try(&.["applied"].as_bool).should be_true
      again = writer.ensure_exact("dingtalk", "main", "c2c:staff-1", "main")
      again.status.should eq(200)
      again.payload.try(&.["applied"].as_bool).should be_false
      again.payload.try(&.["existing"].as_bool).should be_true
      ::Sebas::Platform::Config::CURRENT.get.bindings.size.should eq(1)

      group = writer.ensure_exact("dingtalk", "main", "group:group-1", "main")
      group.status.should eq(200)
      group.payload.try(&.["applied"].as_bool).should be_true
      ::Sebas::Platform::Config::CURRENT.get.bindings.size.should eq(2)
      %w[c2c:staff-1 group:group-1].each do |peer|
        ::Sebas::Platform::Config::CURRENT.get.bindings.any? { |b| b.peer == peer }.should be_true
      end
      File.read(env[:path]).should contain("c2c:staff-1")

      writer.ensure_exact("pigeon", "main", "c2c:staff-1", "main").status.should eq(400)
      writer.ensure_exact("dingtalk", "nope", "c2c:staff-1", "main").status.should eq(400)
      writer.ensure_exact("dingtalk", "main", "c2c:staff-1", "ghost").status.should eq(400)
      FileUtils.rm_rf(env[:dir])
    end
  end
end
