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
    account_ids = ->(_channel : String) { [] of String }

    it "目录扫描把六种判定与文件一一对应，revision 是内容 sha256" do
      entries = ::Sebas::Orchestration::WorkflowDirectory.scan(fixture.dir, agent_ids, account_ids)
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
      result = ::Sebas::Admin::Service::Workflows.list(fixture.root, agent_ids, account_ids)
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

    it "registered_ids 收敛 directory.loaded（M10.4-WP4 #907 §4.5）：空注册 → loaded 空、pending 全量" do
      result = ::Sebas::Admin::Service::Workflows.list(fixture.root, agent_ids, account_ids, [] of String)
      payload = result.payload.as(Hash(String, JSON::Any))
      payload["workflows"].as_a.should be_empty
      directory = payload["directory"]
      directory["loaded"].as_a.should be_empty
      pending = directory["pending"].as_a
      pending.map(&.["id"].as_s).sort!.should eq(["dup-flow", "ok-flow"])
      pending.first["file"].as_s.should_not be_empty
      pending.first["revision"].as_s.should_not be_empty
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
      result = ::Sebas::Admin::Service::Workflows.list(empty_root, agent_ids, account_ids)
      result.ok?.should be_true
      empty_payload = result.payload.as(Hash(String, JSON::Any))
      empty_payload["workflows"].as_a.should be_empty
      empty_payload["directory"]["loaded"].as_a.should be_empty
    end
  end
end

# M10.4-WP4 #907：directory 四段语义（契约 workflow-write-consistency.md §4.5）。
describe "workflows.list 四段语义（M10.4-WP4 #907）" do
  it "手写文件落盘后 pending 含它、loaded 不含；注册后转入 loaded" do
    root = Path[Dir.tempdir, "sebas-wp4-pending", Random::Secure.hex(6)]
    dir = root / "workflows"
    FileUtils.mkdir_p(dir)
    File.write(dir / "engine-flow.yaml", <<-ENGINE
      id: engine-flow
      trigger:
        type: cron
        schedule: "*/5 * * * *"
      actions:
        - id: a
          tool: memory.save
      ENGINE
    )
    before = ::Sebas::Admin::Service::Workflows.list(root, ["main"], ->(_c : String) { [] of String }, ["engine-flow"])
    before_payload = before.payload.as(Hash(String, JSON::Any))
    before_payload["directory"]["loaded"].as_a.map(&.as_s).should eq(["engine-flow"])
    before_payload["directory"]["pending"].as_a.should be_empty
    hand_raw = <<-HAND
      id: hand-flow
      trigger:
        type: cron
        schedule: "*/5 * * * *"
      actions:
        - id: a
          tool: memory.save
      HAND
    File.write(dir / "zz-hand.yaml", hand_raw)
    after = ::Sebas::Admin::Service::Workflows.list(root, ["main"], ->(_c : String) { [] of String }, ["engine-flow"])
    after_payload = after.payload.as(Hash(String, JSON::Any))
    after_payload["directory"]["loaded"].as_a.map(&.as_s).should eq(["engine-flow"])
    pending = after_payload["directory"]["pending"].as_a
    pending.map(&.["id"].as_s).should eq(["hand-flow"])
    pending.first["file"].as_s.should eq("zz-hand.yaml")
    pending.first["revision"].as_s.should eq(Digest::SHA256.hexdigest(hand_raw))
    settled = ::Sebas::Admin::Service::Workflows.list(root, ["main"], ->(_c : String) { [] of String }, ["engine-flow", "hand-flow"])
    settled_payload = settled.payload.as(Hash(String, JSON::Any))
    settled_payload["directory"]["loaded"].as_a.map(&.as_s).sort!.should eq(["engine-flow", "hand-flow"])
    settled_payload["directory"]["pending"].as_a.should be_empty
    FileUtils.rm_rf(root)
  end

  it "手写把已注册工作流的文件改坏后 retained 含它（file/id/reason）" do
    root = Path[Dir.tempdir, "sebas-wp4-retained", Random::Secure.hex(6)]
    dir = root / "workflows"
    FileUtils.mkdir_p(dir)
    good = <<-GOOD
      id: broke-flow
      trigger:
        type: cron
        schedule: "*/5 * * * *"
      actions:
        - id: a
          tool: memory.save
      GOOD
    File.write(dir / "broken.yaml", good)
    intact = ::Sebas::Admin::Service::Workflows.list(root, ["main"], ->(_c : String) { [] of String }, ["broke-flow"])
    intact.payload.as(Hash(String, JSON::Any))["directory"]["retained"].as_a.should be_empty
    # 手写改坏（enabled: false，id 可识别）：引擎仍注册，条目 Disabled 不再 Loaded
    # → retained。解析坏到 id 丢失的文件只能进 skipped（无 id 可关联）。
    File.write(dir / "broken.yaml", good.sub("trigger:", "enabled: false\ntrigger:"))
    damaged = ::Sebas::Admin::Service::Workflows.list(root, ["main"], ->(_c : String) { [] of String }, ["broke-flow"])
    retained = damaged.payload.as(Hash(String, JSON::Any))["directory"]["retained"].as_a
    retained.map(&.["id"].as_s).should eq(["broke-flow"])
    retained.first["file"].as_s.should eq("broken.yaml")
    retained.first["reason"].as_s.should eq("disabled")
    # 文件被删（注册残留）也进 retained，reason 照实
    File.delete(dir / "broken.yaml")
    gone = ::Sebas::Admin::Service::Workflows.list(root, ["main"], ->(_c : String) { [] of String }, ["broke-flow"])
    gone_retained = gone.payload.as(Hash(String, JSON::Any))["directory"]["retained"].as_a
    gone_retained.map(&.["id"].as_s).should eq(["broke-flow"])
    gone_retained.first["file"].as_s.should be_empty
    gone_retained.first["reason"].as_s.should eq("file not present in directory")
    FileUtils.rm_rf(root)
  end

  it "registered_ids 未注入时自洽：loaded=全部 Loaded，pending/retained 空" do
    root = Path[Dir.tempdir, "sebas-wp4-selfset", Random::Secure.hex(6)]
    dir = root / "workflows"
    FileUtils.mkdir_p(dir)
    File.write(dir / "ok.yaml", <<-OKF
      id: self-flow
      trigger:
        type: cron
        schedule: "*/5 * * * *"
      actions:
        - id: a
          tool: memory.save
      OKF
    )
    File.write(dir / "bad.yaml", "id: [oops")
    File.write(dir / "dis.yaml", <<-DISF
      id: dis-flow
      enabled: false
      trigger:
        type: cron
        schedule: "*/5 * * * *"
      actions:
        - id: a
          tool: memory.save
      DISF
    )
    result = ::Sebas::Admin::Service::Workflows.list(root, ["main"], ->(_c : String) { [] of String })
    payload = result.payload.as(Hash(String, JSON::Any))
    payload["directory"]["loaded"].as_a.map(&.as_s).should eq(["self-flow"])
    payload["directory"]["pending"].as_a.should be_empty
    payload["directory"]["retained"].as_a.should be_empty
    skipped = payload["directory"]["skipped"].as_a.compact_map { |item| item["reason"]?.try(&.as_s) }.sort!
    skipped.should eq(["disabled", "parse_error"])
    FileUtils.rm_rf(root)
  end
end
