require "spec"
require "file_utils"
require "json"
require "../../../src/platform/store/store"
require "../../../src/orchestration/calendar/sync_engine"
require "../../../src/orchestration/calendar/google_calendar_adapter"
require "../../../src/orchestration/calendar/revaluation"

class RevalTestTransport < ::Sebas::Orchestration::Calendar::HttpTransport
  @handler : Proc(String, String, ::Sebas::Orchestration::Calendar::HttpResponse)

  def initialize(&@handler : String, String -> ::Sebas::Orchestration::Calendar::HttpResponse)
  end

  def request(method : String, url : String,
              headers : Hash(String, String), body : String? = nil) : ::Sebas::Orchestration::Calendar::HttpResponse
    @handler.call(method, url)
  end
end

def reval_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-revaluation-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def insert_reval_commitment(store : ::Sebas::Platform::Store::Store,
                            id : String,
                            due_at : String?,
                            state : String = "ready",
                            prepare_window : String? = "3600",
                            paused : Bool = false) : ::Sebas::Platform::Store::CommitmentRow
  row = ::Sebas::Platform::Store::CommitmentRow.new(
    id: id, outcome: "准备评审材料 #{id}", source: "用户原话", owner: "user-1", state: state,
    due_at: due_at, prepare_window: prepare_window, due_wall: nil, due_tz: nil,
    completion_condition: nil, followup_policy: nil, remind_policy: nil,
    plan_version: 1, paused: paused, missing_fields: nil, clarify_by: nil,
    next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
    created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z"
  )
  store.insert_commitment(row)
  row
end

def seed_reval_reminder_and_delivery(store : ::Sebas::Platform::Store::Store,
                                     commitment_id : String,
                                     rem_id : String,
                                     dlv_id : String,
                                     dlv_state : String = "scheduled",
                                     sent_at : String? = nil) : Nil
  store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
    id: rem_id, commitment_id: commitment_id, why: "原准备提醒",
    escalate_budget: 0, due_at: "2026-12-10T10:00:00Z", state: "pending",
    created_at: "2026-12-02T00:00:00Z"
  ))
  store.insert_delivery(::Sebas::Platform::Store::DeliveryRow.new(
    id: dlv_id, reminder_id: rem_id, commitment_id: commitment_id,
    trigger_reason: "time_due", plan_version: 1_i64, channel: "internal",
    state: dlv_state, supersedes: nil, sent_at: sent_at, created_at: "2026-12-02T00:00:00Z"
  ))
end

def link_commitment_to_mirror(store : ::Sebas::Platform::Store::Store,
                              link_id : String, commitment_id : String,
                              provider : String, account_id : String,
                              collection_id : String, resource_id : String) : Nil
  store.upsert_external_link(::Sebas::Platform::Store::ExternalLinkRow.new(
    id: link_id, subject_type: "commitment", subject_id: commitment_id,
    provider: provider, account_id: account_id, collection_id: collection_id,
    resource_id: resource_id, original_recurrence_key: "",
    writer: "external", access: "read_only", sync_direction: "inbound_read_only",
    privacy_profile: "busy_only", sync_state: "synced", last_reconcile_status: "synced",
    last_reconciled_at: "2026-12-02T08:00:00Z", created_at: "2026-12-02T08:00:00Z",
    updated_at: "2026-12-02T08:00:00Z"
  ))
end

def reval_google_col : ::Sebas::Orchestration::Calendar::CollectionDescriptor
  ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
    provider: "google", account_id: "g-1", collection_id: "primary",
    name: "Primary", collection_type: "calendar", access: "read_only",
    default_tz: "UTC", declared_components: ["VEVENT"]
  )
end

module Sebas
  module Orchestration
    module Calendar
      describe "Sebas::Orchestration::Calendar::RevaluationPipeline (M6.3-WP1 外部变化→评估→重估链路)" do
        it "produces one three-part proposal with reasons on external reschedule without mutating Commitment or WorkSession (验收①)" do
          store = reval_store("reschedule-three-part")
          t0 = Time.utc(2026, 12, 10, 7, 0, 0)
          insert_reval_commitment(store, "cmt-linked", "2026-12-10T10:00:00Z", prepare_window: "3600")
          # 未建 ExternalLink 的同时间 Commitment：严禁启发式纳入评估
          insert_reval_commitment(store, "cmt-unlinked", "2026-12-10T10:00:00Z", prepare_window: "3600")

          col = reval_google_col
          scope = SyncScope.new("google:full:primary")
          phase = "initial"
          transport = RevalTestTransport.new do |_method, url|
            if url.includes?("/users/me/calendarList/")
              HttpResponse.new(200, {} of String => String, %({"id":"primary","accessRole":"reader"}))
            elsif phase == "initial"
              HttpResponse.new(200, {} of String => String, <<-JSON)
                {"nextSyncToken": "tok-1",
                 "items": [
                  {"id": "ev-review", "iCalUID": "rev@g", "etag": "\\"v1\\"", "status": "confirmed",
                   "attendees": [{"email": "peer@corp.example"}],
                   "start": {"dateTime": "2026-12-10T10:00:00Z"}, "end": {"dateTime": "2026-12-10T11:00:00Z"}}
                 ]}
                JSON
            else
              # 外部会议从 10:00Z 改期至 14:00Z
              HttpResponse.new(200, {} of String => String, <<-JSON)
                {"nextSyncToken": "tok-2",
                 "items": [
                  {"id": "ev-review", "iCalUID": "rev@g", "etag": "\\"v2\\"", "status": "confirmed",
                   "attendees": [{"email": "peer@corp.example"}],
                   "start": {"dateTime": "2026-12-10T14:00:00Z"}, "end": {"dateTime": "2026-12-10T15:00:00Z"}}
                 ]}
                JSON
            end
          end

          adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/v3", transport: transport)
          work_sessions = [WorkSessionSnapshot.new("ws-1", "cmt-linked", "2026-12-10T08:30:00Z", "2026-12-10T09:30:00Z", "proposed")]
          reports = [] of RevaluationReport
          pipeline = RevaluationPipeline.new(
            store,
            work_sessions_provider: ->(cid : String) { cid == "cmt-linked" ? work_sessions : [] of WorkSessionSnapshot },
            clock: -> { t0 }
          )
          engine = SyncEngine.new(
            store,
            on_evaluation: ->(trigger : EvaluationTrigger) { reports << pipeline.handle_trigger(trigger); nil },
            clock: -> { t0 }
          )

          # 初始同步 + 建立显式 ExternalLink
          engine.sync_collection(adapter, col, scope)
          link_commitment_to_mirror(store, "lnk-1", "cmt-linked", "google", "g-1", "primary", "ev-review")
          reports.clear

          # 外部改期同步 → 自动触发重估管线
          phase = "rescheduled"
          engine.sync_collection(adapter, col, scope)

          reports.size.should eq(1)
          rep = reports.first
          rep.evaluated_commitments.should eq(1)
          rep.proposals.size.should eq(1)

          prop = rep.proposals.first
          prop.commitment_id.should eq("cmt-linked")
          prop.old_plan.due_at.should eq("2026-12-10T10:00:00Z")
          prop.old_plan.prepare_start_at.should eq("2026-12-10T09:00:00Z")
          prop.suggested_plan.due_at.should eq("2026-12-10T14:00:00Z")
          prop.suggested_plan.prepare_start_at.should eq("2026-12-10T13:00:00Z")
          prop.requires_confirmation.should be_true
          prop.confirmation_reasons.any?(&.includes?("涉及他人")).should be_true
          prop.available_actions.should eq([ProposalAction::Accept, ProposalAction::Modify, ProposalAction::Undo])
          prop.notified.should be_true

          rendered = prop.render_three_part
          rendered.should contain("旧计划：")
          rendered.should contain("新建议：")
          rendered.should contain("原因：")
          rendered.should contain("需人工确认")
          rendered.should contain("accept / modify / undo")

          # 硬不变量：本地 Commitment 与 WorkSession 绝不被自动修改；未关联 Commitment 零触碰
          cmt_after = store.commitment("cmt-linked")
          cmt_after.state.should eq("ready")
          cmt_after.due_at.should eq("2026-12-10T10:00:00Z")
          work_sessions.first.start_at.should eq("2026-12-10T08:30:00Z")
          store.checkpoints_for("cmt-unlinked").should be_empty
          store.close
        end

        it "revokes stale pending reminders and scheduled deliveries without touching sent history, and preserves Commitment on cancel/todo-done (验收②)" do
          store = reval_store("revoke-stale-reminders")
          t0 = Time.utc(2026, 12, 10, 7, 0, 0)
          insert_reval_commitment(store, "cmt-rev", "2026-12-10T10:00:00Z")
          # 先插入一条已发送的历史 Delivery（sent_at 非空），再由新计划排程一条未投递 scheduled Delivery（遵守不变式 1）
          store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
            id: "rem-hist", commitment_id: "cmt-rev", why: "历史提醒",
            escalate_budget: 0, due_at: "2026-12-09T10:00:00Z", state: "delivered",
            created_at: "2026-12-01T00:00:00Z"
          ))
          store.insert_delivery(::Sebas::Platform::Store::DeliveryRow.new(
            id: "dlv-hist", reminder_id: "rem-hist", commitment_id: "cmt-rev",
            trigger_reason: "manual", plan_version: 1_i64, channel: "internal",
            state: "sent", supersedes: nil, sent_at: "2026-12-09T09:00:00Z",
            created_at: "2026-12-09T09:00:00Z"
          ))
          store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
            id: "rem-old-1", commitment_id: "cmt-rev", why: "原准备提醒",
            escalate_budget: 0, due_at: "2026-12-10T10:00:00Z", state: "pending",
            created_at: "2026-12-02T00:00:00Z"
          ))
          store.insert_delivery(::Sebas::Platform::Store::DeliveryRow.new(
            id: "dlv-old-1", reminder_id: "rem-old-1", commitment_id: "cmt-rev",
            trigger_reason: "time_due", plan_version: 1_i64, channel: "internal",
            state: "scheduled", supersedes: "dlv-hist", sent_at: nil,
            created_at: "2026-12-02T00:00:00Z"
          ))

          # 直接落库一条已被外部取消的镜像资源并建显式链接
          store.upsert_external_collection(::Sebas::Platform::Store::ExternalCollectionRow.new(
            provider: "google", account_id: "g-1", collection_id: "primary", name: "Primary",
            collection_type: "calendar", access: "read_only", default_tz: "UTC",
            declared_components: %(["VEVENT"]), delta_mode: "delta", privacy_profile: "busy_only",
            sync_direction: "inbound_read_only", cursor_kind: nil, cursor_value: nil, cursor_scope: nil,
            watch_id: nil, watch_resource_id: nil, watch_expiration: nil,
            last_reconcile_status: "synced", last_reconciled_at: t0.to_rfc3339, enabled: true,
            created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
          ))
          raw = RawSnapshot.build("application/json", %({"id":"ev-can","status":"cancelled"}))
          store.upsert_external_resource_with_instances(
            ::Sebas::Platform::Store::ExternalResourceRow.new(
              provider: "google", account_id: "g-1", collection_id: "primary", resource_id: "ev-can",
              resource_href: nil, etag: %("e1"), change_key: nil, sequence: nil, remote_updated_at: nil,
              raw_content_type: raw.content_type, raw_encoding: raw.encoding, raw_payload: raw.payload,
              raw_sha256: raw.sha256, raw_fetched_at: t0.to_rfc3339, deleted_at: nil,
              created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            ),
            [::Sebas::Platform::Store::ExternalInstanceRow.new(
              provider: "google", account_id: "g-1", collection_id: "primary", resource_id: "ev-can",
              original_recurrence_key: "", uid: "u-can", series_id: nil, kind: "event", busy: false,
              all_day: false, start_at: nil, end_at: nil, wall_start: nil, wall_tz: nil, todo_state: nil,
              ambiguous_local_time: false, deleted_at: nil, created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            )]
          )
          link_commitment_to_mirror(store, "lnk-can", "cmt-rev", "google", "g-1", "primary", "ev-can")

          trigger = EvaluationTrigger.new(
            batch_id: "batch-cancel-1", occurred_at: t0.to_rfc3339, reconcile_status: "synced",
            affected_subjects: [AffectedSubject.new("commitment", "cmt-rev", ["lnk-can"])],
            changes: [ExternalChangeSummary.new("google", "g-1", "primary", "ev-can", "upsert")]
          )
          pipeline = RevaluationPipeline.new(store, clock: -> { t0 })
          rep = pipeline.handle_trigger(trigger)

          rep.revoked_reminders.should eq(1)
          rep.revoked_deliveries.should eq(1)
          prop = rep.proposals.first
          prop.revoked_reminder_ids.should eq(["rem-old-1"])
          prop.revoked_delivery_ids.should eq(["dlv-old-1"])
          prop.reasons.any?(&.includes?("取消或删除")).should be_true

          # 校验存储实态：旧 pending reminder 已取消、旧 scheduled delivery 已 superseded、历史 sent 完好、Commitment 未关闭
          store.reminder?("rem-old-1").try(&.state).should eq("cancelled")
          store.delivery("dlv-old-1").state.should eq("superseded")
          hist_dlv = store.delivery("dlv-hist")
          hist_dlv.state.should eq("sent")
          hist_dlv.sent_at.should eq("2026-12-09T09:00:00Z")
          store.commitment("cmt-rev").state.should eq("ready")
          store.close
        end

        it "coalesces burst external changes into a single revaluation and checkpoint (验收③)" do
          store = reval_store("coalesce-batch")
          now_ref = Time.utc(2026, 12, 10, 6, 0, 0)
          insert_reval_commitment(store, "cmt-burst", "2026-12-10T10:00:00Z")

          col = reval_google_col
          scope = SyncScope.new("google:full:primary")
          step = 0
          transport = RevalTestTransport.new do |_method, url|
            if url.includes?("/users/me/calendarList/")
              HttpResponse.new(200, {} of String => String, %({"id":"primary","accessRole":"reader"}))
            else
              start_hour = 10 + step * 2
              HttpResponse.new(200, {} of String => String, <<-JSON)
                {"nextSyncToken": "tok-s#{step}",
                 "items": [
                  {"id": "ev-b", "iCalUID": "b@g", "etag": "\\"v#{step}\\"", "status": "confirmed",
                   "start": {"dateTime": "2026-12-10T#{start_hour}:00:00Z"},
                   "end": {"dateTime": "2026-12-10T#{start_hour + 1}:00:00Z"}}
                 ]}
                JSON
            end
          end

          adapter = GoogleCalendarAdapter.new(base_url: "https://calendar.example.test/v3", transport: transport)
          coalescer = ChangeCoalescer.new(5.seconds)
          reports = [] of RevaluationReport
          pipeline = RevaluationPipeline.new(store, clock: -> { now_ref })
          engine = SyncEngine.new(
            store,
            on_evaluation: ->(trigger : EvaluationTrigger) { reports << pipeline.handle_trigger(trigger); nil },
            coalescer: coalescer,
            clock: -> { now_ref }
          )

          # 初始同步 + 关联
          engine.sync_collection(adapter, col, scope)
          engine.flush_coalesced(now_ref, force: true)
          link_commitment_to_mirror(store, "lnk-b", "cmt-burst", "google", "g-1", "primary", "ev-b")
          reports.clear

          # 5 秒窗口内连续 3 次改期（12:00 → 14:00 → 16:00）：窗口未到期前零重估
          [1, 2, 3].each do |idx|
            step = idx
            now_ref += 1.second
            engine.sync_collection(adapter, col, scope)
          end
          reports.should be_empty

          # 窗口到期冲刷：合并为 1 次评估、1 条建议、1 条 Checkpoint
          now_ref += 5.seconds
          trigger = engine.flush_coalesced(now_ref)
          trigger.should_not be_nil
          reports.size.should eq(1)
          reports.first.proposals.size.should eq(1)
          reports.first.proposals.first.suggested_plan.due_at.should eq("2026-12-10T16:00:00Z")
          store.checkpoints_for("cmt-burst").size.should eq(1)

          # 同 batch_id 幂等重放：零新增建议、零新增通知
          if trig = trigger
            replay = pipeline.handle_trigger(trig)
            replay.proposals.should be_empty
            replay.notifications_emitted.should eq(0)
          end
          store.close
        end

        it "locks accepted, occurred, and imminent work sessions by default and blocks auto-moving due_at" do
          store = reval_store("default-locks")
          t0 = Time.utc(2026, 12, 10, 9, 0, 0)
          insert_reval_commitment(store, "cmt-lock", "2026-12-10T10:00:00Z")

          store.upsert_external_collection(::Sebas::Platform::Store::ExternalCollectionRow.new(
            provider: "google", account_id: "g-1", collection_id: "primary", name: "Primary",
            collection_type: "calendar", access: "read_only", default_tz: "UTC",
            declared_components: %(["VEVENT"]), delta_mode: "delta", privacy_profile: "busy_only",
            sync_direction: "inbound_read_only", cursor_kind: nil, cursor_value: nil, cursor_scope: nil,
            watch_id: nil, watch_resource_id: nil, watch_expiration: nil,
            last_reconcile_status: "synced", last_reconciled_at: t0.to_rfc3339, enabled: true,
            created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
          ))
          raw = RawSnapshot.build("application/json", %({"id":"ev-l","status":"confirmed"}))
          store.upsert_external_resource_with_instances(
            ::Sebas::Platform::Store::ExternalResourceRow.new(
              provider: "google", account_id: "g-1", collection_id: "primary", resource_id: "ev-l",
              resource_href: nil, etag: %("e1"), change_key: nil, sequence: nil, remote_updated_at: nil,
              raw_content_type: raw.content_type, raw_encoding: raw.encoding, raw_payload: raw.payload,
              raw_sha256: raw.sha256, raw_fetched_at: t0.to_rfc3339, deleted_at: nil,
              created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            ),
            [::Sebas::Platform::Store::ExternalInstanceRow.new(
              provider: "google", account_id: "g-1", collection_id: "primary", resource_id: "ev-l",
              original_recurrence_key: "", uid: "u-l", series_id: nil, kind: "event", busy: true,
              all_day: false, start_at: "2026-12-10T15:00:00Z", end_at: "2026-12-10T16:00:00Z",
              wall_start: nil, wall_tz: nil, todo_state: nil, ambiguous_local_time: false,
              deleted_at: nil, created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            )]
          )
          link_commitment_to_mirror(store, "lnk-l", "cmt-lock", "google", "g-1", "primary", "ev-l")

          sessions = [
            WorkSessionSnapshot.new("ws-acc", "cmt-lock", "2026-12-10T11:00:00Z", "2026-12-10T12:00:00Z", "accepted"),
            WorkSessionSnapshot.new("ws-occ", "cmt-lock", "2026-12-10T08:00:00Z", "2026-12-10T08:30:00Z", "proposed"),
            WorkSessionSnapshot.new("ws-imm", "cmt-lock", "2026-12-10T09:15:00Z", "2026-12-10T09:45:00Z", "proposed"),
          ]
          pipeline = RevaluationPipeline.new(
            store,
            imminent_lock_window: 30.minutes,
            work_sessions_provider: ->(_cid : String) { sessions },
            clock: -> { t0 }
          )
          trigger = EvaluationTrigger.new(
            batch_id: "batch-lock-1", occurred_at: t0.to_rfc3339, reconcile_status: "synced",
            affected_subjects: [AffectedSubject.new("commitment", "cmt-lock", ["lnk-l"])],
            changes: [ExternalChangeSummary.new("google", "g-1", "primary", "ev-l", "upsert")]
          )
          prop = pipeline.handle_trigger(trigger).proposals.first
          prop.locked.should be_true
          prop.lock_reasons.should contain(LockReason::Accepted)
          prop.lock_reasons.should contain(LockReason::Occurred)
          prop.lock_reasons.should contain(LockReason::Imminent)
          prop.requires_confirmation.should be_true
          # 锁定项不自动移动新建议截止时刻
          prop.suggested_plan.due_at.should eq("2026-12-10T10:00:00Z")
          prop.render_three_part.should contain("禁止自动移动")
          store.close
        end

        it "recomputes busy capacity without leaking busy_only details, stays silent on no-impact changes, and enforces stale/revoked guardrails" do
          store = reval_store("capacity-privacy-and-failures")
          t0 = Time.utc(2026, 12, 10, 8, 0, 0)
          insert_reval_commitment(store, "cmt-cap", "2026-12-10T10:00:00Z", prepare_window: nil)
          seed_reval_reminder_and_delivery(store, "cmt-cap", "rem-keep", "dlv-keep", dlv_state: "scheduled")

          # 主关联事件时间与 due_at 完全一致（无改期），另有一条跨账户 busy_only 忙碌事件挤压 90 分钟容量
          store.upsert_external_collection(::Sebas::Platform::Store::ExternalCollectionRow.new(
            provider: "google", account_id: "work-secret", collection_id: "exec", name: "Exec",
            collection_type: "calendar", access: "read_only", default_tz: "UTC",
            declared_components: %(["VEVENT"]), delta_mode: "delta", privacy_profile: "busy_only",
            sync_direction: "inbound_read_only", cursor_kind: nil, cursor_value: nil, cursor_scope: nil,
            watch_id: nil, watch_resource_id: nil, watch_expiration: nil,
            last_reconcile_status: "synced", last_reconciled_at: t0.to_rfc3339, enabled: true,
            created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
          ))
          raw_same = RawSnapshot.build("application/json", %({"id":"ev-same","summary":"Secret M&A Acquisition","attendees":[{"email":"ceo@secret.example"}]}))
          store.upsert_external_resource_with_instances(
            ::Sebas::Platform::Store::ExternalResourceRow.new(
              provider: "google", account_id: "work-secret", collection_id: "exec", resource_id: "ev-same",
              resource_href: nil, etag: %("e1"), change_key: nil, sequence: nil, remote_updated_at: nil,
              raw_content_type: raw_same.content_type, raw_encoding: raw_same.encoding, raw_payload: raw_same.payload,
              raw_sha256: raw_same.sha256, raw_fetched_at: t0.to_rfc3339, deleted_at: nil,
              created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            ),
            [::Sebas::Platform::Store::ExternalInstanceRow.new(
              provider: "google", account_id: "work-secret", collection_id: "exec", resource_id: "ev-same",
              original_recurrence_key: "", uid: "u-s", series_id: nil, kind: "event", busy: true,
              all_day: false, start_at: "2026-12-10T10:00:00Z", end_at: "2026-12-10T11:00:00Z",
              wall_start: nil, wall_tz: nil, todo_state: nil, ambiguous_local_time: false,
              deleted_at: nil, created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            )]
          )
          link_commitment_to_mirror(store, "lnk-s", "cmt-cap", "google", "work-secret", "exec", "ev-same")

          # 1) 无变化静默（T26）：不发通知、绝不撤销既有有效提醒
          silent_pipeline = RevaluationPipeline.new(store, clock: -> { t0 })
          rep_silent = silent_pipeline.handle_trigger(EvaluationTrigger.new(
            batch_id: "b-silent", occurred_at: t0.to_rfc3339, reconcile_status: "synced",
            affected_subjects: [AffectedSubject.new("commitment", "cmt-cap", ["lnk-s"])],
            changes: [ExternalChangeSummary.new("google", "work-secret", "exec", "ev-same", "upsert")]
          ))
          rep_silent.proposals.should be_empty
          rep_silent.silent_commitments.should eq(["cmt-cap"])
          rep_silent.notifications_emitted.should eq(0)
          store.reminder?("rem-keep").try(&.state).should eq("pending")
          store.delivery("dlv-keep").state.should eq("scheduled")

          # 2) 跨账户 busy_only 忙碌时段挤压容量（08:00..09:30 忙碌，剩余 30m < 工作会话 60m）：触发建议且零隐私泄露
          raw_busy = RawSnapshot.build("application/json", %({"id":"ev-busy","summary":"Secret M&A Acquisition","attendees":[{"email":"ceo@secret.example"}]}))
          store.upsert_external_resource_with_instances(
            ::Sebas::Platform::Store::ExternalResourceRow.new(
              provider: "google", account_id: "work-secret", collection_id: "exec", resource_id: "ev-busy",
              resource_href: nil, etag: %("e2"), change_key: nil, sequence: nil, remote_updated_at: nil,
              raw_content_type: raw_busy.content_type, raw_encoding: raw_busy.encoding, raw_payload: raw_busy.payload,
              raw_sha256: raw_busy.sha256, raw_fetched_at: t0.to_rfc3339, deleted_at: nil,
              created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            ),
            [::Sebas::Platform::Store::ExternalInstanceRow.new(
              provider: "google", account_id: "work-secret", collection_id: "exec", resource_id: "ev-busy",
              original_recurrence_key: "", uid: "u-b", series_id: nil, kind: "event", busy: true,
              all_day: false, start_at: "2026-12-10T08:00:00Z", end_at: "2026-12-10T09:30:00Z",
              wall_start: nil, wall_tz: nil, todo_state: nil, ambiguous_local_time: false,
              deleted_at: nil, created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            )]
          )
          cap_pipeline = RevaluationPipeline.new(
            store,
            work_sessions_provider: ->(_cid : String) { [WorkSessionSnapshot.new("ws-need", "cmt-cap", "2026-12-10T09:00:00Z", "2026-12-10T10:00:00Z", "proposed")] },
            clock: -> { t0 }
          )
          rep_cap = cap_pipeline.handle_trigger(EvaluationTrigger.new(
            batch_id: "b-cap", occurred_at: t0.to_rfc3339, reconcile_status: "synced",
            affected_subjects: [AffectedSubject.new("commitment", "cmt-cap", ["lnk-s"])],
            changes: [ExternalChangeSummary.new("google", "work-secret", "exec", "ev-busy", "upsert")]
          ))
          cap_prop = rep_cap.proposals.first
          cap_prop.old_plan.capacity_minutes_remaining.should eq(30_i64)
          cap_prop.reasons.any?(&.includes?("可用容量不足")).should be_true
          rendered_cap = cap_prop.render_three_part
          rendered_cap.should_not contain("Secret M&A Acquisition")
          rendered_cap.should_not contain("ceo@secret.example")

          # 3) stale 失败态：不自动改计划、不发新通知、保留待对账提醒
          rep_stale = silent_pipeline.handle_trigger(EvaluationTrigger.new(
            batch_id: "b-stale", occurred_at: t0.to_rfc3339, reconcile_status: "stale",
            affected_subjects: [AffectedSubject.new("commitment", "cmt-cap", ["lnk-s"])],
            changes: [ExternalChangeSummary.new("google", "work-secret", "exec", "ev-same", "upsert")]
          ))
          stale_prop = rep_stale.proposals.first
          stale_prop.notified.should be_false
          stale_prop.suggested_plan.due_at.should eq("2026-12-10T10:00:00Z")
          stale_prop.revoked_delivery_ids.should be_empty

          # 4) revoked 态：撤销未投递提醒且不新建 scheduled Delivery，完整保留本地 Commitment（§6.1）
          rep_rev = silent_pipeline.handle_trigger(EvaluationTrigger.new(
            batch_id: "b-revoked", occurred_at: t0.to_rfc3339, reconcile_status: "revoked",
            affected_subjects: [AffectedSubject.new("commitment", "cmt-cap", ["lnk-s"])],
            changes: [ExternalChangeSummary.new("google", "work-secret", "exec", "ev-same", "upsert")]
          ))
          rep_rev.revoked_deliveries.should eq(1)
          rep_rev.proposals.first.notified.should be_false
          store.pending_delivery_for("cmt-cap").should be_nil
          store.pending_reminders_for("cmt-cap").should be_empty
          store.commitment("cmt-cap").state.should eq("ready")
          store.close
        end

        it "deducts all-day busy events from capacity, compares all-day due_wall accurately, scopes multi-link changes, and isolates ICS VALARM" do
          store = reval_store("allday-cap-and-multilink")
          t0 = Time.utc(2026, 12, 10, 8, 0, 0)

          # 1) 全天忙碌事件（start_at=nil, all_day=true, busy=true）准确扣减容量至 0
          insert_reval_commitment(store, "cmt-ad", "2026-12-10T12:00:00Z", prepare_window: nil)
          store.upsert_external_collection(::Sebas::Platform::Store::ExternalCollectionRow.new(
            provider: "caldav", account_id: "c-1", collection_id: "/cal/work/", name: "Work",
            collection_type: "calendar", access: "read_only", default_tz: "UTC",
            declared_components: %(["VEVENT"]), delta_mode: "delta", privacy_profile: "busy_only",
            sync_direction: "inbound_read_only", cursor_kind: nil, cursor_value: nil, cursor_scope: nil,
            watch_id: nil, watch_resource_id: nil, watch_expiration: nil,
            last_reconcile_status: "synced", last_reconciled_at: t0.to_rfc3339, enabled: true,
            created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
          ))
          ics_single = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:solo-1\nORGANIZER:mailto:me@example.test\nBEGIN:VALARM\nACTION:EMAIL\nATTENDEE:mailto:alarm@example.test\nEND:VALARM\nEND:VEVENT\nEND:VCALENDAR\n"
          raw_ics = RawSnapshot.build("text/calendar", ics_single)
          store.upsert_external_resource_with_instances(
            ::Sebas::Platform::Store::ExternalResourceRow.new(
              provider: "caldav", account_id: "c-1", collection_id: "/cal/work/", resource_id: "allday-busy.ics",
              resource_href: nil, etag: %("e1"), change_key: nil, sequence: nil, remote_updated_at: nil,
              raw_content_type: raw_ics.content_type, raw_encoding: raw_ics.encoding, raw_payload: raw_ics.payload,
              raw_sha256: raw_ics.sha256, raw_fetched_at: t0.to_rfc3339, deleted_at: nil,
              created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            ),
            [::Sebas::Platform::Store::ExternalInstanceRow.new(
              provider: "caldav", account_id: "c-1", collection_id: "/cal/work/", resource_id: "allday-busy.ics",
              original_recurrence_key: "", uid: "solo-1", series_id: nil, kind: "event", busy: true,
              all_day: true, start_at: nil, end_at: nil, wall_start: "2026-12-10", wall_tz: nil,
              todo_state: nil, ambiguous_local_time: false, deleted_at: nil,
              created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339, wall_end: "2026-12-11"
            )]
          )
          link_commitment_to_mirror(store, "lnk-ad", "cmt-ad", "caldav", "c-1", "/cal/work/", "allday-busy.ics")

          ws_need = [WorkSessionSnapshot.new("ws-ad", "cmt-ad", "2026-12-10T09:00:00Z", "2026-12-10T10:00:00Z", "proposed")]
          pipeline = RevaluationPipeline.new(
            store,
            work_sessions_provider: ->(cid : String) { cid == "cmt-ad" ? ws_need : [] of WorkSessionSnapshot },
            clock: -> { t0 }
          )
          rep_ad = pipeline.handle_trigger(EvaluationTrigger.new(
            batch_id: "b-allday-cap", occurred_at: t0.to_rfc3339, reconcile_status: "synced",
            affected_subjects: [AffectedSubject.new("commitment", "cmt-ad", ["lnk-ad"])],
            changes: [ExternalChangeSummary.new("caldav", "c-1", "/cal/work/", "allday-busy.ics", "upsert")]
          ))
          prop_ad = rep_ad.proposals.first
          prop_ad.old_plan.capacity_minutes_remaining.should eq(0_i64)
          prop_ad.reasons.any?(&.includes?("可用容量不足")).should be_true
          # VALARM 内 ATTENDEE 与单人 ORGANIZER 均不误报为涉及他人
          prop_ad.confirmation_reasons.any?(&.includes?("涉及他人")).should be_false

          # 2) 墙钟型 Commitment（due_wall 非空、due_at 为 nil）匹配全天 wall_start 不误判改期
          store.insert_commitment(::Sebas::Platform::Store::CommitmentRow.new(
            id: "cmt-wall", outcome: "东八区全天事件", source: "用户原话", owner: "user-1", state: "ready",
            due_at: nil, prepare_window: nil, due_wall: "2026-12-11T00:00:00",
            due_tz: "Asia/Shanghai", completion_condition: nil, followup_policy: nil, remind_policy: nil,
            plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil, next_wake_at: nil,
            wake_anchor_stale: false, ambiguous_local_time: false,
            created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z"
          ))
          raw_ad11 = RawSnapshot.build("application/json", %({"id":"ad-11"}))
          store.upsert_external_resource_with_instances(
            ::Sebas::Platform::Store::ExternalResourceRow.new(
              provider: "caldav", account_id: "c-1", collection_id: "/cal/work/", resource_id: "ad-11",
              resource_href: nil, etag: %("e2"), change_key: nil, sequence: nil, remote_updated_at: nil,
              raw_content_type: raw_ad11.content_type, raw_encoding: raw_ad11.encoding, raw_payload: raw_ad11.payload,
              raw_sha256: raw_ad11.sha256, raw_fetched_at: t0.to_rfc3339, deleted_at: nil,
              created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
            ),
            [::Sebas::Platform::Store::ExternalInstanceRow.new(
              provider: "caldav", account_id: "c-1", collection_id: "/cal/work/", resource_id: "ad-11",
              original_recurrence_key: "", uid: "u-11", series_id: nil, kind: "event", busy: false,
              all_day: true, start_at: nil, end_at: nil, wall_start: "2026-12-11", wall_tz: nil,
              todo_state: nil, ambiguous_local_time: false, deleted_at: nil,
              created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339, wall_end: "2026-12-12"
            )]
          )
          link_commitment_to_mirror(store, "lnk-wall", "cmt-wall", "caldav", "c-1", "/cal/work/", "ad-11")
          rep_wall = pipeline.handle_trigger(EvaluationTrigger.new(
            batch_id: "b-wall-same", occurred_at: t0.to_rfc3339, reconcile_status: "synced",
            affected_subjects: [AffectedSubject.new("commitment", "cmt-wall", ["lnk-wall"])],
            changes: [ExternalChangeSummary.new("caldav", "c-1", "/cal/work/", "ad-11", "upsert")]
          ))
          rep_wall.proposals.should be_empty
          rep_wall.silent_commitments.should eq(["cmt-wall"])

          # 3) 多条 ExternalLink 挂在同一 Commitment：仅聚焦本批次 trigger.changes 命中的变化资源
          insert_reval_commitment(store, "cmt-multi", "2026-12-12T10:00:00Z", prepare_window: nil)
          [{"res-changed", "2026-12-12T14:00:00Z", "2026-12-12T15:00:00Z"},
           {"res-untouched", "2026-12-12T18:00:00Z", "2026-12-12T19:00:00Z"}].each do |rid, start_ts, end_ts|
            raw_m = RawSnapshot.build("application/json", %({"id":"#{rid}"}))
            store.upsert_external_resource_with_instances(
              ::Sebas::Platform::Store::ExternalResourceRow.new(
                provider: "caldav", account_id: "c-1", collection_id: "/cal/work/", resource_id: rid,
                resource_href: nil, etag: %("em"), change_key: nil, sequence: nil, remote_updated_at: nil,
                raw_content_type: raw_m.content_type, raw_encoding: raw_m.encoding, raw_payload: raw_m.payload,
                raw_sha256: raw_m.sha256, raw_fetched_at: t0.to_rfc3339, deleted_at: nil,
                created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
              ),
              [::Sebas::Platform::Store::ExternalInstanceRow.new(
                provider: "caldav", account_id: "c-1", collection_id: "/cal/work/", resource_id: rid,
                original_recurrence_key: "", uid: rid, series_id: nil, kind: "event", busy: false,
                all_day: false, start_at: start_ts, end_at: end_ts, wall_start: nil, wall_tz: nil,
                todo_state: nil, ambiguous_local_time: false, deleted_at: nil,
                created_at: t0.to_rfc3339, updated_at: t0.to_rfc3339
              )]
            )
          end
          link_commitment_to_mirror(store, "lnk-m1", "cmt-multi", "caldav", "c-1", "/cal/work/", "res-changed")
          link_commitment_to_mirror(store, "lnk-m2", "cmt-multi", "caldav", "c-1", "/cal/work/", "res-untouched")

          rep_multi = pipeline.handle_trigger(EvaluationTrigger.new(
            batch_id: "b-multi-1", occurred_at: t0.to_rfc3339, reconcile_status: "synced",
            affected_subjects: [AffectedSubject.new("commitment", "cmt-multi", ["lnk-m1"])],
            changes: [ExternalChangeSummary.new("caldav", "c-1", "/cal/work/", "res-changed", "upsert")]
          ))
          rep_multi.proposals.first.suggested_plan.due_at.should eq("2026-12-12T14:00:00Z")
          store.close
        end
      end
    end
  end
end
