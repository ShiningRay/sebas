require "spec"
require "../../../src/platform/cli/gateway"

module Sebas
  # #632：gateway_dispatch.cr 等效屏幕行回归闸。
  # 口径取「逐行向上取整、不合并软换行块」的最保守算法——它求出的值不低于
  # tools/check_docs.rb 的 screen_lines（把行并成块后按块取整），因此只要这里
  # ≤400，仓库体量纪律的官方口径也一定 ≤400。
  def self.display_width(line : String) : Int32
    line.each_char.sum { |char| char.ord >= 0x2E80 ? 2 : 1 }
  end

  def self.screen_lines(lines : Array(String)) : Int32
    lines.sum { |line| Math.max(1, (display_width(line) + 99) // 100) }
  end

  describe "GatewayDispatch 体量纪律（#632）" do
    it "gateway_dispatch.cr 物理行与等效屏幕行都不超过 400" do
      path = Path[__DIR__, "../../../src/platform/cli/gateway_dispatch.cr"].normalize
      lines = File.read_lines(path)
      lines.size.should be <= 400
      Sebas.screen_lines(lines).should be <= 400
    end

    it "fork 命令面归属 GatewayFork（拆分回归：方法不得挪回 dispatch）" do
      gateway = ::Sebas::Platform::CLI::Gateway.allocate
      gateway.is_a?(::Sebas::Platform::CLI::GatewayFork).should be_true
      dispatch = File.read(Path[__DIR__, "../../../src/platform/cli/gateway_dispatch.cr"].normalize)
      dispatch.includes?("def handle_fork_command").should be_false
      fork = File.read(Path[__DIR__, "../../../src/platform/cli/gateway_fork.cr"].normalize)
      fork.includes?("def handle_fork_command").should be_true
    end
  end
end
