require "spec"
require "json"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../support/gateway_spec_helper"

# M11.4-WP1 #964：gateway 的 load_workflows / WorkflowReloader / WorkflowWriter
# 装配接入 Config#account_ids，装载期与写命令同路径拒绝非法 report
# （契约 workflow-report-channel.md §4.5）。
module Sebas
  describe "gateway report 装载与写命令装配（M11.4-WP1 #964）" do
    it "load_workflows 与 workflows.create 共用 Config#account_ids 校验 report" do
      dir = gateway_tmp_dir("report-wiring")
      Dir.mkdir_p(dir / "workflows")
      good = <<-YAML
        id: rep-gw-good
        trigger:
          type: cron
          schedule: '* * * * *'
        actions:
          - id: save
            tool: memory.save
            args: { key: k, body: b }
        report:
          channel: email
          account: test-acc
          peer: "you@example.com"
          template: "hi"
        YAML
      bad = <<-YAML
        id: rep-gw-bad
        trigger:
          type: cron
          schedule: '* * * * *'
        actions:
          - id: save
            tool: memory.save
            args: { key: k, body: b }
        report:
          channel: email
          account: ghost
          peer: "you@example.com"
          template: "hi"
        YAML
      File.write(dir / "workflows" / "good.yaml", good)
      File.write(dir / "workflows" / "bad.yaml", bad)
      gateway = Platform::CLI::Gateway.new(gw_test_config, dir) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ok"])
      end
      begin
        gateway.engine.workflows.has_key?("rep-gw-good").should be_true
        gateway.engine.workflows.has_key?("rep-gw-bad").should be_false

        bad_source = bad.sub("rep-gw-bad", "rep-gw-create-bad")
        result = gateway.ipc.commands.call(
          "workflows.create", {"source" => JSON::Any.new(bad_source)})
        result.should_not be_nil
        created = result.as(Admin::Service::Result)
        created.status.should eq(400)
        created.error.to_s.should contain("workflow.rep-gw-create-bad.report.account")
        File.exists?(dir / "workflows" / "rep-gw-create-bad.yaml").should be_false

        good_source = good.sub("rep-gw-good", "rep-gw-create-good")
        created_ok = gateway.ipc.commands.call(
          "workflows.create", {"source" => JSON::Any.new(good_source)})
        created_ok.should_not be_nil
        created_ok.as(Admin::Service::Result).status.should eq(201)
        gateway.engine.workflows.has_key?("rep-gw-create-good").should be_true
      ensure
        gateway.shutdown
      end
    end
  end
end
