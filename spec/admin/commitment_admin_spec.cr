require "spec"
require "file_utils"
require "json"
require "http/client"
require "../../src/admin/commitment_admin"
require "../../src/admin/ipc/server"
require "../../src/admin/tui/client"
require "../../src/admin/http/server"
require "../../src/platform/store/store"
require "../../src/channels/registry"
require "../../src/orchestration/approvals/approvals" # IPC server 类型注解依赖
require "../../src/sessions/lifecycle/lifecycle"      # 同上
require "../../src/agents/agents"                     # 同上（AgentRegistry）
require "../../src/sessions/compaction/compactor"     # lifecycle 依赖（CompactionRunner）
require "../../src/sessions/scheduling/steer"         # 同上（SteerCenter）

# 承诺与提醒管理面 spec（M5.3-WP2 #74）：命令闭集语义 + 鉴权（未授权 401/
# IPC 写命令认证）+ 越权状态迁移被拒 + snooze 纪律（必须形成新时间或条件）。

def cap_admin_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-cap-admin-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def cap_params(hash : Hash(String, JSON::Any)) : ::JSON::Any
  ::JSON::Any.new(hash)
end

def cap_s(value : String) : JSON::Any
  JSON::Any.new(value)
end

COMMITMENTS = ::Sebas::Admin::CommitmentAdmin

module Sebas
  describe "commitment admin face (M5.3-WP2)" do
    it "create：outcome 必填、state 限创建四态、缺省 dormant；list/get 回读一致" do
      admin = COMMITMENTS.new(cap_admin_store)
      code, body = admin.handle("commitments.create", cap_params({
        "outcome" => cap_s("交付周报"), "next_wake_at" => cap_s("2026-12-15T09:00:00Z"),
      } of String => JSON::Any))
      code.should eq(200)
      created = JSON.parse(body)["commitment"]
      created["state"].as_s.should eq("dormant")
      created["source"].as_s.should eq("管理面手工创建")

      # outcome 缺失 → 400（语义 §2.1 outcome 始终必填）
      code2, _ = admin.handle("commitments.create", cap_params({} of String => JSON::Any))
      code2.should eq(400)
      # 非创建态 → 400（active 不是创建入口）
      code3, _ = admin.handle("commitments.create", cap_params({
        "outcome" => cap_s("x"), "state" => cap_s("active"),
      } of String => JSON::Any))
      code3.should eq(400)

      id = created["id"].as_s
      code4, body4 = admin.handle("commitments.get", cap_params({"id" => cap_s(id)} of String => JSON::Any))
      code4.should eq(200)
      JSON.parse(body4)["commitment"]["outcome"].as_s.should eq("交付周报")
      code5, _ = admin.handle("commitments.get", cap_params({"id" => cap_s("cmt:none")} of String => JSON::Any))
      code5.should eq(404)

      code6, body6 = admin.handle("commitments.list", cap_params({} of String => JSON::Any))
      code6.should eq(200)
      JSON.parse(body6)["commitments"].as_a.size.should eq(1)
    end

    # #414：needs_clarification 创建曾因 missing_fields/clarify_by 硬编码为 nil
    # 撞 DB CHECK，异常穿透成 500。修复后要「参数真正生效 + 缺字段 400」。
    it "create 支持 needs_clarification：解析两字段并回读，缺字段显式 400（#414）" do
      admin = COMMITMENTS.new(cap_admin_store)

      code, body = admin.handle("commitments.create", cap_params({
        "outcome"        => cap_s("周末要不要去"),
        "state"          => cap_s("needs_clarification"),
        "missing_fields" => JSON::Any.new([JSON::Any.new("due_at"), JSON::Any.new("owner")]),
        "clarify_by"     => cap_s("2026-12-09T00:00:00Z"),
      } of String => JSON::Any))
      code.should eq(200)
      created = JSON.parse(body)["commitment"]
      created["state"].as_s.should eq("needs_clarification")
      # 两字段必须真正写入（旧实现恒为 null）
      created["missing_fields"].as_s.should contain("due_at")
      created["missing_fields"].as_s.should contain("owner")
      created["clarify_by"].as_s.should eq("2026-12-09T00:00:00Z")

      id = created["id"].as_s
      _, get_body = admin.handle("commitments.get", cap_params({"id" => cap_s(id)} of String => JSON::Any))
      got = JSON.parse(get_body)["commitment"]
      got["missing_fields"].as_s.should contain("due_at")
      got["clarify_by"].as_s.should eq("2026-12-09T00:00:00Z")

      # 缺 missing_fields → 400（不得撞 DB 变 500）
      code2, body2 = admin.handle("commitments.create", cap_params({
        "outcome" => cap_s("缺字段"), "state" => cap_s("needs_clarification"),
        "clarify_by" => cap_s("2026-12-09T00:00:00Z"),
      } of String => JSON::Any))
      code2.should eq(400)
      body2.should contain("missing_fields")

      # 空数组同样 400
      code3, _ = admin.handle("commitments.create", cap_params({
        "outcome" => cap_s("空字段"), "state" => cap_s("needs_clarification"),
        "missing_fields" => JSON::Any.new([] of JSON::Any),
        "clarify_by" => cap_s("2026-12-09T00:00:00Z"),
      } of String => JSON::Any))
      code3.should eq(400)

      # 缺 clarify_by → 400
      code4, body4 = admin.handle("commitments.create", cap_params({
        "outcome" => cap_s("缺截止"), "state" => cap_s("needs_clarification"),
        "missing_fields" => JSON::Any.new([JSON::Any.new("due_at")]),
      } of String => JSON::Any))
      code4.should eq(400)
      body4.should contain("clarify_by")

      # clarify_by 非 RFC3339 → 400
      code5, _ = admin.handle("commitments.create", cap_params({
        "outcome" => cap_s("坏时间"), "state" => cap_s("needs_clarification"),
        "missing_fields" => JSON::Any.new([JSON::Any.new("due_at")]),
        "clarify_by" => cap_s("下周三"),
      } of String => JSON::Any))
      code5.should eq(400)

      # 非澄清态携带这两列 → 400（避免「有缺失字段却不在澄清态」的矛盾行）
      code6, _ = admin.handle("commitments.create", cap_params({
        "outcome"        => cap_s("普通项"),
        "missing_fields" => JSON::Any.new([JSON::Any.new("due_at")]),
      } of String => JSON::Any))
      code6.should eq(400)
    end

    it "update 不触碰 state；pause 落 paused 列" do
      admin = COMMITMENTS.new(cap_admin_store)
      _, body = admin.handle("commitments.create", cap_params({
        "outcome" => cap_s("体检"), "state" => cap_s("ready"),
      } of String => JSON::Any))
      id = JSON.parse(body)["commitment"]["id"].as_s

      code, body2 = admin.handle("commitments.update", cap_params({
        "id" => cap_s(id), "state" => cap_s("completed"), "outcome" => cap_s("年度体检"),
      } of String => JSON::Any))
      code.should eq(200)
      row = JSON.parse(body2)["commitment"]
      row["state"].as_s.should eq("ready") # update 无改态路径（矩阵唯一入口）
      row["outcome"].as_s.should eq("年度体检")

      code3, body3 = admin.handle("commitments.pause", cap_params({"id" => cap_s(id)} of String => JSON::Any))
      code3.should eq(200)
      JSON.parse(body3)["commitment"]["paused"].as_bool.should be_true
      # 显式回 false 解除暂停（键存在判定，false 不得被 || 兜底吞掉——#375 review ③）
      code4, body4 = admin.handle("commitments.update", cap_params({
        "id" => cap_s(id), "paused" => JSON::Any.new(false),
      } of String => JSON::Any))
      code4.should eq(200)
      JSON.parse(body4)["commitment"]["paused"].as_bool.should be_false
      # update 写 due_at/next_wake_at → 400（改期/唤醒唯一入口分别在 dayend/snooze）
      code5, _ = admin.handle("commitments.update", cap_params({
        "id" => cap_s(id), "due_at" => cap_s("2027-01-01T00:00:00Z"),
      } of String => JSON::Any))
      code5.should eq(400)
    end

    it "snooze 纪律：无新时间无条件 400、过去时刻 400、未来时刻/条件生效" do
      admin = COMMITMENTS.new(cap_admin_store)
      _, body = admin.handle("commitments.create", cap_params({"outcome" => cap_s("回访")} of String => JSON::Any))
      id = JSON.parse(body)["commitment"]["id"].as_s
      p = ->(h : Hash(String, JSON::Any)) { cap_params(h.merge({"id" => cap_s(id)} of String => JSON::Any)) }

      code1, _ = admin.handle("commitments.snooze", p.call({} of String => JSON::Any))
      code1.should eq(400) # 不接受「隐藏」
      code2, _ = admin.handle("commitments.snooze", p.call({
        "next_wake_at" => cap_s("2026-01-01T00:00:00Z"),
      } of String => JSON::Any))
      code2.should eq(400)                       # 过去时刻不是「新时间」
      snooze_at = (Time.utc + 7.days).to_rfc3339 # 相对时刻：用例不随日期腐坏（#375 review ①）
      code3, body3 = admin.handle("commitments.snooze", p.call({
        "next_wake_at" => cap_s(snooze_at), "condition" => cap_s("对方回复后"),
      } of String => JSON::Any))
      code3.should eq(200)
      row = JSON.parse(body3)["commitment"]
      row["next_wake_at"].as_s.should eq(snooze_at)
      JSON.parse(row["followup_policy"].as_s)["condition"].as_s.should eq("对方回复后")
    end

    it "越权状态迁移被拒：dormant 直达 completed 409（转移矩阵唯一入口）" do
      admin = COMMITMENTS.new(cap_admin_store)
      _, body = admin.handle("commitments.create", cap_params({"outcome" => cap_s("搬家")} of String => JSON::Any))
      id = JSON.parse(body)["commitment"]["id"].as_s
      code, body2 = admin.handle("commitments.complete", cap_params({"id" => cap_s(id)} of String => JSON::Any))
      code.should eq(409)
      body2.should contain("不在转移矩阵")
      # 合法边：dormant → cancelled
      code3, _ = admin.handle("commitments.cancel", cap_params({"id" => cap_s(id)} of String => JSON::Any))
      code3.should eq(200)
    end

    it "today.dayend：complete 落延期历史；narrow 承载 completion_condition；to_inbox 落 dormant" do
      store = cap_admin_store
      admin = COMMITMENTS.new(store)
      # dayend complete 的合法起点是矩阵可直达态（active），管理面创建入口无
      # active——直接插入 active 行测四操作（ready 直达 completed 本就该 409）
      row = ::Sebas::Platform::Store::CommitmentRow.new(
        id: "cmt:dayend", outcome: "写年报", source: "管理面手工创建", owner: "user",
        state: "active", due_at: "2026-12-31T00:00:00Z", prepare_window: nil,
        due_wall: nil, due_tz: nil, completion_condition: nil, followup_policy: nil,
        remind_policy: nil, plan_version: 1, paused: false, missing_fields: nil,
        clarify_by: nil, next_wake_at: nil, wake_anchor_stale: false,
        ambiguous_local_time: false, created_at: "2026-11-30T00:00:00Z",
        updated_at: "2026-11-30T00:00:00Z"
      )
      store.insert_commitment(row)
      id = "cmt:dayend"
      code, body2 = admin.handle("today.dayend", cap_params({
        "id" => cap_s(id), "op" => cap_s("narrow"), "completion_condition" => cap_s("只写第一章"),
      } of String => JSON::Any))
      code.should eq(200)
      narrowed = JSON.parse(body2)["commitment"]
      narrowed["state"].as_s.should eq("active") # narrow 自环保活（当前态保持）
      narrowed["completion_condition"].as_s.should eq("只写第一章")
      JSON.parse(body2)["history"].as_a.size.should eq(1)

      code2, _ = admin.handle("today.dayend", cap_params({
        "id" => cap_s(id), "op" => cap_s("complete"),
      } of String => JSON::Any))
      code2.should eq(200)
      # 完成后再 dayend：completed 无出边 → 409（T 矩阵终态）
      code3, _ = admin.handle("today.dayend", cap_params({
        "id" => cap_s(id), "op" => cap_s("complete"),
      } of String => JSON::Any))
      code3.should eq(409)
    end

    it "today.view 六段渲染（取 #72 纯函数结果）与 checkpoints/deliveries 清单" do
      store = cap_admin_store
      admin = COMMITMENTS.new(store)
      _, body = admin.handle("commitments.create", cap_params({
        "outcome" => cap_s("收件箱项"),
      } of String => JSON::Any))
      inbox_id = JSON.parse(body)["commitment"]["id"].as_s
      _, body2 = admin.handle("commitments.create", cap_params({
        "outcome" => cap_s("今日任务"), "state" => cap_s("ready"),
        "due_at" => cap_s((Time.utc.at_beginning_of_day + 12.hours).to_rfc3339),
      } of String => JSON::Any))
      task_id = JSON.parse(body2)["commitment"]["id"].as_s

      code, body3 = admin.handle("today.view", cap_params({} of String => JSON::Any))
      code.should eq(200)
      view = JSON.parse(body3)
      view["inbox"].as_a.map(&.["id"].as_s).should contain(inbox_id)
      view["tasks"].as_a.map(&.["id"].as_s).should contain(task_id)
      view["work_sessions"].as_a.size.should eq(0) # 首版恒空（#72 口径）

      code2, _ = admin.handle("checkpoints.list", cap_params({"commitment_id" => cap_s(task_id)} of String => JSON::Any))
      code2.should eq(200)
      code3, _ = admin.handle("checkpoints.list", cap_params({"commitment_id" => cap_s("cmt:none")} of String => JSON::Any))
      code3.should eq(404)
      code4, body4 = admin.handle("deliveries.list", cap_params({} of String => JSON::Any))
      code4.should eq(200)
      dlv = JSON.parse(body4)
      dlv["deliveries"].as_a.size.should eq(0)
      # 冻结口径提醒产品面标注（#77 条件②「提醒」一侧）：与
      # TodayView::ADMISSION_NOTICE 同口径，常驻响应顶层字段。
      dlv["channel_notices"].as_a.first.as_s.should contain("未并入统一 admission")
      _, cp_body = admin.handle("checkpoints.list", cap_params({"commitment_id" => cap_s(task_id)} of String => JSON::Any))
      JSON.parse(cp_body)["channel_notices"].as_a.first.as_s.should contain("批次与字节预算")
    end

    it "IPC 双入口：写命令未认证被拒、认证放行；读命令匿名（语义与 HTTP 一致）" do
      store = cap_admin_store
      admin = COMMITMENTS.new(store)
      data_dir = Path[Dir.tempdir, "sebas-cap-admin-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.commitment_admin_handler = ->(command : String, params : JSON::Any) { admin.handle(command, params) }
      server.listen
      begin
        # 匿名客户端：读可用，写被拒（未认证）——raw socket 带错 token（TUI
        # Client 的 token 固定取自 discovery 同源，无注入口）
        anon = TCPSocket.new("127.0.0.1", server.port)
        anon.sync = true
        anon.read_timeout = 3.seconds
        anon.puts({type: "hello", protocol: "sebas.ipc", version: 1,
                   caps: [] of String, token: "wrong-token"}.to_json)
        anon.gets # hello_ack
        anon.puts({type: "commitments.list", id: "r1"}.to_json)
        read = JSON.parse(anon.gets || raise "no reply")
        read["id"].as_s.should eq("r1")
        read["ok"].as_bool.should be_true

        # 同源 token 客户端：写放行
        authed = Admin::TUI::Client.new(server.discovery_path)
        authed.handshake.should_not be_nil
        created = authed.request("commitments.create", {"outcome" => JSON::Any.new("写周报")}).should_not be_nil
        created["ok"].as_bool.should be_true
        created["payload"]["commitment"]["outcome"].as_s.should eq("写周报")

        anon.puts({type: "commitments.create", id: "r2", outcome: "x"}.to_json)
        denied = JSON.parse(anon.gets || raise "no reply")
        denied["ok"].as_bool.should be_false
        denied["error"].as_s.should contain("authenticated")
        anon.close
        authed.close
      ensure
        server.close
      end
    end

    it "HTTP 入口：未带 token 401；带 token 同语义放行" do
      store = cap_admin_store
      admin = COMMITMENTS.new(store)
      tap = Admin::IPC::EventTap.new
      server = Admin::HTTP::Server.new(Channels::Registry.new, tap, "127.0.0.1", 0,
        "token", "secret-token") { {} of String => JSON::Any }
      server.commitment_admin = admin
      server.listen
      begin
        base = "http://127.0.0.1:#{server.port}"
        no_auth = HTTP::Client.get("#{base}/api/v1/commitments.list")
        no_auth.status_code.should eq(401) # 未授权 401（卡面验收）

        headers = HTTP::Headers{"Authorization" => "Bearer secret-token"}
        ok = HTTP::Client.get("#{base}/api/v1/commitments.list", headers)
        ok.status_code.should eq(200)
        JSON.parse(ok.body)["commitments"].as_a.size.should eq(0)

        created = HTTP::Client.post("#{base}/api/v1/commitments.create", headers,
          %({"outcome": "HTTP 创建"}))
        created.status_code.should eq(200)
        JSON.parse(created.body)["commitment"]["outcome"].as_s.should eq("HTTP 创建")

        # 越权迁移同语义 409
        id = JSON.parse(created.body)["commitment"]["id"].as_s
        denied = HTTP::Client.post("#{base}/api/v1/commitments.complete", headers,
          %({"id": "#{id}"}))
        denied.status_code.should eq(409)
      ensure
        server.close
      end
    end

    # #524：停用/凭据失效的集合必须有显式恢复入口，不必删镜像库。
    it "external.collections.restore：停用后可恢复、参数缺失 400、不存在 409、审计记 connector.restored（#524）" do
      store = cap_admin_store
      admin = COMMITMENTS.new(store)
      store.upsert_external_collection(::Sebas::Platform::Store::ExternalCollectionRow.new(
        provider: "google", account_id: "acct-1", collection_id: "primary", name: "主日历",
        collection_type: "calendar", access: "read_only", default_tz: "Asia/Shanghai",
        declared_components: nil, delta_mode: "delta", privacy_profile: "busy_only",
        sync_direction: "inbound_read_only", cursor_kind: nil, cursor_value: nil, cursor_scope: nil,
        watch_id: nil, watch_resource_id: nil, watch_expiration: nil,
        last_reconcile_status: "synced", last_reconciled_at: "2026-12-02T00:00:00Z",
        enabled: true, created_at: "2026-12-02T00:00:00Z", updated_at: "2026-12-02T00:00:00Z"
      ))
      store.revoke_collection!("google", "acct-1", "primary", "2026-12-02T05:00:00Z")

      code, body = admin.handle("external.collections.restore", cap_params({
        "provider" => cap_s("google"), "account_id" => cap_s("acct-1"), "collection_id" => cap_s("primary"),
      }))
      code.should eq(200)
      JSON.parse(body)["restored"]["restored_links"].as_i.should eq(0)
      store.external_collection("google", "acct-1", "primary").enabled.should be_true

      ledger = store.ledger_replay("connector:google:acct-1:primary")
      ledger.map(&.kind).should contain("connector.restored")

      missing = admin.handle("external.collections.restore", cap_params({"provider" => cap_s("google")}))
      missing[0].should eq(400)

      absent = admin.handle("external.collections.restore", cap_params({
        "provider" => cap_s("google"), "account_id" => cap_s("acct-1"), "collection_id" => cap_s("nope"),
      }))
      absent[0].should eq(409)
      store.close
    end
  end
end
