require "spec"
require "../../../src/platform/cli/command_registry"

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

      it "无参命令带参数不视为命令（/stop now 走聊天）" do
        lookup = ::Sebas::Platform::CLI::CommandRegistry.parse("/stop now")
        lookup.kind.not_a_command?.should be_true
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

      it "大写与空名不进入命令文法" do
        ["/Help", "/ stop", "/", "/-x"].each do |text|
          ::Sebas::Platform::CLI::CommandRegistry.parse(text).kind.not_a_command?.should be_true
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
        names.should eq(["help", "status", "new", "stop", "flush", "steer", "approve", "deny"])
        names.each { |name| name.should eq(::Sebas::Platform::CLI::CommandRegistry.canonical(name)) }
        elevated = ::Sebas::Platform::CLI::CommandRegistry.all.select(&.elevated?).map(&.name)
        elevated.should eq(["approve", "deny"])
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
    end
  end
end
