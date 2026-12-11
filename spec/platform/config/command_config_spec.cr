require "spec"
require "../../../src/platform/config/loader"

private def parse(yaml : String)
  Sebas::Platform::Config::Config.from_yaml(yaml)
end

private def errors(yaml : String) : Array(String)
  Sebas::Platform::Config::Loader.validate(parse(yaml))
end

private def own_errors(yaml : String) : Array(String)
  errors(yaml).reject(&.includes?("agent"))
end

describe "M8.4-WP1 command / approval 配置面" do
  it "缺省 command 与 shell 关闭、approval 为 manual" do
    config = parse("{}")
    config.command.enabled?.should be_false
    config.command.shell.enabled?.should be_false
    config.command.max_output_bytes.should eq(65_536)
    config.approval.mode.should eq("manual")
    own_errors("{}").should be_empty
  end

  it "非法 approval.mode（含 deny）加载期拒绝" do
    errors("approval:\n  mode: deny\n").any?(&.includes?("approval.mode")).should be_true
    errors("approval:\n  mode: always\n").any?(&.includes?("approval.mode")).should be_true
  end

  it "approval.timeout_seconds 必须为正" do
    errors("approval:\n  timeout_seconds: 0\n").any?(&.includes?("timeout_seconds")).should be_true
  end

  it "command 打开但缺 workspace_root 拒绝" do
    errors("command:\n  enabled: true\n").any?(&.includes?("workspace_root")).should be_true
  end

  it "shell 打开但 kind 非法拒绝" do
    errors("command:\n  shell:\n    enabled: true\n    kind: zsh\n").any?(&.includes?("shell.kind")).should be_true
  end

  it "timeout 上限、并发与输出字节校验" do
    errors("command:\n  timeout_ms: 900000\n  max_timeout_ms: 600000\n").any?(&.includes?("max_timeout_ms")).should be_true
    errors("command:\n  max_concurrent: 0\n").any?(&.includes?("max_concurrent")).should be_true
    errors("command:\n  max_output_bytes: 0\n").any?(&.includes?("max_output_bytes")).should be_true
  end

  it "合法配置无错误" do
    yaml = <<-YAML
      command:
        enabled: true
        workspace_root: /tmp/work
        shell: { enabled: true, kind: bash }
      approval: { mode: smart, timeout_seconds: 60 }
      YAML
    own_errors(yaml).should be_empty
  end
end
