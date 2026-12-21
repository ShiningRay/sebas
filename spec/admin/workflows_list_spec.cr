require "spec"
require "file_utils"
require "digest/sha256"
require "../../src/platform/config/loader"
require "../../src/platform/store/store"
require "../../src/admin/service/commands"
require "../../src/orchestration/workflow_directory"

# workflows.list 只读视图（M9.2-WP1 #708，契约 orchestration-write-commands.md §3.2）。
#
# 这里守的是「装载与对账同一口径」：目录扫描的六种判定必须原样出现在
# directory.skipped.reason 里（词表一一对应），revision 必须是文件内容 sha256
# （update 的乐观锁基线），且 HTTP/IPC 共用的命令服务对读命令匿名放行。
module Sebas
  module WorkflowsListSpecSupport
    VALID = <<-HEREDOC # ameba:disable Style/MultilineStringLiteral
      id: ok-flow
      description: 有效工作流
      trigger:
        type: event
        source: email.work-account.message.received
      actions:
        - id: notify
          tool: message.send
          args: { channel: email, peer: "me@example.com", content: "ok" }
          idempotency_key: "notify:${trigger.event_id}"
      HEREDOC

    DISABLED = <<-HEREDOC # ameba:disable Style/MultilineStringLiteral
      id: disabled-flow
      enabled: false
      trigger:
        type: event
        source: email.work-account.message.received
      actions:
        - id: notify
          tool: message.send
          args: { channel: email, peer: "me@example.com", content: "off" }
          idempotency_key: "notify:${trigger.event_id}"
      HEREDOC

    INVALID_WEBHOOK = <<-HEREDOC # ameba:disable Style/MultilineStringLiteral
      id: webhook-flow
      trigger:
        type: webhook
        source: "email:work"
      actions:
        - id: notify
          tool: message.send
          args: { channel: email, peer: "me@example.com", content: "hook" }
          idempotency_key: "notify:${trigger.event_id}"
      HEREDOC

    DUP_A = <<-HEREDOC # ameba:disable Style/MultilineStringLiteral
      id: dup-flow
      trigger:
        type: event
        source: email.work-account.message.received
      actions:
        - id: notify
          tool: message.send
          args: { channel: email, peer: "me@example.com", content: "dup" }
          idempotency_key: "notify:${trigger.event_id}"
      HEREDOC

    DUP_B = DUP_A

    CONFIG_YAML = <<-HEREDOC # ameba:disable Style/MultilineStringLiteral
      agents:
        main:
          model: "test/model"
      HEREDOC

    class Fixture
      getter root : Path
      getter dir : Path
      getter store : Platform::Store::Store

      def initialize
        @root = Path[Dir.tempdir, "sebas-workflows-list-spec", Random::Secure.hex(6)]
        @dir = @root / "workflows"
        FileUtils.mkdir_p(@dir)
        File.write(@dir / "ok.yaml", VALID)
        File.write(@dir / "disabled.yaml", DISABLED)
        File.write(@dir / "bad.yaml", "id: [oops")
        File.write(@dir / "webhook.yaml", INVALID_WEBHOOK)
        File.write(@dir / "dup-a.yaml", DUP_A)
        File.write(@dir / "dup-b.yaml", DUP_B)
        # 目录冒充 .yaml：File.read 抛 IO::Error → unreadable（不存在的权限位
        # 在 Windows 上不可构造，用目录代替）
        Dir.mkdir(@dir / "dir.yaml")
        @store = Platform::Store::Store.new(@root / "sebas.db")
        config = Platform::Config::Loader.from_content(CONFIG_YAML, @root)
        Platform::Config::CURRENT.set(config)
      end

      def close : Nil
        @store.close
      end

      def commands : Admin::Service::Commands
        Admin::Service::Commands.new(@store, @root)
      end
    end
  end

  describe "workflows.list (M9.2-WP1 #708)" do
    # 夹具建库与配置加载会打日志；延到 before_all（spec 的 log_setup 之后）再构造。
    fixture = uninitialized WorkflowsListSpecSupport::Fixture
    before_all do
      fixture = WorkflowsListSpecSupport::Fixture.new
    end
    after_all do
      fixture.close
    end
    agent_ids = ["main"]

    it "目录扫描把六种判定与文件一一对应，revision 是内容 sha256" do
      entries = ::Sebas::Orchestration::WorkflowDirectory.scan(fixture.dir, agent_ids)
      by_file = entries.to_h { |entry| {entry.file, entry} }
      by_file["ok.yaml"].status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Loaded)
      by_file["disabled.yaml"].status.reason.should eq("disabled")
      by_file["bad.yaml"].status.reason.should eq("parse_error")
      by_file["webhook.yaml"].status.reason.should eq("invalid")
      by_file["dup-a.yaml"].status.reason.should eq("loaded")
      by_file["dup-b.yaml"].status.reason.should eq("duplicate_id")
      by_file["dir.yaml"].status.reason.should eq("unreadable")
      by_file["dir.yaml"].revision.should be_nil

      expected = Digest::SHA256.hexdigest(File.read(fixture.dir / "ok.yaml"))
      by_file["ok.yaml"].revision.should eq(expected)
      by_file["ok.yaml"].workflow.as(::Sebas::Orchestration::DSL::Workflow).id.should eq("ok-flow")
    end

    it "workflows.list 返回 workflows 与 directory 两段，skipped 带 reason 词表" do
      result = ::Sebas::Admin::Service::Workflows.list(fixture.root, agent_ids)
      result.ok?.should be_true
      payload = result.payload.as(Hash(String, JSON::Any))
      workflows = payload["workflows"].as_a
      workflows.map(&.["id"].as_s).sort!.should eq(["dup-flow", "ok-flow"])
      workflows.first["actions_count"].should eq(1)
      workflows.first["trigger"]["type"].should eq("event")

      directory = payload["directory"]
      directory["loaded"].as_a.map(&.as_s).sort!.should eq(["dup-flow", "ok-flow"])
      reasons = directory["skipped"].as_a.compact_map { |item| item["reason"]?.try(&.as_s) }.sort!
      reasons.should eq(["disabled", "duplicate_id", "invalid", "parse_error", "unreadable"])
    end

    it "registered_ids 只过滤 workflows[]，directory.loaded 始终是扫描真值" do
      result = ::Sebas::Admin::Service::Workflows.list(fixture.root, agent_ids, [] of String)
      payload = result.payload.as(Hash(String, JSON::Any))
      payload["workflows"].as_a.should be_empty
      payload["directory"]["loaded"].as_a.map(&.as_s).sort!.should eq(["dup-flow", "ok-flow"])
    end

    it "workflows.get 返回源文全文与内容 sha256 revision（编辑回填读命令）" do
      # get 与 writer 同约定按 <id>.yaml 定位（update/delete 同口径）；共享 Fixture
      # 是异名风格（ok.yaml ≠ id ok-flow），这里自建按 id 命名的夹具。
      root = Path[Dir.tempdir, "sebas-workflows-get-spec", Random::Secure.hex(6)]
      dir = root / "workflows"
      FileUtils.mkdir_p(dir)
      raw = "id: get-me\ntrigger:\n  type: cron\n  schedule: \"*/5 * * * *\"\nactions:\n  - id: a\n    tool: memory.save\n"
      File.write(dir / "get-me.yaml", raw)

      result = ::Sebas::Admin::Service::Workflows.get(root, "get-me")
      result.ok?.should be_true
      payload = result.payload.as(Hash(String, JSON::Any))
      payload["id"].as_s.should eq("get-me")
      payload["source"].as_s.should eq(raw)
      payload["revision"].as_s.should eq(Digest::SHA256.hexdigest(raw))
      FileUtils.rm_rf(root)
    end

    it "workflows.get 边界：缺 id 400、未知 id 404、不可读文件 500、白名单要 token" do
      missing = ::Sebas::Admin::Service::Workflows.get(fixture.root, "")
      missing.ok?.should be_false
      missing.status.should eq(400)

      unknown = ::Sebas::Admin::Service::Workflows.get(fixture.root, "no-such-flow")
      unknown.ok?.should be_false
      unknown.status.should eq(404)
      err = unknown.error
      err.should_not be_nil
      err.as(String).should contain("workflow not found")

      unreadable = ::Sebas::Admin::Service::Workflows.get(fixture.root, "dir")
      unreadable.ok?.should be_false
      unreadable.status.should eq(500)

      ::Sebas::Admin::Service::Commands.known?("workflows.get").should be_true
      ::Sebas::Admin::Service::Commands.auth_required?("workflows.get").should be_true
      # commands.call 路径：dir.yaml 的 workflow id 段是 "dir"（文件存在但不可读）
      # → 500，证明命令分发与 service 直调同口径（ok-flow 是异名文件，404 属预期）
      via_commands = fixture.commands.call("workflows.get", {"id" => JSON::Any.new("dir")})
      via_commands.should_not be_nil
      via_commands.as(::Sebas::Admin::Service::Result).status.should eq(500)
    end

    it "命令服务接线：workflows.list 可识别且非白名单读命令一律要 token" do
      ::Sebas::Admin::Service::Commands.known?("workflows.list").should be_true
      ::Sebas::Admin::Service::Commands.auth_required?("workflows.list").should be_true

      result = fixture.commands.call("workflows.list", {} of String => JSON::Any)
      result.should_not be_nil
      command_result = result.as(::Sebas::Admin::Service::Result)
      command_result.ok?.should be_true
      ids = command_result.payload.as(Hash(String, JSON::Any))["workflows"].as_a.map(&.["id"].as_s).sort!
      ids.should eq(["dup-flow", "ok-flow"])
    end

    it "目录不存在时给空态（不报错、不 501）" do
      empty_root = Path[Dir.tempdir, "sebas-workflows-empty", Random::Secure.hex(6)]
      FileUtils.mkdir_p(empty_root)
      result = ::Sebas::Admin::Service::Workflows.list(empty_root, agent_ids)
      result.ok?.should be_true
      empty_payload = result.payload.as(Hash(String, JSON::Any))
      empty_payload["workflows"].as_a.should be_empty
      empty_payload["directory"]["loaded"].as_a.should be_empty
    end
  end
end
