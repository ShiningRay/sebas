require "spec"
require "../../src/orchestration/approvals/command_rules"

private def verdict(argv : Array(String))
  Sebas::Orchestration::Approvals::CommandRules.evaluate(argv)
end

private def shell_verdict(text : String)
  Sebas::Orchestration::Approvals::CommandRules.evaluate_shell(text)
end

describe "M8.4-WP1 命令 hardline 规则" do
  it "rm -rf ./build 放行" do
    verdict(["rm", "-rf", "./build"]).allowed.should be_true
  end

  it "rm -rf . 与 rm -rf / 拒绝" do
    verdict(["rm", "-rf", "."]).allowed.should be_false
    verdict(["rm", "-rf", "/"]).allowed.should be_false
  end

  it "flag 乱序与等价写法同样命中" do
    verdict(["rm", "-fr", "."]).allowed.should be_false
    verdict(["rm", "--recursive", "--force", "."]).allowed.should be_false
    verdict(["rm", "--force", "--recursive", "/"]).allowed.should be_false
  end

  it "非 rm 命令与普通 rm 放行" do
    verdict(["ls", "-la"]).allowed.should be_true
    verdict(["rm", "file.txt"]).allowed.should be_true
  end

  it "shell 形态与 argv 形态同口径" do
    shell_verdict("rm -rf ./build").allowed.should be_true
    shell_verdict("rm -rf .").allowed.should be_false
  end

  it "引号不闭合、尾随转义、空 token 一律拒绝" do
    shell_verdict(%(rm -rf "./build)).allowed.should be_false
    shell_verdict(%(rm -rf ./build\\)).allowed.should be_false
    shell_verdict("   ").allowed.should be_false
  end

  it "未知选项 fail-closed" do
    verdict(["rm", "-z", "."]).allowed.should be_false
    verdict(["rm", "--unknown", "."]).allowed.should be_false
  end
end
