require "spec"
require "../../../src/orchestration/calendar/multi_target_transport"

# 多目标写传输（M7 #645）：一个 gateway 可配置多个日历集合，按三元组键分派。
private class RecordingTransport < ::Sebas::Orchestration::Calendar::ProjectionTransport
  getter probed = [] of String

  def initialize(@label : String)
  end

  def probe(target : ::Sebas::Orchestration::Calendar::ProjectionTarget) : ::Sebas::Orchestration::Calendar::CapabilityProbe?
    @probed << target.key
    ::Sebas::Orchestration::Calendar::CapabilityProbe.new("supported")
  end

  def write(target : ::Sebas::Orchestration::Calendar::ProjectionTarget,
            member : ::Sebas::Orchestration::Calendar::WriteMember,
            idempotency_key : String) : ::Sebas::Orchestration::Calendar::WriteOutcome
    ::Sebas::Orchestration::Calendar::WriteOutcome.new("created", "ref-#{@label}")
  end

  def revoke(target : ::Sebas::Orchestration::Calendar::ProjectionTarget,
             remote_ref : String, etag : String?) : ::Sebas::Orchestration::Calendar::RevokeOutcome
    ::Sebas::Orchestration::Calendar::RevokeOutcome.new("revoked")
  end
end

private def multi_target(account : String, collection : String) : ::Sebas::Orchestration::Calendar::ProjectionTarget
  ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", account, collection)
end

private def multi_member : ::Sebas::Orchestration::Calendar::WriteMember
  ::Sebas::Orchestration::Calendar::WriteMember.new("create", "commitment", "c1", "payload")
end

describe "多目标投影写传输（M7 #645）" do
  it "按目标分派到对应传输" do
    home = multi_target("icloud", "/123/calendars/home/")
    work = multi_target("icloud", "/123/calendars/work/")
    home_transport = RecordingTransport.new("home")
    work_transport = RecordingTransport.new("work")
    transport = ::Sebas::Orchestration::Calendar::MultiTargetTransport.new(
      {home.key => home_transport.as(::Sebas::Orchestration::Calendar::ProjectionTransport),
       work.key => work_transport.as(::Sebas::Orchestration::Calendar::ProjectionTransport)})

    transport.size.should eq(2)
    transport.write(home, multi_member, "key").remote_ref.should eq("ref-home")
    transport.write(work, multi_member, "key").remote_ref.should eq("ref-work")
    probe = transport.probe(work)
    raise "probe 未返回" if probe.nil?
    probe.writable?.should be_true
    work_transport.probed.should eq([work.key])
  end

  it "未登记的目标 fail-closed，不回落" do
    transport = ::Sebas::Orchestration::Calendar::MultiTargetTransport.new(
      {} of String => ::Sebas::Orchestration::Calendar::ProjectionTransport)
    error = expect_raises(::Sebas::Orchestration::Calendar::ProjectionError) do
      transport.write(multi_target("icloud", "/123/calendars/unknown/"), multi_member, "key")
    end
    error.code.should eq("unknown_target")
  end
end
