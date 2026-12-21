require "spec"
require "file_utils"
require "digest/sha256"
require "../../src/sebas"

def wf_write_env
  dir = Path[Dir.tempdir, "sebas-wf-write", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  workflows = dir / "workflows"
  Dir.mkdir_p(workflows)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  executor = ::Sebas::Tools::Executor.new(::Sebas::Tools::Registry.new, ::Sebas::Channels::Registry.new)
  engine = ::Sebas::Orchestration::Engine.new(store, executor)
  triggers = ::Sebas::Orchestration::TriggerManager.new(engine, ::Sebas::Platform::Bus::Bus.new(16))
  agent_ids = -> { ["main"] }
  reloader = ::Sebas::Orchestration::WorkflowReloader.new(engine, triggers, workflows, agent_ids)
  writer = ::Sebas::Admin::Service::WorkflowWriter.new(
    store, workflows, -> { reloader.reload }, ->(id : String) { reloader.registered?(id) }, agent_ids
  )
  {dir: dir, workflows: workflows, store: store, engine: engine, triggers: triggers,
   reloader: reloader, writer: writer}
end

def wf_yaml(id : String, trigger_type : String = "cron", source : String = "*/5 * * * *",
            enabled : Bool = true) : String
  <<-YAML
    id: #{id}
    description: spec
    enabled: #{enabled}
    trigger:
      type: #{trigger_type}
      #{trigger_type == "cron" ? "schedule" : "source"}: "#{source}"
    actions:
      - id: a1
        tool: message.send
        args:
          channel: tui
          content: "hi"
        idempotency_key: "a1:${trigger.event_id}"
    YAML
end

def wf_revision(dir : Path, id : String) : String
  Digest::SHA256.hexdigest(File.read(dir / "workflows" / "#{id}.yaml"))
end

module Sebas
  describe "workflow 写命令与热重载 (M9.2-WP2 #709)" do
    it "create 落盘、注册并启用 cron 行" do
      env = wf_write_env
      result = env[:writer].create(wf_yaml("wf-a"))
      result.status.should eq(201)
      File.exists?(env[:workflows] / "wf-a.yaml").should be_true
      env[:engine].workflows.has_key?("wf-a").should be_true
      env[:store].wake_schedules(enabled_only: true).map(&.id).should contain("sched:cron:wf-a")
    end

    it "非法内容返回 invalid 且不落盘" do
      env = wf_write_env
      bad = "id: bad-wf\ntrigger:\n  type: cron\n  schedule: \"not a cron\"\nactions: []\n"
      result = env[:writer].create(bad)
      result.status.should eq(400)
      result.error.to_s.should contain("cron schedule")
      File.exists?(env[:workflows] / "bad-wf.yaml").should be_false
      env[:engine].workflows.has_key?("bad-wf").should be_false
    end

    it "create 重名返回 conflict" do
      env = wf_write_env
      env[:writer].create(wf_yaml("wf-dup")).status.should eq(201)
      env[:writer].create(wf_yaml("wf-dup")).status.should eq(409)
    end

    it "update 的 if_revision 不匹配返回 conflict，匹配则替换" do
      env = wf_write_env
      env[:writer].create(wf_yaml("wf-u")).status.should eq(201)
      before = wf_revision(env[:dir], "wf-u")
      env[:writer].update("wf-u", wf_yaml("wf-u"), "deadbeef").status.should eq(409)
      updated = env[:writer].update("wf-u", wf_yaml("wf-u").sub("description: spec", "description: spec-v2"), before)
      updated.status.should eq(200)
      wf_revision(env[:dir], "wf-u").should_not eq(before)
    end

    it "update 源内 id 与入参不一致返回 invalid" do
      env = wf_write_env
      env[:writer].create(wf_yaml("wf-id")).status.should eq(201)
      env[:writer].update("wf-id", wf_yaml("other-id"), nil).status.should eq(400)
    end

    it "delete 遇到在途 run 返回 conflict 并列出 run id" do
      env = wf_write_env
      env[:writer].create(wf_yaml("wf-del")).status.should eq(201)
      env[:store].create_task("run:wf-del:evt-1", "run")
      conflict = env[:writer].delete("wf-del")
      conflict.status.should eq(409)
      (conflict.payload || raise "no payload")["run_ids"].as_a.map(&.as_s).should contain("run:wf-del:evt-1")
      File.exists?(env[:workflows] / "wf-del.yaml").should be_true

      env[:store].stop_task("run:wf-del:evt-1")
      env[:writer].delete("wf-del").status.should eq(200)
      File.exists?(env[:workflows] / "wf-del.yaml").should be_false
      env[:engine].workflows.has_key?("wf-del").should be_false
      env[:store].wake_schedules(enabled_only: true).map(&.id).should_not contain("sched:cron:wf-del")
    end

    it "webhook 名在删除后即时失效" do
      env = wf_write_env
      env[:writer].create(wf_yaml("wf-hook", "webhook", "hook-a")).status.should eq(201)
      env[:triggers].webhook?("hook-a").should be_true
      env[:writer].delete("wf-hook").status.should eq(200)
      env[:triggers].webhook?("hook-a").should be_false
    end

    it "enable false 注销并停用 cron 行，enable true 恢复" do
      env = wf_write_env
      env[:writer].create(wf_yaml("wf-en")).status.should eq(201)
      env[:writer].enable("wf-en", false).status.should eq(200)
      env[:engine].workflows.has_key?("wf-en").should be_false
      env[:store].wake_schedules(enabled_only: true).map(&.id).should_not contain("sched:cron:wf-en")

      env[:writer].enable("wf-en", true).status.should eq(200)
      env[:engine].workflows.has_key?("wf-en").should be_true
      env[:store].wake_schedules(enabled_only: true).map(&.id).should contain("sched:cron:wf-en")
    end

    it "解析失败的文件保留旧注册而非注销" do
      env = wf_write_env
      env[:writer].create(wf_yaml("wf-keep")).status.should eq(201)
      File.write(env[:workflows] / "wf-keep.yaml", "id: wf-keep\ntrigger: [oops\n")
      report = env[:reloader].reload
      report.failed.should be_empty
      report.skipped.should_not be_empty
      env[:engine].workflows.has_key?("wf-keep").should be_true
    end

    it "重载失败回执 internal、不回滚文件并记 workflow.reload_failed" do
      env = wf_write_env
      failing = ::Sebas::Admin::Service::WorkflowWriter.new(
        env[:store], env[:workflows],
        -> { ::Sebas::Orchestration::WorkflowReloader::Report.new([] of String, [] of String, [] of String, [] of String, ["boom"]) },
        ->(_id : String) { false },
        -> { ["main"] },
        ->(task_id : String, event : String, payload : String) { env[:store].ledger_append(task_id, event, payload) }
      )
      result = failing.create(wf_yaml("wf-fail"))
      result.status.should eq(500)
      result.error.to_s.should contain("reload failed")
      File.exists?(env[:workflows] / "wf-fail.yaml").should be_true
      events = env[:store].ledger_replay("workflow:wf-fail").map(&.kind)
      events.should contain("workflow.reload_failed")
    end
  end
end

describe "workflow classify 单一真源（M10.4-WP1 #904）" do
  it "classify 对 webhook source 含冒号判 Invalid（F1：写盘前拦截）" do
    source = wf_yaml("colon-wf", trigger_type: "webhook", source: "has:colon")
    entry = ::Sebas::Orchestration::WorkflowDirectory.classify(source, "colon-wf.yaml", ["main"])
    entry.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Invalid)
  end

  it "classify 判定序：Loaded/Disabled/Invalid 各归其位" do
    ok = ::Sebas::Orchestration::WorkflowDirectory.classify(wf_yaml("a-ok"), "a-ok.yaml", ["main"])
    ok.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Loaded)
    dis = ::Sebas::Orchestration::WorkflowDirectory.classify(
      wf_yaml("b-dis", enabled: false), "b-dis.yaml", ["main"]
    )
    dis.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Disabled)
  end

  it "scan 输出与 classify 一致（含跨文件 DuplicateId）" do
    env = wf_write_env
    dir = env[:workflows]
    File.write(dir / "a-ok.yaml", wf_yaml("scan-ok"))
    File.write(dir / "b-dup.yaml", wf_yaml("scan-ok"))
    entries = ::Sebas::Orchestration::WorkflowDirectory.scan(dir, ["main"])
    entries.size.should eq(2)
    entries.first.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Loaded)
    entries.last.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::DuplicateId)
  end

  it "writer.create 拒绝含冒号 source（parse_source → classify 同一真源）" do
    env = wf_write_env
    source = wf_yaml("colon-create", trigger_type: "webhook", source: "has:colon")
    result = env[:writer].create(source)
    result.status.should eq(400)
    result.ok?.should be_false
    File.exists?(env[:workflows] / "colon-create.yaml").should be_false
  end

  it "F2：update 已装载工作流为含冒号 source 回 400，旧文件与旧 hook 注册保留" do
    env = wf_write_env
    env[:writer].create(wf_yaml("f2-wf", "webhook", "hook-f2")).status.should eq(201)
    env[:triggers].webhook?("hook-f2").should be_true
    before = File.read(env[:workflows] / "f2-wf.yaml")
    result = env[:writer].update("f2-wf", wf_yaml("f2-wf", "webhook", "bad:colon"), nil)
    result.status.should eq(400)
    File.read(env[:workflows] / "f2-wf.yaml").should eq(before)
    env[:triggers].webhook?("hook-f2").should be_true
  end

  it "F3：对目录里的非法文件 enable 回 400，文件不动" do
    env = wf_write_env
    bad = wf_yaml("f3-wf", "webhook", "bad:colon")
    File.write(env[:workflows] / "f3-wf.yaml", bad)
    result = env[:writer].enable("f3-wf", true)
    result.status.should eq(400)
    File.read(env[:workflows] / "f3-wf.yaml").should eq(bad)
  end

  it "F7：裸 on 作 source 回 400，文案提示加引号" do
    env = wf_write_env
    source = wf_yaml("f7-wf", "webhook", "on").sub(%(source: "on"), "source: on")
    result = env[:writer].create(source)
    result.status.should eq(400)
    result.error.to_s.should contain("quote YAML literals")
    File.exists?(env[:workflows] / "f7-wf.yaml").should be_false
  end
end
