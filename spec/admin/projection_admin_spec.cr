require "spec"
require "file_utils"
require "json"
require "http/client"
require "../../src/admin/projection_admin"
require "../../src/orchestration/calendar/projection_revoke"
require "../../src/admin/ipc/server"
require "../../src/admin/tui/client"
require "../../src/admin/http/server"
require "../../src/platform/store/store"
require "../../src/channels/registry"
require "../../src/orchestration/approvals/approvals" # IPC server 类型注解依赖
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/agents/agents"
require "../../src/sessions/compaction/compactor"
require "../../src/sessions/scheduling/steer"

# 受控投影管理面 spec（M7.1-WP2 #89）：命令闭集语义、撤销的如实渲染
# （4 成功 1 失败）、审计查询过滤、IPC/HTTP 双入口与鉴权、未装配 fail-closed。

def pa_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-pa-admin-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def pa_params(hash : Hash(String, JSON::Any) = {} of String => JSON::Any) : ::JSON::Any
  ::JSON::Any.new(hash)
end

def pa_s(value : String) : JSON::Any
  JSON::Any.new(value)
end

PA_ADMIN = ::Sebas::Admin::ProjectionAdmin

def pa_batch(store : ::Sebas::Platform::Store::Store,
             batch_id : String) : ::Sebas::Platform::Store::ProjectionBatchRow
  store.projection_batch(batch_id) || raise "批次 #{batch_id} 不存在"
end

module Sebas
  # 管理面 spec 的假 provider：写全成功，撤销按 ref 注入失败
  class ProjectionAdminSpecTransport < ::Sebas::Orchestration::Calendar::ProjectionTransport
    property fail_refs = [] of String

    def probe(target : ::Sebas::Orchestration::Calendar::ProjectionTarget) : ::Sebas::Orchestration::Calendar::CapabilityProbe?
      ::Sebas::Orchestration::Calendar::CapabilityProbe.new("supported")
    end

    def write(target : ::Sebas::Orchestration::Calendar::ProjectionTarget,
              member : ::Sebas::Orchestration::Calendar::WriteMember,
              idempotency_key : String) : ::Sebas::Orchestration::Calendar::WriteOutcome
      ::Sebas::Orchestration::Calendar::WriteOutcome.new("created", "remote-#{member.subject_id}", "etag-1")
    end

    def revoke(target : ::Sebas::Orchestration::Calendar::ProjectionTarget,
               remote_ref : String, etag : String?) : ::Sebas::Orchestration::Calendar::RevokeOutcome
      raise ::Sebas::Orchestration::Calendar::ProjectionError.new("远端拒绝撤销", "remote_error") if @fail_refs.includes?(remote_ref)
      ::Sebas::Orchestration::Calendar::RevokeOutcome.new("revoked", etag)
    end
  end

  describe "projection admin face (M7.1-WP2 #89)" do
    it "list：按状态与批次查询，渲染计数；非法参数 400" do
      store = pa_store
      transport = ProjectionAdminSpecTransport.new
      target = ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", "acct-1", "sebas-calendar")
      members = (0...2).map do |index|
        ::Sebas::Orchestration::Calendar::WriteMember.new(
          operation: "create", subject_type: "work_session",
          subject_id: "ws-#{index}", payload: %({"summary":"#{index}"}), remote_ref: nil
        )
      end
      batch_id = ::Sebas::Orchestration::Calendar::ProjectionWriter.new(store, transport, enabled: true).write(
        ::Sebas::Orchestration::Calendar::WriteRequest.new(target: target, source_type: "commitment", source_id: "cmt-1",
          decided_at: "2026-12-07T00:00:00Z", approved_by: "operator", members: members)
      ).batch_id

      admin = PA_ADMIN.new(store)
      code, body = admin.handle("projections.list", pa_params)
      code.should eq(200)
      parsed = JSON.parse(body)
      parsed["batches"].as_a.size.should eq(1)
      parsed["batches"].as_a.first["counts"]["written"].as_i.should eq(2)
      parsed["batches"].as_a.first["batch_id"].as_s.should eq(batch_id)

      # 按批次精确查
      _, one = admin.handle("projections.list", pa_params({"batch_id" => pa_s(batch_id)}))
      JSON.parse(one)["batches"].as_a.size.should eq(1)
      # 状态不匹配 → 空
      _, none = admin.handle("projections.list", pa_params({"status" => pa_s("revoked")}))
      JSON.parse(none)["batches"].as_a.size.should eq(0)

      admin.handle("projections.list", pa_params({"limit" => JSON::Any.new(0_i64)})).first.should eq(400)
      admin.handle("projections.list", pa_params({"since" => pa_s("2026-12-07")})).first.should eq(400)
    end

    it "revoke：一批 5 条 1 条失败时如实渲染 4 成功 1 失败" do
      store = pa_store
      transport = ProjectionAdminSpecTransport.new
      target = ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", "acct-1", "sebas-calendar")
      members = (0...5).map do |index|
        ::Sebas::Orchestration::Calendar::WriteMember.new(
          operation: "create", subject_type: "work_session",
          subject_id: "ws-#{index}", payload: %({"summary":"#{index}"}), remote_ref: nil
        )
      end
      batch_id = ::Sebas::Orchestration::Calendar::ProjectionWriter.new(store, transport, enabled: true).write(
        ::Sebas::Orchestration::Calendar::WriteRequest.new(target: target, source_type: "commitment", source_id: "cmt-2",
          decided_at: "2026-12-07T00:00:00Z", approved_by: "operator", members: members)
      ).batch_id
      transport.fail_refs = ["remote-ws-3"]

      admin = PA_ADMIN.new(store, ::Sebas::Orchestration::Calendar::ProjectionRevoker.new(store, transport, enabled: true))
      code, body = admin.handle("projections.revoke",
        pa_params({"batch_id" => pa_s(batch_id), "actor" => pa_s("operator")}))
      code.should eq(200)
      parsed = JSON.parse(body)
      parsed["counts"]["revoked"].as_i.should eq(4)
      parsed["counts"]["failed"].as_i.should eq(1)
      parsed["fully_revoked"].as_bool.should be_false
      parsed["members"].as_a.size.should eq(5)
      parsed["members"].as_a.count { |entry| entry["outcome"].as_s == "failed" }.should eq(1)

      # 审计可回读：revoked_by/revoked_at 落库
      stored = pa_batch(store, batch_id)
      stored.status.should eq "revoke_failed"
      stored.revoked_by.should eq "operator"
    end

    it "list/revoke：写路径带「实验/未验证」标注，已验证 provider 不带" do
      store = pa_store
      transport = ProjectionAdminSpecTransport.new
      writer = ::Sebas::Orchestration::Calendar::ProjectionWriter.new(store, transport, enabled: true)
      members = [::Sebas::Orchestration::Calendar::WriteMember.new(
        operation: "create", subject_type: "work_session",
        subject_id: "ws-0", payload: %({"summary":"0"}), remote_ref: nil
      )]
      unverified = writer.write(::Sebas::Orchestration::Calendar::WriteRequest.new(
        target: ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", "acct-1", "sebas-calendar"),
        source_type: "commitment", source_id: "cmt-uv", decided_at: "2026-12-07T00:00:00Z",
        approved_by: "operator", members: members
      )).batch_id
      verified = writer.write(::Sebas::Orchestration::Calendar::WriteRequest.new(
        target: ::Sebas::Orchestration::Calendar::ProjectionTarget.new("microsoft", "acct-1", "sebas-calendar"),
        source_type: "commitment", source_id: "cmt-v", decided_at: "2026-12-07T00:00:00Z",
        approved_by: "operator", members: members
      )).batch_id

      admin = PA_ADMIN.new(store)
      _, body = admin.handle("projections.list", pa_params)
      rows = JSON.parse(body)["batches"].as_a
      caldav = rows.find { |row| row["batch_id"].as_s == unverified } || raise "缺 caldav 批次"
      microsoft = rows.find { |row| row["batch_id"].as_s == verified } || raise "缺 microsoft 批次"
      caldav["verification"]["experimental"].as_bool.should be_true
      caldav["verification"]["status"].as_s.should eq "experimental_unverified"
      caldav["verification"]["label"].as_s.should contain "实验/未验证"
      microsoft["verification"]["experimental"].as_bool.should be_false
      microsoft["verification"]["status"].as_s.should eq "verified_l4"

      revoker = ::Sebas::Orchestration::Calendar::ProjectionRevoker.new(store, transport, enabled: true)
      _, revoked_body = PA_ADMIN.new(store, revoker).handle("projections.revoke",
        pa_params({"batch_id" => pa_s(unverified), "actor" => pa_s("operator")}))
      JSON.parse(revoked_body)["verification"]["experimental"].as_bool.should be_true
    end

    it "revoke：未装配撤销器 503；非法参数 400/404；停用 503" do
      store = pa_store
      transport = ProjectionAdminSpecTransport.new
      target = ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", "acct-1", "sebas-calendar")
      member = ::Sebas::Orchestration::Calendar::WriteMember.new(
        operation: "create", subject_type: "work_session",
        subject_id: "ws-0", payload: %({"summary":"0"}), remote_ref: nil
      )
      batch_id = ::Sebas::Orchestration::Calendar::ProjectionWriter.new(store, transport, enabled: true).write(
        ::Sebas::Orchestration::Calendar::WriteRequest.new(target: target, source_type: "commitment", source_id: "cmt-3",
          decided_at: "2026-12-07T00:00:00Z", approved_by: "operator", members: [member])
      ).batch_id

      unwired = PA_ADMIN.new(store)
      unwired.handle("projections.revoke", pa_params({"batch_id" => pa_s(batch_id), "actor" => pa_s("x")})).first.should eq(503)

      admin = PA_ADMIN.new(store, ::Sebas::Orchestration::Calendar::ProjectionRevoker.new(store, transport, enabled: false))
      code, body = admin.handle("projections.revoke",
        pa_params({"batch_id" => pa_s(batch_id), "actor" => pa_s("x")}))
      code.should eq(503)
      JSON.parse(body)["code"].as_s.should eq "projection_disabled"

      wired = PA_ADMIN.new(store, ::Sebas::Orchestration::Calendar::ProjectionRevoker.new(store, transport, enabled: true))
      wired.handle("projections.revoke", pa_params({"batch_id" => pa_s(batch_id)})).first.should eq(400)
      wired.handle("projections.revoke", pa_params({"batch_id" => pa_s("missing"), "actor" => pa_s("x")})).first.should eq(404)
    end

    it "IPC 双入口：读匿名、写未认证被拒、认证放行" do
      store = pa_store
      transport = ProjectionAdminSpecTransport.new
      target = ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", "acct-1", "sebas-calendar")
      member = ::Sebas::Orchestration::Calendar::WriteMember.new(
        operation: "create", subject_type: "work_session",
        subject_id: "ws-0", payload: %({"summary":"0"}), remote_ref: nil
      )
      batch_id = ::Sebas::Orchestration::Calendar::ProjectionWriter.new(store, transport, enabled: true).write(
        ::Sebas::Orchestration::Calendar::WriteRequest.new(target: target, source_type: "commitment", source_id: "cmt-4",
          decided_at: "2026-12-07T00:00:00Z", approved_by: "operator", members: [member])
      ).batch_id

      admin = PA_ADMIN.new(store, ::Sebas::Orchestration::Calendar::ProjectionRevoker.new(store, transport, enabled: true))
      data_dir = Path[Dir.tempdir, "sebas-pa-admin-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.projection_admin_handler = ->(command : String, params : JSON::Any) { admin.handle(command, params) }
      server.listen
      begin
        anon = TCPSocket.new("127.0.0.1", server.port)
        anon.sync = true
        anon.read_timeout = 3.seconds
        anon.puts({type: "hello", protocol: "sebas.ipc", version: 1,
                   caps: [] of String, token: "wrong-token"}.to_json)
        anon.gets
        anon.puts({type: "projections.list", id: "p1"}.to_json)
        read = JSON.parse(anon.gets || raise "no reply")
        read["ok"].as_bool.should be_true

        anon.puts({type: "projections.revoke", id: "p2", batch_id: batch_id, actor: "x"}.to_json)
        denied = JSON.parse(anon.gets || raise "no reply")
        denied["ok"].as_bool.should be_false
        denied["error"].as_s.should contain("authenticated")

        authed = Admin::TUI::Client.new(server.discovery_path)
        authed.handshake.should_not be_nil
        revoked = authed.request("projections.revoke",
          {"batch_id" => JSON::Any.new(batch_id), "actor" => JSON::Any.new("operator")}).should_not be_nil
        revoked["ok"].as_bool.should be_true
        revoked["payload"]["counts"]["revoked"].as_i.should eq(1)
        anon.close
        authed.close
      ensure
        server.close
      end
    end

    it "HTTP 入口：未带 token 401；带 token 读放行、撤销写放行" do
      store = pa_store
      transport = ProjectionAdminSpecTransport.new
      target = ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", "acct-1", "sebas-calendar")
      member = ::Sebas::Orchestration::Calendar::WriteMember.new(
        operation: "create", subject_type: "work_session",
        subject_id: "ws-0", payload: %({"summary":"0"}), remote_ref: nil
      )
      batch_id = ::Sebas::Orchestration::Calendar::ProjectionWriter.new(store, transport, enabled: true).write(
        ::Sebas::Orchestration::Calendar::WriteRequest.new(target: target, source_type: "commitment", source_id: "cmt-5",
          decided_at: "2026-12-07T00:00:00Z", approved_by: "operator", members: [member])
      ).batch_id

      admin = PA_ADMIN.new(store, ::Sebas::Orchestration::Calendar::ProjectionRevoker.new(store, transport, enabled: true))
      tap = Admin::IPC::EventTap.new
      server = Admin::HTTP::Server.new(Channels::Registry.new, tap, "127.0.0.1", 0,
        "token", "secret-token") { {} of String => JSON::Any }
      server.projection_admin = admin
      server.listen
      begin
        base = "http://127.0.0.1:#{server.port}"
        HTTP::Client.get("#{base}/api/v1/projections.list").status_code.should eq(401)

        headers = HTTP::Headers{"Authorization" => "Bearer secret-token"}
        ok = HTTP::Client.get("#{base}/api/v1/projections.list", headers)
        ok.status_code.should eq(200)
        JSON.parse(ok.body)["batches"].as_a.size.should eq(1)

        revoked = HTTP::Client.post("#{base}/api/v1/projections.revoke", headers,
          %({"batch_id": "#{batch_id}", "actor": "operator"}))
        revoked.status_code.should eq(200)
        JSON.parse(revoked.body)["counts"]["revoked"].as_i.should eq(1)
      ensure
        server.close
      end
    end
  end
end
