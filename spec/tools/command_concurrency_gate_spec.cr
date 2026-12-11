require "spec"
require "../../src/tools/command/concurrency_gate"

# M8.4-WP4 #499：并发闸（契约 §12-2）——超限立即拒绝、不排队。
describe Sebas::Tools::Command::ConcurrencyGate do
  it "占槽到上限后拒绝，释放后可复用" do
    gate = Sebas::Tools::Command::ConcurrencyGate.new(1)
    gate.try_acquire.should be_true
    gate.active.should eq(1)
    gate.try_acquire.should be_false
    gate.release
    gate.active.should eq(0)
    gate.try_acquire.should be_true
    gate.release
  end

  it "多槽位：limit=2 时第三个才拒" do
    gate = Sebas::Tools::Command::ConcurrencyGate.new(2)
    gate.try_acquire.should be_true
    gate.try_acquire.should be_true
    gate.try_acquire.should be_false
    gate.release
    gate.try_acquire.should be_true
    gate.release
    gate.release
  end
end
