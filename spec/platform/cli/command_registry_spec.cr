require "spec"
require "../../../src/platform/cli/command_registry"
require "../../../src/platform/cli/gateway_fork"

# 命令判定文法（M8.6-WP1 #653，Proposal chat-slash-commands A2/A3/A6）。
# 纯单元断言：不启 gateway、不碰 store——判定是注册表的唯一职责。
module Sebas
  describe "对话层命令注册表（M8.6-WP1 #653）" do
    describe "A2 判定文法" do
      it "无参命令整条精确匹配，允许前后空白" do
        ["/stop", "  /stop  ", "\t/flush\t"].each do |text|
          lookup = ::Sebas::Platform::CLI::CommandRegistry.parse(text)
          lookup.kind.matched?.should be_true
          lookup.args.should eq("")
        end
      end

      it "无参命令带参数是用法错误（/stop now 立即回 usage，不送聊天）" do
        lookup = ::Sebas::Platform::CLI::CommandRegistry.parse("/stop now")
        lookup.kind.invalid?.should be_true
        lookup.name.should eq("stop")
        lookup.error.to_s.should contain("usage: /stop")
      end

      it "多行正文一律不视为命令（带参与无参同口径）" do
        ["/stop\nnext line", "/steer text\nmore", "/help\nMore help text"].each do |text|
          ::Sebas::Platform::CLI::CommandRegistry.parse(text).kind.not_a_command?.should be_true
        end
      end

      it "带参命令参数同行剥离" do
        lookup = ::Sebas::Platform::CLI::CommandRegistry.parse("/steer  收紧第三段  ")
        lookup.kind.matched?.should be_true
        lookup.spec.try(&.name).should eq("steer")
        lookup.args.should eq("收紧第三段")
      end

      it "带参命令单独出现命中但参数为空（由 handler 回用法）" do
        lookup = ::Sebas::Platform::CLI::CommandRegistry.parse("/steer")
        lookup.kind.matched?.should be_true
        lookup.args.should eq("")
      end

      it "路径与 URL 类文本不匹配命令文法" do
        ["/etc/hosts", "/usr/local/bin", "/api/v1/status", "//example.com/x"].each do |text|
          ::Sebas::Platform::CLI::CommandRegistry.parse(text).kind.not_a_command?.should be_true
        end
      end

      it "未知但符合文法的命令为 Unknown" do
        lookup = ::Sebas::Platform::CLI::CommandRegistry.parse("/bogus")
        lookup.kind.unknown?.should be_true
        lookup.name.should eq("bogus")

        lookup = ::Sebas::Platform::CLI::CommandRegistry.parse("/bogus arg")
        lookup.kind.unknown?.should be_true
        lookup.name.should eq("bogus")
      end

      it "大写、非法名字与空名都是显式错误，不送聊天" do
        ["/Help", "/-x", "/stop!"].each do |text|
          lookup = ::Sebas::Platform::CLI::CommandRegistry.parse(text)
          lookup.kind.unknown?.should be_true
          lookup.name.should eq(text[1..])
        end
        ["/ stop", "/"].each do |text|
          lookup = ::Sebas::Platform::CLI::CommandRegistry.parse(text)
          lookup.kind.invalid?.should be_true
          lookup.error.to_s.should contain("missing command name")
        end
      end

      it "普通聊天文本不是命令" do
        ["hello", "你好 /stop", "a/b"].each do |text|
          ::Sebas::Platform::CLI::CommandRegistry.parse(text).kind.not_a_command?.should be_true
        end
      end
    end

    describe "A6 注册表即文档" do
      it "P0 命令面齐全且 canonical 名为小写" do
        names = ::Sebas::Platform::CLI::CommandRegistry.all.map(&.name)
        names.should eq(["help", "status", "new", "stop", "flush", "steer", "approve", "deny", "fork"])
        names.each { |name| name.should eq(::Sebas::Platform::CLI::CommandRegistry.canonical(name)) }
        elevated = ::Sebas::Platform::CLI::CommandRegistry.all.select(&.elevated?).map(&.name)
        elevated.should eq(["approve", "deny", "fork"])
        read_only = ::Sebas::Platform::CLI::CommandRegistry.all.select(&.read_only?).map(&.name)
        read_only.should eq(["help", "status"])
      end

      it "/help 渲染与注册表同源（每条命令一行 usage — summary）" do
        text = ::Sebas::Platform::CLI::CommandRegistry.help_text("tui")
        ::Sebas::Platform::CLI::CommandRegistry.all.each do |spec|
          text.should contain("#{spec.usage} — #{spec.summary}")
        end
      end

      it "commands.list 元数据与 /help 同源" do
        metadata = ::Sebas::Platform::CLI::CommandRegistry.metadata
        metadata.map(&.usage).should eq(::Sebas::Platform::CLI::CommandRegistry.all.map(&.usage))
      end

      describe "fork 斜杠命令注册（M10.6-WP1 #987）" do
        it "E8：fork 在注册表（/help 与 commands.list 同源自动带出）" do
          spec = ::Sebas::Platform::CLI::CommandRegistry.all.find { |entry| entry.name == "fork" }
          raise "fork not registered" unless spec
          spec.elevated?.should be_true
          spec.read_only?.should be_false
          spec.arity.should eq(::Sebas::Platform::CLI::CommandRegistry::Arity::SingleLine)
          spec.channels.should be_empty
          spec.usage.should contain("--mode all|any|allSettled")
        end
      end
    end
  end
end

describe "/fork 参数闭集（M10.6-WP1 #987，契约 console-fork-command.md §2.2）" do
  it "E5：无参回 usage；合法参数解析含缺省（count=1 mode=allSettled deadline=3600）" do
    args, err = ::Sebas::Platform::CLI::GatewayFork::ForkSlash.parse("")
    args.should be_nil
    err.to_s.should contain("usage: /fork")
    parsed, err2 = ::Sebas::Platform::CLI::GatewayFork::ForkSlash.parse("审读变更并给结论")
    raise "parse failed: #{err2}" unless parsed
    parsed.task.should eq("审读变更并给结论")
    parsed.count.should eq(1)
    parsed.mode.should eq("allSettled")
    parsed.deadline.should eq(3600)
    err2.should be_nil
  end

  it "E5：合法全参数解析；--count 0、--mode firstSuccess、--parent、未知 flag 各回闭集文案" do
    parsed, err = ::Sebas::Platform::CLI::GatewayFork::ForkSlash.parse("任务 --count 3 --mode any --deadline 600 --role reviewer")
    raise "parse failed: #{err}" unless parsed
    parsed.count.should eq(3)
    parsed.mode.should eq("any")
    parsed.deadline.should eq(600)
    parsed.role.should eq("reviewer")
    err.should be_nil
    _, e1 = ::Sebas::Platform::CLI::GatewayFork::ForkSlash.parse("任务 --count 0")
    e1.to_s.should contain("--count")
    _, e2 = ::Sebas::Platform::CLI::GatewayFork::ForkSlash.parse("任务 --mode firstSuccess")
    e2.to_s.should contain("all|any|allSettled")
    _, e3 = ::Sebas::Platform::CLI::GatewayFork::ForkSlash.parse("任务 --parent other")
    e3.to_s.should contain("--parent")
    _, e4 = ::Sebas::Platform::CLI::GatewayFork::ForkSlash.parse("任务 --window 5")
    e4.to_s.should contain("未知参数")
  end
end
