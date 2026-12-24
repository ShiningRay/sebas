require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# workflows.run 手动立即运行（web 工作流页「立即运行」按钮后端）。
#
# 守的是三条语义：① 引擎注册表单点启动（Engine#start），ctx_session 沿
# workflow.agent 派生；② event_id 口径与 webhook 同型——缺省一次性
# manual:<id>:<hex>（一次调用一次新 run），显式传时经 intent 幂等去重；
# ③ 未注册两态分流：目录无 <id>.yaml 404，文件在未装载 409（reason 与
# workflows.list directory.skipped 同词表）。账本 run.manual_started 审计。
module Sebas
  RUN_SPEC_WF = <<-YAML # ameba:disable Style/MultilineStringLiteral
    id: run-me
    description: 手动运行夹具
    trigger:
      type: cron
      schedule: "*/5 * * * *"
    actions:
      - id: notify
        tool: message.send
        args: { channel: email, account: test-acc, peer: "peer@example.com", content: "manual" }
        idempotency_key: "notify:${trigger.event_id}"
    YAML

  RUN_SPEC_DISABLED = <<-YAML # ameba:disable Style/MultilineStringLiteral
    id: disabled-flow
    enabled: false
    trigger:
      type: cron
      schedule: "*/5 * * * *"
    actions:
      - id: notify
        tool: message.send
        args: { channel: email, account: test-acc, peer: "peer@example.com", content: "off" }
        idempotency_key: "notify:${trigger.event_id}"
    YAML

  # 记录 message.send 投递次数（与 run_replay_spec 的计数适配器同型，异名防跨文件冲突）
  class ManualRunCountingAdapter < ::Sebas::Channels::ChannelAdapter
    getter sends = [] of String
    @mutex = Mutex.new

    def initialize
      super("email", "test-acc")
    end

    def start : Nil; end

    def stop : Nil; end

    def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
      @mutex.synchronize do
        @sends << "#{peer}:#{content}:#{idempotency_key}"
        ::Sebas::Channels::SendResult.success("msg-#{@sends.size}")
      end
    end

    def send_count : Int32
      @mutex.synchronize { @sends.size }
    end
  end

  class ManualRunFixture
    getter root : Path
    getter store : Platform::Store::Store
    getter adapter : ManualRunCountingAdapter
    getter ledger_events : Array(Tuple(String, String))

    def initialize
      @root = Path[Dir.tempdir, "sebas-workflows-run-spec", Random::Secure.hex(6)]
      dir = @root / "workflows"
      FileUtils.mkdir_p(dir)
      File.write(dir / "run-me.yaml", RUN_SPEC_WF)
      File.write(dir / "disabled-flow.yaml", RUN_SPEC_DISABLED)
      @store = Platform::Store::Store.new(@root / "sebas.db")
      config = Platform::Config::Loader.from_content("agents:\n  main:\n    model: \"test/model\"\n", @root)
      Platform::Config::CURRENT.set(config)
      @adapter = ManualRunCountingAdapter.new
      channels = ::Sebas::Channels::Registry.new
      channels.register(@adapter)
      tools = ::Sebas::Tools.default_registry(channels)
      @engine = ::Sebas::Orchestration::Engine.new(@store,
        ::Sebas::Tools::Executor.new(tools, channels),
        ledger: ::Sebas::Orchestration::Ledger.new(@store))
      @ledger_events = [] of Tuple(String, String)
      # 只注册已装载的 run-me；disabled-flow 不注册（与网关装载语义一致）
      entries = ::Sebas::Orchestration::WorkflowDirectory.scan(
        dir, ["main"], ->(_c : String) { [] of String })
      entries.each do |entry|
        workflow = entry.workflow
        @engine.register(workflow) if entry.status.loaded? && workflow
      end
    end

    getter engine : ::Sebas::Orchestration::Engine

    def writer : Admin::Service::WorkflowRunWriter
      Admin::Service::WorkflowRunWriter.new(@store, @engine, @root,
        ->(task_id : String, event : String, payload : String) do
          @ledger_events << {task_id, "#{event}:#{payload}"}
          nil
        end)
    end

    def wait_run(run_id : String, seconds : Time::Span = 5.seconds) : Bool
      deadline = Time.instant + seconds
      until Time.instant > deadline
        status = @store.task_status?(run_id)
        return true if status && %w[done failed].includes?(status)
        sleep 20.milliseconds
      end
      false
    end

    def close : Nil
      @store.close
    end
  end

  describe "workflows.run (手动立即运行)" do
    it "已注册 workflow 缺省一次性 event_id，立即启动一次 run 并记账本" do
      fixture = ManualRunFixture.new
      writer = fixture.writer
      result = writer.run("run-me", "tester")
      result.ok?.should be_true
      payload = result.payload.as(Hash(String, JSON::Any))
      payload["status"].as_s.should eq("started")
      run_id = payload["run_id"].as_s
      run_id.should start_with("run:run-me:manual:")
      payload["event_id"].as_s.should eq(run_id.sub("run:run-me:", ""))

      fixture.wait_run(run_id).should be_true
      fixture.store.task_status?(run_id).should eq("done")
      # 账本审计：恰一条 run.manual_started，operator 进载荷
      manual = fixture.ledger_events.select { |(_, event)| event.starts_with?("run.manual_started") }
      manual.size.should eq(1)
      manual.first[0].should eq(run_id)
      manual.first[1].should contain("\"operator\": \"tester\"")
      fixture.adapter.send_count.should eq(1)
      fixture.close
    end

    it "显式 event_id 幂等去重：重复调用不重跑（status=exists）" do
      fixture = ManualRunFixture.new
      writer = fixture.writer
      first = writer.run("run-me", "tester", "manual:fixed-1")
      first.ok?.should be_true
      first_payload = first.payload.as(Hash(String, JSON::Any))
      first_payload["status"].as_s.should eq("started")
      run_id = first_payload["run_id"].as_s
      fixture.wait_run(run_id).should be_true

      repeat = writer.run("run-me", "tester", "manual:fixed-1")
      repeat.ok?.should be_true
      repeat_payload = repeat.payload.as(Hash(String, JSON::Any))
      repeat_payload["status"].as_s.should eq("exists")
      repeat_payload["run_id"].as_s.should eq(run_id)
      fixture.adapter.send_count.should eq(1) # 第二次调用未产生新投递
      manual = fixture.ledger_events.select { |(_, event)| event.starts_with?("run.manual_started") }
      manual.size.should eq(1)
      fixture.close
    end

    it "未注册两态分流：缺 id 400、未知 id 404、未装载 409 带 disabled 词" do
      fixture = ManualRunFixture.new
      writer = fixture.writer

      writer.run("", "tester").status.should eq(400)

      missing = writer.run("no-such-flow", "tester")
      missing.status.should eq(404)
      missing.error.to_s.should contain("workflow not found")

      not_loaded = writer.run("disabled-flow", "tester")
      not_loaded.status.should eq(409)
      not_loaded.error.to_s.should contain("not loaded")
      not_loaded.error.to_s.should contain("disabled")
      fixture.close
    end

    it "命令面接线：known/auth、未装配 501、注入后 commands.call 同口径" do
      ::Sebas::Admin::Service::Commands.known?("workflows.run").should be_true
      ::Sebas::Admin::Service::Commands.auth_required?("workflows.run").should be_true

      fixture = ManualRunFixture.new
      commands = ::Sebas::Admin::Service::Commands.new(fixture.store, fixture.root)
      unwired = commands.call("workflows.run", {"id" => JSON::Any.new("run-me")})
      unwired.as(::Sebas::Admin::Service::Result).status.should eq(501)

      commands.workflow_run_writer = fixture.writer
      wired = commands.call("workflows.run", {"id" => JSON::Any.new("run-me")})
      wired.should_not be_nil
      result = wired.as(::Sebas::Admin::Service::Result)
      result.ok?.should be_true
      run_id = result.payload.as(Hash(String, JSON::Any))["run_id"].as_s
      run_id.should start_with("run:run-me:manual:")
      fixture.wait_run(run_id).should be_true
      fixture.close
    end
  end
end
