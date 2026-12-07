require "spec"
require "file_utils"
require "../../../src/platform/store/store"
require "../../../src/orchestration/calendar/projection_revoke"

# 受控投影整批撤销用例（M7.1-WP2 #89）。
# 契约：calendar-adapter-contract.md §9.2 撤销状态机、§9.5 撤销审计、
# §9.7 失败与撤销语义。假 provider 回放，不联网。
#
# 验收主线来自卡面 #89：一批 5 条中 1 条撤销失败时，结果必须是
# 「4 成功 1 失败」，不是「全成功」。
def rv_target(collection_id : String = "sebas-calendar") : ::Sebas::Orchestration::Calendar::ProjectionTarget
  ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", "acct-1", collection_id)
end

def rv_member(subject : String, index : Int32) : ::Sebas::Orchestration::Calendar::WriteMember
  ::Sebas::Orchestration::Calendar::WriteMember.new(
    operation: "create",
    subject_type: "work_session",
    subject_id: subject,
    payload: %({"summary":"#{subject}","subject":"#{subject}"}),
    remote_ref: nil
  )
end

def rv_request(members : Array(::Sebas::Orchestration::Calendar::WriteMember),
               target : ::Sebas::Orchestration::Calendar::ProjectionTarget = rv_target) : ::Sebas::Orchestration::Calendar::WriteRequest
  ::Sebas::Orchestration::Calendar::WriteRequest.new(
    target: target,
    source_type: "commitment",
    source_id: "cmt-77",
    decided_at: "2026-12-07T00:00:00Z",
    approved_by: "operator",
    members: members
  )
end

def rv_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-projection-revoke-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def rv_batch(store : ::Sebas::Platform::Store::Store,
             batch_id : String) : ::Sebas::Platform::Store::ProjectionBatchRow
  store.projection_batch(batch_id) || raise "批次 #{batch_id} 不存在"
end

module Sebas
  module Orchestration
    module Calendar
      # 可注入撤销结果的假 provider
      class RevokeTransport < ProjectionTransport
        getter revokes = [] of String
        property conflict_refs = [] of String
        property absent_refs = [] of String
        property fail_refs = [] of String

        def probe(target : ProjectionTarget) : CapabilityProbe?
          CapabilityProbe.new("supported")
        end

        def write(target : ProjectionTarget, member : WriteMember,
                  idempotency_key : String) : WriteOutcome
          WriteOutcome.new("created", "remote-#{member.subject_id}", "etag-1")
        end

        def revoke(target : ProjectionTarget, remote_ref : String, etag : String?) : RevokeOutcome
          @revokes << remote_ref
          return RevokeOutcome.new("conflicted", etag, "conflicted") if @conflict_refs.includes?(remote_ref)
          return RevokeOutcome.new("absent") if @absent_refs.includes?(remote_ref)
          raise ProjectionError.new("远端拒绝撤销", "remote_error") if @fail_refs.includes?(remote_ref)
          RevokeOutcome.new("revoked", etag)
        end
      end

      describe "受控投影整批撤销（M7.1-WP2 #89）" do
        it "5 条中 1 条撤销失败时如实报 4 成功 1 失败，批次 revoke_failed" do
          store = rv_store("partial")
          transport = RevokeTransport.new
          members = (0...5).map { |index| rv_member("ws-#{index}", index) }
          batch_id = ProjectionWriter.new(store, transport, enabled: true)
            .write(rv_request(members)).batch_id
          transport.fail_refs = ["remote-ws-3"]

          report = ProjectionRevoker.new(store, transport, enabled: true).revoke(batch_id, "operator")

          report.counts["revoked"].should eq 4
          report.counts["failed"].should eq 1
          report.status.should eq "revoke_failed"
          report.fully_revoked?.should be_false
          report.failures.map(&.subject_id).should eq ["ws-3"]

          stored = rv_batch(store, batch_id)
          stored.status.should eq "revoke_failed"
          stored.revoked_by.should eq "operator"
          stored.revoked_at.should_not be_nil
        end

        it "远端版本不一致的成员标 conflicted，不覆盖手工修改" do
          store = rv_store("conflict")
          transport = RevokeTransport.new
          batch_id = ProjectionWriter.new(store, transport, enabled: true)
            .write(rv_request((0...3).map { |index| rv_member("ws-#{index}", index) })).batch_id
          transport.conflict_refs = ["remote-ws-1"]

          report = ProjectionRevoker.new(store, transport, enabled: true).revoke(batch_id, "operator")

          report.counts["conflicted"].should eq 1
          report.counts["revoked"].should eq 2
          member = store.projection_members(batch_id).find! { |candidate| candidate.subject_id == "ws-1" }
          member.revoke_state.should eq "pending"
          member.sync_state.should eq "conflicted"
          rv_batch(store, batch_id).status.should eq "revoke_failed"
        end

        it "从未写成的成员记 skipped，不发远端撤销" do
          store = rv_store("skipped")
          transport = RevokeTransport.new
          batch_id = ProjectionWriter.new(store, transport, enabled: true)
            .write(rv_request((0...2).map { |index| rv_member("ws-#{index}", index) })).batch_id
          transport.revokes.clear
          # 把其中一条改成从未写入的失败态（模拟部分失败批次的成员）
          failed = store.projection_members(batch_id).first
          store.update_projection_member_result!(failed.member_id, "failed", nil, nil, "remote_error")

          report = ProjectionRevoker.new(store, transport, enabled: true).revoke(batch_id, "operator")

          report.counts["skipped"].should eq 1
          report.counts["revoked"].should eq 1
          transport.revokes.should eq ["remote-ws-1"]
          report.status.should eq "revoked"
        end

        it "远端已无对象时按已撤销记账并留 already_absent 证据" do
          store = rv_store("absent")
          transport = RevokeTransport.new
          batch_id = ProjectionWriter.new(store, transport, enabled: true)
            .write(rv_request([rv_member("ws-0", 0)])).batch_id
          transport.absent_refs = ["remote-ws-0"]

          report = ProjectionRevoker.new(store, transport, enabled: true).revoke(batch_id, "operator")

          report.counts["revoked"].should eq 1
          report.members.first.error_code.should eq "already_absent"
          report.status.should eq "revoked"
        end

        it "关闭开关时零远端请求" do
          store = rv_store("disabled")
          transport = RevokeTransport.new
          batch_id = ProjectionWriter.new(store, transport, enabled: true)
            .write(rv_request([rv_member("ws-0", 0)])).batch_id
          transport.revokes.clear

          error = expect_raises(ProjectionError) do
            ProjectionRevoker.new(store, transport, enabled: false).revoke(batch_id, "operator")
          end
          error.code.should eq "projection_disabled"
          transport.revokes.should be_empty
          rv_batch(store, batch_id).status.should eq "committed"
        end

        it "重复撤销幂等，不产生第二次远端删除" do
          store = rv_store("idempotent")
          transport = RevokeTransport.new
          batch_id = ProjectionWriter.new(store, transport, enabled: true)
            .write(rv_request((0...2).map { |index| rv_member("ws-#{index}", index) })).batch_id
          revoker = ProjectionRevoker.new(store, transport, enabled: true)
          revoker.revoke(batch_id, "operator")
          calls = transport.revokes.size

          again = revoker.revoke(batch_id, "operator")

          again.status.should eq "revoked"
          again.counts["revoked"].should eq 2
          transport.revokes.size.should eq calls
        end

        it "拒绝未知批次、空发起人与不可撤销状态" do
          store = rv_store("guards")
          transport = RevokeTransport.new
          batch_id = ProjectionWriter.new(store, transport, enabled: true)
            .write(rv_request([rv_member("ws-0", 0)])).batch_id
          revoker = ProjectionRevoker.new(store, transport, enabled: true)

          expect_raises(ProjectionError, /不存在/) { revoker.revoke("missing", "operator") }
          expect_raises(ProjectionError, /发起人/) { revoker.revoke(batch_id, "  ") }

          store.set_projection_batch_status!(batch_id, "committing")
          error = expect_raises(ProjectionError) { revoker.revoke(batch_id, "operator") }
          error.code.should eq "batch_not_revocable"
          transport.revokes.should be_empty
        end

        it "目标不在允许清单时 fail-closed" do
          store = rv_store("allowlist")
          transport = RevokeTransport.new
          batch_id = ProjectionWriter.new(store, transport, enabled: true)
            .write(rv_request([rv_member("ws-0", 0)])).batch_id

          error = expect_raises(ProjectionError) do
            ProjectionRevoker.new(store, transport, enabled: true, allowed_targets: [rv_target("other")])
              .revoke(batch_id, "operator")
          end
          error.code.should eq "target_not_allowed"
          transport.revokes.should be_empty
        end
      end
    end
  end
end
