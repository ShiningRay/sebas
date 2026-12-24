require "spec"
require "../../src/sebas"

# M11.4-WP1 #964：workflow 级 report 块解析与装载期校验
# （契约 workflow-report-channel.md §4.1、§4.5、§6 E1/E10）。
def report_policy_yaml(report_block : String, enabled : Bool = true,
                       id : String = "rep-wf") : String
  "id: #{id}\ndescription: report spec\nenabled: #{enabled}\n" \
  "trigger:\n  type: cron\n  schedule: \"*/5 * * * *\"\n" \
  "actions:\n  - id: a1\n    tool: memory.save\n    args: { key: k, body: b }\n" \
  "#{report_block}\n"
end

def report_policy_block(fields : String) : String
  "report:\n" + fields.lines.map { |line| "  #{line}" }.join("\n")
end

def report_policy_workflow(fields : String, enabled : Bool = true)
  ::Sebas::Orchestration::DSL::Parser.parse_workflow(
    report_policy_yaml(report_policy_block(fields), enabled))
end

module Sebas
  describe "workflow.report DSL 解析（M11.4-WP1 #964）" do
    it "E1 对照组：无 report 块时 report 为 nil，校验结果与既有一致且不调用账号解析器" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(report_policy_yaml(""))
      wf.report.should be_nil
      calls = [] of String
      resolver = ->(channel : String) do
        calls << channel
        [] of String
      end
      ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], resolver).should be_empty
      calls.should be_empty
    end

    it "合法 report 解析：on 缺省 [failed, stopped]，显式子集按序保留，字段齐全" do
      default_wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(report_policy_yaml(
        report_policy_block("channel: email\naccount: test-acc\npeer: \"you@example.com\"\ntemplate: \"run ${run.status}\"")))
      default_report = default_wf.report.should_not be_nil
      default_report.on.should eq(["failed", "stopped"])
      default_report.channel.should eq("email")
      default_report.account.should eq("test-acc")
      default_report.peer.should eq("you@example.com")
      default_report.template.should eq("run ${run.status}")

      explicit_wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(report_policy_yaml(
        report_policy_block("on: [done, failed]\nchannel: email\naccount: test-acc\npeer: p\ntemplate: t")))
      explicit_report = explicit_wf.report.should_not be_nil
      explicit_report.on.should eq(["done", "failed"])

      quoted_wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(report_policy_yaml(
        report_policy_block("\"on\": [stopped]\nchannel: email\naccount: test-acc\npeer: p\ntemplate: t")))
      quoted_report = quoted_wf.report.should_not be_nil
      quoted_report.on.should eq(["stopped"])
    end

    it "E10 块非 mapping（含显式 null）在解析期被拒" do
      ["report: true", "report: []", "report: \"x\"", "report: null"].each do |block|
        expect_raises(::Sebas::Orchestration::DSL::DSLError,
          /workflow\.rep-wf\.report must be a mapping/) do
          ::Sebas::Orchestration::DSL::Parser.parse_workflow(report_policy_yaml(block))
        end
      end
    end

    it "E10 未知键在解析期被拒并定位到 workflow.<id>.report.<key>" do
      expect_raises(::Sebas::Orchestration::DSL::DSLError,
        /workflow\.rep-wf\.report\.extra: unknown key/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(report_policy_yaml(
          report_policy_block("channel: email\nextra: 1")))
      end
    end

    it "E10 字段类型错误定位到 workflow.<id>.report.<field>" do
      {
        "channel: 123"    => /workflow\.rep-wf\.report\.channel must be a string/,
        "account: [a]"    => /workflow\.rep-wf\.report\.account must be a string/,
        "peer: 1"         => /workflow\.rep-wf\.report\.peer must be a string/,
        "template: true"  => /workflow\.rep-wf\.report\.template must be a string/,
        "channel: null"   => /workflow\.rep-wf\.report\.channel must be a string/,
        "on: failed"      => /workflow\.rep-wf\.report\.on must be a list of strings/,
        "on: [failed, 1]" => /workflow\.rep-wf\.report\.on must be a list of strings/,
        "on: null"        => /workflow\.rep-wf\.report\.on must be a list of strings/,
      }.each do |fields, pattern|
        expect_raises(::Sebas::Orchestration::DSL::DSLError, pattern) do
          ::Sebas::Orchestration::DSL::Parser.parse_workflow(
            report_policy_yaml(report_policy_block(fields)))
        end
      end
    end

    it "E10 on 闭集 done/failed/stopped、非空、无重复" do
      expect_raises(::Sebas::Orchestration::DSL::DSLError,
        /workflow\.rep-wf\.report\.on must not be empty/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          report_policy_yaml(report_policy_block("on: []\nchannel: email")))
      end
      ["cancelled", "interrupted", "expired", "unknown"].each do |value|
        expect_raises(::Sebas::Orchestration::DSL::DSLError,
          /workflow\.rep-wf\.report\.on: unsupported status '#{value}'/) do
          ::Sebas::Orchestration::DSL::Parser.parse_workflow(
            report_policy_yaml(report_policy_block("on: [#{value}]\nchannel: email")))
        end
      end
      expect_raises(::Sebas::Orchestration::DSL::DSLError,
        /workflow\.rep-wf\.report\.on: duplicate status 'failed'/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          report_policy_yaml(report_policy_block("on: [failed, failed]\nchannel: email")))
      end
    end
  end

  describe "workflow.report 装载期校验（M11.4-WP1 #964）" do
    accounts = ->(channel : String) do
      channel == "email" ? ["test-acc", "other-acc"] : [] of String
    end

    valid_fields = "channel: email\naccount: test-acc\npeer: \"you@example.com\"\ntemplate: \"hi\""

    it "合法声明通过：channel/account 命中解析器，peer/template 非空，模板 4000 字符边界" do
      wf = report_policy_workflow(valid_fields)
      ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], accounts).should be_empty

      at_limit = report_policy_workflow(
        "channel: email\naccount: test-acc\npeer: p\ntemplate: \"#{"a" * 4000}\"")
      ::Sebas::Orchestration::DSL::Validator.validate(at_limit, ["main"], accounts).should be_empty
    end

    it "E10 channel/account 未命中或未配置被拒并定位到字段" do
      unknown_channel = report_policy_workflow(
        "channel: sms\naccount: test-acc\npeer: p\ntemplate: t")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(unknown_channel, ["main"], accounts)
      errors.should eq(["workflow.rep-wf.report.channel: channel 'sms' is not configured"])

      unknown_account = report_policy_workflow(
        "channel: email\naccount: ghost\npeer: p\ntemplate: t")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(unknown_account, ["main"], accounts)
      errors.should eq(["workflow.rep-wf.report.account: account 'ghost' is not configured for channel 'email'"])

      empty_channel = report_policy_workflow("channel: \"\"\naccount: test-acc\npeer: p\ntemplate: t")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(empty_channel, ["main"], accounts)
      errors.should eq(["workflow.rep-wf.report.channel: must not be empty"])

      empty_account = report_policy_workflow("channel: email\naccount: \"\"\npeer: p\ntemplate: t")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(empty_account, ["main"], accounts)
      errors.should eq(["workflow.rep-wf.report.account: must not be empty"])
    end

    it "E10 peer/template 为空与模板超长被拒并定位到字段" do
      empty_peer = report_policy_workflow(
        "channel: email\naccount: test-acc\npeer: \"  \"\ntemplate: t")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(empty_peer, ["main"], accounts)
      errors.should eq(["workflow.rep-wf.report.peer: must not be empty"])

      empty_template = report_policy_workflow(
        "channel: email\naccount: test-acc\npeer: p\ntemplate: \"\"")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(empty_template, ["main"], accounts)
      errors.should eq(["workflow.rep-wf.report.template: must not be empty"])

      too_long = report_policy_workflow(
        "channel: email\naccount: test-acc\npeer: p\ntemplate: \"#{"a" * 4001}\"")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(too_long, ["main"], accounts)
      errors.should eq(["workflow.rep-wf.report.template: must be at most 4000 characters (got 4001)"])
    end

    it "缺省必填字段（channel/account/peer/template）被拒" do
      missing_all = report_policy_workflow("on: [failed]")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(missing_all, ["main"], accounts)
      errors.should eq([
        "workflow.rep-wf.report.channel: must not be empty",
        "workflow.rep-wf.report.peer: must not be empty",
        "workflow.rep-wf.report.template: must not be empty",
      ])

      missing_rest = report_policy_workflow("channel: email\naccount: test-acc")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(missing_rest, ["main"], accounts)
      errors.should eq([
        "workflow.rep-wf.report.peer: must not be empty",
        "workflow.rep-wf.report.template: must not be empty",
      ])
    end

    it "enabled: false 的 workflow 不校验 report（沿用 disabled 先于校验的既有顺序）" do
      disabled = report_policy_workflow(
        "channel: email\naccount: ghost\npeer: \"\"\ntemplate: \"\"", enabled: false)
      ::Sebas::Orchestration::DSL::Validator.validate(disabled, ["main"], accounts).should be_empty

      entry = ::Sebas::Orchestration::WorkflowDirectory.classify(
        report_policy_yaml(report_policy_block("channel: email\naccount: ghost\npeer: p\ntemplate: t"), enabled: false),
        "rep-wf.yaml", ["main"], accounts)
      entry.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Disabled)
    end

    it "classify/scan 经同一账号解析器拒绝非法 report 并定位到字段" do
      raw = report_policy_yaml(report_policy_block("channel: email\naccount: ghost\npeer: p\ntemplate: t"))
      entry = ::Sebas::Orchestration::WorkflowDirectory.classify(raw, "rep-wf.yaml", ["main"], accounts)
      entry.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Invalid)
      entry.errors.should eq(["workflow.rep-wf.report.account: account 'ghost' is not configured for channel 'email'"])
    end
  end
end
