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
  account_ids = ->(channel : String) { channel == "email" ? ["test-acc"] : [] of String }
  reloader = ::Sebas::Orchestration::WorkflowReloader.new(engine, triggers, workflows, agent_ids, account_ids)
  writer = ::Sebas::Admin::Service::WorkflowWriter.new(
    store, workflows, -> { reloader.reload }, ->(id : String) { reloader.registered?(id) }, agent_ids,
    account_ids
  )
  {dir: dir, workflows: workflows, store: store, engine: engine, triggers: triggers,
   reloader: reloader, writer: writer, account_ids: account_ids}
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
        ->(_channel : String) { [] of String },
        ->(task_id : String, event : String, payload : String) { env[:store].ledger_append(task_id, event, payload) }
      )
      result = failing.create(wf_yaml("wf-fail"))
      result.status.should eq(500)
      result.error.to_s.should contain("reload failed")
      # M10.4-WP2 #905（契约 §4.2）：create 落失败行删除本次写入的新文件
      # （此前不存在、从未注册，删除即恢复原状）；「不回滚保留文件」仅 update/enable。
      File.exists?(env[:workflows] / "wf-fail.yaml").should be_false
      events = env[:store].ledger_replay("workflow:wf-fail").map(&.kind)
      events.should contain("workflow.reload_failed")
    end
  end
end

describe "workflow classify 单一真源（M10.4-WP1 #904）" do
  it "classify 对 webhook source 含冒号判 Invalid（F1：写盘前拦截）" do
    source = wf_yaml("colon-wf", trigger_type: "webhook", source: "has:colon")
    entry = ::Sebas::Orchestration::WorkflowDirectory.classify(
      source, "colon-wf.yaml", ["main"], ->(_c : String) { [] of String })
    entry.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Invalid)
  end

  it "classify 判定序：Loaded/Disabled/Invalid 各归其位" do
    ok = ::Sebas::Orchestration::WorkflowDirectory.classify(
      wf_yaml("a-ok"), "a-ok.yaml", ["main"], ->(_c : String) { [] of String })
    ok.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Loaded)
    dis = ::Sebas::Orchestration::WorkflowDirectory.classify(
      wf_yaml("b-dis", enabled: false), "b-dis.yaml", ["main"], ->(_c : String) { [] of String }
    )
    dis.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Disabled)
  end

  it "scan 输出与 classify 一致（含跨文件 DuplicateId）" do
    env = wf_write_env
    dir = env[:workflows]
    File.write(dir / "a-ok.yaml", wf_yaml("scan-ok"))
    File.write(dir / "b-dup.yaml", wf_yaml("scan-ok"))
    entries = ::Sebas::Orchestration::WorkflowDirectory.scan(
      dir, ["main"], ->(_c : String) { [] of String })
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

def env_with_reload_ledger(env, &reload_hook)
  events = [] of {String, String, String}
  writer = ::Sebas::Admin::Service::WorkflowWriter.new(
    env[:store], env[:workflows],
    -> { reload_hook.call; env[:reloader].reload },
    ->(id : String) { env[:reloader].registered?(id) },
    -> { ["main"] },
    ->(_channel : String) { [] of String },
    ->(key : String, event : String, payload : String) { events << {key, event, payload}; nil },
  )
  {writer: writer, events: events}
end

# M10.4-WP2 #905：写前查重与写后对账（契约 workflow-write-consistency.md §4.2）。
# 竞态用注入 reload 闭包模拟：reload 前改写目录，复现「写盘与重载之间」的窗口。
describe "workflow 写前查重与写后对账（M10.4-WP2 #905）" do
  it "F5a：异名同 id 手写文件排序在前，create 409 带 file，手写文件与注册不动" do
    env = wf_write_env
    File.write(env[:workflows] / "aa-hand.yaml", wf_yaml("f5-wf"))
    writer = ::Sebas::Admin::Service::WorkflowWriter.new(
      env[:store], env[:workflows], -> { env[:reloader].reload },
      ->(id : String) { env[:reloader].registered?(id) }, -> { ["main"] },
      ->(_channel : String) { [] of String })
    result = writer.create(wf_yaml("f5-wf"))
    result.status.should eq(409)
    (result.payload || raise "no payload")["file"].as_s.should eq("aa-hand.yaml")
    File.exists?(env[:workflows] / "aa-hand.yaml").should be_true
    File.exists?(env[:workflows] / "f5-wf.yaml").should be_false
    env[:reloader].registered?("f5-wf").should be_false
  end

  it "F5b：异名同 id 手写文件排序在后，create 仍 409（不写盘）" do
    env = wf_write_env
    File.write(env[:workflows] / "zz-hand.yaml", wf_yaml("f5-wf"))
    writer = ::Sebas::Admin::Service::WorkflowWriter.new(
      env[:store], env[:workflows], -> { env[:reloader].reload },
      ->(id : String) { env[:reloader].registered?(id) }, -> { ["main"] },
      ->(_channel : String) { [] of String })
    result = writer.create(wf_yaml("f5-wf"))
    result.status.should eq(409)
    (result.payload || raise "no payload")["file"].as_s.should eq("zz-hand.yaml")
    File.exists?(env[:workflows] / "f5-wf.yaml").should be_false
  end

  it "create 竞态落 DuplicateId 回 409 带 conflicts_with，新文件已删除" do
    env = wf_write_env
    pair = env_with_reload_ledger(env) do
      File.write(env[:workflows] / "aa-race.yaml", wf_yaml("race-wf"))
    end
    result = pair[:writer].create(wf_yaml("race-wf"))
    result.status.should eq(409)
    (result.payload || raise "no payload")["conflicts_with"].as_s.should eq("aa-race.yaml")
    File.exists?(env[:workflows] / "race-wf.yaml").should be_false
    pair[:events].map(&.[1]).should contain("workflow.not_loaded")
    File.exists?(env[:workflows] / "aa-race.yaml").should be_true
  end

  it "update 对账不符（revision 被竞态改写）回 500，文件保留，ledger 有 not_loaded" do
    env = wf_write_env
    env[:writer].create(wf_yaml("upd-wf")).status.should eq(201)
    pair = env_with_reload_ledger(env) do
      File.write(env[:workflows] / "upd-wf.yaml",
        wf_yaml("upd-wf").sub("description: spec", "description: race-touched"))
    end
    result = pair[:writer].update("upd-wf", wf_yaml("upd-wf"), nil)
    result.status.should eq(500)
    File.exists?(env[:workflows] / "upd-wf.yaml").should be_true
    event = pair[:events].find { |e| e[1] == "workflow.not_loaded" }
    raise "no not_loaded event" unless event
    payload = JSON.parse(event[2])
    payload["workflow_id"].as_s.should eq("upd-wf")
    payload["event"].as_s.should eq("workflow.updated")
    payload["file"].as_s.should eq("upd-wf.yaml")
    payload["reason"].as_s.should contain("revision_mismatch=true")
  end

  it "enable 对账不符回 500，文件保留，ledger 有 not_loaded" do
    env = wf_write_env
    env[:writer].create(wf_yaml("en-wf")).status.should eq(201)
    pair = env_with_reload_ledger(env) do
      File.delete(env[:workflows] / "en-wf.yaml")
    end
    result = pair[:writer].enable("en-wf", true)
    result.status.should eq(500)
    event = pair[:events].find { |e| e[1] == "workflow.not_loaded" }
    raise "no not_loaded event" unless event
    payload = JSON.parse(event[2])
    payload["event"].as_s.should eq("workflow.enabled")
    payload["reason"].as_s.should contain("absent from directory scan")
  end

  it "create 禁用工作流是合法终态：201、落盘、未注册（Disabled 且未注册 = 成功）" do
    env = wf_write_env
    result = env[:writer].create(wf_yaml("dis-create", enabled: false))
    result.status.should eq(201)
    File.exists?(env[:workflows] / "dis-create.yaml").should be_true
    env[:reloader].registered?("dis-create").should be_false
  end
end

# M10.4-WP3 #906：删除前置与按 id 定位（契约 workflow-write-consistency.md §4.3/§4.4）。
describe "workflow 删除前置与 file_for 定位（M10.4-WP3 #906）" do
  it "create enabled:false 回 201，随后 delete 回 200（禁用文件删得掉，F4）" do
    env = wf_write_env
    env[:writer].create(wf_yaml("dis-del", enabled: false)).status.should eq(201)
    env[:reloader].registered?("dis-del").should be_false
    result = env[:writer].delete("dis-del")
    result.status.should eq(200)
    File.exists?(env[:workflows] / "dis-del.yaml").should be_false
  end

  it "disable 后 delete 回 200，ledger was_loaded=false；已装载删除 was_loaded=true" do
    env = wf_write_env
    writer = ::Sebas::Admin::Service::WorkflowWriter.new(
      env[:store], env[:workflows], -> { env[:reloader].reload },
      ->(id : String) { env[:reloader].registered?(id) }, -> { ["main"] },
      ->(_channel : String) { [] of String },
      ->(key : String, event : String, payload : String) { env[:store].ledger_append(key, event, payload); nil })
    writer.create(wf_yaml("wl-wf")).status.should eq(201)
    writer.delete("wl-wf").status.should eq(200)
    writer.create(wf_yaml("wl-wf2")).status.should eq(201)
    writer.enable("wl-wf2", false).status.should eq(200)
    writer.delete("wl-wf2").status.should eq(200)
    payload_deleted = env[:store].ledger_replay("workflow:wl-wf").map(&.kind)
    payload_deleted.should contain("workflow.deleted")
    row = env[:store].ledger_replay("workflow:wl-wf2").reverse_each.find { |e| e.kind == "workflow.deleted" }
    raise "no deleted event for wl-wf2" unless row
    JSON.parse(row.payload)["was_loaded"].as_bool.should be_false
    row_first = env[:store].ledger_replay("workflow:wl-wf").reverse_each.find { |e| e.kind == "workflow.deleted" }
    raise "no deleted event for wl-wf" unless row_first
    JSON.parse(row_first.payload)["was_loaded"].as_bool.should be_true
  end

  it "手写异名文件（zz-hand.yaml，id handmade）：enable/update/delete 均 200 且作用于该文件" do
    env = wf_write_env
    File.write(env[:workflows] / "zz-hand.yaml", wf_yaml("handmade", enabled: false))
    result = env[:writer].enable("handmade", true)
    result.status.should eq(200)
    (result.payload || raise("no payload"))["workflow"]["file"].as_s.should eq("zz-hand.yaml")
    env[:reloader].registered?("handmade").should be_true
    raw = File.read(env[:workflows] / "zz-hand.yaml")
    raw.should contain("enabled: true")

    updated = env[:writer].update("handmade", wf_yaml("handmade").sub("description: spec", "description: handmade-v2"), nil)
    updated.status.should eq(200)
    File.read(env[:workflows] / "zz-hand.yaml").should contain("handmade-v2")
    File.exists?(env[:workflows] / "handmade.yaml").should be_false

    deleted = env[:writer].delete("handmade")
    deleted.status.should eq(200)
    File.exists?(env[:workflows] / "zz-hand.yaml").should be_false
    env[:reloader].registered?("handmade").should be_false
  end

  it "删除不存在的 id 回 404（file_for 无命中回退 <id>.yaml 也不存在）" do
    env = wf_write_env
    env[:writer].delete("no-such").status.should eq(404)
  end

  it "异名文件有在途 run 时删除回 409 带 run_ids，文件保留" do
    env = wf_write_env
    File.write(env[:workflows] / "zz-run.yaml", wf_yaml("run-hand"))
    env[:store].create_task("run:run-hand:evt-1", "run")
    result = env[:writer].delete("run-hand")
    result.status.should eq(409)
    (result.payload || raise("no payload"))["run_ids"].as_a.map(&.as_s).should contain("run:run-hand:evt-1")
    File.exists?(env[:workflows] / "zz-run.yaml").should be_true
  end
end

# M11.7-WP1 #993：compaction 块经 workflows.create / workflows.update 与热更新
# 同口径生效（契约 compaction-run-terminal-seal.md §4.6）。
describe "workflow.compaction 写命令同口径（M11.7-WP1 #993）" do
  it "create 拒绝未知 compaction 键且不落盘" do
    env = wf_write_env
    bad = wf_yaml("cmp-bad") + "\ncompaction:\n  seal_on_run_end: true\n  unknown_key: 1\n"
    result = env[:writer].create(bad)
    result.status.should eq(400)
    result.error.to_s.should contain("workflow.cmp-bad.compaction.unknown_key")
    File.exists?(env[:workflows] / "cmp-bad.yaml").should be_false
  end

  it "update 拒绝非法 compaction 类型并保留原文件" do
    env = wf_write_env
    env[:writer].create(wf_yaml("cmp-upd")).status.should eq(201)
    before = wf_revision(env[:dir], "cmp-upd")
    bad = wf_yaml("cmp-upd") + "\ncompaction:\n  seal_on_run_end: nope\n"
    result = env[:writer].update("cmp-upd", bad, before)
    result.status.should eq(400)
    result.error.to_s.should contain("workflow.cmp-upd.compaction.seal_on_run_end")
    wf_revision(env[:dir], "cmp-upd").should eq(before)
  end

  it "create/update 接受合法 compaction 块；enabled:false 不校验 compaction 键闭集" do
    env = wf_write_env
    ok = wf_yaml("cmp-ok") + "\ncompaction:\n  seal_on_run_end: false\n"
    env[:writer].create(ok).status.should eq(201)
    env[:engine].workflows["cmp-ok"].compaction.try(&.seal_on_run_end).should be_false
    before = wf_revision(env[:dir], "cmp-ok")
    updated = wf_yaml("cmp-ok").sub("description: spec", "description: cmp-v2") +
              "\ncompaction:\n  seal_on_run_end: true\n"
    env[:writer].update("cmp-ok", updated, before).status.should eq(200)
    env[:engine].workflows["cmp-ok"].compaction.try(&.seal_on_run_end).should be_true

    disabled = wf_yaml("cmp-dis", enabled: false) + "\ncompaction:\n  unknown_key: 1\n"
    env[:writer].create(disabled).status.should eq(201)
    env[:reloader].registered?("cmp-dis").should be_false
  end
end

# M11.4-WP1 #964：report 块经 workflows.create / workflows.update 与热更新同口径
# 被拒（契约 workflow-report-channel.md §4.5、§6 E10）。
describe "workflow.report 写命令与热更新同口径（M11.4-WP1 #964）" do
  it "create 拒绝非法 report（未知账号）且不落盘，错误定位到字段" do
    env = wf_write_env
    bad = wf_yaml("rep-bad") + "\nreport:\n  channel: email\n  account: ghost\n  peer: p\n  template: t\n"
    result = env[:writer].create(bad)
    result.status.should eq(400)
    result.error.to_s.should contain("workflow.rep-bad.report.account")
    File.exists?(env[:workflows] / "rep-bad.yaml").should be_false
    env[:engine].workflows.has_key?("rep-bad").should be_false
  end

  it "create 拒绝解析期非法 report（未知键 / 非闭集 on）并定位到字段" do
    env = wf_write_env
    unknown_key = wf_yaml("rep-unknown") + "\nreport:\n  channel: email\n  extra: 1\n"
    result = env[:writer].create(unknown_key)
    result.status.should eq(400)
    result.error.to_s.should contain("workflow.rep-unknown.report.extra: unknown key")
    File.exists?(env[:workflows] / "rep-unknown.yaml").should be_false

    bad_on = wf_yaml("rep-on") + "\nreport:\n  on: [cancelled]\n  channel: email\n  account: test-acc\n  peer: p\n  template: t\n"
    result = env[:writer].create(bad_on)
    result.status.should eq(400)
    result.error.to_s.should contain("workflow.rep-on.report.on")
    File.exists?(env[:workflows] / "rep-on.yaml").should be_false
  end

  it "update 拒绝非法 report 并保留原文件" do
    env = wf_write_env
    env[:writer].create(wf_yaml("rep-upd")).status.should eq(201)
    before = wf_revision(env[:dir], "rep-upd")
    bad = wf_yaml("rep-upd") + "\nreport:\n  channel: email\n  account: ghost\n  peer: p\n  template: t\n"
    result = env[:writer].update("rep-upd", bad, before)
    result.status.should eq(400)
    result.error.to_s.should contain("workflow.rep-upd.report.account")
    wf_revision(env[:dir], "rep-upd").should eq(before)
  end

  it "create/update 接受合法 report 块并写入 Workflow#report" do
    env = wf_write_env
    good = wf_yaml("rep-ok") + "\nreport:\n  on: [done, failed]\n  channel: email\n  account: test-acc\n  peer: \"you@example.com\"\n  template: \"hi\"\n"
    env[:writer].create(good).status.should eq(201)
    report = env[:engine].workflows["rep-ok"].report.should_not be_nil
    report.on.should eq(["done", "failed"])
    report.channel.should eq("email")
    report.account.should eq("test-acc")
    before = wf_revision(env[:dir], "rep-ok")
    updated = wf_yaml("rep-ok").sub("description: spec", "description: spec-v2") +
              "\nreport:\n  channel: email\n  account: test-acc\n  peer: \"you@example.com\"\n  template: \"v2\"\n"
    env[:writer].update("rep-ok", updated, before).status.should eq(200)
    updated_report = env[:engine].workflows["rep-ok"].report.should_not be_nil
    updated_report.template.should eq("v2")
  end

  it "enabled: false 的 workflow 不校验 report：create 201 且不注册" do
    env = wf_write_env
    disabled = wf_yaml("rep-dis", enabled: false) +
               "\nreport:\n  channel: email\n  account: ghost\n  peer: \"\"\n  template: \"\"\n"
    env[:writer].create(disabled).status.should eq(201)
    env[:reloader].registered?("rep-dis").should be_false
  end

  it "热更新同路径拒绝：非法 report 不注册新 workflow，已注册者保留旧注册" do
    env = wf_write_env
    good = wf_yaml("rep-reload") + "\nreport:\n  channel: email\n  account: test-acc\n  peer: p\n  template: t\n"
    File.write(env[:workflows] / "rep-reload.yaml", good)
    first = env[:reloader].reload
    first.failed.should be_empty
    env[:engine].workflows.has_key?("rep-reload").should be_true

    bad = wf_yaml("rep-reload") + "\nreport:\n  channel: email\n  account: ghost\n  peer: p\n  template: t\n"
    File.write(env[:workflows] / "rep-reload.yaml", bad)
    second = env[:reloader].reload
    second.skipped.should contain("rep-reload")
    env[:engine].workflows.has_key?("rep-reload").should be_true
    retained_report = env[:engine].workflows["rep-reload"].report.should_not be_nil
    retained_report.account.should eq("test-acc")

    File.write(env[:workflows] / "rep-new-bad.yaml",
      wf_yaml("rep-new-bad") + "\nreport:\n  channel: email\n  account: ghost\n  peer: p\n  template: t\n")
    third = env[:reloader].reload
    third.skipped.should contain("rep-new-bad")
    env[:engine].workflows.has_key?("rep-new-bad").should be_false
  end
end
