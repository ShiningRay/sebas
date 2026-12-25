require "spec"
require "file_utils"
require "../../src/sebas"

module TriggerSecuritySpecSupport
  def self.workflow(id : String = "wf-sec", enabled : Bool = true,
                    trigger_type : String = "webhook",
                    source : String = "hooks/github", schedule : String? = nil,
                    security : String? = nil) : String
    String.build do |io|
      io << "id: " << id << "\n"
      io << "description: security spec\n"
      io << "enabled: " << (enabled ? "true" : "false") << "\n"
      io << "trigger:\n"
      io << "  type: " << trigger_type << "\n"
      if schedule
        io << "  schedule: " << schedule.to_json << "\n"
      elsif trigger_type != "cron"
        io << "  source: " << source.to_json << "\n"
      end
      if block = security
        block.each_line(chomp: true) { |line| io << "  " << line << "\n" }
      end
      io << "actions:\n"
      io << "  - id: notify\n"
      io << "    tool: message.send\n"
      io << "    args:\n"
      io << "      channel: tui\n"
      io << "      content: hi\n"
      io << "    idempotency_key: notify:${trigger.event_id}\n"
    end
  end

  def self.parse_error(yaml : String) : String
    ex = expect_raises(::Sebas::Orchestration::DSL::DSLError) do
      ::Sebas::Orchestration::DSL::Parser.parse_workflow(yaml)
    end
    ex.message.to_s
  end

  def self.write_env(tag : String)
    dir = Path[Dir.tempdir, "sebas-trigger-security", "#{tag}-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(dir)
    workflows = dir / "workflows"
    Dir.mkdir_p(workflows)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    executor = ::Sebas::Tools::Executor.new(::Sebas::Tools::Registry.new, ::Sebas::Channels::Registry.new)
    engine = ::Sebas::Orchestration::Engine.new(store, executor)
    triggers = ::Sebas::Orchestration::TriggerManager.new(engine, ::Sebas::Platform::Bus::Bus.new(16))
    agent_ids = -> { ["main"] }
    account_ids = ->(_channel : String) { [] of String }
    reloader = ::Sebas::Orchestration::WorkflowReloader.new(engine, triggers, workflows, agent_ids, account_ids)
    writer = ::Sebas::Admin::Service::WorkflowWriter.new(
      store, workflows, -> { reloader.reload }, ->(id : String) { reloader.registered?(id) },
      agent_ids, account_ids
    )
    {dir: dir, workflows: workflows, store: store, engine: engine,
     reloader: reloader, writer: writer}
  end

  def self.security_of(workflow : ::Sebas::Orchestration::DSL::Workflow) : ::Sebas::Orchestration::DSL::TriggerSecurity
    workflow.trigger.security || raise "workflow #{workflow.id} has no trigger.security"
  end
end

module Sebas
  module Orchestration
    module DSL
      describe "trigger.security 配置解析与装载校验（M12.2-WP1 #1026 E2/E14）" do
        it "无 security 的 workflow 解析与旧三参数 Trigger.new 兼容且结果不变" do
          yaml = TriggerSecuritySpecSupport.workflow("wf-legacy")
          parsed = Parser.parse_workflow(yaml)
          parsed.trigger.type.should eq("webhook")
          parsed.trigger.source.should eq("hooks/github")
          parsed.trigger.security.should be_nil
          parsed.trigger.should eq(Trigger.new("webhook", "", "hooks/github"))
          Validator.validate(parsed, ["main"], ->(_channel : String) { [] of String }).should be_empty
          old = Trigger.new("webhook", "", "hooks/github")
          old.schedule.should eq("")
          old.security.should be_nil
        end

        it "解析合法 security：hmac 容差/限流、none、空 security 与缺省值" do
          default_hmac = Parser.parse_workflow(TriggerSecuritySpecSupport.workflow(
            "wf-hmac-default", security: "security:\n  mode: hmac"
          ))
          sec = TriggerSecuritySpecSupport.security_of(default_hmac)
          sec.mode.should eq("hmac")
          sec.hmac?.should be_true
          sec.timestamp_tolerance_seconds.should eq(300)
          sec.effective_timestamp_tolerance_seconds.should eq(300)
          sec.rate_limit.rps.should eq(5.0)
          sec.rate_limit.burst.should eq(10)
          Validator.validate(default_hmac, ["main"], ->(_channel : String) { [] of String }).should be_empty

          custom = Parser.parse_workflow(TriggerSecuritySpecSupport.workflow(
            "wf-hmac-custom",
            security: "security:\n  mode: hmac\n  timestamp_tolerance_seconds: 120\n  rate_limit:\n    rps: 2.5\n    burst: 4"
          ))
          custom_sec = TriggerSecuritySpecSupport.security_of(custom)
          custom_sec.timestamp_tolerance_seconds.should eq(120)
          custom_sec.rate_limit.rps.should eq(2.5)
          custom_sec.rate_limit.burst.should eq(4)

          # 仅覆盖 rate_limit 的单项时另一项回落缺省；边界 1/3600 与小数 rps 合法。
          partial = Parser.parse_workflow(TriggerSecuritySpecSupport.workflow(
            "wf-partial",
            security: "security:\n  mode: hmac\n  timestamp_tolerance_seconds: 3600\n  rate_limit:\n    rps: 0.5"
          ))
          partial_sec = TriggerSecuritySpecSupport.security_of(partial)
          partial_sec.rate_limit.rps.should eq(0.5)
          partial_sec.rate_limit.burst.should eq(10)
          boundary = Parser.parse_workflow(TriggerSecuritySpecSupport.workflow(
            "wf-boundary",
            security: "security:\n  mode: hmac\n  timestamp_tolerance_seconds: 1\n  rate_limit:\n    burst: 1"
          ))
          boundary_sec = TriggerSecuritySpecSupport.security_of(boundary)
          boundary_sec.timestamp_tolerance_seconds.should eq(1)
          boundary_sec.rate_limit.rps.should eq(5.0)
          boundary_sec.rate_limit.burst.should eq(1)

          none_sec = Parser.parse_workflow(TriggerSecuritySpecSupport.workflow(
            "wf-none", security: "security:\n  mode: none"
          ))
          none_value = TriggerSecuritySpecSupport.security_of(none_sec)
          none_value.mode.should eq("none")
          none_value.hmac?.should be_false
          none_value.rate_limit.rps.should eq(5.0)
          none_value.rate_limit.burst.should eq(10)
          Validator.validate(none_sec, ["main"], ->(_channel : String) { [] of String }).should be_empty

          empty_sec = Parser.parse_workflow(TriggerSecuritySpecSupport.workflow(
            "wf-empty-sec", security: "security: {}"
          ))
          TriggerSecuritySpecSupport.security_of(empty_sec).mode.should eq("none")
          Validator.validate(empty_sec, ["main"], ->(_channel : String) { [] of String }).should be_empty

          rate_only = Parser.parse_workflow(TriggerSecuritySpecSupport.workflow(
            "wf-rate-only", security: "security:\n  rate_limit: { rps: 3, burst: 7 }"
          ))
          rate_only_sec = TriggerSecuritySpecSupport.security_of(rate_only)
          rate_only_sec.mode.should eq("none")
          rate_only_sec.rate_limit.rps.should eq(3.0)
          rate_only_sec.rate_limit.burst.should eq(7)
        end

        it "非法 security 在解析阶段拒绝并定位 workflow.<id>.trigger.security.<field>" do
          cases = [
            {"security: true", "workflow.wf-bad.trigger.security"},
            {"security: [hmac]", "workflow.wf-bad.trigger.security"},
            {"security: null", "workflow.wf-bad.trigger.security"},
            {"security:\n  mode: bearer", "workflow.wf-bad.trigger.security.mode"},
            {"security:\n  mode: true", "workflow.wf-bad.trigger.security.mode"},
            {"security:\n  mode: null", "workflow.wf-bad.trigger.security.mode"},
            {"security:\n  mode: hmac\n  extra: 1", "workflow.wf-bad.trigger.security.extra"},
            {"security:\n  mode: none\n  timestamp_tolerance_seconds: 300", "workflow.wf-bad.trigger.security.timestamp_tolerance_seconds"},
            {"security:\n  mode: hmac\n  timestamp_tolerance_seconds: 0", "workflow.wf-bad.trigger.security.timestamp_tolerance_seconds"},
            {"security:\n  mode: hmac\n  timestamp_tolerance_seconds: 3601", "workflow.wf-bad.trigger.security.timestamp_tolerance_seconds"},
            {"security:\n  mode: hmac\n  timestamp_tolerance_seconds: 300.0", "workflow.wf-bad.trigger.security.timestamp_tolerance_seconds"},
            {"security:\n  mode: hmac\n  timestamp_tolerance_seconds: \"300\"", "workflow.wf-bad.trigger.security.timestamp_tolerance_seconds"},
            {"security:\n  mode: hmac\n  rate_limit: true", "workflow.wf-bad.trigger.security.rate_limit"},
            {"security:\n  mode: hmac\n  rate_limit:\n    nope: 1", "workflow.wf-bad.trigger.security.rate_limit.nope"},
            {"security:\n  mode: hmac\n  rate_limit:\n    rps: 0", "workflow.wf-bad.trigger.security.rate_limit.rps"},
            {"security:\n  mode: hmac\n  rate_limit:\n    rps: -1.5", "workflow.wf-bad.trigger.security.rate_limit.rps"},
            {"security:\n  mode: hmac\n  rate_limit:\n    rps: \"5\"", "workflow.wf-bad.trigger.security.rate_limit.rps"},
            {"security:\n  mode: hmac\n  rate_limit:\n    rps: .inf", "workflow.wf-bad.trigger.security.rate_limit.rps"},
            {"security:\n  mode: hmac\n  rate_limit:\n    rps: .nan", "workflow.wf-bad.trigger.security.rate_limit.rps"},
            {"security:\n  mode: hmac\n  rate_limit:\n    burst: 0", "workflow.wf-bad.trigger.security.rate_limit.burst"},
            {"security:\n  mode: hmac\n  rate_limit:\n    burst: -3", "workflow.wf-bad.trigger.security.rate_limit.burst"},
            {"security:\n  mode: hmac\n  rate_limit:\n    burst: 1.5", "workflow.wf-bad.trigger.security.rate_limit.burst"},
            {"security:\n  mode: hmac\n  rate_limit:\n    burst: \"10\"", "workflow.wf-bad.trigger.security.rate_limit.burst"},
            {"security:\n  mode: hmac\n  rate_limit:\n    burst: 999999999999", "workflow.wf-bad.trigger.security.rate_limit.burst"},
          ]
          cases.each do |security_yaml, expected_path|
            yaml = TriggerSecuritySpecSupport.workflow("wf-bad", security: security_yaml)
            message = TriggerSecuritySpecSupport.parse_error(yaml)
            message.should contain(expected_path)
          end
        end

        it "非 webhook trigger 声明 security 在解析期拒绝并定位 trigger.security" do
          cron_yaml = TriggerSecuritySpecSupport.workflow(
            "wf-cron-sec", trigger_type: "cron", schedule: "0 9 * * *",
            security: "security:\n  mode: hmac"
          )
          TriggerSecuritySpecSupport.parse_error(cron_yaml).should contain("workflow.wf-cron-sec.trigger.security")
          event_yaml = TriggerSecuritySpecSupport.workflow(
            "wf-event-sec", trigger_type: "event", source: "email.message.received",
            security: "security:\n  mode: none"
          )
          TriggerSecuritySpecSupport.parse_error(event_yaml).should contain("workflow.wf-event-sec.trigger.security")
          account_yaml = TriggerSecuritySpecSupport.workflow(
            "wf-account-sec", trigger_type: "account", source: "connected",
            security: "security: {}"
          )
          TriggerSecuritySpecSupport.parse_error(account_yaml).should contain("workflow.wf-account-sec.trigger.security")
        end

        it "Validator 纯函数校验拒绝手工构造的非法 security 并保留错误字段路径" do
          TriggerSecurityConfig.validate_security(TriggerSecurity.new).should be_empty
          TriggerSecurityConfig.validate_security(
            TriggerSecurity.new("hmac", 3600, TriggerRateLimit.new(0.25, 1))
          ).should be_empty

          mode_errors = TriggerSecurityConfig.validate_security(TriggerSecurity.new("bearer"), "webhook", "wf-pure")
          mode_errors.should eq(["workflow.wf-pure.trigger.security.mode: must be none or hmac (got 'bearer')"])

          tol_errors = TriggerSecurityConfig.validate_security(
            TriggerSecurity.new("hmac", 0, TriggerRateLimit.new), "webhook", "wf-pure"
          )
          tol_errors.should contain("workflow.wf-pure.trigger.security.timestamp_tolerance_seconds: must be in 1..3600 (got 0)")
          tol_high = TriggerSecurityConfig.validate_security(
            TriggerSecurity.new("hmac", 3601, TriggerRateLimit.new), "webhook", "wf-pure"
          )
          tol_high.should contain("workflow.wf-pure.trigger.security.timestamp_tolerance_seconds: must be in 1..3600 (got 3601)")
          none_tol = TriggerSecurityConfig.validate_security(
            TriggerSecurity.new("none", 120, TriggerRateLimit.new), "webhook", "wf-pure"
          )
          none_tol.should contain("workflow.wf-pure.trigger.security.timestamp_tolerance_seconds: only allowed when mode is hmac")

          bad_rate = TriggerSecurityConfig.validate_security(
            TriggerSecurity.new("hmac", 300, TriggerRateLimit.new(Float64::NAN, 0)), "webhook", "wf-pure"
          )
          bad_rate.should contain("workflow.wf-pure.trigger.security.rate_limit.rps: must be a positive finite number (got NaN)")
          bad_rate.should contain("workflow.wf-pure.trigger.security.rate_limit.burst: must be an integer >= 1 (got 0)")
          neg_rate = TriggerSecurityConfig.validate_security(
            TriggerSecurity.new("hmac", 300, TriggerRateLimit.new(-1.0, 10)), "webhook", "wf-pure"
          )
          neg_rate.should contain("workflow.wf-pure.trigger.security.rate_limit.rps: must be a positive finite number (got -1.0)")

          non_webhook = TriggerSecurityConfig.validate_security(TriggerSecurity.new("hmac"), "cron", "wf-pure")
          non_webhook.should eq(["workflow.wf-pure.trigger.security: only allowed for webhook trigger"])

          base = Parser.parse_workflow(TriggerSecuritySpecSupport.workflow("wf-pure"))
          wf = Workflow.new(
            base.id, base.description, true,
            Trigger.new("webhook", "", "hooks/github", TriggerSecurity.new("hmac", 300, TriggerRateLimit.new(0.0, 10))),
            base.actions, base.batch
          )
          errors = Validator.validate(wf, ["main"], ->(_channel : String) { [] of String })
          errors.should contain("workflow.wf-pure.trigger.security.rate_limit.rps: must be a positive finite number (got 0.0)")
        end
      end

      describe "trigger.security 在装载/写命令/热重载同路径（M12.2-WP1 #1026）" do
        it "scan/写命令/热重载同样拒绝非法 security 并保留旧注册" do
          env = TriggerSecuritySpecSupport.write_env("paths")
          begin
            bad_security = "security:\n  mode: hmac\n  rate_limit:\n    rps: 0"
            bad_yaml = TriggerSecuritySpecSupport.workflow("wf-bad", security: bad_security)

            loaded = WorkflowDirectory.classify(bad_yaml, "wf-bad.yaml", ["main"], ->(_channel : String) { [] of String })
            loaded.status.should eq(WorkflowDirectory::Status::ParseError)
            loaded.errors.join("\n").should contain("workflow.wf-bad.trigger.security.rate_limit.rps")

            invalid_create = env[:writer].create(bad_yaml)
            invalid_create.status.should eq(400)
            invalid_create.error.to_s.should contain("workflow.wf-bad.trigger.security.rate_limit.rps")
            File.exists?(env[:workflows] / "wf-bad.yaml").should be_false
            env[:engine].workflows.has_key?("wf-bad").should be_false

            valid_yaml = TriggerSecuritySpecSupport.workflow(
              "wf-sec", security: "security:\n  mode: hmac\n  timestamp_tolerance_seconds: 120\n  rate_limit:\n    rps: 2\n    burst: 3"
            )
            created = env[:writer].create(valid_yaml)
            created.status.should eq(201)
            old_workflow = env[:engine].workflows["wf-sec"] || raise "missing wf-sec"
            old_sec = TriggerSecuritySpecSupport.security_of(old_workflow)
            old_sec.mode.should eq("hmac")
            old_sec.timestamp_tolerance_seconds.should eq(120)

            # 热重载：直接写入非法 security 文件；旧注册保留，条目错误定位字段。
            dirty = TriggerSecuritySpecSupport.workflow(
              "wf-sec", security: "security:\n  mode: hmac\n  timestamp_tolerance_seconds: 9999"
            )
            File.write(env[:workflows] / "wf-sec.yaml", dirty)
            report = env[:reloader].reload
            report.skipped.should contain("wf-sec.yaml")
            entry = report.entries.find { |candidate| candidate.file == "wf-sec.yaml" } || raise "missing entry"
            entry.errors.join("\n").should contain("workflow.wf-sec.trigger.security.timestamp_tolerance_seconds")
            env[:engine].workflows.has_key?("wf-sec").should be_true
            kept = env[:engine].workflows["wf-sec"] || raise "missing kept workflow"
            TriggerSecuritySpecSupport.security_of(kept).timestamp_tolerance_seconds.should eq(120)

            # 写命令 update 同拒并不落盘。
            before_revision = Digest::SHA256.hexdigest(File.read(env[:workflows] / "wf-sec.yaml"))
            invalid_update = env[:writer].update("wf-sec", bad_yaml.sub("wf-bad", "wf-sec"), nil)
            invalid_update.status.should eq(400)
            invalid_update.error.to_s.should contain("workflow.wf-sec.trigger.security.rate_limit.rps")
            Digest::SHA256.hexdigest(File.read(env[:workflows] / "wf-sec.yaml")).should eq(before_revision)

            # 合法变更重载成功：新 security 立即替换旧注册。
            fresh = TriggerSecuritySpecSupport.workflow(
              "wf-sec", security: "security:\n  mode: none\n  rate_limit:\n    rps: 4\n    burst: 8"
            )
            File.write(env[:workflows] / "wf-sec.yaml", fresh)
            reloaded = env[:reloader].reload
            reloaded.updated.should contain("wf-sec")
            loaded_wf = env[:engine].workflows["wf-sec"] || raise "missing updated workflow"
            loaded_sec = TriggerSecuritySpecSupport.security_of(loaded_wf)
            loaded_sec.mode.should eq("none")
            loaded_sec.rate_limit.rps.should eq(4.0)
            loaded_sec.rate_limit.burst.should eq(8)
          ensure
            env[:store].close
            FileUtils.rm_rf(env[:dir])
          end
        end

        it "enabled: false 且 security 合法的 workflow 仍走 Disabled 语义" do
          env = TriggerSecuritySpecSupport.write_env("disabled")
          begin
            yaml = TriggerSecuritySpecSupport.workflow(
              "wf-disabled", enabled: false,
              security: "security:\n  mode: hmac\n  rate_limit: { rps: 1, burst: 2 }"
            )
            created = env[:writer].create(yaml)
            created.status.should eq(201)
            env[:engine].workflows.has_key?("wf-disabled").should be_false
            entry = WorkflowDirectory.scan(env[:workflows], ["main"], ->(_channel : String) { [] of String }).first || raise "missing entry"
            entry.status.should eq(WorkflowDirectory::Status::Disabled)
            disabled_wf = entry.workflow || raise "missing disabled workflow"
            TriggerSecuritySpecSupport.security_of(disabled_wf).mode.should eq("hmac")
          ensure
            env[:store].close
            FileUtils.rm_rf(env[:dir])
          end
        end
      end
    end
  end
end
