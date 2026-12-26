# spec-external-ok: 管理面 notices 命令服务用例（本地临时 SQLite，无外部网络）
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/admin/service/notices"
require "../../src/platform/store/store"
require "../../src/platform/config/reload"
require "../../src/orchestration/notices/notices"

private def notices_cmd_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-notices-cmd", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def notices_params(values : Hash(String, String)) : Hash(String, JSON::Any)
  result = {} of String => JSON::Any
  values.each { |key, value| result[key] = JSON::Any.new(value) }
  result
end

module Sebas
  describe "notices.broadcast / notices.list 命令服务（M12.6-WP3 #1067 E8/E9/E10）" do
    it "注册/路由/token 权威/未注入 501/入参闭集与校验失败不产生广播" do
      dir = notices_cmd_dir("register")
      store = Platform::Store::Store.new(dir / "sebas.db")
      begin
        Admin::Service::Commands.known?("notices.broadcast").should be_true
        Admin::Service::Commands.known?("notices.list").should be_true
        Admin::Service::Commands.auth_required?("notices.broadcast").should be_true
        Admin::Service::Commands.auth_required?("notices.list").should be_true
        Admin::Service::Commands.auth_required?("sessions.list").should be_false
        Admin::Service::Commands::REGISTRY.route_table["notices.broadcast"].should eq(
          ["POST", "/api/v1/notices.broadcast"])
        Admin::Service::Commands::REGISTRY.route_table["notices.list"].should eq(
          ["GET", "/api/v1/notices.list"])
        Admin::IPC::CAPABILITIES.should contain("notices.broadcast")
        Admin::IPC::CAPABILITIES.should contain("notices.list")

        unwired = Admin::Service::Commands.new(store, dir)
        %w[notices.broadcast notices.list].each do |command|
          result = unwired.call(command, {} of String => JSON::Any).should_not be_nil
          result.status.should eq(501)
          result.error.to_s.should contain("not wired")
        end

        cfg = Platform::Config::NoticesConfig.new(max_targets: 3, max_body_bytes: 256)
        seen = [] of Orchestration::Notices::Delivery
        service = Admin::Service::NoticesService.new(
          store,
          -> { ["main", "work", "ghost"] },
          -> { cfg },
          ->(delivery : Orchestration::Notices::Delivery) do
            seen << delivery
            Orchestration::Notices::AdmissionOutcome.accepted
          end
        )
        commands = Admin::Service::Commands.new(store, dir)
        commands.notices_service = service

        bad_cases = [
          {"body" => JSON::Any.new(nil)},
          {"body" => JSON::Any.new(123_i64)},
          {"body" => JSON::Any.new("")},
          {"body" => JSON::Any.new("   ")},
          {"body" => JSON::Any.new("x" * 257)},
          {"body" => JSON::Any.new("ok"), "severity" => JSON::Any.new("bogus")},
          {"body" => JSON::Any.new("ok"), "severity" => JSON::Any.new(5_i64)},
          {"body" => JSON::Any.new("ok"), "title" => JSON::Any.new("t" * 257)},
          {"body" => JSON::Any.new("ok"), "title" => JSON::Any.new(5_i64)},
          {"body" => JSON::Any.new("ok"), "kind" => JSON::Any.new("Bad Kind")},
          {"body" => JSON::Any.new("ok"), "kind" => JSON::Any.new(5_i64)},
          {"body" => JSON::Any.new("ok"), "broadcast_id" => JSON::Any.new("bad id!")},
          {"body" => JSON::Any.new("ok"), "broadcast_id" => JSON::Any.new(5_i64)},
          {"body" => JSON::Any.new("ok"), "extra" => JSON::Any.new(1_i64)},
          {"body" => JSON::Any.new("ok"), "source" => JSON::Any.new("agent")},
        ]
        bad_cases.each do |params|
          result = commands.call("notices.broadcast", params).should_not be_nil
          result.status.should eq(400)
          result.error.to_s.should_not be_empty
        end
        commands.call("notices.broadcast", {} of String => JSON::Any).try(&.status).should eq(400)
        store.broadcast_count.should eq(0_i64)
        store.delivery_count.should eq(0_i64)
        seen.should be_empty

        too_many = commands.call("notices.broadcast", {
          "body" => JSON::Any.new("ok"),
        }).should_not be_nil
        too_many.status.should eq(200)
        store.broadcast_count.should eq(1_i64)

        cfg = Platform::Config::NoticesConfig.new(max_targets: 2, max_body_bytes: 256)
        over_targets = commands.call("notices.broadcast", {
          "body" => JSON::Any.new("ok"),
        }).should_not be_nil
        over_targets.status.should eq(400)
        over_targets.error.to_s.should contain("max_targets")
        store.broadcast_count.should eq(1_i64)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "广播回执/幂等/409 冲突/部分失败/重试/自动 id/来源固定/上限热换" do
      dir = notices_cmd_dir("broadcast")
      store = Platform::Store::Store.new(dir / "sebas.db")
      begin
        cfg = Platform::Config::NoticesConfig.new(max_targets: 3, max_body_bytes: 4096)
        outcomes = {"main" => "accepted", "work" => "skipped", "ghost" => "rejected"}
        seen = [] of Orchestration::Notices::Delivery
        admit = ->(delivery : Orchestration::Notices::Delivery) do
          seen << delivery
          case outcomes[delivery.agent_id]?
          when "accepted"
            Orchestration::Notices::AdmissionOutcome.accepted("batch:#{delivery.agent_id}")
          when "skipped"
            Orchestration::Notices::AdmissionOutcome.skipped("unknown_agent")
          else
            Orchestration::Notices::AdmissionOutcome.rejected
          end
        end
        service = Admin::Service::NoticesService.new(
          store, -> { ["main", "work", "ghost"] }, -> { cfg }, admit
        )
        commands = Admin::Service::Commands.new(store, dir)
        commands.notices_service = service

        params = notices_params({
          "body"         => "维护正文-marker-1067",
          "severity"     => "warning",
          "title"        => "维护通知",
          "kind"         => "operator",
          "broadcast_id" => "bcast:cmd:1",
        }).merge({
          "type" => JSON::Any.new("notices.broadcast"),
          "id"   => JSON::Any.new("frame-1"),
        })
        first = commands.call("notices.broadcast", params).should_not be_nil
        first.status.should eq(200)
        payload = first.payload || raise "missing receipt"
        payload.keys.sort!.should eq(
          ["accepted", "broadcast_id", "duplicate", "rejected", "skipped", "total"])
        payload["broadcast_id"].as_s.should eq("bcast:cmd:1")
        payload["total"].as_i.should eq(3)
        payload["accepted"].as_i.should eq(1)
        payload["duplicate"].as_i.should eq(0)
        payload["rejected"].as_a.map(&.as_h).should eq([
          {"agent" => JSON::Any.new("ghost"), "reason" => JSON::Any.new("admission_rejected")} of String => JSON::Any,
        ])
        payload["skipped"].as_a.map(&.as_h).should eq([
          {"agent" => JSON::Any.new("work"), "reason" => JSON::Any.new("unknown_agent")} of String => JSON::Any,
        ])

        stored = store.broadcast("bcast:cmd:1")
        stored.kind.should eq("operator")
        stored.severity.should eq("warning")
        stored.title.should eq("维护通知")
        stored.body.should eq("维护正文-marker-1067")
        stored.source.should eq("operator")
        stored.targets_snapshot.should eq(["ghost", "main", "work"])
        store.deliveries("bcast:cmd:1").map(&.agent_id).should eq(["ghost", "main", "work"])
        seen.map(&.agent_id).should eq(["ghost", "main", "work"])
        seen.each do |delivery|
          delivery.delivery_id.should eq("notice:bcast:cmd:1:#{delivery.agent_id}")
          delivery.session_key.should eq("agent:#{delivery.agent_id}:internal:notice:system")
          delivery.channel_type.should eq("notice")
          delivery.peer.should eq("system")
          delivery.content.should contain("System notice (operator/warning): 维护通知")
          delivery.content.should contain("[notice: notice:bcast:cmd:1:#{delivery.agent_id}] [broadcast: bcast:cmd:1]")
        end

        # 同 id 同内容重发：已 accepted 计 duplicate 且不再调回调；skipped/rejected 目标重试。
        seen.clear
        outcomes["work"] = "accepted"
        outcomes["ghost"] = "skipped"
        retry_same = commands.call("notices.broadcast", params).should_not be_nil
        retry_same.status.should eq(200)
        retry_payload = retry_same.payload || raise "missing retry receipt"
        retry_payload["broadcast_id"].as_s.should eq("bcast:cmd:1")
        retry_payload["total"].as_i.should eq(3)
        retry_payload["accepted"].as_i.should eq(1)
        retry_payload["duplicate"].as_i.should eq(1)
        retry_payload["rejected"].as_a.size.should eq(0)
        retry_payload["skipped"].as_a.map(&.["agent"].as_s).should eq(["ghost"])
        seen.map(&.agent_id).should eq(["ghost", "work"])
        store.broadcast_count.should eq(1_i64)
        store.delivery("bcast:cmd:1", "work").status.should eq("accepted")
        store.delivery("bcast:cmd:1", "main").status.should eq("accepted")

        # 同 id 不同内容：409 conflict，不改广播/投递，不调回调。
        seen.clear
        conflict_params = params.merge({"body" => JSON::Any.new("不同正文")})
        conflict = commands.call("notices.broadcast", conflict_params).should_not be_nil
        conflict.status.should eq(409)
        conflict.code.should eq("broadcast_id_conflict")
        conflict.error.to_s.should contain("broadcast_id_conflict")
        seen.should be_empty
        store.broadcast_count.should eq(1_i64)
        store.broadcast("bcast:cmd:1").body.should eq("维护正文-marker-1067")

        # 无广播 id 自动生成；缺省 severity=info、kind=operator、title 可空。
        auto = commands.call("notices.broadcast", {
          "body" => JSON::Any.new("auto body"),
        }).should_not be_nil
        auto.status.should eq(200)
        auto_payload = auto.payload || raise "missing auto receipt"
        auto_id = auto_payload["broadcast_id"].as_s
        auto_id.should start_with("bcast:")
        Orchestration::Notices::Validation.valid_broadcast_id?(auto_id).should be_true
        auto_row = store.broadcast(auto_id)
        auto_row.severity.should eq("info")
        auto_row.kind.should eq("operator")
        auto_row.title.should be_nil
        auto_row.source.should eq("operator")

        # 上限快照随配置提供者热换：下一次发射使用新 max_body_bytes/max_targets。
        cfg = Platform::Config::NoticesConfig.new(max_targets: 3, max_body_bytes: 512)
        exact = commands.call("notices.broadcast", {
          "body" => JSON::Any.new("x" * 512),
        }).should_not be_nil
        exact.status.should eq(200)
        too_big = commands.call("notices.broadcast", {
          "body" => JSON::Any.new("x" * 513),
        }).should_not be_nil
        too_big.status.should eq(400)
        too_big.error.to_s.should contain("max_body_bytes")
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "notices.list 摘要/详情/limit/倒序/404/只读/无凭据" do
      dir = notices_cmd_dir("list")
      store = Platform::Store::Store.new(dir / "sebas.db")
      begin
        old_b = Orchestration::Notices::Broadcast.new(
          "bcast:list:old", "operator", "info", nil, "old-body-marker",
          "operator", "2026-12-25T01:00:00Z", ["main", "work"]
        )
        new_b = Orchestration::Notices::Broadcast.new(
          "bcast:list:new", "account.health", "warning", "健康提醒", "new-body-marker",
          "account.health", "2026-12-25T02:00:00Z", ["main"]
        )
        store.insert_broadcast(old_b)
        store.insert_broadcast(new_b)
        store.insert_delivery(Orchestration::Notices::BroadcastDelivery.new(
          old_b.broadcast_id, "main", old_b.delivery_id_for("main"), old_b.session_key_for("main"),
          "accepted", nil, "batch:old-main", "2026-12-25T01:00:01Z"
        ))
        store.insert_delivery(Orchestration::Notices::BroadcastDelivery.new(
          old_b.broadcast_id, "work", old_b.delivery_id_for("work"), old_b.session_key_for("work"),
          "skipped", "session_archived", nil, "2026-12-25T01:00:02Z"
        ))
        store.insert_delivery(Orchestration::Notices::BroadcastDelivery.new(
          new_b.broadcast_id, "main", new_b.delivery_id_for("main"), new_b.session_key_for("main"),
          "rejected", "admission_rejected", nil, "2026-12-25T02:00:01Z"
        ))

        commands = Admin::Service::Commands.new(store, dir)
        commands.notices_service = Admin::Service::NoticesService.new(store)

        summary = commands.call("notices.list", {} of String => JSON::Any).should_not be_nil
        summary.status.should eq(200)
        summary_payload = summary.payload || raise "missing list payload"
        summary_payload["broadcasts"].as_a.size.should eq(2)
        summary_payload["notices"].as_a.size.should eq(2)
        first = summary_payload["broadcasts"].as_a[0].as_h
        second = summary_payload["broadcasts"].as_a[1].as_h
        first["broadcast_id"].as_s.should eq("bcast:list:new")
        second["broadcast_id"].as_s.should eq("bcast:list:old")
        first["kind"].as_s.should eq("account.health")
        first["severity"].as_s.should eq("warning")
        first["title"].as_s.should eq("健康提醒")
        first["source"].as_s.should eq("account.health")
        first["created_at"].as_s.should eq("2026-12-25T02:00:00Z")
        first["total"].as_i.should eq(1)
        first["accepted"].as_i.should eq(0)
        first["rejected"].as_i.should eq(1)
        first["skipped"].as_i.should eq(0)
        first["counts"]["rejected"].as_i.should eq(1)
        second["title"].raw.should be_nil
        second["total"].as_i.should eq(2)
        second["accepted"].as_i.should eq(1)
        second["rejected"].as_i.should eq(0)
        second["skipped"].as_i.should eq(1)
        summary_payload.to_json.should_not contain("old-body-marker")
        summary_payload.to_json.should_not contain("new-body-marker")

        limited = commands.call("notices.list", {"limit" => JSON::Any.new(1_i64)}).should_not be_nil
        limited.status.should eq(200)
        limited.payload.try(&.["broadcasts"].as_a.size).should eq(1)
        limited.payload.try(&.["broadcasts"].as_a[0]["broadcast_id"].as_s).should eq("bcast:list:new")
        [0_i64, 201_i64, "abc", 1.5, true].each do |bad|
          res = commands.call("notices.list", {"limit" => JSON::Any.new(bad)}).should_not be_nil
          res.status.should eq(400)
          res.error.to_s.should contain("limit")
        end
        unknown_key = commands.call("notices.list", {"bogus" => JSON::Any.new(1_i64)}).should_not be_nil
        unknown_key.status.should eq(400)
        unknown_key.error.to_s.should contain("unknown field")

        detail = commands.call("notices.list", {
          "broadcast_id" => JSON::Any.new("bcast:list:new"),
        }).should_not be_nil
        detail.status.should eq(200)
        detail_payload = detail.payload || raise "missing detail payload"
        detail_payload["body"].as_s.should eq("new-body-marker")
        detail_payload["broadcast"]["body"].as_s.should eq("new-body-marker")
        detail_payload["title"].as_s.should eq("健康提醒")
        detail_payload["targets_snapshot"].as_a.map(&.as_s).should eq(["main"])
        deliveries = detail_payload["deliveries"].as_a
        deliveries.size.should eq(1)
        item = deliveries[0].as_h
        item.keys.sort!.should eq(
          ["agent_id", "batch_id", "delivery_id", "reason", "session_key", "status", "updated_at"])
        item["agent_id"].as_s.should eq("main")
        item["delivery_id"].as_s.should eq("notice:bcast:list:new:main")
        item["session_key"].as_s.should eq("agent:main:internal:notice:system")
        item["status"].as_s.should eq("rejected")
        item["reason"].as_s.should eq("admission_rejected")
        item["batch_id"].raw.should be_nil
        item["updated_at"].as_s.should eq("2026-12-25T02:00:01Z")
        detail_payload["total"].as_i.should eq(1)
        detail_payload["rejected"].as_i.should eq(1)
        detail_payload.to_json.should_not contain("secret")
        detail_payload.to_json.should_not contain("password")
        detail_payload.to_json.should_not contain("api_key")

        missing = commands.call("notices.list", {
          "broadcast_id" => JSON::Any.new("bcast:missing"),
        }).should_not be_nil
        missing.status.should eq(404)
        missing.code.should eq("not_found")
        missing.error.to_s.should contain("not_found")
        bad_id = commands.call("notices.list", {"broadcast_id" => JSON::Any.new(5_i64)}).should_not be_nil
        bad_id.status.should eq(400)
        blank_id = commands.call("notices.list", {"broadcast_id" => JSON::Any.new("  ")}).should_not be_nil
        blank_id.status.should eq(400)

        # 只读：list 前后广播/投递状态与更新时间不变。
        before_rows = store.deliveries("bcast:list:old").map { |row| {row.agent_id, row.status, row.reason, row.updated_at} }
        commands.call("notices.list", {"broadcast_id" => JSON::Any.new("bcast:list:old")})
        after_rows = store.deliveries("bcast:list:old").map { |row| {row.agent_id, row.status, row.reason, row.updated_at} }
        after_rows.should eq(before_rows)
        store.broadcast_count.should eq(2_i64)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "广播命令日志只记 broadcast_id/kind/状态计数，不记正文与标题" do
      dir = notices_cmd_dir("logs")
      store = Platform::Store::Store.new(dir / "sebas.db")
      backend = ::Log::MemoryBackend.new
      ::Log.builder.bind("sebas.admin.notices", ::Log::Severity::Trace, backend)
      begin
        cfg = Platform::Config::NoticesConfig.new
        service = Admin::Service::NoticesService.new(
          store, -> { ["main"] }, -> { cfg },
          ->(_delivery : Orchestration::Notices::Delivery) { Orchestration::Notices::AdmissionOutcome.accepted }
        )
        commands = Admin::Service::Commands.new(store, dir)
        commands.notices_service = service
        body_marker = "command-log-body-marker"
        title_marker = "command-log-title-marker"
        result = commands.call("notices.broadcast", {
          "body"         => JSON::Any.new(body_marker),
          "title"        => JSON::Any.new(title_marker),
          "broadcast_id" => JSON::Any.new("bcast:cmd:log"),
        }).should_not be_nil
        result.status.should eq(200)
        messages = backend.entries.map(&.message)
        joined = messages.join("\n")
        joined.should contain("notices.broadcast broadcast_id=bcast:cmd:log")
        joined.should contain("kind=operator")
        joined.should contain("total=1")
        joined.should contain("accepted=1")
        joined.should_not contain(body_marker)
        joined.should_not contain(title_marker)
      ensure
        ::Log.builder.unbind("sebas.admin.notices", ::Log::Severity::Trace, backend)
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
