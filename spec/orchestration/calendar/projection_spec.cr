require "spec"
require "file_utils"
require "../../../src/platform/store/store"
require "../../../src/orchestration/calendar/projection"

# 受控投影写端口用例（M7.1-WP1 #88）。
# 契约：calendar-adapter-contract.md §9.2 批次身份、§9.3 幂等键、
# §9.4 启停、§9.7 部分失败与不确定态。全部用假 provider 回放，不联网。
def proj_target(collection_id : String = "sebas-calendar") : ::Sebas::Orchestration::Calendar::ProjectionTarget
  ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", "acct-1", collection_id)
end

def proj_member(subject : String, index : Int32 = 0,
                operation : String = "create") : ::Sebas::Orchestration::Calendar::WriteMember
  ::Sebas::Orchestration::Calendar::WriteMember.new(
    operation: operation,
    subject_type: "work_session",
    subject_id: subject,
    payload: %({"summary":"时段 #{index}","subject":"#{subject}"}),
    remote_ref: operation == "create" ? nil : "remote-#{subject}"
  )
end

def proj_request(members : Array(::Sebas::Orchestration::Calendar::WriteMember),
                 target : ::Sebas::Orchestration::Calendar::ProjectionTarget = proj_target) : ::Sebas::Orchestration::Calendar::WriteRequest
  ::Sebas::Orchestration::Calendar::WriteRequest.new(
    target: target,
    source_type: "commitment",
    source_id: "cmt-42",
    decided_at: "2026-12-07T00:00:00Z",
    approved_by: "operator",
    members: members
  )
end

def proj_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-projection-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

module Sebas
  module Orchestration
    module Calendar
      # 记录型假 provider：既能回放成功，也能按 subject 注入失败或超时
      class RecordingProjectionTransport < ProjectionTransport
        getter writes = [] of NamedTuple(target: String, operation: String, subject: String, key: String)
        getter probe_calls = 0
        property probe_result : CapabilityProbe? = CapabilityProbe.new("supported")
        property fail_subjects = {} of String => String
        property timeout_subjects = [] of String
        getter revokes = [] of NamedTuple(target: String, ref: String, etag: String?)
        property conflict_refs = [] of String
        property absent_refs = [] of String
        property fail_revoke_code : String? = nil
        # 按 subject 注入指定结局（#647）：conflicted/absent/deleted 等原先落不进
        # result 白名单，只能从传输层注入才复现得出来。
        property outcomes = {} of String => ::Sebas::Orchestration::Calendar::WriteOutcome

        def probe(target : ProjectionTarget) : CapabilityProbe?
          @probe_calls += 1
          @probe_result
        end

        def write(target : ProjectionTarget, member : WriteMember, idempotency_key : String) : WriteOutcome
          if timeout_subjects.includes?(member.subject_id)
            raise ::IO::TimeoutError.new("模拟读写超时")
          end
          if code = fail_subjects[member.subject_id]?
            raise ProjectionError.new("远端拒绝 #{member.subject_id}", code)
          end
          @writes << {target: target.key, operation: member.operation,
                      subject: member.subject_id, key: idempotency_key}
          if outcome = @outcomes[member.subject_id]?
            return outcome
          end
          WriteOutcome.new("created", "remote-#{member.subject_id}", "etag-#{@writes.size}")
        end

        def revoke(target : ProjectionTarget, remote_ref : String, etag : String?) : RevokeOutcome
          @revokes << {target: target.key, ref: remote_ref, etag: etag}
          if code = @fail_revoke_code
            raise ProjectionError.new("远端拒绝撤销 #{remote_ref}", code)
          end
          return RevokeOutcome.new("conflicted", etag, "conflicted") if @conflict_refs.includes?(remote_ref)
          return RevokeOutcome.new("absent") if @absent_refs.includes?(remote_ref)
          RevokeOutcome.new("revoked", etag)
        end
      end

      describe "受控投影写端口（M7.1-WP1 #88）" do
        it "首次写入把成员全部投影并落 committed" do
          store = proj_store("first")
          transport = RecordingProjectionTransport.new
          writer = ProjectionWriter.new(store, transport, enabled: true)
          report = writer.write(proj_request([proj_member("ws-1", 0), proj_member("ws-2", 1)]))

          report.committed?.should be_true
          report.members.size.should eq 2
          report.members.each(&.ok?.should(be_true))
          report.batch_id.empty?.should be_false
          transport.writes.size.should eq 2
          transport.writes[0][:operation].should eq "create"

          batch = store.projection_batch(report.batch_id) || raise "缺少批次快照"
          batch.status.should eq "committed"
          batch.approved_by.should eq "operator"
          batch.decided_at.should eq "2026-12-07T00:00:00Z"
          store.close
        end

        it "重放同一请求不产生第二条远端实体" do
          store = proj_store("replay")
          transport = RecordingProjectionTransport.new
          writer = ProjectionWriter.new(store, transport, enabled: true)
          request = proj_request([proj_member("ws-1", 0)])

          first = writer.write(request)
          second = writer.write(request)

          second.batch_id.should eq first.batch_id
          second.members.size.should eq 1
          second.members[0].result.should eq "created"
          transport.writes.size.should eq 1
          transport.probe_calls.should eq 1
          store.close
        end

        it "幂等键由批次内不变量派生，重放保持同一键" do
          store = proj_store("idem-key")
          transport = RecordingProjectionTransport.new
          writer = ProjectionWriter.new(store, transport, enabled: true)
          request = proj_request([proj_member("ws-1", 0)])

          writer.write(request)
          writer.write(request)
          transport.writes.size.should eq 1
          transport.writes[0][:key].size.should eq 64
          members = store.projection_members(ProjectionIdentity.batch_id(request))
          members[0].idempotency_key.should eq transport.writes[0][:key]
          store.close
        end

        it "部分失败落 partial_failure，成功成员保留、失败成员可重试" do
          store = proj_store("partial")
          transport = RecordingProjectionTransport.new
          transport.fail_subjects = {"ws-2" => "remote_rejected"}
          writer = ProjectionWriter.new(store, transport, enabled: true)

          report = writer.write(proj_request([proj_member("ws-1", 0), proj_member("ws-2", 1)]))

          report.status.should eq "partial_failure"
          report.members[0].result.should eq "created"
          report.members[1].result.should eq "failed"
          report.members[1].error_code.should eq "remote_rejected"
          report.failures.size.should eq 1
          transport.writes.size.should eq 1

          # 重试只对失败成员发起，键不变
          transport.fail_subjects = {} of String => String
          retried = writer.retry(report.batch_id)
          retried.status.should eq "committed"
          transport.writes.size.should eq 2
          transport.writes[1][:subject].should eq "ws-2"
          store.projection_members(report.batch_id)[1].idempotency_key.should eq transport.writes[1][:key]
          store.projection_members(report.batch_id)[1].attempt.should eq 2
          store.close
        end

        it "停用时拒绝写入且不落任何批次" do
          store = proj_store("disabled")
          transport = RecordingProjectionTransport.new
          writer = ProjectionWriter.new(store, transport, enabled: false)

          error = expect_raises(ProjectionError) { writer.write(proj_request([proj_member("ws-1")])) }
          error.code.should eq "projection_disabled"
          transport.writes.size.should eq 0
          transport.probe_calls.should eq 0
          store.projection_batches.empty?.should be_true
          store.close
        end

        it "目标不在允许清单时拒绝写入" do
          store = proj_store("allowlist")
          transport = RecordingProjectionTransport.new
          writer = ProjectionWriter.new(store, transport, enabled: true,
            allowed_targets: [proj_target("another-collection")])

          error = expect_raises(ProjectionError) { writer.write(proj_request([proj_member("ws-1")])) }
          error.code.should eq "target_not_allowed"
          transport.writes.size.should eq 0
          store.close
        end

        it "能力探测失败时 fail-closed 不写" do
          store = proj_store("probe-nil")
          transport = RecordingProjectionTransport.new
          transport.probe_result = nil
          writer = ProjectionWriter.new(store, transport, enabled: true)

          error = expect_raises(ProjectionError) { writer.write(proj_request([proj_member("ws-1")])) }
          error.code.should eq "capability_probe_failed"
          transport.writes.size.should eq 0
          store.projection_batches.empty?.should be_true
          store.close
        end

        it "能力未宣称条件写时 fail-closed 不写" do
          store = proj_store("probe-unclaimed")
          transport = RecordingProjectionTransport.new
          transport.probe_result = CapabilityProbe.new("unclaimed")
          writer = ProjectionWriter.new(store, transport, enabled: true)

          error = expect_raises(ProjectionError) { writer.write(proj_request([proj_member("ws-1")])) }
          error.code.should eq "write_not_supported"
          transport.writes.size.should eq 0
          store.close
        end

        it "超时落 unknown 而不是成功，重试可再次发起" do
          store = proj_store("timeout")
          transport = RecordingProjectionTransport.new
          transport.timeout_subjects = ["ws-1"]
          writer = ProjectionWriter.new(store, transport, enabled: true)

          report = writer.write(proj_request([proj_member("ws-1")]))
          report.status.should eq "failed"
          report.members[0].result.should eq "unknown"
          report.members[0].error_code.should eq "timeout"

          transport.timeout_subjects = [] of String
          retried = writer.retry(report.batch_id)
          retried.status.should eq "committed"
          retried.members[0].result.should eq "created"
          store.close
        end

        it "update 缺 remote_ref 时拒绝" do
          store = proj_store("update-no-ref")
          transport = RecordingProjectionTransport.new
          writer = ProjectionWriter.new(store, transport, enabled: true)
          member = WriteMember.new(operation: "update", subject_type: "work_session",
            subject_id: "ws-1", payload: %({"summary":"改期"}))

          error = expect_raises(ProjectionError) { writer.write(proj_request([member])) }
          error.code.should eq "missing_remote_ref"
          transport.writes.size.should eq 0
          store.close
        end

        it "空批次被拒绝" do
          store = proj_store("empty")
          transport = RecordingProjectionTransport.new
          writer = ProjectionWriter.new(store, transport, enabled: true)

          error = expect_raises(ProjectionError) { writer.write(proj_request([] of ::Sebas::Orchestration::Calendar::WriteMember)) }
          error.code.should eq "empty_batch"
          store.close
        end

        it "审计字段可追溯到批次与批准人" do
          store = proj_store("audit")
          transport = RecordingProjectionTransport.new
          writer = ProjectionWriter.new(store, transport, enabled: true)
          report = writer.write(proj_request([proj_member("ws-1", 0)]))

          members = store.projection_members(report.batch_id)
          members.size.should eq 1
          members[0].idempotency_key.empty?.should be_false
          members[0].payload_digest.size.should eq 64
          members[0].result.should eq "created"
          members[0].revoke_state.should eq "not_applicable"
          members[0].remote_ref.should eq "remote-ws-1"
          (store.projection_batch(report.batch_id) || raise "缺少批次快照").source_id.should eq "cmt-42"
          store.close
        end
      end
    end
  end

  describe "投影成员结局白名单（#647）" do
    it "冲突写入落 conflicted 并保留 error_code" do
      store = proj_store("conflict")
      transport = ::Sebas::Orchestration::Calendar::RecordingProjectionTransport.new
      transport.outcomes["ws-1"] = ::Sebas::Orchestration::Calendar::WriteOutcome.new("conflicted", "remote-ws-1", "etag-1", "conflicted")
      writer = ::Sebas::Orchestration::Calendar::ProjectionWriter.new(store, transport, enabled: true)

      # 一条成功一条冲突 → partial_failure（全失败才是 failed）
      report = writer.write(proj_request([proj_member("ws-0", 0), proj_member("ws-1", 1)]))
      report.committed?.should be_false

      members = store.projection_members(report.batch_id)
      members.size.should eq 2
      member = members.find! { |row| row.subject_id == "ws-1" }
      member.result.should eq "conflicted"
      member.error_code.should eq "conflicted"
      member.remote_etag.should eq "etag-1"
      (store.projection_batch(report.batch_id) || raise "缺少批次").status.should eq "partial_failure"
      store.close
    end

    it "删除成功落 deleted 且批次算提交" do
      store = proj_store("deleted")
      transport = ::Sebas::Orchestration::Calendar::RecordingProjectionTransport.new
      transport.outcomes["ws-2"] = ::Sebas::Orchestration::Calendar::WriteOutcome.new("deleted", "remote-ws-2")
      writer = ::Sebas::Orchestration::Calendar::ProjectionWriter.new(store, transport, enabled: true)

      report = writer.write(proj_request([proj_member("ws-2", 0, "delete")]))
      report.committed?.should be_true

      member = store.projection_members(report.batch_id)[0]
      member.result.should eq "deleted"
      member.error_code.should be_nil
      store.close
    end

    it "目标已不存在落 absent 且批次失败" do
      store = proj_store("absent")
      transport = ::Sebas::Orchestration::Calendar::RecordingProjectionTransport.new
      transport.outcomes["ws-3"] = ::Sebas::Orchestration::Calendar::WriteOutcome.new("absent", nil, nil, "absent")
      writer = ::Sebas::Orchestration::Calendar::ProjectionWriter.new(store, transport, enabled: true)

      report = writer.write(proj_request([proj_member("ws-3", 0, "update")]))
      report.committed?.should be_false

      member = store.projection_members(report.batch_id)[0]
      member.result.should eq "absent"
      member.error_code.should eq "absent"
      (store.projection_batch(report.batch_id) || raise "缺少批次").status.should eq "failed"
      store.close
    end
  end
end
