require "spec"
require "file_utils"
require "json"
require "../../../src/platform/store/store"
require "../../../src/orchestration/calendar/sync_engine"
require "../../../src/orchestration/calendar/microsoft_graph_adapter"

# 录制回放 HTTP 桩（记录请求方法/URL/请求头/请求体并按路由回放）
class RecordedGraphTransport < ::Sebas::Orchestration::Calendar::HttpTransport
  record Call, method : String, url : String, headers : Hash(String, String), body : String?

  getter calls = [] of Call

  @handler : Proc(Call, ::Sebas::Orchestration::Calendar::HttpResponse)

  def initialize(&@handler : Call -> ::Sebas::Orchestration::Calendar::HttpResponse)
  end

  def request(method : String, url : String,
              headers : Hash(String, String), body : String? = nil) : ::Sebas::Orchestration::Calendar::HttpResponse
    call = Call.new(method, url, headers.dup, body)
    @calls << call
    @handler.call(call)
  end
end

def graph_spec_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-ms-graph-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def graph_json_ok(body : String, headers : Hash(String, String) = {} of String => String) : ::Sebas::Orchestration::Calendar::HttpResponse
  ::Sebas::Orchestration::Calendar::HttpResponse.new(200, headers, body)
end

def graph_calendar_col(account_id : String = "ms-acc-1", access : String = "read_only") : ::Sebas::Orchestration::Calendar::CollectionDescriptor
  ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
    provider: "microsoft",
    account_id: account_id,
    collection_id: "cal-work-imm",
    name: "Work Calendar",
    collection_type: "calendar",
    access: access,
    default_tz: "Eastern Standard Time",
    declared_components: ["VEVENT"]
  )
end

def graph_todo_col(account_id : String = "ms-acc-1", access : String = "read_write") : ::Sebas::Orchestration::Calendar::CollectionDescriptor
  ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
    provider: "microsoft",
    account_id: account_id,
    collection_id: "list-tasks-imm",
    name: "My Tasks",
    collection_type: "todo_list",
    access: access,
    default_tz: nil,
    declared_components: ["VTODO"]
  )
end

module Sebas
  module Orchestration
    module Calendar
      describe "Sebas::Orchestration::Calendar::MicrosoftGraphAdapter (M6.2-WP3 Microsoft Graph 只读适配器)" do
        it "exposes 11-cell CapabilityMatrix, experimental status, zero write methods, ImmutableId header, and lists calendars + todo lists" do
          base = "https://graph.example.test/v1.0"
          transport = RecordedGraphTransport.new do |call|
            if call.url == "#{base}/users/alice%40corp.example/calendars"
              graph_json_ok(<<-JSON)
                {"@odata.nextLink": "#{base}/users/alice%40corp.example/calendars?$skip=1",
                 "value": [
                  {"id": "cal-work-imm", "name": "Work Calendar", "canEdit": true, "timeZone": "Eastern Standard Time"}
                 ]}
                JSON
            elsif call.url == "#{base}/users/alice%40corp.example/calendars?$skip=1"
              graph_json_ok(<<-JSON)
                {"value": [
                  {"id": "cal-shared-imm", "name": "Team Holidays", "canEdit": false, "timeZone": "UTC"}
                 ]}
                JSON
            elsif call.url == "#{base}/users/alice%40corp.example/todo/lists"
              graph_json_ok(<<-JSON)
                {"value": [
                  {"id": "list-tasks-imm", "displayName": "My Tasks", "isOwner": true, "isShared": false}
                 ]}
                JSON
            elsif call.url == "#{base}/users/alice%40corp.example/calendars/cal-work-imm"
              graph_json_ok(%({"id": "cal-work-imm", "canEdit": true}))
            elsif call.url == "#{base}/users/alice%40corp.example/calendars/cal-shared-imm"
              graph_json_ok(%({"id": "cal-shared-imm", "canEdit": false}))
            elsif call.url == "#{base}/users/alice%40corp.example/todo/lists/list-tasks-imm"
              graph_json_ok(%({"id": "list-tasks-imm", "isOwner": true, "isShared": false}))
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = MicrosoftGraphAdapter.new(
            base_url: base,
            mailbox: "alice@corp.example",
            bearer_token: "eyJ.ms-readonly-token",
            transport: transport
          )

          adapter.provider.should eq("microsoft")
          adapter.mailbox.should eq("alice@corp.example")
          adapter.verification_status.should eq("experimental_unverified")

          # 反蔓延硬护栏（§2.1）：编译期静态断言绝不暴露五类写回/双向同步方法
          forbidden = %w[create_resource update_resource put_full_resource delete_resource sync_bidirectional]
          defined_methods = {% begin %}[{{ MicrosoftGraphAdapter.methods.map(&.name.stringify).splat }}]{% end %}
          forbidden.each { |method_name| defined_methods.should_not contain(method_name) }

          cols = adapter.list_collections("ms-acc-1")
          cols.size.should eq(3)
          cols[0].collection_type.should eq("calendar")
          cols[0].access.should eq("read_write")
          cols[0].default_tz.should eq("America/New_York")
          cols[1].collection_type.should eq("calendar")
          cols[1].access.should eq("read_only")
          cols[2].collection_type.should eq("todo_list")
          cols[2].declared_components.should eq(["VTODO"])

          # 强制请求 ImmutableId 与 Bearer 头
          transport.calls.all? { |call| call.headers["Prefer"]? == %(IdType="ImmutableId") }.should be_true
          transport.calls.first.headers["Authorization"]?.should eq("Bearer eyJ.ms-readonly-token")

          # 11 格能力矩阵严格对齐 calendar-adapter-contract.md §4 Microsoft Graph 列
          cal_matrix = adapter.probe_capabilities(cols[0])
          cal_matrix.vevent_read_mirror.should eq(CapabilitySupport::Supported)
          cal_matrix.vtodo_read_mirror.should eq(CapabilitySupport::Unsupported)
          cal_matrix.valarm_preserve.should eq(CapabilitySupport::Supported)
          cal_matrix.recurrence_master_and_exception.should eq(CapabilitySupport::Supported)
          cal_matrix.recurrence_lossless_cross_platform.should eq(CapabilitySupport::Unclaimed)
          cal_matrix.incremental_cursor.should eq(CapabilitySupport::Supported)
          cal_matrix.conditional_write_probe.should eq(CapabilitySupport::Supported)
          cal_matrix.server_rewrite_zero_diff.should eq(CapabilitySupport::Unclaimed)
          cal_matrix.bidirectional_full_sync.should eq(CapabilitySupport::Unsupported)
          cal_matrix.change_push_hint.should eq(CapabilitySupport::Supported)
          cal_matrix.push_as_complete_changelog.should eq(CapabilitySupport::Unsupported)
          cal_matrix.delta_mode.should eq("delta")

          ro_cal_matrix = adapter.probe_capabilities(cols[1])
          ro_cal_matrix.conditional_write_probe.should eq(CapabilitySupport::Unsupported)

          todo_matrix = adapter.probe_capabilities(cols[2])
          todo_matrix.vevent_read_mirror.should eq(CapabilitySupport::Unsupported)
          todo_matrix.vtodo_read_mirror.should eq(CapabilitySupport::Supported)
          todo_matrix.incremental_cursor.should eq(CapabilitySupport::Supported)
          todo_matrix.bidirectional_full_sync.should eq(CapabilitySupport::Unsupported)
        end

        it "binds calendarView/delta to time window, invalidates old deltaLink on window change, and holds cursor on pagination failure (验收①)" do
          store = graph_spec_store("window-scope-and-delta")
          base = "https://graph.example.test/v1.0"
          col = graph_calendar_col
          adapter_probe = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me")
          scope_w1 = adapter_probe.calendar_view_scope(col.collection_id, "2026-12-01T00:00:00Z", "2026-12-15T00:00:00Z")
          scope_w2 = adapter_probe.calendar_view_scope(col.collection_id, "2026-12-08T00:00:00Z", "2026-12-22T00:00:00Z")
          scope_w1.cursor_scope.should_not eq(scope_w2.cursor_scope)

          fail_p2 = true
          transport = RecordedGraphTransport.new do |call|
            if call.url == "#{base}/me/calendars/cal-work-imm"
              graph_json_ok(%({"id": "cal-work-imm", "canEdit": false}))
            elsif call.url == "#{base}/me/calendars/cal-work-imm/calendarView/delta?skiptoken=w1-p2"
              raise IO::Error.new("reset mid-delta-page") if fail_p2
              graph_json_ok(<<-JSON)
                {"@odata.deltaLink": "#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=tok-w1",
                 "value": [
                  {"id": "ev-in-both", "iCalUId": "both@ms", "@odata.etag": "\\"eb-1\\"", "changeKey": "ck-b1",
                   "type": "singleInstance", "showAs": "busy",
                   "start": {"dateTime": "2026-12-10T10:00:00.0000000", "timeZone": "UTC"},
                   "end": {"dateTime": "2026-12-10T11:00:00.0000000", "timeZone": "UTC"}},
                  {"id": "ev-gone-in-w2", "iCalUId": "gone@ms", "@odata.etag": "\\"eg-1\\"", "changeKey": "ck-g1",
                   "type": "singleInstance", "showAs": "busy",
                   "start": {"dateTime": "2026-12-12T10:00:00.0000000", "timeZone": "UTC"},
                   "end": {"dateTime": "2026-12-12T11:00:00.0000000", "timeZone": "UTC"}}
                 ]}
                JSON
            elsif call.url.includes?("startDateTime=2026-12-01")
              # 中间页注入干扰 @odata.deltaLink，验证适配器只在无 @odata.nextLink 末页才返回游标
              graph_json_ok(<<-JSON)
                {"@odata.nextLink": "#{base}/me/calendars/cal-work-imm/calendarView/delta?skiptoken=w1-p2",
                 "@odata.deltaLink": "#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=premature",
                 "value": [
                  {"id": "ev-outside-w2", "iCalUId": "out@ms", "@odata.etag": "\\"eo-1\\"", "changeKey": "ck-o1",
                   "type": "singleInstance", "showAs": "busy",
                   "start": {"dateTime": "2026-12-03T10:00:00.0000000", "timeZone": "UTC"},
                   "end": {"dateTime": "2026-12-03T11:00:00.0000000", "timeZone": "UTC"}}
                 ]}
                JSON
            elsif call.url.includes?("startDateTime=2026-12-08")
              # 新窗口 W2：ev-in-both 仍在，ev-gone-in-w2 在 W2 内消失（应墓碑），ev-outside-w2 在 W2 外（绝不误删）
              graph_json_ok(<<-JSON)
                {"@odata.deltaLink": "#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=tok-w2",
                 "value": [
                  {"id": "ev-in-both", "iCalUId": "both@ms", "@odata.etag": "\\"eb-2\\"", "changeKey": "ck-b2",
                   "type": "singleInstance", "showAs": "busy",
                   "start": {"dateTime": "2026-12-10T10:00:00.0000000", "timeZone": "UTC"},
                   "end": {"dateTime": "2026-12-10T11:00:00.0000000", "timeZone": "UTC"}}
                 ]}
                JSON
            elsif call.url.includes?("deltatoken=tok-w2")
              HttpResponse.new(400, {} of String => String, %({"error":{"code":"SyncStateNotFound","message":"Delta token expired"}}))
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", transport: transport)
          engine = SyncEngine.new(store)

          # 1) 分页中途失败 → 不前推 deltaLink
          interrupted = engine.sync_collection(adapter, col, scope_w1)
          interrupted.status.should eq("unknown")
          interrupted.cursor_advanced.should be_false
          store.external_collection("microsoft", col.account_id, col.collection_id).cursor_value.should be_nil

          # 2) 完成 W1 两页 → 写入 graph_delta_link 与 scope_w1
          fail_p2 = false
          r_w1 = engine.sync_collection(adapter, col, scope_w1)
          r_w1.status.should eq("synced")
          r_w1.cursor_advanced.should be_true
          ch1 = store.external_collection("microsoft", col.account_id, col.collection_id)
          ch1.cursor_kind.should eq("graph_delta_link")
          ch1.cursor_value.should eq("#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=tok-w1")
          ch1.cursor_scope.should eq(scope_w1.cursor_scope)

          # 3) 时间窗变更为 W2 → 触发新作用域、旧 deltaLink 失效清零并全量重建（验收①）
          r_w2 = engine.sync_collection(adapter, col, scope_w2)
          r_w2.mode.should eq("rebuild_after_expired")
          r_w2.status.should eq("synced")
          r_w2.cursor_cleared.should be_true
          r_w2.cursor_advanced.should be_true
          r_w2.deleted_resources.should eq(1)

          ch2 = store.external_collection("microsoft", col.account_id, col.collection_id)
          ch2.cursor_scope.should eq(scope_w2.cursor_scope)
          ch2.cursor_value.should eq("#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=tok-w2")

          # 窗口外对象 ev-outside-w2 保留未误删；W2 内消失对象 ev-gone-in-w2 落墓碑
          live_ids = store.live_instances("microsoft", col.account_id, col.collection_id).map(&.resource_id).sort!
          live_ids.should eq(["ev-in-both", "ev-outside-w2"])
          store.external_resource?("microsoft", col.account_id, col.collection_id, "ev-gone-in-w2").try(&.deleted_at).should_not be_nil

          # 4) SyncStateNotFound (HTTP 400) 同样触发 CursorExpiredError 清旧游标全量重建
          r_expired = engine.sync_collection(adapter, col, scope_w2)
          r_expired.mode.should eq("rebuild_after_expired")
          r_expired.cursor_cleared.should be_true
          r_expired.status.should eq("synced")
          store.close
        end

        it "expresses calendarView page size via Prefer: odata.maxpagesize, never `$top` (真机发现的 400)" do
          # 真机事实：calendarView/delta 带 `$top` 会被 Graph 直接 400 拒绝——
          # ErrorInvalidUrlQuery：change tracking 下页大小无法保证，只接受 Prefer 头。
          store = graph_spec_store("calendar-view-no-top")
          base = "https://graph.example.test/v1.0"
          col = graph_calendar_col
          seen = [] of RecordedGraphTransport::Call

          transport = RecordedGraphTransport.new do |call|
            seen << call
            if call.url == "#{base}/me/calendars/cal-work-imm"
              graph_json_ok(%({"id": "cal-work-imm", "canEdit": false}))
            else
              graph_json_ok(<<-JSON)
                {"@odata.deltaLink": "#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=tok-top",
                 "value": []}
                JSON
            end
          end
          adapter = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", transport: transport)
          engine = SyncEngine.new(store)
          scope = adapter.calendar_view_scope(col.collection_id, "2026-12-01T00:00:00Z", "2026-12-15T00:00:00Z")
          engine.sync_collection(adapter, col, scope).status.should eq("synced")

          delta_calls = seen.select(&.url.includes?("/calendarView/delta?"))
          delta_calls.size.should eq(1)
          delta_call = delta_calls.first
          # 1) 初始 URL 不得携带 `$top`。注意 `URI::Params` 会把 `$` 编码成 `%24`，
          #    只断言字面量 `$top` 会在缺陷回归时仍然通过（该回归曾因此不可证伪）。
          delta_call.url.should_not contain("$top")
          delta_call.url.should_not contain("%24top")
          delta_call.url.downcase.should_not contain("top=")
          # 2) 页大小改由 Prefer 头表达，且不可变 ID 偏好不得丢失
          prefer = delta_call.headers["Prefer"]
          prefer.should contain("odata.maxpagesize=#{MicrosoftGraphAdapter::DEFAULT_PAGE_SIZE}")
          prefer.should contain(%(IdType="ImmutableId"))
          store.close
        end

        it "models To Do tasks independently and never auto-closes linked Commitment on To Do completion (验收②)" do
          store = graph_spec_store("todo-independent-commitment")
          base = "https://graph.example.test/v1.0"
          todo_col = graph_todo_col

          # 创建一条本地 Commitment（状态 ready）
          commitment = ::Sebas::Platform::Store::CommitmentRow.new(
            id: "cmt-todo-1", outcome: "提交财务报销", source: "用户原话", owner: "user-a", state: "ready",
            due_at: "2026-12-15T10:00:00Z", prepare_window: nil, due_wall: nil, due_tz: nil,
            completion_condition: nil, followup_policy: nil, remind_policy: nil,
            plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
            next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
            created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z"
          )
          store.insert_commitment(commitment)

          triggers = [] of EvaluationTrigger
          transport = RecordedGraphTransport.new do |call|
            if call.url == "#{base}/me/todo/lists/list-tasks-imm"
              graph_json_ok(%({"id": "list-tasks-imm", "isOwner": true, "isShared": false}))
            elsif call.url == "#{base}/me/todo/lists/list-tasks-imm/tasks/delta"
              graph_json_ok(<<-JSON)
                {"@odata.deltaLink": "#{base}/me/todo/lists/list-tasks-imm/tasks/delta?deltatoken=td-1",
                 "value": [
                  {"id": "task-imm-1", "@odata.etag": "\\"t-1\\"", "changeKey": "tck-1",
                   "lastModifiedDateTime": "2026-12-02T08:00:00Z",
                   "title": "Submit expense report", "status": "notStarted",
                   "isReminderOn": true,
                   "reminderDateTime": {"dateTime": "2026-12-14T09:00:00.0000000", "timeZone": "UTC"},
                   "dueDateTime": {"dateTime": "2026-12-15T00:00:00.0000000", "timeZone": "UTC"},
                   "extensions": [{"id": "com.sebas.meta", "sebasKey": "cmt-todo-1"}]},
                  {"id": "task-imm-2", "@odata.etag": "\\"t-2\\"", "changeKey": "tck-2",
                   "title": "Draft notes", "status": "inProgress"}
                 ]}
                JSON
            elsif call.url == "#{base}/me/todo/lists/list-tasks-imm/tasks/delta?deltatoken=td-1"
              # task-imm-1 在外部 To Do 标记 completed，task-imm-2 被 @removed 删除
              graph_json_ok(<<-JSON)
                {"@odata.deltaLink": "#{base}/me/todo/lists/list-tasks-imm/tasks/delta?deltatoken=td-2",
                 "value": [
                  {"id": "task-imm-1", "@odata.etag": "\\"t-2\\"", "changeKey": "tck-2",
                   "lastModifiedDateTime": "2026-12-02T09:30:00Z",
                   "title": "Submit expense report", "status": "completed",
                   "completedDateTime": {"dateTime": "2026-12-02T09:30:00.0000000", "timeZone": "UTC"},
                   "dueDateTime": {"dateTime": "2026-12-15T00:00:00.0000000", "timeZone": "UTC"}},
                  {"id": "task-imm-2", "@removed": {"reason": "deleted"}}
                 ]}
                JSON
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", transport: transport)
          scope = adapter.todo_list_scope(todo_col.collection_id)
          engine = SyncEngine.new(store, on_evaluation: ->(trigger : EvaluationTrigger) { triggers << trigger; nil })

          # 首次同步 To Do 清单：kind=todo、busy=nil、uid=nil（无 iCalUId）
          r1 = engine.sync_collection(adapter, todo_col, scope)
          r1.status.should eq("synced")
          r1.upserted_resources.should eq(2)
          inst1 = store.external_instance("microsoft", todo_col.account_id, todo_col.collection_id, "task-imm-1", "")
          inst1.kind.should eq("todo")
          inst1.busy.should be_nil
          inst1.uid.should be_nil
          inst1.todo_state.should eq("not_started")

          # 原文重放：reminderDateTime 与 extensions 无损保留
          raw1 = store.replay_external_raw("microsoft", todo_col.account_id, todo_col.collection_id, "task-imm-1").raw_payload
          ext1 = MicrosoftGraphAdapter.extract_raw_extensions(raw1)
          ext1.is_reminder_on.should be_true
          ext1.extensions.try(&.dig?(0, "sebasKey")).try(&.as_s?).should eq("cmt-todo-1")

          # 显式关联 Commitment ↔ To Do 镜像
          store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
            id: "link-todo-1", subject_type: "commitment", subject_id: "cmt-todo-1",
            provider: "microsoft", account_id: todo_col.account_id, collection_id: todo_col.collection_id,
            resource_id: "task-imm-1", original_recurrence_key: "",
            writer: "external", access: "read_write", sync_direction: "inbound_read_only",
            privacy_profile: "busy_only", sync_state: "synced", last_reconcile_status: "synced",
            last_reconciled_at: "2026-12-02T08:00:00Z", created_at: "2026-12-02T08:00:00Z",
            updated_at: "2026-12-02T08:00:00Z"
          ))

          # 增量同步：外部 To Do 完成 → 镜像更新为 completed + 派发评估触发，但关联 Commitment 保持 ready 绝不自动关闭（验收②）
          triggers.clear
          r2 = engine.sync_collection(adapter, todo_col, scope)
          r2.status.should eq("synced")
          r2.upserted_resources.should eq(1)
          r2.deleted_resources.should eq(1)

          inst1_after = store.external_instance("microsoft", todo_col.account_id, todo_col.collection_id, "task-imm-1", "")
          inst1_after.todo_state.should eq("completed")
          store.external_resource?("microsoft", todo_col.account_id, todo_col.collection_id, "task-imm-2").try(&.deleted_at).should_not be_nil

          # 硬不变量：本地 Commitment 状态纹丝不动，且已向重估层发出 EvaluationTrigger
          cmt_after = store.commitment("cmt-todo-1")
          cmt_after.state.should eq("ready")
          triggers.size.should eq(1)
          triggers.first.affected_subjects.map(&.subject_id).should eq(["cmt-todo-1"])
          store.close
        end

        it "separates seriesMaster, occurrence, and exception despite shared iCalUId, preserving all-day, Windows TZ DST, and raw extensions (验收③)" do
          store = graph_spec_store("recurrence-and-windows-tz")
          base = "https://graph.example.test/v1.0"
          col = graph_calendar_col

          transport = RecordedGraphTransport.new do |call|
            if call.url == "#{base}/me/calendars/cal-work-imm"
              graph_json_ok(%({"id": "cal-work-imm", "canEdit": false}))
            elsif call.url.includes?("/calendarView/delta")
              graph_json_ok(<<-JSON)
                {"@odata.deltaLink": "#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=tok-rec",
                 "value": [
                  {"id": "AAMk-master", "iCalUId": "weekly-sync@outlook.com", "@odata.etag": "\\"m-1\\"", "changeKey": "ck-m1",
                   "type": "seriesMaster", "showAs": "busy", "isReminderOn": true, "reminderMinutesBeforeStart": 15,
                   "recurrence": {"pattern": {"type": "weekly", "interval": 1, "daysOfWeek": ["monday"]},
                                  "range": {"type": "noEnd", "startDate": "2026-12-07"}},
                   "extensions": [{"id": "com.sebas.ext", "tag": "keep-raw"}],
                   "start": {"dateTime": "2026-12-07T09:00:00.0000000", "timeZone": "Eastern Standard Time"},
                   "end": {"dateTime": "2026-12-07T09:30:00.0000000", "timeZone": "Eastern Standard Time"}},
                  {"id": "AAMk-occ-1", "iCalUId": "weekly-sync@outlook.com", "seriesMasterId": "AAMk-master",
                   "@odata.etag": "\\"o-1\\"", "changeKey": "ck-o1", "type": "occurrence", "showAs": "busy",
                   "start": {"dateTime": "2026-12-07T09:00:00.0000000", "timeZone": "Eastern Standard Time"},
                   "end": {"dateTime": "2026-12-07T09:30:00.0000000", "timeZone": "Eastern Standard Time"}},
                  {"id": "AAMk-exc-1", "iCalUId": "weekly-sync@outlook.com", "seriesMasterId": "AAMk-master",
                   "originalStart": "2026-12-14T14:00:00Z",
                   "@odata.etag": "\\"e-1\\"", "changeKey": "ck-e1", "type": "exception", "showAs": "free",
                   "start": {"dateTime": "2026-12-14T11:00:00.0000000", "timeZone": "Eastern Standard Time"},
                   "end": {"dateTime": "2026-12-14T11:30:00.0000000", "timeZone": "Eastern Standard Time"}},
                  {"id": "AAMk-allday", "iCalUId": "allday@outlook.com", "@odata.etag": "\\"ad-1\\"", "isAllDay": true,
                   "type": "singleInstance",
                   "start": {"dateTime": "2026-12-18T00:00:00.0000000", "timeZone": "UTC"},
                   "end": {"dateTime": "2026-12-19T00:00:00.0000000", "timeZone": "UTC"}},
                  {"id": "AAMk-dst-gap", "iCalUId": "gap@outlook.com", "@odata.etag": "\\"dg-1\\"",
                   "type": "singleInstance",
                   "start": {"dateTime": "2026-03-08T02:30:00.0000000", "timeZone": "Eastern Standard Time"},
                   "end": {"dateTime": "2026-03-08T03:30:00.0000000", "timeZone": "Eastern Standard Time"}},
                  {"id": "AAMk-dst-fall", "iCalUId": "fall@outlook.com", "@odata.etag": "\\"df-1\\"",
                   "type": "singleInstance",
                   "start": {"dateTime": "2026-11-01T01:30:00.0000000", "timeZone": "Eastern Standard Time"},
                   "end": {"dateTime": "2026-11-01T02:30:00.0000000", "timeZone": "Eastern Standard Time"}}
                 ]}
                JSON
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", transport: transport)
          scope = adapter.calendar_view_scope(col.collection_id, "2026-01-01T00:00:00Z", "2026-12-31T23:59:59Z")
          engine = SyncEngine.new(store)

          report = engine.sync_collection(adapter, col, scope)
          report.status.should eq("synced")
          report.upserted_resources.should eq(6)

          by_id = store.live_instances("microsoft", col.account_id, col.collection_id)
            .each_with_object({} of String => ::Sebas::Platform::Store::ExternalInstanceRow) { |row, map| map[row.resource_id] = row }

          # 同 iCalUId 下的 seriesMaster / occurrence / exception 三者独立成行不误并（验收③）
          master = by_id["AAMk-master"]
          master.uid.should eq("weekly-sync@outlook.com")
          master.series_id.should eq("AAMk-master")
          master.original_recurrence_key.should eq("")
          master.busy.should be_true

          occ = by_id["AAMk-occ-1"]
          occ.uid.should eq("weekly-sync@outlook.com")
          occ.series_id.should eq("AAMk-master")
          occ.original_recurrence_key.should eq("2026-12-07T09:00:00.0000000")

          exc = by_id["AAMk-exc-1"]
          exc.uid.should eq("weekly-sync@outlook.com")
          exc.series_id.should eq("AAMk-master")
          exc.original_recurrence_key.should eq("2026-12-14T14:00:00Z")
          exc.busy.should be_false

          # 原文重放：结构化 recurrence / reminder / extensions 完整无损
          raw_m = store.replay_external_raw("microsoft", col.account_id, col.collection_id, "AAMk-master").raw_payload
          ext_m = MicrosoftGraphAdapter.extract_raw_extensions(raw_m)
          ext_m.is_reminder_on.should be_true
          ext_m.reminder_minutes.should eq(15_i64)
          ext_m.recurrence.try(&.dig?("pattern", "type")).try(&.as_s?).should eq("weekly")
          ext_m.extensions.try(&.dig?(0, "tag")).try(&.as_s?).should eq("keep-raw")

          # 全天事件不绑时区
          ad = by_id["AAMk-allday"]
          ad.all_day.should be_true
          ad.start_at.should be_nil
          ad.wall_start.should eq("2026-12-18")
          ad.wall_end.should eq("2026-12-19")
          ad.wall_tz.should be_nil

          # Windows 时区 Eastern Standard Time → America/New_York DST 缺口与秋季重复精确处理
          gap = by_id["AAMk-dst-gap"]
          gap.start_at.should be_nil
          gap.wall_tz.should eq("America/New_York")
          gap.ambiguous_local_time.should be_true

          fall = by_id["AAMk-dst-fall"]
          fall.wall_tz.should eq("America/New_York")
          fall.ambiguous_local_time.should be_true
          store.close
        end

        it "parses resource-id-only notifications, converges missed updates via delta after subscription expiry, and renews without touching deltaLink" do
          store = graph_spec_store("subscription-expiry")
          base = "https://graph.example.test/v1.0"
          col = graph_calendar_col

          # 通知可能只带 resource ID；校验 clientState 防伪造
          notifs = MicrosoftGraphAdapter.parse_change_notifications(<<-JSON, expected_client_state: "sec-state-1")
            {"value": [
              {"subscriptionId": "sub-old", "changeType": "updated",
               "resource": "me/calendars/cal-work-imm/events/ev-1",
               "resourceData": {"id": "ev-1"}, "clientState": "sec-state-1"}
            ]}
            JSON
          notifs.size.should eq(1)
          notifs.first.resource_id.should eq("ev-1")
          notifs.first.change_type.should eq("updated")

          expect_raises(UnknownSyncError) do
            MicrosoftGraphAdapter.parse_change_notifications(
              %({"value":[{"subscriptionId":"sub-old","changeType":"updated","resource":"me/events/1","clientState":"wrong"}]}),
              expected_client_state: "sec-state-1"
            )
          end

          t0 = Time.utc(2026, 12, 2, 10, 0, 0)
          deleted_subs = [] of String
          sub_seq = 0

          transport = RecordedGraphTransport.new do |call|
            if call.url == "#{base}/me/calendars/cal-work-imm"
              graph_json_ok(%({"id": "cal-work-imm", "canEdit": false}))
            elsif call.method == "POST" && call.url == "#{base}/subscriptions"
              sub_seq += 1
              sid = sub_seq == 1 ? "sub-old" : "sub-new"
              exp = sub_seq == 1 ? (t0 + 1.hour).to_rfc3339 : (t0 + 24.hours).to_rfc3339
              graph_json_ok(%({"id": "#{sid}", "resource": "me/calendars/cal-work-imm/events", "expirationDateTime": "#{exp}"}))
            elsif call.method == "DELETE" && call.url.includes?("/subscriptions/")
              deleted_subs << call.url.split('/').last
              HttpResponse.new(404, {} of String => String, "{}")
            elsif call.url.includes?("deltatoken=d-init")
              graph_json_ok(<<-JSON)
                {"@odata.deltaLink": "#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=d-after",
                 "value": [
                  {"id": "ev-1", "iCalUId": "e1@ms", "@odata.etag": "\\"v2\\"", "type": "singleInstance",
                   "start": {"dateTime": "2026-12-08T10:00:00.0000000", "timeZone": "UTC"},
                   "end": {"dateTime": "2026-12-08T11:00:00.0000000", "timeZone": "UTC"}},
                  {"id": "ev-2", "@removed": {"reason": "deleted"}}
                 ]}
                JSON
            elsif call.url.includes?("/calendarView/delta")
              graph_json_ok(<<-JSON)
                {"@odata.deltaLink": "#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=d-init",
                 "value": [
                  {"id": "ev-1", "iCalUId": "e1@ms", "@odata.etag": "\\"v1\\"", "type": "singleInstance",
                   "start": {"dateTime": "2026-12-08T09:00:00.0000000", "timeZone": "UTC"},
                   "end": {"dateTime": "2026-12-08T10:00:00.0000000", "timeZone": "UTC"}},
                  {"id": "ev-2", "iCalUId": "e2@ms", "@odata.etag": "\\"v1\\"", "type": "singleInstance",
                   "start": {"dateTime": "2026-12-08T12:00:00.0000000", "timeZone": "UTC"},
                   "end": {"dateTime": "2026-12-08T13:00:00.0000000", "timeZone": "UTC"}}
                 ]}
                JSON
            else
              HttpResponse.new(404, {} of String => String, "{}")
            end
          end

          adapter = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", transport: transport)
          scope = adapter.calendar_view_scope(col.collection_id, "2026-12-01T00:00:00Z", "2026-12-31T00:00:00Z")
          engine = SyncEngine.new(store)

          engine.sync_collection(adapter, col, scope, now: t0).status.should eq("synced")
          s1 = adapter.renew_subscription_if_needed(store, col, "https://hooks.sebas.example/ms",
            now: t0, ttl: 1.hour, client_state: "sec-state-1")
          s1.try(&.subscription_id).should eq("sub-old")

          # 订阅过期（t0 + 2h）漏通知：经 handle_watch_hint 走 deltaLink 对账收敛
          t_expired = t0 + 2.hours
          delta_rep = engine.handle_watch_hint(adapter, col, scope, now: t_expired)
          delta_rep.status.should eq("synced")
          delta_rep.mode.should eq("delta")
          delta_rep.watch_renewal_needed.should be_true
          delta_rep.upserted_resources.should eq(1)
          delta_rep.deleted_resources.should eq(1)

          # 重建订阅：仅更新第 6 类 watch 列，绝不触碰第 5 类 graph_delta_link
          s2 = adapter.renew_subscription_if_needed(store, col, "https://hooks.sebas.example/ms",
            now: t_expired, ttl: 24.hours)
          s2.try(&.subscription_id).should eq("sub-new")
          deleted_subs.should eq(["sub-old"])

          row = store.external_collection("microsoft", col.account_id, col.collection_id)
          row.watch_id.should eq("sub-new")
          row.cursor_value.should eq("#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=d-after")

          # 未过期再调返回 nil
          adapter.renew_subscription_if_needed(store, col, "https://hooks.sebas.example/ms",
            now: t_expired + 1.hour).should be_nil
          store.close
        end

        it "accepts OData key-literal deltaLink from Graph but still rejects links pointing at another collection" do
          # 真机事实：Graph 的 @odata.deltaLink 用 OData 键字面量描述集合
          #   /v1.0/me/calendars('AAkALg…')/calendarView/delta?$deltatoken=…
          # 而适配器请求用的是路径段形式 /v1.0/me/calendars/AAkALg…/calendarView。
          # 归一化必须「接受等价形态」而不是「放宽前缀」：指向别的集合仍然要被拒绝。
          base = "https://graph.example.test/v1.0"
          adapter_probe = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me")
          # 用一段形如真实 Graph 集合 id 的值（含大小写、数字、下划线、连字符）
          raw_cid = "AAkALgAAAAAAHYQDEapmEc2byACqAC-EWg0AC-idb3Ko0E_SLtauVjqn4QAAAA9hmwAA"
          col = ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
            provider: "microsoft",
            account_id: "ms-acc-1",
            collection_id: raw_cid,
            name: "Primary",
            collection_type: "calendar",
            access: "read_write",
            default_tz: "UTC",
            declared_components: ["VEVENT"]
          )
          scope = adapter_probe.calendar_view_scope(raw_cid, "2026-01-01T00:00:00Z", "2027-01-01T00:00:00Z")

          # 1) 等价形态必须被接受：键字面量与路径段指向同一集合
          accepted = "https://graph.example.test/v1.0/me/calendars('#{raw_cid}')/calendarView/delta?$deltatoken=tok-ok"
          transport_ok = RecordedGraphTransport.new { |_call| graph_json_ok(%({"value": []})) }
          adapter_ok = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", bearer_token: "tok-1", transport: transport_ok)
          adapter_ok.fetch_delta(col, SyncCursor.new("graph_delta_link", accepted, scope.cursor_scope))
          transport_ok.calls.last.url.should eq(accepted)

          # 2) 键字面量指向「另一个集合」必须被拒绝——归一化不得变成前缀放宽
          other = "AAkALgAAAAAAHYQDEapmEc2byACqAC-EWg0AC-idb3Ko0E_SLtauVjqn4QAAAA9hmwAB"
          rejected = "https://graph.example.test/v1.0/me/calendars('#{other}')/calendarView/delta?$deltatoken=tok-bad"
          transport_bad = RecordedGraphTransport.new { |_call| graph_json_ok(%({"value": []})) }
          adapter_bad = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", bearer_token: "tok-1", transport: transport_bad)
          ex = expect_raises(UnknownSyncError) do
            adapter_bad.fetch_delta(col, SyncCursor.new("graph_delta_link", rejected, scope.cursor_scope))
          end
          ex.code.should eq("odata_link_scope_mismatch")
          transport_bad.calls.size.should eq(0)

          # 3) 键字面量里塞路径分隔符（试图逃逸出集合作用域）同样拒绝
          escaping = "https://graph.example.test/v1.0/me/calendars('#{raw_cid}/../../other')/calendarView/delta"
          transport_esc = RecordedGraphTransport.new { |_call| graph_json_ok(%({"value": []})) }
          adapter_esc = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", bearer_token: "tok-1", transport: transport_esc)
          ex2 = expect_raises(UnknownSyncError) do
            adapter_esc.fetch_delta(col, SyncCursor.new("graph_delta_link", escaping, scope.cursor_scope))
          end
          ex2.code.should eq("invalid_odata_link")
          transport_esc.calls.size.should eq(0)
        end

        # 百分号编码曾经能绕过上面的前缀守卫：`uri.path` 保持编码原样，
        # 按字面比较段名看不见 `%2e%2e`，于是 `/calendarView/%2e%2e/%2e%2e/me/messages`
        # 既通过段检查、也通过前缀检查，请求被真的发出去（同源内读取任意 Graph 端点）。
        it "rejects percent-encoded traversal and separator smuggling in OData links" do
          base = "https://graph.example.test/v1.0"
          cid = "cal-work-imm"
          col = ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
            provider: "microsoft",
            account_id: "ms-acc-1",
            collection_id: cid,
            name: "Work",
            collection_type: "calendar",
            access: "read_write",
            default_tz: "UTC",
            declared_components: ["VEVENT"]
          )
          transport = RecordedGraphTransport.new { |_call| graph_json_ok(%({"value": []})) }
          adapter = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", bearer_token: "tok-1", transport: transport)
          scope = adapter.calendar_view_scope(cid, "2026-01-01T00:00:00Z", "2027-01-01T00:00:00Z")

          smuggling = [
            "#{base}/me/calendars/#{cid}/calendarView/%2e%2e/%2e%2e/%2e%2e/me/messages",
            "#{base}/me/calendars/#{cid}/calendarView/%2E%2E/other",
            "#{base}/me/calendars/#{cid}/calendarView/delta%2f%2e%2e%2fother",
            "#{base}/me/calendars/#{cid}/calendarView/delta%5c..%5cother",
            "#{base}/me/calendars/#{cid}/calendarView/%252e%252e/other",
          ]

          smuggling.each do |link|
            before = transport.calls.size
            ex = expect_raises(UnknownSyncError) do
              adapter.fetch_delta(col, SyncCursor.new("graph_delta_link", link, scope.cursor_scope))
            end
            ex.code.should eq("invalid_odata_link")
            transport.calls.size.should eq(before), "被拒绝的链接不得真的发出请求（#{link}）"
          end
        end

        it "enforces SSRF same-origin odata link guards, CWE-319, read-only ETag/changeKey probe, and 403 throttling vs revoke" do
          base = "https://graph.example.test/v1.0"
          # 1) CWE-319 / userinfo / query / CRLF 拦截且不泄露凭据
          expect_raises(ArgumentError) { MicrosoftGraphAdapter.new(base_url: "http://graph.example.com/v1.0") }
          begin
            MicrosoftGraphAdapter.new(base_url: "https://u:supersecret@graph.example.com/v1.0")
          rescue ex : ArgumentError
            ex.message.to_s.should_not contain("supersecret")
          end
          expect_raises(ArgumentError) { MicrosoftGraphAdapter.new(base_url: "https://graph.example.com/v1.0?a=1") }
          expect_raises(ArgumentError) { MicrosoftGraphAdapter.new(base_url: "https://graph.example.com/v1.0\r\nX-Bad: 1") }

          rw_col = graph_calendar_col(access: "read_write")
          ro_col = graph_calendar_col(access: "read_only")
          mode = "cross_origin_next"

          transport = RecordedGraphTransport.new do |_call|
            case mode
            when "cross_origin_next"
              graph_json_ok(%({"@odata.nextLink": "https://evil.attacker/steal-token", "value": []}))
            when "cross_origin_delta"
              graph_json_ok(%({"@odata.deltaLink": "https://evil.attacker/delta", "value": []}))
            when "probe_match"
              graph_json_ok(%({"id": "ev-1", "@odata.etag": "\\"e-9\\"", "changeKey": "ck-9", "lastModifiedDateTime": "2026-12-02T06:00:00Z"}))
            when "probe_mismatch"
              graph_json_ok(%({"id": "ev-1", "@odata.etag": "\\"e-10\\"", "changeKey": "ck-10"}))
            when "probe_404"
              HttpResponse.new(404, {} of String => String, %({"error":{"code":"ErrorItemNotFound"}}))
            when "rate_403"
              HttpResponse.new(403, {} of String => String, %({"error":{"code":"activityLimitReached","message":"Throttled"}}))
            else
              HttpResponse.new(403, {} of String => String, %({"error":{"code":"ErrorAccessDenied","message":"Denied"}}))
            end
          end

          adapter = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", bearer_token: "tok-1", transport: transport)
          scope = adapter.calendar_view_scope(ro_col.collection_id, "2026-12-01T00:00:00Z", "2026-12-02T00:00:00Z")

          # 2) 跨源 @odata.nextLink / @odata.deltaLink 严格拦截（绝不将 Bearer 发往第三方主机）
          expect_raises(UnknownSyncError) { adapter.fetch_page(ro_col, scope) }
          mode = "cross_origin_delta"
          expect_raises(UnknownSyncError) { adapter.fetch_page(ro_col, scope) }
          expect_raises(UnknownSyncError) do
            adapter.fetch_delta(ro_col, SyncCursor.new("graph_delta_link", "https://evil.attacker/delta", scope.cursor_scope))
          end
          transport.calls.any?(&.url.includes?("evil.attacker")).should be_false

          # 3) 只读条件写前提探测（仅发 GET，核对强/弱 @odata.etag 与 changeKey；拒绝只读集合/缺版本/404/冲突）
          expect_raises(AuthRevokedError) do
            adapter.check_conditional_write_precondition(ro_col, "ev-1", expected_etag: %("e-9"))
          end
          expect_raises(ConflictError) do
            adapter.check_conditional_write_precondition(rw_col, "ev-1")
          end
          expect_raises(ConflictError) do
            adapter.check_conditional_write_precondition(rw_col, "ev-1", expected_etag: "\"bad\r\nX-Evil: 1\"")
          end

          mode = "probe_match"
          snap = adapter.check_conditional_write_precondition(rw_col, "ev-1",
            expected_etag: %("e-9"), expected_change_key: "ck-9")
          snap.etag.should eq(%("e-9"))
          snap.change_key.should eq("ck-9")
          transport.calls.last.headers["If-Match"]?.should eq(%("e-9"))
          transport.calls.all? { |call| call.method == "GET" }.should be_true

          mode = "probe_mismatch"
          expect_raises(ConflictError) do
            adapter.check_conditional_write_precondition(rw_col, "ev-1", expected_change_key: "ck-9")
          end

          mode = "probe_404"
          expect_raises(ConflictError) do
            adapter.check_conditional_write_precondition(rw_col, "ev-1", expected_etag: %("e-9"))
          end

          # 4) 403 限流（UnknownSyncError）vs 真实权限拒绝（AuthRevokedError）
          mode = "rate_403"
          expect_raises(UnknownSyncError) { adapter.fetch_page(ro_col, scope) }
          mode = "deny_403"
          expect_raises(AuthRevokedError) { adapter.fetch_page(ro_col, scope) }

          # 5) 缺时间窗调 calendarView/delta 拒绝 + 订阅 notification_url 强制 https + token_provider 异常隔离
          expect_raises(UnknownSyncError) { adapter.fetch_page(ro_col, SyncScope.new("no-window")) }
          expect_raises(ArgumentError) do
            adapter.register_subscription(rw_col, "http://hooks.example.com/ms", Time.utc + 1.hour)
          end
          broken_token_adapter = MicrosoftGraphAdapter.new(
            base_url: base, mailbox: "me",
            token_provider: -> : String { raise "vault locked" },
            transport: transport
          )
          expect_raises(UnknownSyncError) { broken_token_adapter.fetch_page(ro_col, scope) }
        end

        it "handles camelCase/nested Graph error codes, weak @odata.etag, unknown Windows TZ, OData path scope & traversal guards, and strict notification checks" do
          base = "https://graph.example.test/v1.0"
          rw_col = graph_calendar_col(access: "read_write")
          ro_col = graph_calendar_col(access: "read_only")

          # 1) 路径穿越拦截：mailbox / subscription_id / resource_id 拒绝 "." / ".." 与控制字符
          expect_raises(ArgumentError) { MicrosoftGraphAdapter.new(base_url: base, mailbox: "..") }
          expect_raises(ArgumentError) { MicrosoftGraphAdapter.new(base_url: base, mailbox: ".") }

          resp_mode = "camel_sync_state"
          transport = RecordedGraphTransport.new do |_call|
            case resp_mode
            when "camel_sync_state"
              HttpResponse.new(400, {} of String => String, %({"error":{"code":"syncStateNotFound"}}))
            when "nested_resync"
              HttpResponse.new(404, {} of String => String, %({"error":{"code":"Request_ResourceNotFound","innerError":{"code":"outer","innerError":{"code":"resyncRequired"}}}}))
            when "nested_rate_limit"
              HttpResponse.new(403, {} of String => String, %({"error":{"code":"Forbidden","innerError":{"code":"outer","innerError":{"code":"activityLimitReached"}}}}))
            when "weak_etag_ok"
              graph_json_ok(%({"id":"ev-w","@odata.etag":"W/\\"CQAAABYAAAD123\\"","changeKey":"CQAAABYAAAD123"}))
            when "weak_etag_changed"
              graph_json_ok(%({"id":"ev-w","@odata.etag":"W/\\"CQAAABYAAAD999\\"","changeKey":"CQAAABYAAAD999"}))
            when "unknown_tz_and_bad_allday"
              graph_json_ok(<<-JSON)
                {"value":[
                  {"id":"ev-unk-tz","type":"singleInstance",
                   "start":{"dateTime":"2026-12-10T09:00:00.0000000","timeZone":"Mars Standard Time"},
                   "end":{"dateTime":"2026-12-10T10:00:00.0000000","timeZone":"Mars Standard Time"}},
                  {"id":"ev-bad-ad","type":"singleInstance","isAllDay":true,
                   "start":{"dateTime":"not-a-date","timeZone":"UTC"}}
                ]}
                JSON
            when "uri_error"
              raise ::URI::Error.new("synthetic uri parse failure")
            else
              graph_json_ok(%({"value":[]}))
            end
          end

          adapter = MicrosoftGraphAdapter.new(base_url: base, mailbox: "me", transport: transport)
          scope = adapter.calendar_view_scope(ro_col.collection_id, "2026-12-01T00:00:00Z", "2026-12-15T00:00:00Z")
          valid_cursor = SyncCursor.new("graph_delta_link", "#{base}/me/calendars/cal-work-imm/calendarView/delta?deltatoken=t0", scope.cursor_scope)

          expect_raises(ArgumentError) { adapter.delete_subscription("..") }
          expect_raises(ConflictError) { adapter.check_conditional_write_precondition(rw_col, "..", expected_change_key: "ck") }

          # 2) camelCase 与多层嵌套 innerError 错误码精确识别
          expect_raises(CursorExpiredError) { adapter.fetch_delta(ro_col, valid_cursor) }
          resp_mode = "nested_resync"
          expect_raises(CursorExpiredError) { adapter.fetch_delta(ro_col, valid_cursor) }
          resp_mode = "nested_rate_limit"
          expect_raises(UnknownSyncError) { adapter.fetch_page(ro_col, scope) }

          # 3) Microsoft Graph 真实弱 @odata.etag（W/"..."）：匹配通过且不发 If-Match；变更仍拒
          resp_mode = "weak_etag_ok"
          weak_snap = adapter.check_conditional_write_precondition(rw_col, "ev-w", expected_etag: %(W/"CQAAABYAAAD123"))
          weak_snap.etag.should eq(%(W/"CQAAABYAAAD123"))
          weak_snap.change_key.should eq("CQAAABYAAAD123")
          transport.calls.last.headers.has_key?("If-Match").should be_false

          resp_mode = "weak_etag_changed"
          expect_raises(ConflictError) do
            adapter.check_conditional_write_precondition(rw_col, "ev-w", expected_etag: %(W/"CQAAABYAAAD123"))
          end

          # 4) OData 链接：拒绝控制字节/未编码空白/跨集合路径/非 base_url 前缀/.. 穿越
          bad_links = [
            "#{base}/me\t/calendars/cal-work-imm/calendarView/delta?deltatoken=x",
            "#{base}/me\u001f/calendars/cal-work-imm/calendarView/delta?deltatoken=x",
            "https://graph.example.test/other/unrelated/endpoint",
            "#{base}/users/victim/calendars/other/calendarView/delta?deltatoken=x",
            "#{base}/me/calendars/other-cal/calendarView/delta?deltatoken=x",
            "#{base}/me/calendars/cal-work-imm/calendarView/../events",
          ]
          bad_links.each do |bad_link|
            expect_raises(UnknownSyncError) do
              adapter.fetch_delta(ro_col, SyncCursor.new("graph_delta_link", bad_link, scope.cursor_scope))
            end
          end

          # 5) 未知 Windows 时区不污染 wall_tz（落 nil）；isAllDay 非法日期记 invalid_event 而非静默降级
          resp_mode = "unknown_tz_and_bad_allday"
          page = adapter.fetch_page(ro_col, scope)
          page.items.size.should eq(1)
          page.items.first.instances.first.wall_tz.should be_nil
          page.items.first.instances.first.start_at.should be_nil
          page.item_errors.any? { |err| err.resource_id == "ev-bad-ad" && err.code == "invalid_event" }.should be_true

          # 6) send_json 捕获 URI::Error；手工倒置时间窗拒绝；extract_raw_extensions 拒非 Hash；clientState 前置与精确校验
          resp_mode = "uri_error"
          expect_raises(UnknownSyncError) { adapter.fetch_page(ro_col, scope) }
          expect_raises(UnknownSyncError) do
            adapter.fetch_page(ro_col, SyncScope.new("bad-win", "2026-12-20T00:00:00Z", "2026-12-10T00:00:00Z"))
          end
          expect_raises(UnknownSyncError) { MicrosoftGraphAdapter.extract_raw_extensions("[1,2,3]") }
          expect_raises(UnknownSyncError) do
            MicrosoftGraphAdapter.parse_change_notifications(
              %({"value":[{"clientState":"wrong-even-without-sub-id"}]}),
              expected_client_state: "expected-secret"
            )
          end
          expect_raises(UnknownSyncError) do
            MicrosoftGraphAdapter.parse_change_notifications(
              %({"value":[{"subscriptionId":"s1","changeType":"updated","resource":"me/events/1","clientState":"  expected-secret  "}]}),
              expected_client_state: "expected-secret"
            )
          end
        end
      end
    end
  end
end
