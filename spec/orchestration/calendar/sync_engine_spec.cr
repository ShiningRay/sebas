require "spec"
require "file_utils"
require "../../../src/orchestration/calendar/sync_engine"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def calendar_sync_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-calendar-sync-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def sample_collection(provider : String = "google", account_id : String = "acct-1",
                      collection_id : String = "primary",
                      collection_type : String = "calendar") : ::Sebas::Orchestration::Calendar::CollectionDescriptor
  ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
    provider: provider,
    account_id: account_id,
    collection_id: collection_id,
    name: "测试集合",
    collection_type: collection_type,
    access: "read_only",
    default_tz: "Asia/Shanghai",
    declared_components: ["VEVENT"]
  )
end

def sample_draft(resource_id : String, uid : String? = nil, etag : String = %("e1"),
                 start_at : String? = "2026-12-10T02:00:00Z",
                 end_at : String? = "2026-12-10T03:00:00Z",
                 kind : String = "event",
                 raw_payload : String? = nil) : ::Sebas::Orchestration::Calendar::MirrorResourceDraft
  payload = raw_payload || %({"id":"#{resource_id}","etag":#{etag.to_json}})
  raw = ::Sebas::Orchestration::Calendar::RawSnapshot.build("application/json", payload)
  inst = ::Sebas::Orchestration::Calendar::MirrorInstanceDraft.new(
    original_recurrence_key: "",
    uid: uid || "#{resource_id}@example.com",
    kind: kind,
    busy: kind == "event" ? true : nil,
    all_day: false,
    start_at: start_at,
    end_at: end_at,
    wall_start: nil,
    wall_tz: nil,
    todo_state: kind == "todo" ? "notStarted" : nil,
    ambiguous_local_time: false
  )
  ::Sebas::Orchestration::Calendar::MirrorResourceDraft.new(
    resource_id: resource_id,
    raw: raw,
    instances: [inst],
    resource_href: "https://example.test/#{resource_id}",
    etag: etag,
    sequence: 1_i64,
    remote_updated_at: "2026-12-02T08:00:00Z"
  )
end

# 模拟进程强杀（非 SyncError 异常：引擎不得吞掉，靠写入顺序保证重启幂等与游标不前推）
class SimulatedKillError < Exception; end

# 假只读适配器（仅实现 ReadOnlyCalendarAdapter 五操作，供契约与故障注入测试）
class FakeCalendarAdapter < ::Sebas::Orchestration::Calendar::ReadOnlyCalendarAdapter
  getter provider : String
  property matrix : ::Sebas::Orchestration::Calendar::CapabilityMatrix
  property page_calls : Array(Tuple(String, String?)) = [] of Tuple(String, String?)
  property delta_calls : Array(Tuple(String, String, String?)) = [] of Tuple(String, String, String?)

  @page_handler : (::Sebas::Orchestration::Calendar::CollectionDescriptor, ::Sebas::Orchestration::Calendar::SyncScope, String? -> ::Sebas::Orchestration::Calendar::PageResult)?
  @delta_handler : (::Sebas::Orchestration::Calendar::CollectionDescriptor, ::Sebas::Orchestration::Calendar::SyncCursor, String? -> ::Sebas::Orchestration::Calendar::DeltaResult)?
  @probe_handler : (::Sebas::Orchestration::Calendar::CollectionDescriptor -> ::Sebas::Orchestration::Calendar::CapabilityMatrix)?

  def initialize(@provider : String = "google",
                 @matrix : ::Sebas::Orchestration::Calendar::CapabilityMatrix = ::Sebas::Orchestration::Calendar::CapabilityMatrix.new(
                   incremental_cursor: ::Sebas::Orchestration::Calendar::CapabilitySupport::Supported
                 ))
  end

  def on_probe(&block : ::Sebas::Orchestration::Calendar::CollectionDescriptor -> ::Sebas::Orchestration::Calendar::CapabilityMatrix) : Nil
    @probe_handler = block
  end

  def on_fetch_page(&block : ::Sebas::Orchestration::Calendar::CollectionDescriptor, ::Sebas::Orchestration::Calendar::SyncScope, String? -> ::Sebas::Orchestration::Calendar::PageResult) : Nil
    @page_handler = block
  end

  def on_fetch_delta(&block : ::Sebas::Orchestration::Calendar::CollectionDescriptor, ::Sebas::Orchestration::Calendar::SyncCursor, String? -> ::Sebas::Orchestration::Calendar::DeltaResult) : Nil
    @delta_handler = block
  end

  def list_collections(account_id : String) : Array(::Sebas::Orchestration::Calendar::CollectionDescriptor)
    [sample_collection(provider: @provider, account_id: account_id)]
  end

  def probe_capabilities(collection : ::Sebas::Orchestration::Calendar::CollectionDescriptor) : ::Sebas::Orchestration::Calendar::CapabilityMatrix
    if handler = @probe_handler
      return handler.call(collection)
    end
    @matrix
  end

  def fetch_page(collection : ::Sebas::Orchestration::Calendar::CollectionDescriptor,
                 scope : ::Sebas::Orchestration::Calendar::SyncScope,
                 page_token : String? = nil) : ::Sebas::Orchestration::Calendar::PageResult
    @page_calls << {collection.collection_id, page_token}
    handler = @page_handler
    raise "page_handler not configured" if handler.nil?
    handler.call(collection, scope, page_token)
  end

  def fetch_delta(collection : ::Sebas::Orchestration::Calendar::CollectionDescriptor,
                  cursor : ::Sebas::Orchestration::Calendar::SyncCursor,
                  page_token : String? = nil) : ::Sebas::Orchestration::Calendar::DeltaResult
    @delta_calls << {collection.collection_id, cursor.value, page_token}
    handler = @delta_handler
    raise "delta_handler not configured" if handler.nil?
    handler.call(collection, cursor, page_token)
  end
end

module Sebas
  module Orchestration
    module Calendar
      describe "Sebas::Orchestration::Calendar::SyncEngine" do
        it "completes paginated full sync before advancing cursor, then applies incremental upsert/delete" do
          store = calendar_sync_store("full-then-delta")
          adapter = FakeCalendarAdapter.new("google")
          col = sample_collection("google", "acct-1", "primary")
          scope = SyncScope.new("google:primary")
          cursor_mid_page : String? = "not-checked"

          adapter.on_fetch_page do |_collection, _scope, token|
            if token.nil?
              # 即使中间页意外携带 final_cursor，引擎也绝不得在分页未完时提前落库
              PageResult.new(
                items: [sample_draft("ev-1", etag: %("v1"))],
                next_page_token: "p2",
                final_cursor: SyncCursor.new("google_sync_token", "premature-tok", "google:primary")
              )
            else
              cursor_mid_page = store.external_collection("google", "acct-1", "primary").cursor_value
              PageResult.new(
                items: [sample_draft("ev-2", etag: %("v1"))],
                next_page_token: nil,
                final_cursor: SyncCursor.new("google_sync_token", "tok-1", "google:primary")
              )
            end
          end

          triggers = [] of EvaluationTrigger
          t0 = Time.utc(2026, 12, 2, 8, 0, 0)
          engine = SyncEngine.new(store, on_evaluation: ->(trigger : EvaluationTrigger) { triggers << trigger; nil },
            clock: -> { t0 })

          full_report = engine.sync_collection(adapter, col, scope)
          full_report.mode.should eq("full")
          full_report.status.should eq("synced")
          full_report.upserted_resources.should eq(2)
          full_report.cursor_advanced.should be_true
          cursor_mid_page.should be_nil
          store.external_collection("google", "acct-1", "primary").cursor_value.should eq("tok-1")
          triggers.size.should eq(1)
          triggers[0].changes.size.should eq(2)

          # 第二轮走增量：更新 ev-1、删除 ev-2、重复删除 ev-missing 幂等忽略
          adapter.on_fetch_delta do |_collection, cursor, _token|
            cursor.value.should eq("tok-1")
            cursor.scope.should eq("google:primary")
            DeltaResult.new(
              changes: [
                DeltaChange.upsert(sample_draft("ev-1", etag: %("v2"))),
                DeltaChange.delete("ev-2"),
                DeltaChange.delete("ev-never-existed"),
              ],
              next_page_token: nil,
              next_cursor: SyncCursor.new("google_sync_token", "tok-2", "google:primary")
            )
          end

          delta_report = engine.sync_collection(adapter, col, scope, now: t0 + 1.minute)
          delta_report.mode.should eq("delta")
          delta_report.status.should eq("synced")
          delta_report.upserted_resources.should eq(1)
          delta_report.deleted_resources.should eq(1)
          delta_report.cursor_advanced.should be_true
          store.external_collection("google", "acct-1", "primary").cursor_value.should eq("tok-2")
          store.external_resource("google", "acct-1", "primary", "ev-1").etag.should eq(%("v2"))
          store.live_resources("google", "acct-1", "primary").map(&.resource_id).should eq(["ev-1"])
          store.close
        end

        it "does not duplicate rows or advance cursor when killed mid-pagination and restarted (验收① + 重复页)" do
          store = calendar_sync_store("mid-kill-restart")
          adapter = FakeCalendarAdapter.new("google")
          col = sample_collection("google", "acct-1", "primary")
          scope = SyncScope.new("google:primary")
          should_crash = true

          adapter.on_fetch_page do |_collection, _scope, token|
            if token.nil?
              PageResult.new(
                items: [sample_draft("ev-1"), sample_draft("ev-2")],
                next_page_token: "page-2"
              )
            elsif should_crash
              raise SimulatedKillError.new("simulated SIGKILL on page 2")
            else
              # 重启后第二页甚至重复包含 ev-2，验证重复页幂等不产生第二行
              PageResult.new(
                items: [sample_draft("ev-2", etag: %("v2")), sample_draft("ev-3")],
                next_page_token: nil,
                final_cursor: SyncCursor.new("google_sync_token", "tok-complete", "google:primary")
              )
            end
          end

          engine1 = SyncEngine.new(store, clock: -> { Time.utc(2026, 12, 2, 8, 0, 0) })
          expect_raises(SimulatedKillError) { engine1.sync_collection(adapter, col, scope) }

          # 中途崩溃后断言：前页资源已落库，但游标未前推，且无误删
          store.external_collection("google", "acct-1", "primary").cursor_value.should be_nil
          store.db.scalar("SELECT COUNT(*) FROM external_mirror_resources").should eq(2)
          store.db.scalar("SELECT COUNT(*) FROM external_mirror_instances").should eq(2)

          # 模拟进程重启：新建引擎重拉全量（含重复页），不重复入库且完成后才前推游标
          should_crash = false
          engine2 = SyncEngine.new(store, clock: -> { Time.utc(2026, 12, 2, 8, 1, 0) })
          report = engine2.sync_collection(adapter, col, scope)
          report.status.should eq("synced")
          report.cursor_advanced.should be_true
          store.external_collection("google", "acct-1", "primary").cursor_value.should eq("tok-complete")
          store.db.scalar("SELECT COUNT(*) FROM external_mirror_resources").should eq(3)
          store.db.scalar("SELECT COUNT(*) FROM external_mirror_instances").should eq(3)
          store.external_resource("google", "acct-1", "primary", "ev-2").etag.should eq(%("v2"))
          store.close
        end

        it "clears stale cursor on 410 CursorExpiredError and performs full rebuild with diff delete (验收②)" do
          store = calendar_sync_store("410-rebuild")
          adapter = FakeCalendarAdapter.new("google")
          col = sample_collection("google", "acct-1", "primary")
          scope = SyncScope.new("google:primary")

          # 初始全量建立 3 条资源与旧游标 tok-old
          adapter.on_fetch_page do |_collection, _scope, _token|
            PageResult.new(
              items: [sample_draft("ev-1"), sample_draft("ev-2"), sample_draft("ev-3")],
              final_cursor: SyncCursor.new("google_sync_token", "tok-old", "google:primary")
            )
          end
          engine = SyncEngine.new(store, clock: -> { Time.utc(2026, 12, 2, 8, 0, 0) })
          engine.sync_collection(adapter, col, scope).status.should eq("synced")
          store.external_collection("google", "acct-1", "primary").cursor_value.should eq("tok-old")

          # 下轮增量收到 410：先清旧游标（可在 fetch_page 内直接观测为 nil），再全量重建删掉 ev-3
          cursor_during_rebuild : String? = "still-present"
          adapter.on_fetch_delta do |_collection, _cursor, _token|
            raise CursorExpiredError.new("HTTP 410 Gone")
          end
          adapter.on_fetch_page do |_collection, _scope, _token|
            cursor_during_rebuild = store.external_collection("google", "acct-1", "primary").cursor_value
            PageResult.new(
              items: [sample_draft("ev-1", etag: %("v2")), sample_draft("ev-2")],
              final_cursor: SyncCursor.new("google_sync_token", "tok-rebuilt", "google:primary")
            )
          end

          rebuild_report = engine.sync_collection(adapter, col, scope, now: Time.utc(2026, 12, 2, 8, 10, 0))
          cursor_during_rebuild.should be_nil
          rebuild_report.mode.should eq("rebuild_after_expired")
          rebuild_report.status.should eq("synced")
          rebuild_report.cursor_cleared.should be_true
          rebuild_report.cursor_advanced.should be_true
          rebuild_report.deleted_resources.should eq(1)
          store.external_collection("google", "acct-1", "primary").cursor_value.should eq("tok-rebuilt")
          store.live_resources("google", "acct-1", "primary").map(&.resource_id).should eq(["ev-1", "ev-2"])
          store.external_resource("google", "acct-1", "primary", "ev-3").deleted_at.should_not be_nil

          # 410 重建中途崩溃时：旧游标也已清除，重启不再撞 410
          adapter.on_fetch_delta { |_c, _cur, _t| raise CursorExpiredError.new("HTTP 410 again") }
          adapter.on_fetch_page { |_c, _s, _t| raise SimulatedKillError.new("crash during rebuild") }
          expect_raises(SimulatedKillError) { engine.sync_collection(adapter, col, scope) }
          store.external_collection("google", "acct-1", "primary").cursor_value.should be_nil

          # cursor_scope 变更（如 Graph 时间窗变化）同样触发清旧游标并全量重建
          store.set_collection_cursor!("google", "acct-1", "primary",
            "google_sync_token", "tok-win-old", "window:2026-12")
          new_scope = SyncScope.new("window:2027-01")
          adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(
              items: [sample_draft("ev-1")],
              final_cursor: SyncCursor.new("google_sync_token", "tok-win-new", "window:2027-01")
            )
          end
          scope_report = engine.sync_collection(adapter, col, new_scope, now: Time.utc(2026, 12, 2, 9, 0, 0))
          scope_report.mode.should eq("rebuild_after_expired")
          scope_report.cursor_cleared.should be_true
          store.external_collection("google", "acct-1", "primary").cursor_scope.should eq("window:2027-01")
          store.external_collection("google", "acct-1", "primary").cursor_value.should eq("tok-win-new")
          store.close
        end

        it "marks partial_failure without advancing cursor on item errors and multi-collection failures (验收③)" do
          store = calendar_sync_store("partial-failure")
          adapter = FakeCalendarAdapter.new("microsoft")
          col_ok = sample_collection("microsoft", "m-1", "cal-ok")
          col_partial = sample_collection("microsoft", "m-1", "cal-partial")

          # 先初始化两个集合的既有游标与一条已关联资源
          engine = SyncEngine.new(store, clock: -> { Time.utc(2026, 12, 2, 8, 0, 0) })
          adapter.on_fetch_page do |collection, scope, _token|
            PageResult.new(
              items: [sample_draft("#{collection.collection_id}-ev-0")],
              final_cursor: SyncCursor.new("graph_delta_link", "delta-0-#{collection.collection_id}", scope.cursor_scope)
            )
          end
          engine.sync_collection(adapter, col_ok, SyncScope.new("scope:cal-ok"))
          engine.sync_collection(adapter, col_partial, SyncScope.new("scope:cal-partial"))
          store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
            id: "link-p0", subject_type: "commitment", subject_id: "c-1",
            provider: "microsoft", account_id: "m-1", collection_id: "cal-partial",
            resource_id: "cal-partial-ev-0", original_recurrence_key: "",
            writer: "external", access: "read_only", sync_direction: "inbound_read_only",
            privacy_profile: "busy_only", sync_state: "synced", last_reconcile_status: "synced",
            last_reconciled_at: "2026-12-02T08:00:00Z", created_at: "2026-12-02T08:00:00Z",
            updated_at: "2026-12-02T08:00:00Z"
          ))

          # 多集合同步：cal-ok 成功前推游标；cal-partial 内 1 条合法 + 1 条空载荷失败 → partial_failure 不前推游标
          adapter.on_fetch_delta do |collection, _cursor, _token|
            if collection.collection_id == "cal-ok"
              DeltaResult.new(
                changes: [DeltaChange.upsert(sample_draft("cal-ok-ev-1"))],
                next_cursor: SyncCursor.new("graph_delta_link", "delta-1-cal-ok", "scope:cal-ok")
              )
            else
              bad_raw = RawSnapshot.new("application/json", "utf-8", "", "0" * 64)
              bad_draft = MirrorResourceDraft.new(resource_id: "cal-partial-ev-0", raw: bad_raw,
                instances: [] of MirrorInstanceDraft)
              DeltaResult.new(
                changes: [
                  DeltaChange.upsert(sample_draft("cal-partial-ev-good")),
                  DeltaChange.upsert(bad_draft),
                ],
                next_cursor: SyncCursor.new("graph_delta_link", "delta-1-must-not-commit", "scope:cal-partial")
              )
            end
          end

          acct_report = engine.sync_account(adapter, "m-1", [col_ok, col_partial],
            now: Time.utc(2026, 12, 2, 8, 5, 0)) { |col| SyncScope.new("scope:#{col.collection_id}") }

          # 账户级绝不掩盖局部失败为 synced
          acct_report.overall_status.should eq("partial_failure")
          ok_rep = acct_report.collections.find! { |rep| rep.collection_id == "cal-ok" }
          part_rep = acct_report.collections.find! { |rep| rep.collection_id == "cal-partial" }

          ok_rep.status.should eq("synced")
          ok_rep.cursor_advanced.should be_true
          store.external_collection("microsoft", "m-1", "cal-ok").cursor_value.should eq("delta-1-cal-ok")

          part_rep.status.should eq("partial_failure")
          part_rep.upserted_resources.should eq(1)
          part_rep.cursor_advanced.should be_false
          part_rep.errors.size.should eq(1)
          store.external_collection("microsoft", "m-1", "cal-partial").cursor_value.should eq("delta-0-cal-partial")
          store.external_collection("microsoft", "m-1", "cal-partial").last_reconcile_status.should eq("partial_failure")
          # 合法对象已独立落库；命中失败对象的 ExternalLink 标 partial_failure → sync_state=failed
          store.external_resource?("microsoft", "m-1", "cal-partial", "cal-partial-ev-good").should_not be_nil
          store.external_link("link-p0").sync_state.should eq("failed")
          store.external_link("link-p0").last_reconcile_status.should eq("partial_failure")
          store.close
        end

        it "restricts diff deletes to the declared observation window on window_full_scan (§3.1.7)" do
          store = calendar_sync_store("window-scope-boundary")
          # CalDAV 不宣称增量游标 → CapabilityMatrix 自动降级 delta_mode = window_full_scan
          caldav_matrix = CapabilityMatrix.new(incremental_cursor: CapabilitySupport::Unclaimed)
          caldav_matrix.delta_mode.should eq("window_full_scan")
          adapter = FakeCalendarAdapter.new("caldav", caldav_matrix)
          col = sample_collection("caldav", "c-1", "/cal/work/")
          engine = SyncEngine.new(store, clock: -> { Time.utc(2026, 12, 2, 8, 0, 0) })

          # 先种下 4 条资源：2 条在 12 月窗内、1 条在明年 2 月（窗外）、1 条无时间 TODO
          full_scope = SyncScope.new("caldav:/cal/work/")
          adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(items: [
              sample_draft("in-kept", start_at: "2026-12-10T02:00:00Z", end_at: "2026-12-10T03:00:00Z"),
              sample_draft("in-gone", start_at: "2026-12-20T02:00:00Z", end_at: "2026-12-20T03:00:00Z"),
              sample_draft("out-of-window", start_at: "2027-02-01T02:00:00Z", end_at: "2027-02-01T03:00:00Z"),
              sample_draft("todo-untimed", start_at: nil, end_at: nil, kind: "todo"),
            ])
          end
          engine.sync_collection(adapter, col, full_scope).status.should eq("synced")
          store.external_collection("caldav", "c-1", "/cal/work/").delta_mode.should eq("window_full_scan")
          store.external_collection("caldav", "c-1", "/cal/work/").cursor_value.should be_nil

          # 12 月时间窗扫描只返回 in-kept：只删 in-gone，窗外 out-of-window 与无时间 todo-untimed 绝不误删
          dec_scope = SyncScope.new(
            cursor_scope: "window:2026-12",
            window_start: "2026-12-01T00:00:00Z",
            window_end: "2026-12-31T23:59:59Z"
          )
          adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(items: [
              sample_draft("in-kept", etag: %("v2"), start_at: "2026-12-10T02:00:00Z", end_at: "2026-12-10T03:00:00Z"),
            ])
          end
          win_report = engine.sync_collection(adapter, col, dec_scope, now: Time.utc(2026, 12, 2, 9, 0, 0))
          win_report.mode.should eq("window_full_scan")
          win_report.status.should eq("synced")
          win_report.deleted_resources.should eq(1)
          win_report.cursor_advanced.should be_false
          store.live_resources("caldav", "c-1", "/cal/work/").map(&.resource_id).should eq(
            ["in-kept", "out-of-window", "todo-untimed"]
          )
          store.external_resource("caldav", "c-1", "/cal/work/", "in-gone").deleted_at.should_not be_nil
          store.close
        end

        it "coalesces short-window burst changes into one evaluation trigger without touching Commitment (§1/§6.3)" do
          store = calendar_sync_store("coalesce-and-watch")
          # 创建一条本地 Commitment：同步全程严禁修改其状态、字段或写入任何提醒投递
          commitment = ::Sebas::Platform::Store::CommitmentRow.new(
            id: "c-guard-1", outcome: "准备季度汇报", source: "用户原话", owner: "user-a", state: "ready",
            due_at: "2026-12-20T10:00:00Z", prepare_window: nil, due_wall: nil, due_tz: nil,
            completion_condition: nil, followup_policy: nil, remind_policy: nil,
            plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
            next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
            created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z"
          )
          store.insert_commitment(commitment)

          adapter = FakeCalendarAdapter.new("google")
          col = sample_collection("google", "acct-1", "primary")
          scope = SyncScope.new("google:primary")

          # 初始全量并挂两条 ExternalLink 指向同一 Commitment，再设一个已过期 watch
          adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(
              items: [sample_draft("ev-a"), sample_draft("ev-b")],
              final_cursor: SyncCursor.new("google_sync_token", "tok-0", "google:primary")
            )
          end
          t0 = Time.utc(2026, 12, 2, 10, 0, 0)
          init_engine = SyncEngine.new(store, clock: -> { t0 })
          init_engine.sync_collection(adapter, col, scope)
          store.set_collection_watch!("google", "acct-1", "primary",
            "watch-1", "res-1", (t0 - 10.minutes).to_rfc3339)

          ["ev-a", "ev-b"].each_with_index do |res_id, idx|
            store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
              id: "link-#{idx}", subject_type: "commitment", subject_id: "c-guard-1",
              provider: "google", account_id: "acct-1", collection_id: "primary",
              resource_id: res_id, original_recurrence_key: "",
              writer: "external", access: "read_only", sync_direction: "inbound_read_only",
              privacy_profile: "busy_only", sync_state: "synced", last_reconcile_status: "synced",
              last_reconciled_at: t0.to_rfc3339, created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            ))
          end

          # 使用 5 秒批量合并窗口，连续处理两轮漏通知/watch hint 增量变化
          triggers = [] of EvaluationTrigger
          coalescer = ChangeCoalescer.new(5.seconds)
          engine = SyncEngine.new(store,
            on_evaluation: ->(trigger : EvaluationTrigger) { triggers << trigger; nil },
            coalescer: coalescer,
            clock: -> { t0 })

          round = 0
          adapter.on_fetch_delta do |_c, _cur, _t|
            round += 1
            if round == 1
              DeltaResult.new(
                changes: [DeltaChange.upsert(sample_draft("ev-a", etag: %("v2")))],
                next_cursor: SyncCursor.new("google_sync_token", "tok-1", "google:primary")
              )
            else
              DeltaResult.new(
                changes: [DeltaChange.delete("ev-b")],
                next_cursor: SyncCursor.new("google_sync_token", "tok-2", "google:primary")
              )
            end
          end

          rep1 = engine.handle_watch_hint(adapter, col, scope, now: t0 + 1.second)
          rep1.watch_renewal_needed.should be_true
          rep2 = engine.handle_watch_hint(adapter, col, scope, now: t0 + 3.seconds)
          rep2.deleted_resources.should eq(1)
          # 5 秒窗口未到：两次短时变化仍在缓冲，未重复触发评估
          triggers.should be_empty
          coalescer.pending_change_count.should eq(2)

          # T0 + 6s 到窗：flush 仅触发 1 次评估，去重合并指向 c-guard-1 的两条关联
          flushed = engine.flush_coalesced(t0 + 6.seconds)
          flushed.should_not be_nil
          triggers.size.should eq(1)
          triggers[0].changes.size.should eq(2)
          triggers[0].affected_subjects.size.should eq(1)
          triggers[0].affected_subjects[0].subject_id.should eq("c-guard-1")
          triggers[0].affected_subjects[0].link_ids.should eq(["link-0", "link-1"])

          # 硬边界验证：外部事件删除后，本地 Commitment 完好无损且零提醒投递
          after = store.commitment("c-guard-1")
          after.should eq(commitment)
          store.db.scalar("SELECT COUNT(*) FROM notification_deliveries").should eq(0)
          store.close
        end

        it "fails closed on duplicate page tokens, scope mismatch, ConflictError, UnknownSyncError, and AuthRevokedError" do
          store = calendar_sync_store("fail-closed-errors")
          store.insert_commitment(::Sebas::Platform::Store::CommitmentRow.new(
            id: "c-keep", outcome: "本地意图保留", source: "用户原话", owner: "user-a", state: "active",
            due_at: nil, prepare_window: nil, due_wall: nil, due_tz: nil,
            completion_condition: nil, followup_policy: nil, remind_policy: nil,
            plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
            next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
            created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z"
          ))

          adapter = FakeCalendarAdapter.new("google")
          col = sample_collection("google", "acct-1", "primary")
          scope = SyncScope.new("google:primary")
          t0 = Time.utc(2026, 12, 2, 11, 0, 0)
          engine = SyncEngine.new(store, clock: -> { t0 })

          # 1) 重复分页游标循环 → fail-closed unknown，游标不前推
          adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(items: [sample_draft("ev-1")], next_page_token: "loop-token")
          end
          loop_rep = engine.sync_collection(adapter, col, scope)
          loop_rep.status.should eq("unknown")
          loop_rep.cursor_advanced.should be_false
          store.external_collection("google", "acct-1", "primary").cursor_value.should be_nil

          # 2) 返回错配 cursor_scope → fail-closed unknown，拒绝写入污染游标
          adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(
              items: [sample_draft("ev-1")],
              final_cursor: SyncCursor.new("google_sync_token", "bad-scope-tok", "wrong:scope")
            )
          end
          mismatch_rep = engine.sync_collection(adapter, col, scope)
          mismatch_rep.status.should eq("unknown")
          mismatch_rep.cursor_advanced.should be_false
          store.external_collection("google", "acct-1", "primary").cursor_value.should be_nil

          # 正常建游标与关联
          adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(
              items: [sample_draft("ev-1")],
              final_cursor: SyncCursor.new("google_sync_token", "tok-valid", "google:primary")
            )
          end
          engine.sync_collection(adapter, col, scope).status.should eq("synced")
          store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
            id: "link-keep", subject_type: "commitment", subject_id: "c-keep",
            provider: "google", account_id: "acct-1", collection_id: "primary",
            resource_id: "ev-1", original_recurrence_key: "",
            writer: "external", access: "read_only", sync_direction: "inbound_read_only",
            privacy_profile: "busy_only", sync_state: "synced", last_reconcile_status: "synced",
            last_reconciled_at: t0.to_rfc3339, created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
          ))

          # 3) ConflictError → conflicted，关联置 stale，游标不前推
          adapter.on_fetch_delta { |_c, _cur, _t| raise ConflictError.new("etag mismatch") }
          conf_rep = engine.sync_collection(adapter, col, scope)
          conf_rep.status.should eq("conflicted")
          conf_rep.cursor_advanced.should be_false
          store.external_link("link-keep").sync_state.should eq("stale")
          store.external_collection("google", "acct-1", "primary").cursor_value.should eq("tok-valid")

          # 4) UnknownSyncError → unknown，关联置 failed，游标不前推
          adapter.on_fetch_delta { |_c, _cur, _t| raise UnknownSyncError.new("timeout") }
          unk_rep = engine.sync_collection(adapter, col, scope)
          unk_rep.status.should eq("unknown")
          store.external_link("link-keep").sync_state.should eq("failed")

          # 5) AuthRevokedError → 记 auth 失效（enabled 保持 1）并把关联置 revoked，
          #    本地 Commitment 完整保留；退避期内不再调用适配器（#524 起与运维停用分离）
          adapter.on_fetch_delta { |_c, _cur, _t| raise AuthRevokedError.new("HTTP 401") }
          rev_rep = engine.sync_collection(adapter, col, scope)
          rev_rep.status.should eq("revoked")
          failed_channel = store.external_collection("google", "acct-1", "primary")
          failed_channel.enabled.should be_true # #524：不是运维停用，不能永久钉死
          failed_channel.auth_blocked.should be_true
          failed_channel.auth_failed_count.should eq(1)
          fanout = store.external_link("link-keep")
          fanout.sync_state.should eq("revoked")
          store.commitment("c-keep").state.should eq("active")

          calls_before = adapter.delta_calls.size
          engine.sync_collection(adapter, col, scope).status.should eq("revoked")
          adapter.delta_calls.size.should eq(calls_before)
          store.close
        end

        # #524 回归：凭据过期一次不会让集合永久停摆——退避到期后自动重试，
        # 换有效凭据即自愈，不需要删库或人工恢复。
        it "recovers from credential failure automatically after backoff (#524)" do
          store = calendar_sync_store("auth-auto-recovery")
          store.insert_commitment(::Sebas::Platform::Store::CommitmentRow.new(
            id: "c-auth", outcome: "本地意图保留", source: "用户原话", owner: "user-a", state: "active",
            due_at: nil, prepare_window: nil, due_wall: nil, due_tz: nil,
            completion_condition: nil, followup_policy: nil, remind_policy: nil,
            plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
            next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
            created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z"
          ))
          adapter = FakeCalendarAdapter.new("google")
          col = sample_collection("google", "acct-1", "primary")
          scope = SyncScope.new("google:primary")
          t0 = Time.utc(2026, 12, 2, 11, 0, 0)
          now = t0
          engine = SyncEngine.new(store, clock: -> { now })

          # 首轮成功（不落 final_cursor，后续仍走 full：本用例只关心凭据终态）
          adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(items: [sample_draft("ev-auth")])
          end
          engine.sync_collection(adapter, col, scope).status.should eq("synced")
          store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
            id: "link-auth", subject_type: "commitment", subject_id: "c-auth",
            provider: "google", account_id: "acct-1", collection_id: "primary",
            resource_id: "ev-auth", original_recurrence_key: "",
            writer: "external", access: "read_only", sync_direction: "inbound_read_only",
            privacy_profile: "busy_only", sync_state: "synced", last_reconcile_status: "synced",
            last_reconciled_at: t0.to_rfc3339, created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
          ))

          # ① access token 到期：401 → auth_blocked，enabled 仍是 1，链路 revoked
          adapter.on_fetch_page { |_c, _s, _t| raise AuthRevokedError.new("HTTP 401") }
          failed = engine.sync_collection(adapter, col, scope)
          failed.status.should eq("revoked")
          failed.errors.first.code.should eq("auth_revoked")
          ch = store.external_collection("google", "acct-1", "primary")
          ch.enabled.should be_true
          ch.auth_blocked.should be_true
          ch.last_reconcile_status.should eq("revoked")
          store.external_link("link-auth").sync_state.should eq("revoked")

          # ② 退避期内：不打 provider，错误码区分成 auth_backoff（可读计数与错误码）
          calls_before = adapter.page_calls.size
          now = t0 + 30.seconds
          backoff = engine.sync_collection(adapter, col, scope)
          backoff.status.should eq("revoked")
          backoff.errors.first.code.should eq("auth_backoff")
          backoff.errors.first.message.to_s.should contain("auth_revoked")
          adapter.page_calls.size.should eq(calls_before)

          # ③ 换回有效凭据 + 退避到期：自动恢复（无任何人工恢复动作）
          adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(items: [sample_draft("ev-auth", etag: %("e2"))])
          end
          now = t0 + 61.seconds
          recovered = engine.sync_collection(adapter, col, scope)
          recovered.status.should eq("synced")
          ch = store.external_collection("google", "acct-1", "primary")
          ch.auth_blocked.should be_false
          ch.auth_failed_count.should eq(0)
          ch.last_auth_error.should be_nil
          ch.next_auth_probe_at.should be_nil
          store.external_link("link-auth").sync_state.should eq("synced")
          store.commitment("c-auth").state.should eq("active")

          # ④ 运维停用仍是不可逆（短路，不打 provider）；显式 restore 能拉回
          store.revoke_collection!("google", "acct-1", "primary", (t0 + 2.hours).to_rfc3339)
          calls_before = adapter.page_calls.size
          engine.sync_collection(adapter, col, scope).status.should eq("revoked")
          adapter.page_calls.size.should eq(calls_before)
          store.restore_collection!("google", "acct-1", "primary", (t0 + 3.hours).to_rfc3339)
          store.external_collection("google", "acct-1", "primary").enabled.should be_true
          store.close
        end

        it "blocks half/inverted window deletes, isolates probe errors, preserves mid-page counts, sanitizes multi-page 410 changes, and rejects invalid cursors before diff delete (独立核验整改)" do
          store = calendar_sync_store("verifier-regressions")
          t0 = Time.utc(2026, 12, 2, 12, 0, 0)

          # 1) 阻断回归：半时间窗与倒置时间窗均 fail-closed 零删除（绝不退化为全集合删除）
          caldav_adapter = FakeCalendarAdapter.new("caldav",
            CapabilityMatrix.new(incremental_cursor: CapabilitySupport::Unclaimed))
          caldav_col = sample_collection("caldav", "c-1", "/cal/a/")
          engine = SyncEngine.new(store, clock: -> { t0 })
          caldav_adapter.on_fetch_page do |_collection, _scope, _token|
            PageResult.new(items: [
              sample_draft("long-ev", start_at: "2026-12-01T00:00:00Z", end_at: "2026-12-31T23:59:59Z"),
              sample_draft("untimed-todo", start_at: nil, end_at: nil, kind: "todo"),
            ])
          end
          engine.sync_collection(caldav_adapter, caldav_col, SyncScope.new("caldav:/cal/a/"))

          caldav_adapter.on_fetch_page { |_c, _s, _t| PageResult.new(items: [] of MirrorResourceDraft) }
          # 半时间窗（仅有 start 无 end；仅有 end 无 start）与倒置时间窗（start > end）
          half_start = SyncScope.new("half:start", window_start: "2026-12-10T00:00:00Z", window_end: nil)
          half_end = SyncScope.new("half:end", window_start: nil, window_end: "2026-12-20T00:00:00Z")
          inverted = SyncScope.new("inv", window_start: "2026-12-20T00:00:00Z", window_end: "2026-12-10T00:00:00Z")
          half_start.windowed?.should be_true
          half_end.windowed?.should be_true
          [half_start, half_end, inverted].each do |bad_scope|
            rep = engine.sync_collection(caldav_adapter, caldav_col, bad_scope)
            rep.deleted_resources.should eq(0)
          end
          store.live_resources("caldav", "c-1", "/cal/a/").map(&.resource_id).should eq(["long-ev", "untimed-todo"])

          # 2) 应修 #1：probe_capabilities 抛错在 sync_account 中被隔离，不中断其余集合
          probe_adapter = FakeCalendarAdapter.new("google")
          col_bad_probe = sample_collection("google", "g-iso", "bad-probe")
          col_good = sample_collection("google", "g-iso", "good-cal")
          probe_adapter.on_probe do |collection|
            raise AuthRevokedError.new("403 forbidden") if collection.collection_id == "bad-probe"
            CapabilityMatrix.new(incremental_cursor: CapabilitySupport::Supported)
          end
          probe_adapter.on_fetch_page do |_collection, scope, _token|
            PageResult.new(
              items: [sample_draft("good-ev")],
              final_cursor: SyncCursor.new("google_sync_token", "tok-good", scope.cursor_scope)
            )
          end
          acct_rep = engine.sync_account(probe_adapter, "g-iso", [col_bad_probe, col_good], now: t0) do |collection|
            SyncScope.new("scope:#{collection.collection_id}")
          end
          acct_rep.overall_status.should eq("partial_failure")
          acct_rep.collections.find! { |rep| rep.collection_id == "bad-probe" }.status.should eq("revoked")
          acct_rep.collections.find! { |rep| rep.collection_id == "good-cal" }.status.should eq("synced")
          store.external_resource?("google", "g-iso", "good-cal", "good-ev").should_not be_nil

          # 3) 应修 #2：多页增量第 2 页 410 不污染 changes_out 且不漏计前页已删资源
          triggers = [] of EvaluationTrigger
          engine_tr = SyncEngine.new(store,
            on_evaluation: ->(trigger : EvaluationTrigger) { triggers << trigger; nil },
            clock: -> { t0 })
          delta410_adapter = FakeCalendarAdapter.new("google")
          col410 = sample_collection("google", "g-410", "primary")
          scope410 = SyncScope.new("google:g-410:primary")
          delta410_adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(
              items: [sample_draft("ev-revived"), sample_draft("ev-gone")],
              final_cursor: SyncCursor.new("google_sync_token", "tok-init", scope410.cursor_scope)
            )
          end
          engine_tr.sync_collection(delta410_adapter, col410, scope410)
          triggers.clear

          delta410_adapter.on_fetch_delta do |_c, _cur, token|
            if token.nil?
              # 第 1 页删了 ev-revived 和 ev-gone，随后第 2 页撞 410
              DeltaResult.new(
                changes: [DeltaChange.delete("ev-revived"), DeltaChange.delete("ev-gone")],
                next_page_token: "d-p2"
              )
            else
              raise CursorExpiredError.new("410 on page 2")
            end
          end
          delta410_adapter.on_fetch_page do |_c, _s, _t|
            # 全量重建表明 ev-revived 仍存在，只有 ev-gone 真正删除
            PageResult.new(
              items: [sample_draft("ev-revived", etag: %("v2"))],
              final_cursor: SyncCursor.new("google_sync_token", "tok-after-410", scope410.cursor_scope)
            )
          end
          rep410 = engine_tr.sync_collection(delta410_adapter, col410, scope410)
          rep410.mode.should eq("rebuild_after_expired")
          rep410.status.should eq("synced")
          rep410.deleted_resources.should eq(1)
          triggers.size.should eq(1)
          revived_changes = triggers[0].changes.select { |change| change.resource_id == "ev-revived" }
          revived_changes.map(&.change_kind).should eq(["upsert"])
          gone_changes = triggers[0].changes.select { |change| change.resource_id == "ev-gone" }
          gone_changes.map(&.change_kind).should eq(["delete"])

          # 4) 应修 #3：分页中途抛 UnknownSyncError 时，报告如实记录前页已落库数（非 0）
          mid_adapter = FakeCalendarAdapter.new("google")
          col_mid = sample_collection("google", "g-mid", "primary")
          mid_adapter.on_fetch_page do |_c, _s, token|
            if token.nil?
              PageResult.new(items: [sample_draft("m-1"), sample_draft("m-2")], next_page_token: "p2")
            else
              raise UnknownSyncError.new("network reset on p2")
            end
          end
          mid_rep = engine.sync_collection(mid_adapter, col_mid, SyncScope.new("scope:mid"))
          mid_rep.status.should eq("unknown")
          mid_rep.upserted_resources.should eq(2)

          # 5) 应修 #4：非法游标（空值 / 未知 kind）在差集删除前即被 fail-closed 拦截，不删既有资源、不抛 StoreError
          inv_cur_adapter = FakeCalendarAdapter.new("google")
          col_inv = sample_collection("google", "g-invcur", "primary")
          scope_inv = SyncScope.new("scope:invcur")
          inv_cur_adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(
              items: [sample_draft("keep-me")],
              final_cursor: SyncCursor.new("google_sync_token", "tok-ok", scope_inv.cursor_scope)
            )
          end
          engine.sync_collection(inv_cur_adapter, col_inv, scope_inv).status.should eq("synced")
          store.clear_collection_cursor!("google", "g-invcur", "primary")

          # 末页返回空游标值且列表为空：必须在差集删除之前拒绝，keep-me 不被删除
          inv_cur_adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(
              items: [] of MirrorResourceDraft,
              final_cursor: SyncCursor.new("google_sync_token", "", scope_inv.cursor_scope)
            )
          end
          empty_tok_rep = engine.sync_collection(inv_cur_adapter, col_inv, scope_inv)
          empty_tok_rep.status.should eq("unknown")
          empty_tok_rep.deleted_resources.should eq(0)
          store.live_resources("google", "g-invcur", "primary").map(&.resource_id).should eq(["keep-me"])

          inv_cur_adapter.on_fetch_page do |_c, _s, _t|
            PageResult.new(
              items: [] of MirrorResourceDraft,
              final_cursor: SyncCursor.new("bogus_kind", "tok-x", scope_inv.cursor_scope)
            )
          end
          bad_kind_rep = engine.sync_collection(inv_cur_adapter, col_inv, scope_inv)
          bad_kind_rep.status.should eq("unknown")
          bad_kind_rep.deleted_resources.should eq(0)
          store.live_resources("google", "g-invcur", "primary").map(&.resource_id).should eq(["keep-me"])

          # 6) 顺手收口：负合并窗口抛 ArgumentError；sync_collection 拦截 provider 错配
          expect_raises(ArgumentError) { ChangeCoalescer.new(-1.seconds) }
          wrong_col = sample_collection("caldav", "g-invcur", "primary")
          engine.sync_collection(inv_cur_adapter, wrong_col, scope_inv).status.should eq("unknown")
          store.close
        end
      end
    end
  end
end
