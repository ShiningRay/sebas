# spec-transport-ok: L3 真传输用例：LiveHttpTransport 连的是本进程起的 127.0.0.1 假 CalDAV 服务，URL 本身在白名单内
require "spec"
require "../../../src/orchestration/calendar/caldav_adapter"
require "../../support/fake_caldav_server"

# L3 层：进程内最小 CalDAV 服务 + **真实** LiveHttpTransport（M6.8-WP2 #529）。
# 断言的是「真发出了什么请求、解析了什么样的响应」，不是录制回放桩的自洽。
# 本层证据不等于真机（L4），不得据此去掉 experimental_unverified（见 m6-gate §3）。

CALDAV_HOME  = "/dav/alice/"
CALDAV_WORK  = "/dav/alice/work/"
CALDAV_TASKS = "/dav/alice/tasks/"

def caldav_event_ics(uid : String, summary : String = "研发周会") : String
  [
    "BEGIN:VCALENDAR",
    "VERSION:2.0",
    "PRODID:-//Sebas CalDAV L3//CN",
    "BEGIN:VEVENT",
    "UID:#{uid}",
    "SEQUENCE:1",
    "DTSTART:20261211T020000Z",
    "DTEND:20261211T030000Z",
    "SUMMARY:#{summary}",
    "END:VEVENT",
    "END:VCALENDAR",
    "",
  ].join("\r\n")
end

def caldav_todo_ics(uid : String) : String
  [
    "BEGIN:VCALENDAR",
    "VERSION:2.0",
    "BEGIN:VTODO",
    "UID:#{uid}",
    "DUE:20261212T100000Z",
    "STATUS:NEEDS-ACTION",
    "SUMMARY:待办 #{uid}",
    "END:VTODO",
    "END:VCALENDAR",
    "",
  ].join("\r\n")
end

# 起一个已放好两个日历与三个资源的假服务，跑完必定关掉（真监听端口，不泄漏）
def with_caldav_server(&) : Nil
  server = FakeCalDavServer.new(CALDAV_HOME)
  server.add_calendar(CALDAV_WORK, "工作日历", ["VEVENT"], "read_only")
  server.add_calendar(CALDAV_TASKS, "待办清单", ["VTODO"], "read_write")
  server.put_resource(CALDAV_WORK, "#{CALDAV_WORK}e1.ics", caldav_event_ics("e1@example.test", "架构评审"), %("etag-e1-1"))
  server.put_resource(CALDAV_WORK, "#{CALDAV_WORK}e2.ics", caldav_event_ics("e2@example.test", "周会"), %("etag-e2-1"))
  server.put_resource(CALDAV_TASKS, "#{CALDAV_TASKS}t1.ics", caldav_todo_ics("t1@example.test"), %("etag-t1-1"))
  server.serve
  begin
    yield server
  ensure
    server.close
  end
end

def caldav_adapter_for(server : FakeCalDavServer,
                       transport : ::Sebas::Orchestration::Calendar::HttpTransport? = nil)
  ::Sebas::Orchestration::Calendar::CalDAVAdapter.new(
    server.base_url, CALDAV_HOME,
    username: "alice", password: "secret-password",
    transport: transport || ::Sebas::Orchestration::Calendar::LiveHttpTransport.new
  )
end

def caldav_collection(href : String, components : Array(String) = ["VEVENT"]) : ::Sebas::Orchestration::Calendar::CollectionDescriptor
  ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
    provider: "caldav", account_id: "acct-alice", collection_id: href,
    name: "测试集合", collection_type: components == ["VTODO"] ? "todo_list" : "calendar",
    access: "read_only", declared_components: components
  )
end

def caldav_scope(href : String, windowed : Bool = false) : ::Sebas::Orchestration::Calendar::SyncScope
  return ::Sebas::Orchestration::Calendar::SyncScope.new("caldav:#{href}") unless windowed
  ::Sebas::Orchestration::Calendar::SyncScope.new(
    "caldav:#{href}:windowed", "2026-12-01T00:00:00Z", "2027-01-01T00:00:00Z"
  )
end

describe "CalDAV L3 真传输（M6.8-WP2 #529）" do
  it "枚举集合与能力矩阵：请求行/方法/深度落在真服务上" do
    with_caldav_server do |server|
      adapter = caldav_adapter_for(server)

      collections = adapter.list_collections("acct-alice")
      collections.map(&.collection_id).should eq([CALDAV_WORK, CALDAV_TASKS])
      collections[0].name.should eq("工作日历")
      collections[0].access.should eq("read_only")
      collections[0].declared_components.should eq(["VEVENT"])
      collections[1].collection_type.should eq("todo_list")
      collections[1].access.should eq("read_write")

      work_matrix = adapter.probe_capabilities(collections[0])
      work_matrix.incremental_cursor.supported?.should be_true
      work_matrix.delta_mode.should eq("delta")
      work_matrix.vtodo_read_mirror.unsupported?.should be_true
      work_matrix.conditional_write_probe.unsupported?.should be_true

      tasks_matrix = adapter.probe_capabilities(collections[1])
      tasks_matrix.vtodo_read_mirror.supported?.should be_true
      tasks_matrix.conditional_write_probe.supported?.should be_true

      requests = server.recorded_requests
      requests.map(&.method).should eq(["PROPFIND", "PROPFIND", "PROPFIND"])
      requests.map(&.depth).should eq(["1", "0", "0"])
      requests[0].path.should eq(CALDAV_HOME)
      requests[1].path.should eq(CALDAV_WORK)
      # 凭据只断言「存在」，录制结构里没有头值，值不可能泄漏
      requests.all?(&.authorized).should be_true
    end
  end

  it "calendar-query 不内联正文时自动 calendar-multiget 补拉，原文可回放" do
    with_caldav_server do |server|
      server.suppress_query_calendar_data
      adapter = caldav_adapter_for(server)
      page = adapter.fetch_page(caldav_collection(CALDAV_WORK), caldav_scope(CALDAV_WORK, windowed: true))

      page.items.size.should eq(2)
      page.item_errors.should be_empty
      page.final_cursor.should be_nil # 合规 calendar-query 不承载 sync-token
      page.items.map(&.resource_id).sort!.should eq(["e1.ics", "e2.ics"])
      page.items.each do |item|
        item.raw.payload.should contain("BEGIN:VEVENT")
        item.etag.should_not be_nil
      end

      reports = server.recorded_requests.select { |req| req.method == "REPORT" }
      reports.size.should eq(2)
      reports.all? { |req| req.depth == "1" }.should be_true
      reports.all? { |req| req.body_size > 0 }.should be_true
    end
  end

  it "初始 sync-collection 拿游标，增量只回变更，删除成墓碑" do
    with_caldav_server do |server|
      adapter = caldav_adapter_for(server)
      collection = caldav_collection(CALDAV_WORK)
      adapter.probe_capabilities(collection) # 引擎的真实顺序：先探测能力，再决定全量路径

      page = adapter.fetch_page(collection, caldav_scope(CALDAV_WORK))
      page.items.size.should eq(2)
      cursor = page.final_cursor.should_not be_nil
      cursor.kind.should eq("caldav_sync_token")
      cursor.value.should contain("fake.caldav.test/token/")

      updated = caldav_event_ics("e1@example.test", "架构评审（改期）")
      server.put_resource(CALDAV_WORK, "#{CALDAV_WORK}e1.ics", updated, %("etag-e1-2"))
      delta = adapter.fetch_delta(collection, cursor)
      delta.changes.size.should eq(1)
      delta.changes[0].kind.should eq(::Sebas::Orchestration::Calendar::DeltaKind::Upsert)
      delta.changes[0].resource_id.should eq("e1.ics")
      delta.changes[0].resource.try(&.raw.payload).should eq(updated)
      next_cursor = delta.next_cursor.should_not be_nil

      server.delete_resource(CALDAV_WORK, "#{CALDAV_WORK}e2.ics")
      after_delete = adapter.fetch_delta(collection, next_cursor)
      after_delete.changes.size.should eq(1)
      after_delete.changes[0].kind.should eq(::Sebas::Orchestration::Calendar::DeltaKind::Delete)
      after_delete.changes[0].resource_id.should eq("e2.ics")
      after_cursor = after_delete.next_cursor.should_not be_nil

      adapter.fetch_delta(collection, after_cursor).changes.should be_empty
    end
  end

  it "同步令牌拒绝：410 过期与 403 valid-sync-token 各自触达，重建拿到新令牌并能继续" do
    with_caldav_server do |server|
      adapter = caldav_adapter_for(server)
      collection = caldav_collection(CALDAV_WORK)
      adapter.probe_capabilities(collection)
      first = adapter.fetch_page(collection, caldav_scope(CALDAV_WORK)).final_cursor.should_not be_nil

      # ---- 410 分支：令牌过期 ----
      server.reset_recorded_requests
      server.expire_token(first.value)
      expired = expect_raises(::Sebas::Orchestration::Calendar::CursorExpiredError) do
        adapter.fetch_delta(collection, first)
      end
      expired.code.should eq("valid_sync_token")
      statuses = server.responded.map(&.status)
      statuses.should contain(410)
      statuses.should_not contain(403)

      # 重建：服务端在过期时前移了版本，所以初始同步必须拿到一个**不同的、可用的**新令牌
      rebuilt = adapter.fetch_page(collection, caldav_scope(CALDAV_WORK))
      second = rebuilt.final_cursor.should_not be_nil
      second.value.should_not eq(first.value)
      second.value.should eq(server.current_token)

      # 重建后确实能继续：用新令牌做增量不再抛（中间没有任何别的变更，专门钉住这一点）
      server.reset_recorded_requests
      adapter.fetch_delta(collection, second).changes.should be_empty
      server.responded.map(&.status).should_not contain(410)

      # 过期期间远端删掉一条：重建结果里不能再出现它（引擎据此做差集删除）
      server.delete_resource(CALDAV_WORK, "#{CALDAV_WORK}e2.ics")
      after_delete = adapter.fetch_page(collection, caldav_scope(CALDAV_WORK))
      after_delete.items.map(&.resource_id).sort!.should eq(["e1.ics"])
      third = after_delete.final_cursor.should_not be_nil

      # ---- 403 分支：令牌被吊销 ----
      server.reset_recorded_requests
      server.invalidate_token(third.value)
      invalidated = expect_raises(::Sebas::Orchestration::Calendar::CursorExpiredError) do
        adapter.fetch_delta(collection, third)
      end
      invalidated.code.should eq("valid_sync_token")
      server.responded.map(&.status).should contain(403)

      # ---- 未知/伪造令牌也归 403（提案 §4：未知 token 回 403 或 410） ----
      server.reset_recorded_requests
      forged = ::Sebas::Orchestration::Calendar::SyncCursor.new(
        third.kind, "#{FakeCalDavServer::TOKEN_PREFIX}9999", third.scope)
      expect_raises(::Sebas::Orchestration::Calendar::CursorExpiredError) do
        adapter.fetch_delta(collection, forged)
      end
      server.responded.map(&.status).should contain(403)
    end
  end

  it "条件写前提：If-Match 命中放行，412 与「200 但 ETag 不同」都抛 ConflictError" do
    with_caldav_server do |server|
      adapter = caldav_adapter_for(server)
      collection = caldav_collection(CALDAV_WORK)
      href = "#{CALDAV_WORK}e1.ics"

      adapter.check_conditional_write_precondition(collection, href, %("etag-e1-1")).should be_true

      server.set_etag(CALDAV_WORK, href, %("etag-e1-2"))
      stale = expect_raises(::Sebas::Orchestration::Calendar::ConflictError) do
        adapter.check_conditional_write_precondition(collection, href, %("etag-e1-1"))
      end
      stale.code.should eq("precondition_failed")

      server.force_head_ok
      mismatch = expect_raises(::Sebas::Orchestration::Calendar::ConflictError) do
        adapter.check_conditional_write_precondition(collection, href, %("etag-e1-1"))
      end
      mismatch.code.should eq("etag_mismatch")
    end
  end

  it "HTTP 层：CRLF 注入拦在头构造处，断连与读超时都映射成 network_error" do
    with_caldav_server do |server|
      adapter = caldav_adapter_for(server)
      collection = caldav_collection(CALDAV_WORK)
      href = "#{CALDAV_WORK}e1.ics"

      # 恶意 ETag 回灌：CRLF 尝试拼出第二个头，必须在发出请求前被拒
      before = server.recorded_requests.size
      expect_raises(ArgumentError) do
        adapter.check_conditional_write_precondition(collection, href, "abc\r\nX-Injected: yes")
      end
      server.recorded_requests.size.should eq(before)

      weak = expect_raises(::Sebas::Orchestration::Calendar::ConflictError) do
        adapter.check_conditional_write_precondition(collection, href, %(W/"etag-e1-1"))
      end
      weak.code.should eq("weak_etag_rejected")
      missing = expect_raises(::Sebas::Orchestration::Calendar::ConflictError) do
        adapter.check_conditional_write_precondition(collection, "", %("etag-e1-1"))
      end
      missing.code.should eq("missing_resource_href")
      server.recorded_requests.size.should eq(before)

      # 读超时（慢响应）同样映射成 network_error
      slow = caldav_adapter_for(
        server,
        ::Sebas::Orchestration::Calendar::LiveHttpTransport.new(read_timeout: 200.milliseconds)
      )
      server.delay_response(2.seconds)
      timed_out = expect_raises(::Sebas::Orchestration::Calendar::UnknownSyncError) do
        slow.list_collections("acct-alice")
      end
      timed_out.code.should eq("network_error")
      server.delay_response(Time::Span.zero)

      # 服务端 handler 抛异常时：客户端拿到 500（**有响应**，不是断连），
      # 而 `responded` 必须记真实状态码 500，不能因为 ensure 读到默认 200 而撒谎。
      server.boom_next_request
      boom = expect_raises(::Sebas::Orchestration::Calendar::UnknownSyncError) do
        adapter.list_collections("acct-alice")
      end
      boom.code.should eq("http_500")
      server.responded.last.status.should eq(500)

      # 断连（#529 契约里的 `drop_connections`）：关掉监听后连接被拒，
      # 客户端应映射成 network_error。注意 500 是服务端「有响应」，不算断连。
      server.drop_connections
      sleep 50.milliseconds
      dropped = expect_raises(::Sebas::Orchestration::Calendar::UnknownSyncError) do
        adapter.list_collections("acct-alice")
      end
      dropped.code.should eq("network_error")
    end
  end
end
