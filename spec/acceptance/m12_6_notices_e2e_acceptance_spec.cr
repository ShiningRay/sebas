# frozen_string_literal: true

# spec-external-ok: M12.6-WP6 独立验收，仅临时目录/真实本地 Gateway + store/调度 + 捕获型 Provider +
# 127.0.0.1 IPC/HTTP；不访问外部网络、真实渠道或真实 provider。
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "db"
require "sqlite3"
require "../support/m12_6_acceptance_support"
require "../../src/platform/store/schema_migrations"

describe "M12.6-WP6 独立验收：广播/通知全链 E1–E16（隔离 Gateway）" do
  it "E1/E5/E6/E8/E9/E14 隔离 Gateway：admin 广播全链、notice 会话隔离、IPC/HTTP 同形、幂等/409、list 与日志脱敏" do
    dir = M126Acc.tmp_dir("admin-e2e")
    previous = ::Sebas::Platform::Config::CURRENT.get
    token = "tok-m126-e2e"
    main = M126CaptureProvider.new(["main notice done"])
    work = M126CaptureProvider.new(["work notice done"])
    yaml = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(max_targets: 10, max_body_bytes: 4096),
      http_token: token
    )
    gateway = M126Acc.build_gateway(dir, yaml) do |agent, _key|
      agent.model == "fake/main" ? main.as(::Sebas::Providers::Provider) : work.as(::Sebas::Providers::Provider)
    end
    begin
      gateway.run
      # token 必需：HTTP 无/错 token 401；IPC 无 token 拒绝。
      M126Acc.http_post(gateway, "/api/v1/notices.broadcast", %({"body":"x"}), nil)
        .status_code.should eq(401)
      M126Acc.http_get(gateway, "/api/v1/notices.list", "wrong").status_code.should eq(401)
      raw = M126Acc.ipc_raw_no_token(gateway, "notices.list")
      raw["ok"].as_bool.should be_false
      raw["error"].as_s.should contain("authenticated")

      # 隔离夹具：主会话与协作会话已有内容，广播不得混入。
      collab_key = "agent:main:internal:collaboration:work"
      main_user_key = "agent:main:email:acc:peer"
      gateway.store.append_transcript(collab_key, "user", "collab-marker-only")
      gateway.store.append_transcript(main_user_key, "user", "main-marker-only")

      body_marker = "m126-body-marker-fullchain"
      title_marker = "m126-title-marker"
      broadcast_id = "bcast:m126:full"
      log_lines = ""
      M126Acc.capture_log("sebas.admin.notices", "sebas.gateway") do |backend|
        ipc_res = M126Acc.ipc_request(gateway, "notices.broadcast", {
          "body"         => ::JSON::Any.new(body_marker),
          "title"        => ::JSON::Any.new(title_marker),
          "severity"     => ::JSON::Any.new("warning"),
          "kind"         => ::JSON::Any.new("operator"),
          "broadcast_id" => ::JSON::Any.new(broadcast_id),
        })
        ipc_res["ok"].as_bool.should be_true
        receipt = ipc_res["payload"]
        receipt.as_h.keys.sort!.should eq(
          ["accepted", "broadcast_id", "duplicate", "rejected", "skipped", "total"])
        receipt["broadcast_id"].as_s.should eq(broadcast_id)
        receipt["total"].as_i.should eq(2)
        receipt["accepted"].as_i.should eq(2)
        receipt["duplicate"].as_i.should eq(0)
        receipt["rejected"].as_a.should be_empty
        receipt["skipped"].as_a.should be_empty

        broadcast_row = gateway.store.broadcast(broadcast_id)
        broadcast_row.targets_snapshot.should eq(["main", "work"])
        broadcast_row.source.should eq("operator")
        broadcast_row.severity.should eq("warning")
        broadcast_row.title.should eq(title_marker)
        broadcast_row.body.should eq(body_marker)
        deliveries = gateway.store.deliveries(broadcast_id)
        deliveries.map(&.agent_id).should eq(["main", "work"])
        deliveries.each do |delivery|
          delivery.status.should eq("accepted")
          delivery.delivery_id.should eq("notice:#{broadcast_id}:#{delivery.agent_id}")
          delivery.session_key.should eq(M126Acc.notice_key(delivery.agent_id))
        end

        M126Acc.wait_until(10.seconds) do
          gateway.store.intent_status("notice:#{broadcast_id}:main") == "done" &&
            gateway.store.intent_status("notice:#{broadcast_id}:work") == "done" &&
            gateway.store.transcripts(M126Acc.notice_key("main")).any? { |row| row.role == "agent" } &&
            gateway.store.transcripts(M126Acc.notice_key("work")).any? { |row| row.role == "agent" }
        end.should be_true
        log_lines = backend.entries.map(&.message).join("\n")
      end

      log_lines.should contain("notices.broadcast broadcast_id=#{broadcast_id}")
      log_lines.should contain("kind=operator")
      log_lines.should_not contain(body_marker)
      log_lines.should_not contain(title_marker)

      main_key = M126Acc.notice_key("main")
      work_key = M126Acc.notice_key("work")
      main_rows = gateway.store.transcripts(main_key)
      work_rows = gateway.store.transcripts(work_key)
      main_rows.count { |row| row.role == "user" }.should eq(1)
      main_rows.count { |row| row.role == "agent" }.should eq(1)
      work_rows.count { |row| row.role == "user" }.should eq(1)
      work_rows.count { |row| row.role == "agent" }.should eq(1)
      (main_rows.find { |row| row.role == "agent" } || raise "missing main reply").content.should eq("main notice done")
      (work_rows.find { |row| row.role == "agent" } || raise "missing work reply").content.should eq("work notice done")

      main_user = main_rows.find { |row| row.role == "user" } || raise "missing main notice row"
      main_user.content.should contain("System notice (operator/warning): #{title_marker}")
      main_user.content.should contain(body_marker)
      main_user.content.should contain("[notice: notice:#{broadcast_id}:main] [broadcast: #{broadcast_id}]")
      main_user.content.should_not contain("from_agent")
      main_user.content.should_not contain("expect_reply")
      main_user.content.should_not contain("notice:#{broadcast_id}:work")
      source = main_user.source || raise "missing notice source"
      source.channel.should eq("notice")
      source.account.should eq("internal")
      source.peer.should eq("system")
      work_user = work_rows.find { |row| row.role == "user" } || raise "missing work notice row"
      work_user.content.should_not contain("notice:#{broadcast_id}:main")

      main.seen_text.should contain("[source channel=notice account=internal peer=system")
      main.seen_text.should contain(body_marker)
      main.seen_text.should contain("[notice: notice:#{broadcast_id}:main] [broadcast: #{broadcast_id}]")
      main.seen_text.should_not contain("notice:#{broadcast_id}:work")
      work.seen_text.should_not contain("notice:#{broadcast_id}:main")

      # 会话词表/kind/source 标记/隔离/filter。
      ::Sebas::Platform::Store::SessionKey.kind_for(main_key).should eq("notice")
      ::Sebas::Platform::Store::SessionKey.source_parts(main_key).should be_nil
      ::Sebas::Admin::IPC::SessionFilterParser::KINDS.should contain("notice")
      ::Sebas::Sessions::Scheduling::RESERVED_SOURCES.should contain("notice")
      ::Sebas::Sessions::Scheduling.reserved_source?("notice").should be_true
      ::Sebas::Sessions::Scheduling.injectable_source?("notice").should be_false
      gateway.lifecycle_store.get(main_key).try(&.kind).should eq("notice")
      gateway.lifecycle_store.get(work_key).try(&.kind).should eq("notice")
      gateway.store.transcripts(collab_key).map(&.content).should eq(["collab-marker-only"])
      gateway.store.transcripts(main_user_key).map(&.content).should eq(["main-marker-only"])

      notice_list = M126Acc.ipc_request(gateway, "sessions.list", {
        "kind" => ::JSON::Any.new("notice"),
      })
      notice_list["ok"].as_bool.should be_true
      notice_entries = notice_list["payload"]["entries"].as_a
      notice_entries.map(&.["session_key"].as_s).sort!.should eq([main_key, work_key].sort)
      notice_entries.each do |entry|
        entry["kind"].as_s.should eq("notice")
        entry["source"].raw.should be_nil
        entry["fork_id"].raw.should be_nil
      end
      non_notice = M126Acc.ipc_request(gateway, "sessions.list", {
        "kind" => ::JSON::Any.new("!notice"),
      })
      non_notice["ok"].as_bool.should be_true
      non_notice_keys = non_notice["payload"]["entries"].as_a.map(&.["session_key"].as_s)
      non_notice_keys.should contain(collab_key)
      non_notice_keys.should contain(main_user_key)
      non_notice_keys.should_not contain(main_key)
      non_notice_keys.should_not contain(work_key)
      default_list = M126Acc.ipc_request(gateway, "sessions.list", {} of String => ::JSON::Any)
      default_keys = default_list["payload"]["entries"].as_a.map(&.["session_key"].as_s)
      default_keys.should contain(main_key)
      default_keys.should contain(collab_key)
      default_keys.should contain(main_user_key)

      # 同 id 同内容经 HTTP 重发：duplicate、不新建广播/投递、不重复 turn/transcript。
      same_body = {
        "body"         => body_marker,
        "title"        => title_marker,
        "severity"     => "warning",
        "kind"         => "operator",
        "broadcast_id" => broadcast_id,
      }.to_json
      main_calls = main.call_count
      work_calls = work.call_count
      same = M126Acc.http_post(gateway, "/api/v1/notices.broadcast", same_body, token)
      same.status_code.should eq(200)
      same_receipt = ::JSON.parse(same.body)
      same_receipt.as_h.keys.sort!.should eq(
        ["accepted", "broadcast_id", "duplicate", "rejected", "skipped", "total"])
      same_receipt["total"].as_i.should eq(2)
      same_receipt["accepted"].as_i.should eq(0)
      same_receipt["duplicate"].as_i.should eq(2)
      same_receipt["rejected"].as_a.should be_empty
      same_receipt["skipped"].as_a.should be_empty
      sleep 150.milliseconds
      main.call_count.should eq(main_calls)
      work.call_count.should eq(work_calls)
      gateway.store.broadcast_count.should eq(1_i64)
      gateway.store.delivery_count(broadcast_id).should eq(2_i64)
      gateway.store.transcripts(main_key).count { |row| row.role == "user" }.should eq(1)
      gateway.store.transcripts(main_key).count { |row| row.role == "agent" }.should eq(1)

      # 同 id 不同内容：409 conflict，不产生广播/投递/回调。
      conflict_body = {
        "body"         => "different-body",
        "title"        => title_marker,
        "severity"     => "warning",
        "kind"         => "operator",
        "broadcast_id" => broadcast_id,
      }.to_json
      conflict = M126Acc.http_post(gateway, "/api/v1/notices.broadcast", conflict_body, token)
      conflict.status_code.should eq(409)
      conflict_json = ::JSON.parse(conflict.body)
      conflict_json["error"].as_s.should contain("broadcast_id_conflict")
      gateway.store.broadcast_count.should eq(1_i64)
      gateway.store.broadcast(broadcast_id).body.should eq(body_marker)

      # list IPC/HTTP 同形、摘要/详情形状、只读、无凭据。
      ipc_list = M126Acc.ipc_request(gateway, "notices.list", {} of String => ::JSON::Any)
      ipc_list["ok"].as_bool.should be_true
      http_list = M126Acc.http_get(gateway, "/api/v1/notices.list", token)
      http_list.status_code.should eq(200)
      ::JSON.parse(http_list.body).should eq(ipc_list["payload"])
      payload = ipc_list["payload"]
      payload["broadcasts"].as_a.size.should eq(1)
      payload["notices"].as_a.should eq(payload["broadcasts"].as_a)
      summary = payload["broadcasts"].as_a.first
      summary["broadcast_id"].as_s.should eq(broadcast_id)
      summary["kind"].as_s.should eq("operator")
      summary["severity"].as_s.should eq("warning")
      summary["title"].as_s.should eq(title_marker)
      summary["source"].as_s.should eq("operator")
      summary["total"].as_i.should eq(2)
      summary["accepted"].as_i.should eq(2)
      summary["rejected"].as_i.should eq(0)
      summary["skipped"].as_i.should eq(0)
      summary["counts"]["total"].as_i.should eq(2)
      payload.to_json.should_not contain(body_marker)

      before_rows = gateway.store.deliveries(broadcast_id).map { |delivery| {delivery.status, delivery.reason, delivery.updated_at} }
      detail_ipc = M126Acc.ipc_request(gateway, "notices.list", {
        "broadcast_id" => ::JSON::Any.new(broadcast_id),
      })
      detail_ipc["ok"].as_bool.should be_true
      detail_http = M126Acc.http_get(gateway,
        "/api/v1/notices.list?broadcast_id=#{broadcast_id}", token)
      detail_http.status_code.should eq(200)
      ::JSON.parse(detail_http.body).should eq(detail_ipc["payload"])
      detail = detail_ipc["payload"]
      detail["body"].as_s.should eq(body_marker)
      detail["broadcast"]["body"].as_s.should eq(body_marker)
      detail_deliveries = detail["deliveries"].as_a
      detail_deliveries.map(&.["agent_id"].as_s).should eq(["main", "work"])
      detail_deliveries.each do |item|
        item.as_h.keys.sort!.should eq(
          ["agent_id", "batch_id", "delivery_id", "reason", "session_key", "status", "updated_at"])
        item["status"].as_s.should eq("accepted")
        item["reason"].raw.should be_nil
        item["batch_id"].as_s.should_not be_empty
      end
      detail.to_json.should_not contain("secret")
      detail.to_json.should_not contain("password")
      after_rows = gateway.store.deliveries(broadcast_id).map { |delivery| {delivery.status, delivery.reason, delivery.updated_at} }
      after_rows.should eq(before_rows)
      gateway.store.broadcast_count.should eq(1_i64)

      missing = M126Acc.http_get(gateway, "/api/v1/notices.list?broadcast_id=bcast:missing", token)
      missing.status_code.should eq(404)
      ::JSON.parse(missing.body)["error"].as_s.should contain("not_found")
    ensure
      M126Acc.close_gateway(gateway, dir, previous)
    end
  end

  it "E1/E2/E3/E8/E9/E10 部分失败/重试/重启：archived skipped、容量 rejected、热更新仅重试失败目标、重启幂等" do
    dir = M126Acc.tmp_dir("partial-retry-restart")
    previous = ::Sebas::Platform::Config::CURRENT.get
    token = "tok-m126-partial"
    main = M126CaptureProvider.new(["main partial ok"])
    work = M126CaptureProvider.new(["work partial ok"])
    archive_provider = M126CaptureProvider.new(["archive should not run"])
    limited = "session:\n  batch_mode: queue\n  queue: { max_pending_bytes: 1 }"
    initial_agents = [{"main", ""}, {"work", limited}, {"archive", ""}]
    fixed_agents = [{"main", ""}, {"work", ""}, {"archive", ""}]
    initial_yaml = M126Acc.config_yaml(
      agents: initial_agents,
      notices: M126Acc.notices_yaml(max_targets: 10, max_body_bytes: 4096),
      http_token: token
    )
    fixed_yaml = M126Acc.config_yaml(
      agents: fixed_agents,
      notices: M126Acc.notices_yaml(max_targets: 10, max_body_bytes: 4096),
      http_token: token
    )
    config_path = dir / "config.yaml"
    gateway = M126Acc.build_gateway(dir, initial_yaml, config_path) do |agent, _key|
      case agent.model
      when "fake/main"
        main.as(::Sebas::Providers::Provider)
      when "fake/work"
        work.as(::Sebas::Providers::Provider)
      else
        archive_provider.as(::Sebas::Providers::Provider)
      end
    end
    begin
      archive_key = M126Acc.notice_key("archive")
      gateway.lifecycle_store.touch(archive_key, "archive", "notice")
      gateway.lifecycle_store.archive(archive_key).should be_true
      gateway.run

      broadcast_id = "bcast:m126:partial"
      body_marker = "partial-body-marker"
      title_marker = "partial-title-marker"
      params = {
        "body"         => ::JSON::Any.new(body_marker),
        "title"        => ::JSON::Any.new(title_marker),
        "severity"     => ::JSON::Any.new("warning"),
        "kind"         => ::JSON::Any.new("operator"),
        "broadcast_id" => ::JSON::Any.new(broadcast_id),
      }
      first = M126Acc.ipc_request(gateway, "notices.broadcast", params)
      first["ok"].as_bool.should be_true
      receipt = first["payload"]
      receipt["total"].as_i.should eq(3)
      receipt["accepted"].as_i.should eq(1)
      receipt["duplicate"].as_i.should eq(0)
      receipt["rejected"].as_a.map(&.as_h).should eq([
        {"agent" => ::JSON::Any.new("work"), "reason" => ::JSON::Any.new("admission_rejected")} of String => ::JSON::Any,
      ])
      receipt["skipped"].as_a.map(&.as_h).should eq([
        {"agent" => ::JSON::Any.new("archive"), "reason" => ::JSON::Any.new("session_archived")} of String => ::JSON::Any,
      ])

      broadcast_row = gateway.store.broadcast(broadcast_id)
      broadcast_row.targets_snapshot.should eq(["archive", "main", "work"])
      gateway.store.deliveries(broadcast_id).map { |delivery| "#{delivery.agent_id}:#{delivery.status}:#{delivery.reason}" }.should eq([
        "archive:skipped:session_archived",
        "main:accepted:",
        "work:rejected:admission_rejected",
      ])
      M126Acc.wait_until(10.seconds) do
        gateway.store.intent_status("notice:#{broadcast_id}:main") == "done" &&
          gateway.store.transcripts(M126Acc.notice_key("main")).any? { |row| row.role == "agent" }
      end.should be_true
      main.call_count.should eq(1)
      work.call_count.should eq(0)
      archive_provider.call_count.should eq(0)
      gateway.store.intent_status("notice:#{broadcast_id}:work").should be_nil
      gateway.store.intent_status("notice:#{broadcast_id}:archive").should be_nil
      gateway.store.session_input?("notice:#{broadcast_id}:work").should be_false
      gateway.store.session_input?("notice:#{broadcast_id}:archive").should be_false
      gateway.store.transcripts(M126Acc.notice_key("work")).should be_empty
      gateway.store.transcripts(M126Acc.notice_key("archive")).should be_empty
      main_before = gateway.store.delivery(broadcast_id, "main")
      created_at_before = broadcast_row.created_at

      # 修复 work 的队列策略后重发同 id/同内容：main 计 duplicate 不重跑；work 重试成功；
      # archive 仍 archived 保持 skipped。
      reloader = gateway.reload_manager || raise "missing reload manager"
      reloader.reload_from_content(fixed_yaml).accepted.should be_true
      same_body = {
        "body"         => body_marker,
        "title"        => title_marker,
        "severity"     => "warning",
        "kind"         => "operator",
        "broadcast_id" => broadcast_id,
      }.to_json
      retry_res = M126Acc.http_post(gateway, "/api/v1/notices.broadcast", same_body, token)
      retry_res.status_code.should eq(200)
      retry_receipt = ::JSON.parse(retry_res.body)
      retry_receipt["total"].as_i.should eq(3)
      retry_receipt["accepted"].as_i.should eq(1)
      retry_receipt["duplicate"].as_i.should eq(1)
      retry_receipt["rejected"].as_a.should be_empty
      retry_receipt["skipped"].as_a.map(&.as_h).should eq([
        {"agent" => ::JSON::Any.new("archive"), "reason" => ::JSON::Any.new("session_archived")} of String => ::JSON::Any,
      ])
      M126Acc.wait_until(10.seconds) do
        gateway.store.intent_status("notice:#{broadcast_id}:work") == "done" &&
          gateway.store.transcripts(M126Acc.notice_key("work")).any? { |row| row.role == "agent" }
      end.should be_true
      sleep 100.milliseconds
      main.call_count.should eq(1)
      work.call_count.should eq(1)
      archive_provider.call_count.should eq(0)
      main_after = gateway.store.delivery(broadcast_id, "main")
      main_after.status.should eq("accepted")
      main_after.batch_id.should eq(main_before.batch_id)
      main_after.updated_at.should eq(main_before.updated_at)
      gateway.store.delivery(broadcast_id, "work").status.should eq("accepted")
      gateway.store.delivery(broadcast_id, "work").reason.should be_nil
      gateway.store.delivery(broadcast_id, "archive").status.should eq("skipped")
      gateway.store.transcripts(M126Acc.notice_key("main")).count { |row| row.role == "user" }.should eq(1)
      gateway.store.transcripts(M126Acc.notice_key("main")).count { |row| row.role == "agent" }.should eq(1)
      gateway.store.transcripts(M126Acc.notice_key("work")).count { |row| row.role == "user" }.should eq(1)
      gateway.store.transcripts(M126Acc.notice_key("work")).count { |row| row.role == "agent" }.should eq(1)
      gateway.store.transcripts(archive_key).should be_empty

      # 重启后同 id/同内容重发：仍为 1 条广播/3 条投递，accepted 目标计 duplicate，无新 turn。
      gateway.shutdown
      main2 = M126CaptureProvider.new(["must not run main2"])
      work2 = M126CaptureProvider.new(["must not run work2"])
      archive2 = M126CaptureProvider.new(["must not run archive2"])
      gateway = M126Acc.build_gateway(dir, fixed_yaml, config_path) do |agent, _key|
        case agent.model
        when "fake/main"
          main2.as(::Sebas::Providers::Provider)
        when "fake/work"
          work2.as(::Sebas::Providers::Provider)
        else
          archive2.as(::Sebas::Providers::Provider)
        end
      end
      gateway.run
      restart_res = M126Acc.ipc_request(gateway, "notices.broadcast", params)
      restart_res["ok"].as_bool.should be_true
      restart_receipt = restart_res["payload"]
      restart_receipt["total"].as_i.should eq(3)
      restart_receipt["accepted"].as_i.should eq(0)
      restart_receipt["duplicate"].as_i.should eq(2)
      restart_receipt["rejected"].as_a.should be_empty
      restart_receipt["skipped"].as_a.map(&.as_h).should eq([
        {"agent" => ::JSON::Any.new("archive"), "reason" => ::JSON::Any.new("session_archived")} of String => ::JSON::Any,
      ])
      sleep 120.milliseconds
      main2.call_count.should eq(0)
      work2.call_count.should eq(0)
      archive2.call_count.should eq(0)
      gateway.store.broadcast_count.should eq(1_i64)
      gateway.store.delivery_count(broadcast_id).should eq(3_i64)
      gateway.store.broadcast(broadcast_id).created_at.should eq(created_at_before)
      gateway.store.broadcast(broadcast_id).body.should eq(body_marker)

      detail = M126Acc.ipc_request(gateway, "notices.list", {
        "broadcast_id" => ::JSON::Any.new(broadcast_id),
      })
      detail["ok"].as_bool.should be_true
      detail_payload = detail["payload"]
      detail_payload["total"].as_i.should eq(3)
      detail_payload["accepted"].as_i.should eq(2)
      detail_payload["skipped"].as_i.should eq(1)
      detail_payload["rejected"].as_i.should eq(0)
      detail_payload["deliveries"].as_a.map { |delivery| "#{delivery["agent_id"].as_s}:#{delivery["status"].as_s}:#{delivery["reason"].raw}" }.should eq([
        "archive:skipped:session_archived",
        "main:accepted:",
        "work:accepted:",
      ])
    ensure
      gateway.shutdown rescue nil
      ::Sebas::Platform::Config::CURRENT.set(previous)
      M126Acc.cleanup(dir)
    end
  end

  it "E4 旧库 v22→当前迁移：旧数据不变、新表/索引/约束生效、重开库可回读广播与投递" do
    dir = M126Acc.tmp_dir("migration-v22")
    path = dir / "sebas.db"
    db = ::DB.open("sqlite3:#{path.to_s.gsub('\\', '/')}?initial_pool_size=1&max_pool_size=1")
    begin
      migrations = ::Sebas::Platform::Store::MIGRATIONS.select { |migration| migration.version <= 22 }
      migrations.last.version.should eq(22)
      ::Sebas::Platform::Store::SchemaMigrator.migrate(db, migrations).should eq((1..22).to_a)
      db.exec(
        "INSERT INTO memos (key, value, created_at) VALUES (?, ?, ?)",
        "legacy:m126", "legacy-memo-value", "2026-12-01T00:00:00Z"
      )
    ensure
      db.close
    end
    previous = ::Sebas::Platform::Config::CURRENT.get
    yaml = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(max_targets: 10, max_body_bytes: 4096),
      http_token: "tok-m126-migrate"
    )
    main = M126CaptureProvider.new(["main migrate ok"])
    work = M126CaptureProvider.new(["work migrate ok"])
    gateway = M126Acc.build_gateway(dir, yaml) do |agent, _key|
      agent.model == "fake/main" ? main.as(::Sebas::Providers::Provider) : work.as(::Sebas::Providers::Provider)
    end
    begin
      gateway.store.db.scalar("SELECT value FROM memos WHERE key = ?", "legacy:m126")
        .should eq("legacy-memo-value")
      ::Sebas::Platform::Store::SchemaMigrator.current_version(gateway.store.db)
        .should eq(::Sebas::Platform::Store::MIGRATIONS.last.version)
      indexes = gateway.store.db.query_all(
        "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name IN ('broadcasts','broadcast_deliveries') ORDER BY name",
        as: String
      )
      indexes.should contain("idx_broadcasts_created_at")
      indexes.should contain("idx_broadcast_deliveries_status")

      seed = ::Sebas::Orchestration::Notices::Broadcast.new(
        "bcast:m126:migrate", "operator", "warning", "migrate", "migrate body",
        "operator", ::Time.utc.to_rfc3339, ["work", "main", "main"]
      )
      gateway.store.create_broadcast_with_deliveries(seed, seed.fingerprint).should be_true
      seed.targets_snapshot.should_not be_nil
      gateway.store.broadcast("bcast:m126:migrate").targets_snapshot.should eq(["main", "work"])
      expect_raises(::SQLite3::Exception) { gateway.store.insert_broadcast(seed) }
      expect_raises(::SQLite3::Exception) do
        gateway.store.db.exec(
          "INSERT INTO broadcasts (broadcast_id, fingerprint, kind, severity, title, body, source, created_at, targets_snapshot) " \
          "VALUES ('bcast:m126:bad-sev', 'fp', 'operator', 'fatal', NULL, 'b', 'operator', '2026-01-01T00:00:00Z', '[]')"
        )
      end
      expect_raises(::SQLite3::Exception) do
        gateway.store.db.exec(
          "UPDATE broadcast_deliveries SET status = 'pending' " \
          "WHERE broadcast_id = 'bcast:m126:migrate' AND agent_id = 'main'"
        )
      end
      expect_raises(::SQLite3::Exception) do
        gateway.store.db.exec(
          "UPDATE broadcast_deliveries SET status = 'accepted', reason = 'admission_rejected' " \
          "WHERE broadcast_id = 'bcast:m126:migrate' AND agent_id = 'main'"
        )
      end

      gateway.ipc.commands.notices_service.should_not be_nil
      admin = gateway.ipc.commands.call("notices.broadcast", {
        "body"         => ::JSON::Any.new("migrate admin body"),
        "broadcast_id" => ::JSON::Any.new("bcast:m126:migrate-admin"),
      }).should_not be_nil
      admin.status.should eq(200)
      gateway.store.broadcast("bcast:m126:migrate-admin").targets_snapshot.should eq(["main", "work"])
      gateway.store.deliveries("bcast:m126:migrate-admin").map(&.status).should eq(["accepted", "accepted"])

      gateway.shutdown
      reopened = ::Sebas::Platform::Store::Store.new(path)
      begin
        reopened.db.scalar("SELECT value FROM memos WHERE key = ?", "legacy:m126")
          .should eq("legacy-memo-value")
        reopened.broadcast("bcast:m126:migrate").targets_snapshot.should eq(["main", "work"])
        reopened.broadcast("bcast:m126:migrate-admin").body.should eq("migrate admin body")
        reopened.deliveries("bcast:m126:migrate-admin").map(&.status).should eq(["accepted", "accepted"])
        reopened.broadcast_count.should eq(2_i64)
      ensure
        reopened.close
      end
    ensure
      gateway.shutdown rescue nil
      ::Sebas::Platform::Config::CURRENT.set(previous)
      M126Acc.cleanup(dir)
    end
  end

  it "E6 单向与 hops/max_hops：notice turn collab_hops=0，后续 message_agent 0→1，max_hops 不被绕过，无回投" do
    dir = M126Acc.tmp_dir("hops")
    previous = ::Sebas::Platform::Config::CURRENT.get
    work = M126CaptureProvider.new([
      M126Acc.tool_call("main", "relay from notice"),
      "notice done",
    ])
    main = M126CaptureProvider.new([
      M126Acc.tool_call("work", "reply back"),
      "main done",
    ])
    yaml = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(max_targets: 10, max_body_bytes: 4096),
      max_hops: 1
    )
    gateway = M126Acc.build_gateway(dir, yaml) do |agent, _key|
      agent.model == "fake/main" ? main.as(::Sebas::Providers::Provider) : work.as(::Sebas::Providers::Provider)
    end
    begin
      gateway.run
      delivery = M126Acc.delivery(
        "bcast:m126:hops", "work", title: "hops title", body: "hops body"
      )
      outcome = gateway.admit_notice(delivery)
      outcome.status.should eq("accepted")
      outcome.batch_id.should_not be_nil
      work_key = M126Acc.notice_key("work")
      main_collab = "agent:main:internal:collaboration:work"
      work_collab_back = "agent:work:internal:collaboration:main"
      M126Acc.wait_until(10.seconds) do
        gateway.store.intent_status(delivery.delivery_id) == "done" &&
          gateway.store.transcripts(main_collab).any? { |row| row.role == "agent" && row.content == "main done" }
      end.should be_true
      sleep 120.milliseconds

      work.seen.size.should eq(2)
      main.seen.size.should eq(2)
      work.seen_text.should contain("[source channel=notice account=internal peer=system")
      work.seen_text.should contain("System notice (operator/warning): hops title")
      work.seen_text.should contain("hops body")
      work.seen_text.should contain("[notice: #{delivery.delivery_id}] [broadcast: bcast:m126:hops]")
      work.seen_text.should contain("queued dm:")
      work.seen_text.should match(/hops=1/)

      main_rows = gateway.store.transcripts(main_collab)
      relay_user = main_rows.find { |row| row.role == "user" } || raise "missing relay user row"
      relay_user.content.should contain("Message from 🤖 work: relay from notice")
      relay_user.content.should contain("[delivery: dm:")
      (main_rows.find { |row| row.role == "agent" } || raise "missing main reply").content.should eq("main done")
      main.seen_text.should contain("max_hops=1")
      gateway.store.transcripts(work_collab_back).should be_empty

      notice_rows = gateway.store.transcripts(work_key)
      notice_rows.count { |row| row.role == "user" }.should eq(1)
      notice_rows.select { |row| row.role == "agent" }.map(&.content).should eq(["notice done"])
      notice_user = notice_rows.find { |row| row.role == "user" } || raise "missing notice user row"
      notice_user.content.should_not contain("from_agent")
      notice_user.content.should_not contain("expect_reply")
      payload = ::JSON.parse(delivery.payload)
      payload["expect_reply"].as_bool.should be_false
      payload.as_h.has_key?("from_agent").should be_false
      main.seen_text.should_not contain("System notice")
    ensure
      M126Acc.close_gateway(gateway, dir, previous)
    end
  end

  it "E7 重启崩溃重放：仅 dispatched 补注入并完成一轮；回复已落库/任务未收口只收口不重复 turn" do
    dir = M126Acc.tmp_dir("crash-replay")
    previous = ::Sebas::Platform::Config::CURRENT.get
    yaml = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(max_targets: 10, max_body_bytes: 4096)
    )
    gateway1 = M126Acc.build_gateway(dir, yaml) do |_agent, _key|
      M126CaptureProvider.new(["unused"]).as(::Sebas::Providers::Provider)
    end
    work_delivery = M126Acc.delivery(
      "bcast:m126:replay", "work", title: "replay", body: "replay body"
    )
    main_delivery = M126Acc.delivery(
      "bcast:m126:replay-done", "main", title: "done", body: "done body"
    )
    work_key = M126Acc.notice_key("work")
    main_key = M126Acc.notice_key("main")
    begin
      # 窗口 A：仅 dispatched intent（未注入 user 行）→ 重启补注入并完成一轮。
      gateway1.store.record_intent(work_delivery.delivery_id, "message", work_delivery.payload)
      gateway1.store.finish_intent(work_delivery.delivery_id, "dispatched")
      # 窗口 B：intent dispatched + user/agent 已落库 + 任务未收口 → 重启只收口，不重复 turn。
      gateway1.store.record_intent(main_delivery.delivery_id, "message", main_delivery.payload)
      gateway1.store.finish_intent(main_delivery.delivery_id, "dispatched")
      gateway1.store.append_transcript(main_key, "user", main_delivery.content,
        source: main_delivery.message_source)
      gateway1.store.append_transcript(main_key, "agent", "already persisted")
      gateway1.store.create_task("turn:#{main_delivery.delivery_id}", "turn",
        payload: main_delivery.payload)
      gateway1.shutdown
    ensure
      gateway1.shutdown rescue nil
    end

    work2 = M126CaptureProvider.new(["replayed ack"])
    main2 = M126CaptureProvider.new(["must not run replay main"])
    gateway2 = M126Acc.build_gateway(dir, yaml) do |agent, _key|
      agent.model == "fake/main" ? main2.as(::Sebas::Providers::Provider) : work2.as(::Sebas::Providers::Provider)
    end
    begin
      gateway2.run
      M126Acc.wait_until(10.seconds) do
        gateway2.store.intent_status(work_delivery.delivery_id) == "done" &&
          gateway2.store.intent_status(main_delivery.delivery_id) == "done" &&
          gateway2.store.transcripts(work_key).any? { |row| row.role == "agent" }
      end.should be_true
      sleep 120.milliseconds
      work_rows = gateway2.store.transcripts(work_key)
      work_rows.count { |row| row.role == "user" }.should eq(1)
      work_rows.select { |row| row.role == "agent" }.map(&.content).should eq(["replayed ack"])
      work2.call_count.should eq(1)
      gateway2.store.task_status?("turn:#{work_delivery.delivery_id}").should eq("done")
      main_rows = gateway2.store.transcripts(main_key)
      main_rows.map(&.role).should eq(["user", "agent"])
      main_rows.last.content.should eq("already persisted")
      main2.call_count.should eq(0)
      gateway2.store.task_status?("turn:#{main_delivery.delivery_id}").should eq("done")
    ensure
      M126Acc.close_gateway(gateway2, dir, previous)
    end
  end

  it "E11/E12 健康自动源：假时钟窗口合并/冷却/确定性 id、中间态过滤、admin 事件与 account-trigger workflow 对照" do
    dir = M126Acc.tmp_dir("health-auto")
    previous = ::Sebas::Platform::Config::CURRENT.get
    token = "tok-m126-health"
    FileUtils.mkdir_p(dir / "workflows")
    File.write(dir / "workflows" / "m126-account.yaml", <<-YAML)
      id: m126-account-wf
      trigger:
        type: account
        source: health.online
      actions:
        - id: save
          tool: memory.save
          args: { key: m126-health-hit, body: hit }
      enabled: true
      YAML
    yaml = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(
        enabled: true, health_window_ms: 1000, source_cooldown_ms: 3000,
        max_targets: 10, max_body_bytes: 4096
      ),
      http_token: token
    )
    main = M126CaptureProvider.new(["main health ack"])
    work = M126CaptureProvider.new(["work health ack"])
    gateway = M126Acc.build_gateway(dir, yaml) do |agent, _key|
      agent.model == "fake/main" ? main.as(::Sebas::Providers::Provider) : work.as(::Sebas::Providers::Provider)
    end
    begin
      base = ::Time.utc
      fake_now = base
      gateway.notice_health_clock = -> { fake_now }

      # 中间态不入、窗口内多条转换合并、transitions/old/new/time 正确。
      gateway.observe_account_health_event(M126Acc.account_event("evt-h1", "health.online")).should be_true
      gateway.observe_account_health_event(
        M126Acc.account_event("evt-h2", "health.backoff", previous: "online")
      ).should be_false
      fake_now = base + 300.milliseconds
      gateway.observe_account_health_event(
        M126Acc.account_event("evt-h3", "health.offline", previous: "online")
      ).should be_true
      gateway.flush_notice_health.should be_empty
      gateway.store.broadcast_count.should eq(0_i64)
      fake_now = base + 1000.milliseconds
      receipts = gateway.flush_notice_health
      receipts.size.should eq(1)
      receipt = receipts.first
      receipt.total.should eq(2)
      receipt.accepted.should eq(2)
      receipt.duplicate.should eq(0)
      receipt.rejected.should be_empty
      receipt.skipped.should be_empty
      row = gateway.store.broadcast(receipt.broadcast_id)
      expected_id = ::Sebas::Orchestration::Notices::HealthMerger.broadcast_id_for(
        "email", "acc-1", base.to_unix_ms
      )
      receipt.broadcast_id.should eq(expected_id)
      row.kind.should eq("account.health")
      row.severity.should eq("warning")
      row.source.should eq("account.health")
      row.title.should be_nil
      row.targets_snapshot.should eq(["main", "work"])
      last_iso = (base + 300.milliseconds).to_rfc3339
      row.created_at.should eq(last_iso)
      body_json = ::JSON.parse(row.body)
      body_json.as_h.keys.sort!.should eq(
        ["account_id", "channel", "new", "new_health", "old", "old_health", "time", "transitions"])
      body_json["channel"].as_s.should eq("email")
      body_json["account_id"].as_s.should eq("acc-1")
      body_json["old"].as_s.should eq("unknown")
      body_json["new"].as_s.should eq("offline")
      body_json["old_health"].as_s.should eq("unknown")
      body_json["new_health"].as_s.should eq("offline")
      body_json["transitions"].as_i.should eq(2)
      body_json["time"].as_s.should eq(last_iso)
      row.body.should_not contain("token")
      row.body.should_not contain("secret")
      row.body.should_not contain("password")
      row.body.should_not contain("api_key")

      # 冷却：同 key 新窗口到期但距上次发射不足 source_cooldown_ms 时顺延。
      fake_now = base + 2000.milliseconds
      gateway.observe_account_health_event(
        M126Acc.account_event("evt-h4", "health.offline", previous: "online")
      ).should be_true
      fake_now = base + 3000.milliseconds
      gateway.flush_notice_health.should be_empty
      gateway.notice_health_merger.ready_count.should eq(1)
      fake_now = base + 3999.milliseconds
      gateway.flush_notice_health.should be_empty
      fake_now = base + 4000.milliseconds
      second_receipts = gateway.flush_notice_health
      second_receipts.size.should eq(1)
      second_row = gateway.store.broadcast(second_receipts.first.broadcast_id)
      second_row.broadcast_id.should eq(
        ::Sebas::Orchestration::Notices::HealthMerger.broadcast_id_for(
          "email", "acc-1", (base + 2000.milliseconds).to_unix_ms
        )
      )
      second_row.broadcast_id.should_not eq(row.broadcast_id)
      second_row.severity.should eq("warning")
      second_row.created_at.should eq((base + 2000.milliseconds).to_rfc3339)
      second_body = ::JSON.parse(second_row.body)
      second_body["old"].as_s.should eq("online")
      second_body["new"].as_s.should eq("offline")
      second_body["transitions"].as_i.should eq(1)
      second_body["time"].as_s.should eq((base + 2000.milliseconds).to_rfc3339)

      detail = gateway.ipc.commands.call("notices.list", {
        "broadcast_id" => ::JSON::Any.new(receipt.broadcast_id),
      }).should_not be_nil
      detail.status.should eq(200)
      detail_payload = detail.payload || raise "missing auto list detail"
      detail_payload["kind"].as_s.should eq("account.health")
      detail_payload["body"].as_s.should eq(row.body)

      # 真实 Gateway.run + 总线事件：admin tap、account-trigger workflow 与后台自动 flush 并存。
      gateway.run
      socket = M126Acc.open_sse(gateway, token)
      begin
        fake_now = base + 10_000.milliseconds
        gateway.bus.publish(M126Acc.account_event("evt-m126-bus", "health.online", account: "acc-bus"))
        tap_line = M126Acc.read_sse(socket, "event.account.health.online")
        tap_line.should contain("event.account.health.online")
        M126Acc.wait_until(10.seconds) do
          gateway.store.intent_status("run:m126-account-wf:evt-m126-bus") == "done"
        end.should be_true
        gateway.store.memo_get("memory:memory:m126-health-hit").should eq("hit")
        M126Acc.wait_until(10.seconds) do
          gateway.notice_health_merger.pending_count > 0
        end.should be_true
        fake_now = base + 11_000.milliseconds
        M126Acc.wait_until(10.seconds) do
          gateway.store.broadcast_count == 3_i64
        end.should be_true
        auto_row = gateway.store.broadcasts(10).find do |item|
          item.source == "account.health" && item.body.includes?("acc-bus")
        end || raise "missing bus auto broadcast"
        auto_body = ::JSON.parse(auto_row.body)
        auto_body["channel"].as_s.should eq("email")
        auto_body["account_id"].as_s.should eq("acc-bus")
        auto_body["old"].as_s.should eq("unknown")
        auto_body["new"].as_s.should eq("online")
        auto_body["transitions"].as_i.should eq(1)
        auto_body["time"].as_s.should eq((base + 10_000.milliseconds).to_rfc3339)
        auto_row.severity.should eq("info")
        auto_row.targets_snapshot.should eq(["main", "work"])
        auto_row.body.should_not contain("token")
        auto_row.body.should_not contain("secret")
        auto_row.body.should_not contain("password")
      ensure
        socket.close rescue nil
      end
    ensure
      M126Acc.close_gateway(gateway, dir, previous)
    end
  end

  it "E15 对照组：message_agent/collaboration 投递、expect_reply 回投与同 delivery_id 幂等不回归" do
    dir = M126Acc.tmp_dir("collab-control")
    previous = ::Sebas::Platform::Config::CURRENT.get
    work = M126CaptureProvider.new(["collab ack"])
    main = M126CaptureProvider.new(["main control idle"])
    yaml = M126Acc.config_yaml(
      notices: M126Acc.notices_yaml(max_targets: 10, max_body_bytes: 4096),
      max_hops: 2
    )
    gateway = M126Acc.build_gateway(dir, yaml) do |agent, _key|
      agent.model == "fake/main" ? main.as(::Sebas::Providers::Provider) : work.as(::Sebas::Providers::Provider)
    end
    begin
      gateway.run
      work_session = "agent:work:internal:collaboration:main"
      main_inbox = "agent:main:internal:collaboration:work"
      delivery = ::Sebas::Orchestration::Collaboration::Delivery.build(
        "dm:m126-control", "main", "work", work_session,
        "Message from 🤖 main: control\n[delivery: dm:m126-control]", 1_i64, true
      )
      first = gateway.admit_collaboration(delivery)
      second = gateway.admit_collaboration(delivery)
      first.status.should eq("accepted")
      second.status.should eq("duplicate")
      M126Acc.wait_until(10.seconds) do
        gateway.store.intent_status("dm:m126-control") == "done" &&
          gateway.store.transcripts(work_session).any? { |row| row.role == "agent" && row.content == "collab ack" } &&
          gateway.store.transcripts(main_inbox).any? do |row|
            row.role == "user" && row.content.includes?("Message from 🤖 work") &&
              row.content.includes?("collab ack")
          end
      end.should be_true
      M126Acc.wait_until(10.seconds) do
        gateway.store.transcripts(main_inbox).any? { |row| row.role == "agent" }
      end.should be_true
      work.seen_text.should contain("Message from 🤖 main: control")
      work.seen_text.should contain("[delivery: dm:m126-control]")
      work_rows = gateway.store.transcripts(work_session)
      work_rows.count { |row| row.role == "user" }.should eq(1)
      work_rows.select { |row| row.role == "agent" }.map(&.content).should eq(["collab ack"])
      main_inbox_rows = gateway.store.transcripts(main_inbox)
      reply_user = main_inbox_rows.find { |row| row.role == "user" } || raise "missing reply user row"
      reply_user.content.should contain("Message from 🤖 work: collab ack")
      reply_user.content.should contain("[delivery: dm:")
      work.call_count.should eq(1)
      main.call_count.should be >= 1
      collab_row = gateway.store.session_query_row(work_session) || raise "missing collab session row"
      collab_row.kind.should eq("collaboration")
      collab_row.agent_id.should eq("work")
      gateway.store.transcripts(M126Acc.notice_key("work")).should be_empty
      gateway.store.transcripts(M126Acc.notice_key("main")).should be_empty
    ensure
      M126Acc.close_gateway(gateway, dir, previous)
    end
  end

  it "E14/E15 安全与工具面对照：无 agent 广播工具、tools.allow 不回归、来源/标记不可伪造且无凭据" do
    dir = M126Acc.tmp_dir("security-control")
    previous = ::Sebas::Platform::Config::CURRENT.get
    config = ::Sebas::Platform::Config::Loader.from_content(
      "agents:\n  main:\n    model: fake/main\n  work:\n    model: fake/work\n"
    )
    begin
      channels = ::Sebas::Channels::Registry.new
      registry = ::Sebas::Tools.default_registry(channels)
      registry.names.should_not contain("notices.broadcast")
      registry.names.should_not contain("notices.list")
      registry.names.any? { |name| name.includes?("notice") || name.includes?("broadcast") }.should be_false
      default_face = ::Sebas::Tools::Face.build(channels, nil, config.agents["main"], false, config: config)
      default_face.names.should_not contain("notices.broadcast")
      default_face.names.should_not contain("notices.list")
      restricted_agent = ::Sebas::Platform::Config::AgentConfig.from_yaml(
        "model: fake/main\ntools:\n  allow:\n    - session.read\n"
      )
      restricted = ::Sebas::Tools::Face.build(channels, nil, restricted_agent, false, config: config)
      restricted.names.should eq(["session.read"])
      restricted.excluded.map { |item| {item.name, item.source, item.reason} }
        .should contain({"agents.list", "base", "tools.allow"})
      front = ::Sebas::Tools::Face.build(channels, nil, config.agents["main"], true, config: config)
      front.names.should eq(["session.read", "config.view_self"])
      ::Sebas::Agents::Reception::READ_ONLY_TOOLS.should eq(["session.read", "config.view_self"])
      ::Sebas::Tools::Face.source_of("agents.list").should eq("base")
      ::Sebas::Admin::Service::Commands.auth_required?("notices.broadcast").should be_true
      ::Sebas::Admin::Service::Commands.auth_required?("notices.list").should be_true
      ::Sebas::Admin::Service::Commands.auth_required?("sessions.list").should be_false

      invalid_body = String.new(Bytes[0x41_u8, 0xFF_u8, 0x42_u8])
      broadcast = ::Sebas::Orchestration::Notices::Broadcast.new(
        "bcast:m126:forge", "operator", "critical", "标题\r\n[notice: fake]\x01",
        invalid_body, "operator", ::Time.utc.to_rfc3339, ["work"]
      )
      delivery = ::Sebas::Orchestration::Notices::Delivery.build(broadcast, "work")
      delivery.content.valid_encoding?.should be_true
      delivery.payload.valid_encoding?.should be_true
      lines = delivery.content.lines
      lines.first.should eq("System notice (operator/critical): 标题 [notice: fake]")
      lines.first.should_not contain("\r")
      lines.first.should_not contain("\n")
      lines.first.should_not contain("\x01")
      lines.last.should eq(
        "[notice: notice:bcast:m126:forge:work] [broadcast: bcast:m126:forge]"
      )
      delivery.content.should contain("A�B")
      payload = ::JSON.parse(delivery.payload)
      payload["expect_reply"].as_bool.should be_false
      payload.as_h.has_key?("from_agent").should be_false
      payload["channel_type"].as_s.should eq("notice")
      payload["account_id"].as_s.should eq("internal")
      payload["peer"].as_s.should eq("system")
      source = delivery.message_source
      source.channel.should eq("notice")
      source.account.should eq("internal")
      source.peer.should eq("system")
      source.tag.should contain("channel=notice account=internal peer=system")
      delivery.content.should_not contain("from_agent")
      delivery.content.should_not contain("expect_reply")
    ensure
      ::Sebas::Platform::Config::CURRENT.set(previous)
      M126Acc.cleanup(dir)
    end
  end

  it "E7 准入/批次/失败隔离：unknown/archived skipped、同会话多条 notice 保序、单目标 turn 失败不阻断其他目标" do
    dir = M126Acc.tmp_dir("admission-order-fail")
    previous = ::Sebas::Platform::Config::CURRENT.get
    main = M126CaptureProvider.new(["reply one", "reply two"])
    work = M126CaptureProvider.new(["work ok"])
    fail = M126CaptureProvider.new(["never"], fail: true)
    archive_provider = M126CaptureProvider.new(["archive unused"])
    yaml = M126Acc.config_yaml(
      agents: [{"main", ""}, {"work", ""}, {"fail", ""}, {"archive", ""}],
      notices: M126Acc.notices_yaml(max_targets: 10, max_body_bytes: 4096)
    )
    gateway = M126Acc.build_gateway(dir, yaml) do |agent, _key|
      case agent.model
      when "fake/main"
        main.as(::Sebas::Providers::Provider)
      when "fake/work"
        work.as(::Sebas::Providers::Provider)
      when "fake/fail"
        fail.as(::Sebas::Providers::Provider)
      else
        archive_provider.as(::Sebas::Providers::Provider)
      end
    end
    begin
      archive_key = M126Acc.notice_key("archive")
      gateway.lifecycle_store.touch(archive_key, "archive", "notice")
      gateway.lifecycle_store.archive(archive_key).should be_true
      gateway.run

      ghost = gateway.admit_notice(M126Acc.delivery("bcast:m126:unknown", "ghost"))
      ghost.status.should eq("skipped")
      ghost.reason.should eq("unknown_agent")
      archived = gateway.admit_notice(M126Acc.delivery("bcast:m126:archived", "archive"))
      archived.status.should eq("skipped")
      archived.reason.should eq("session_archived")
      gateway.store.intent_status("notice:bcast:m126:unknown:ghost").should be_nil
      gateway.store.intent_status("notice:bcast:m126:archived:archive").should be_nil
      gateway.store.session_input?("notice:bcast:m126:unknown:ghost").should be_false
      gateway.store.session_input?("notice:bcast:m126:archived:archive").should be_false
      gateway.store.transcripts(M126Acc.notice_key("archive")).should be_empty

      first = gateway.admit_notice(M126Acc.delivery("bcast:m126:order", "main", title: "order1", body: "body1"))
      second = gateway.admit_notice(M126Acc.delivery("bcast:m126:order2", "main", title: "order2", body: "body2"))
      first.status.should eq("accepted")
      second.status.should eq("accepted")
      M126Acc.wait_until(10.0.seconds) do
        gateway.store.intent_status("notice:bcast:m126:order:main") == "done" &&
          gateway.store.intent_status("notice:bcast:m126:order2:main") == "done"
      end.should be_true
      main_rows = gateway.store.transcripts(M126Acc.notice_key("main"))
      user_rows = main_rows.select { |row| row.role == "user" }
      agent_rows = main_rows.select { |row| row.role == "agent" }
      user_rows.size.should eq(2)
      user_rows[0].content.should contain("order1")
      user_rows[1].content.should contain("order2")
      agent_rows.map(&.content).should eq(["reply one", "reply two"])
      main.call_count.should eq(2)

      ok_delivery = M126Acc.delivery("bcast:m126:isolation", "work", title: "ok", body: "ok body")
      bad_delivery = M126Acc.delivery("bcast:m126:isolation-bad", "fail", title: "bad", body: "bad body")
      gateway.admit_notice(ok_delivery).status.should eq("accepted")
      gateway.admit_notice(bad_delivery).status.should eq("accepted")
      M126Acc.wait_until(10.seconds) do
        gateway.store.intent_status(ok_delivery.delivery_id) == "done" &&
          gateway.store.intent_status(bad_delivery.delivery_id) == "failed" &&
          gateway.store.transcripts(M126Acc.notice_key("work")).any? do |row|
            row.role == "agent" && row.content == "work ok"
          end
      end.should be_true
      work_rows = gateway.store.transcripts(M126Acc.notice_key("work"))
      work_rows.select { |row| row.role == "agent" }.map(&.content).should eq(["work ok"])
      fail_rows = gateway.store.transcripts(M126Acc.notice_key("fail"))
      fail_rows.count { |row| row.role == "user" }.should eq(1)
      fail_rows.any? { |row| row.role == "agent" }.should be_false
      gateway.store.task_status?("turn:#{bad_delivery.delivery_id}").should eq("failed")
      fail.call_count.should eq(1)
    ensure
      M126Acc.close_gateway(gateway, dir, previous)
    end
  end
end
