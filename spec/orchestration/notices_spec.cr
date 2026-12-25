require "spec"
require "json"
require "file_utils"
require "../../src/orchestration/notices/notices"

module NoticeBroadcastSpecHelper
  def self.store(name : String) : {::Sebas::Platform::Store::Store, Path}
    dir = Path[Dir.tempdir, "sebas-notices-spec", name]
    FileUtils.rm_rf(dir)
    Dir.mkdir_p(dir)
    path = dir / "sebas.db"
    {::Sebas::Platform::Store::Store.new(path), path}
  end

  def self.now : Time
    Time.utc(2026, 12, 25, 1, 2, 3)
  end
end

module Sebas
  module Orchestration
    module Notices
      describe "Notices 广播核心与持久化（M12.6-WP1 #1065 E1–E3）" do
        it "E1 首次发射写一条广播 + 每目标一条 delivery，targets 排序去重且回执键稳定" do
          store, path = NoticeBroadcastSpecHelper.store("e1-first")
          begin
            seen = [] of BroadcastDelivery
            broadcaster = Broadcaster.new(store)
            receipt = broadcaster.emit(
              body: "维护通知：今晚升级",
              targets: ["zeta", "alpha", "alpha", "beta"],
              broadcast_id: "bcast:e1",
              kind: "operator",
              severity: "warning",
              title: "升级提醒",
              source: "operator",
              now: NoticeBroadcastSpecHelper.now
            ) do |delivery|
              seen << delivery
              AdmissionOutcome.accepted("batch-#{delivery.agent_id}")
            end

            seen.map(&.agent_id).should eq(["alpha", "beta", "zeta"])
            seen.map(&.delivery_id).should eq([
              "notice:bcast:e1:alpha", "notice:bcast:e1:beta", "notice:bcast:e1:zeta",
            ])
            seen.map(&.session_key).should eq([
              "agent:alpha:internal:notice:system",
              "agent:beta:internal:notice:system",
              "agent:zeta:internal:notice:system",
            ])
            receipt.broadcast_id.should eq("bcast:e1")
            receipt.total.should eq(3)
            receipt.accepted.should eq(3)
            receipt.duplicate.should eq(0)
            receipt.rejected.should be_empty
            receipt.skipped.should be_empty
            receipt.consistent?.should be_true
            receipt.to_h.keys.should eq(["broadcast_id", "total", "accepted", "duplicate", "rejected", "skipped"])
            JSON.parse(receipt.to_json).as_h.keys.should eq(
              ["broadcast_id", "total", "accepted", "duplicate", "rejected", "skipped"]
            )

            store.broadcast_count.should eq(1)
            store.broadcasts(10).size.should eq(1)
            broadcast = store.broadcast("bcast:e1")
            broadcast.broadcast_id.should eq("bcast:e1")
            broadcast.kind.should eq("operator")
            broadcast.severity.should eq("warning")
            broadcast.title.should eq("升级提醒")
            broadcast.body.should eq("维护通知：今晚升级")
            broadcast.source.should eq("operator")
            broadcast.created_at.should eq(NoticeBroadcastSpecHelper.now.to_rfc3339)
            broadcast.targets_snapshot.should eq(["alpha", "beta", "zeta"])
            broadcast.fingerprint.should eq(Validation.fingerprint(
              "operator", "warning", "升级提醒", "维护通知：今晚升级", "operator"
            ))
            store.broadcast_fingerprint("bcast:e1").should eq(broadcast.fingerprint)
            JSON.parse(broadcast.to_json).as_h["targets_snapshot"].as_a.map(&.as_s).should eq(
              ["alpha", "beta", "zeta"]
            )

            store.delivery_count("bcast:e1").should eq(3)
            store.delivery_count.should eq(3)
            store.delivery_status_counts("bcast:e1")["accepted"].should eq(3)
            deliveries = store.deliveries("bcast:e1")
            deliveries.map(&.agent_id).should eq(["alpha", "beta", "zeta"])
            deliveries.each do |delivery|
              delivery.status.should eq("accepted")
              delivery.reason.should be_nil
              delivery.batch_id.should eq("batch-#{delivery.agent_id}")
              delivery.delivery_id.should eq("notice:bcast:e1:#{delivery.agent_id}")
              delivery.session_key.should eq("agent:#{delivery.agent_id}:internal:notice:system")
              delivery.updated_at.should eq(NoticeBroadcastSpecHelper.now.to_rfc3339)
            end
            store.close

            reopened = ::Sebas::Platform::Store::Store.new(path)
            begin
              reopened.broadcast("bcast:e1").targets_snapshot.should eq(["alpha", "beta", "zeta"])
              reopened.deliveries("bcast:e1").map(&.status).should eq(["accepted", "accepted", "accepted"])
            ensure
              reopened.close
            end
          ensure
            FileUtils.rm_rf(path.parent)
          end
        end

        it "E1 targets 快照冻结：后续配置目标漂移不改已持久化广播与目标集合" do
          store, path = NoticeBroadcastSpecHelper.store("e1-snapshot")
          begin
            calls = [] of String
            broadcaster = Broadcaster.new(store)
            first = broadcaster.emit(
              body: "config snapshot", targets: ["main", "worker"],
              broadcast_id: "bcast:snapshot", now: NoticeBroadcastSpecHelper.now
            ) do |delivery|
              calls << delivery.agent_id
              AdmissionOutcome.accepted("b-" + delivery.agent_id)
            end
            first.total.should eq(2)

            # 模拟配置新增 agent + 重发同广播：仍只重放快照中的原目标，已全部
            # accepted 的目标计 duplicate 且不再入队；新目标不进入旧广播快照。
            second = broadcaster.emit(
              body: "config snapshot", targets: ["main", "worker", "late-agent"],
              broadcast_id: "bcast:snapshot", now: NoticeBroadcastSpecHelper.now + 5.seconds
            ) do |delivery|
              calls << delivery.agent_id
              AdmissionOutcome.accepted
            end
            second.total.should eq(2)
            second.accepted.should eq(0)
            second.duplicate.should eq(2)
            calls.should eq(["main", "worker"])
            store.broadcast("bcast:snapshot").targets_snapshot.should eq(["main", "worker"])
            store.deliveries("bcast:snapshot").map(&.agent_id).should eq(["main", "worker"])
            store.delivery_count("bcast:snapshot").should eq(2)

            # 不同 broadcast_id 看到当前配置的新快照。
            fresh = broadcaster.emit(
              body: "config snapshot", targets: ["main", "worker", "late-agent"],
              broadcast_id: "bcast:snapshot:2", now: NoticeBroadcastSpecHelper.now + 10.seconds
            ) { |_delivery| AdmissionOutcome.accepted }
            fresh.total.should eq(3)
            store.broadcast("bcast:snapshot:2").targets_snapshot.should eq(["late-agent", "main", "worker"])
            store.broadcast_count.should eq(2)
          ensure
            store.close
            FileUtils.rm_rf(path.parent)
          end
        end

        it "E2 同 id 同内容重发幂等：已 accepted 计 duplicate，仅重试 rejected/skipped" do
          store, path = NoticeBroadcastSpecHelper.store("e2-idempotent")
          begin
            broadcaster = Broadcaster.new(store)
            first_round = [] of String
            first = broadcaster.emit(
              body: "idempotent body", targets: ["d", "a", "c", "b"],
              broadcast_id: "bcast:idem", now: NoticeBroadcastSpecHelper.now
            ) do |delivery|
              first_round << delivery.agent_id
              case delivery.agent_id
              when "a" then AdmissionOutcome.accepted("batch-a-1")
              when "b" then AdmissionOutcome.rejected
              when "c" then AdmissionOutcome.skipped("unknown_agent")
              else          AdmissionOutcome.skipped("session_archived")
              end
            end
            first_round.should eq(["a", "b", "c", "d"])
            first.total.should eq(4)
            first.accepted.should eq(1)
            first.duplicate.should eq(0)
            first.rejected.should eq([AgentReason.new("b", "admission_rejected")])
            first.skipped.should eq([
              AgentReason.new("c", "unknown_agent"),
              AgentReason.new("d", "session_archived"),
            ])
            original = store.broadcast("bcast:idem")
            original_created_at = original.created_at
            original_fp = store.broadcast_fingerprint("bcast:idem")
            original_a = store.delivery("bcast:idem", "a")
            original_a_updated_at = original_a.updated_at

            second_round = [] of String
            second = broadcaster.emit(
              body: "idempotent body", targets: ["a", "b", "c", "d"],
              broadcast_id: "bcast:idem", now: NoticeBroadcastSpecHelper.now + 60.seconds
            ) do |delivery|
              second_round << delivery.agent_id
              case delivery.agent_id
              when "b" then AdmissionOutcome.accepted("batch-b-2")
              when "c" then AdmissionOutcome.skipped("session_archived")
              else          AdmissionOutcome.rejected
              end
            end
            second_round.should eq(["b", "c", "d"])
            second.total.should eq(4)
            second.accepted.should eq(1)
            second.duplicate.should eq(1)
            second.rejected.should eq([AgentReason.new("d", "admission_rejected")])
            second.skipped.should eq([AgentReason.new("c", "session_archived")])
            second.to_h["accepted"].as_i.should eq(1)

            store.broadcast_count.should eq(1)
            store.broadcast("bcast:idem").created_at.should eq(original_created_at)
            store.broadcast_fingerprint("bcast:idem").should eq(original_fp)
            store.delivery_count("bcast:idem").should eq(4)
            store.delivery("bcast:idem", "a").status.should eq("accepted")
            store.delivery("bcast:idem", "a").batch_id.should eq("batch-a-1")
            store.delivery("bcast:idem", "a").updated_at.should eq(original_a_updated_at)
            store.delivery("bcast:idem", "b").status.should eq("accepted")
            store.delivery("bcast:idem", "b").batch_id.should eq("batch-b-2")
            store.delivery("bcast:idem", "c").status.should eq("skipped")
            store.delivery("bcast:idem", "c").reason.should eq("session_archived")
            store.delivery("bcast:idem", "d").status.should eq("rejected")
            store.delivery("bcast:idem", "d").reason.should eq("admission_rejected")
            store.delivery("bcast:idem", "d").batch_id.should be_nil

            third_round = [] of String
            third = broadcaster.emit(
              body: "idempotent body", targets: ["a", "b", "c", "d"],
              broadcast_id: "bcast:idem", now: NoticeBroadcastSpecHelper.now + 120.seconds
            ) do |delivery|
              third_round << delivery.agent_id
              AdmissionOutcome.accepted("batch-#{delivery.agent_id}-3")
            end
            third_round.should eq(["c", "d"])
            third.total.should eq(4)
            third.accepted.should eq(2)
            third.duplicate.should eq(2)
            third.rejected.should be_empty
            third.skipped.should be_empty
            store.delivery_status_counts("bcast:idem")["accepted"].should eq(4)

            fourth_round = [] of String
            fourth = broadcaster.emit(
              body: "idempotent body", targets: ["a", "b", "c", "d"],
              broadcast_id: "bcast:idem", now: NoticeBroadcastSpecHelper.now + 180.seconds
            ) do |delivery|
              fourth_round << delivery.agent_id
              AdmissionOutcome.accepted
            end
            fourth_round.should be_empty
            fourth.total.should eq(4)
            fourth.accepted.should eq(0)
            fourth.duplicate.should eq(4)
            store.delivery_count("bcast:idem").should eq(4)
            store.delivery("bcast:idem", "c").batch_id.should eq("batch-c-3")
          ensure
            store.close
            FileUtils.rm_rf(path.parent)
          end
        end

        it "E2 同 broadcast_id 不同内容抛 broadcast_id_conflict，不改广播/投递/不调回调" do
          store, path = NoticeBroadcastSpecHelper.store("e2-conflict")
          begin
            calls = 0
            broadcaster = Broadcaster.new(store)
            broadcaster.emit(
              body: "original", targets: ["main"], broadcast_id: "bcast:conflict",
              kind: "operator", severity: "info", title: "t", source: "operator",
              now: NoticeBroadcastSpecHelper.now
            ) do |_delivery|
              calls += 1
              AdmissionOutcome.accepted("batch-original")
            end
            original = store.broadcast("bcast:conflict")
            original_delivery = store.delivery("bcast:conflict", "main")

            variants = [
              {"changed", "operator", "info", "t", "operator"},
              {"original", "operator", "critical", "t", "operator"},
              {"original", "maintenance", "info", "t", "operator"},
              {"original", "operator", "info", nil, "operator"},
              {"original", "operator", "info", "t", "supervisor"},
            ]
            variants.each do |variant|
              body, kind, severity, title, source = variant
              ex = expect_raises(BroadcastConflictError) do
                broadcaster.emit(
                  body: body,
                  targets: ["main"],
                  broadcast_id: "bcast:conflict",
                  kind: kind,
                  severity: severity,
                  title: title,
                  source: source,
                  now: NoticeBroadcastSpecHelper.now + 30.seconds
                ) do |_delivery|
                  calls += 1
                  AdmissionOutcome.accepted
                end
              end
              ex.code.should eq("broadcast_id_conflict")
              ex.message.to_s.should contain("broadcast_id_conflict")
            end

            calls.should eq(1)
            store.broadcast_count.should eq(1)
            store.delivery_count("bcast:conflict").should eq(1)
            store.broadcast("bcast:conflict").body.should eq(original.body)
            store.broadcast("bcast:conflict").title.should eq("t")
            store.broadcast("bcast:conflict").created_at.should eq(original.created_at)
            store.delivery("bcast:conflict", "main").updated_at.should eq(original_delivery.updated_at)
            store.delivery("bcast:conflict", "main").status.should eq("accepted")
          ensure
            store.close
            FileUtils.rm_rf(path.parent)
          end
        end

        it "E3 聚合回执按 agent 排序，部分失败不回滚，闭集 reason，admission 异常只影响该目标" do
          store, path = NoticeBroadcastSpecHelper.store("e3-partial")
          begin
            calls = [] of String
            broadcaster = Broadcaster.new(store)
            receipt = broadcaster.emit(
              body: "partial", targets: ["echo", "delta", "alpha", "charlie", "bravo"],
              broadcast_id: "bcast:partial", now: NoticeBroadcastSpecHelper.now
            ) do |delivery|
              calls << delivery.agent_id
              case delivery.agent_id
              when "alpha"
                AdmissionOutcome.skipped("unknown_agent")
              when "bravo"
                AdmissionOutcome.accepted("batch-bravo")
              when "charlie"
                raise "admission exploded"
              when "delta"
                AdmissionOutcome.rejected("some-internal-reason")
              else
                AdmissionOutcome.skipped("session_archived")
              end
            end

            calls.should eq(["alpha", "bravo", "charlie", "delta", "echo"])
            receipt.total.should eq(5)
            receipt.accepted.should eq(1)
            receipt.duplicate.should eq(0)
            receipt.rejected.should eq([
              AgentReason.new("charlie", "admission_rejected"),
              AgentReason.new("delta", "admission_rejected"),
            ])
            receipt.skipped.should eq([
              AgentReason.new("alpha", "unknown_agent"),
              AgentReason.new("echo", "session_archived"),
            ])
            receipt.rejected.map(&.agent).should eq(["charlie", "delta"])
            receipt.skipped.map(&.agent).should eq(["alpha", "echo"])
            receipt.consistent?.should be_true

            # 部分成功持久化：bravo accepted；其余失败逐目标入账，不整体回滚。
            store.broadcast_count.should eq(1)
            store.delivery_count("bcast:partial").should eq(5)
            store.delivery("bcast:partial", "bravo").status.should eq("accepted")
            store.delivery("bcast:partial", "bravo").batch_id.should eq("batch-bravo")
            store.delivery("bcast:partial", "charlie").status.should eq("rejected")
            store.delivery("bcast:partial", "charlie").reason.should eq("admission_rejected")
            store.delivery("bcast:partial", "delta").status.should eq("rejected")
            store.delivery("bcast:partial", "delta").reason.should eq("admission_rejected")
            store.delivery("bcast:partial", "alpha").status.should eq("skipped")
            store.delivery("bcast:partial", "alpha").reason.should eq("unknown_agent")
            store.delivery("bcast:partial", "echo").status.should eq("skipped")
            store.delivery("bcast:partial", "echo").reason.should eq("session_archived")
            store.delivery_status_counts("bcast:partial").should eq(
              {"accepted" => 1_i64, "rejected" => 2_i64, "skipped" => 2_i64}
            )
            # 回执 JSON 的 rejected/skipped 条目键固定为 agent/reason。
            parsed = JSON.parse(receipt.to_json)
            parsed["rejected"][0].as_h.keys.should eq(["agent", "reason"])
            parsed["rejected"][0]["agent"].as_s.should eq("charlie")
            parsed["rejected"][0]["reason"].as_s.should eq("admission_rejected")
            parsed["skipped"][0].as_h.keys.should eq(["agent", "reason"])
          ensure
            store.close
            FileUtils.rm_rf(path.parent)
          end
        end

        it "E3/E2 上限与非法参数在入口拒绝且不建广播/不投递/不调回调" do
          store, path = NoticeBroadcastSpecHelper.store("limits")
          begin
            calls = 0
            limits = Limits.new(max_targets: 2, max_body_bytes: 8)
            broadcaster = Broadcaster.new(store, limits)

            ex = expect_raises(ValidationError) do
              broadcaster.emit(
                body: "ok", targets: ["a", "b", "c"], broadcast_id: "bcast:too-many",
                now: NoticeBroadcastSpecHelper.now
              ) do |_delivery|
                calls += 1
                AdmissionOutcome.accepted
              end
            end
            ex.code.should eq("too_many_targets")
            ex = expect_raises(ValidationError) do
              broadcaster.emit(
                body: "123456789", targets: ["a"], broadcast_id: "bcast:too-large",
                now: NoticeBroadcastSpecHelper.now
              ) do |_delivery|
                calls += 1
                AdmissionOutcome.accepted
              end
            end
            ex.code.should eq("body_too_large")
            ["", "   "].each do |body|
              ex = expect_raises(ValidationError) do
                broadcaster.emit(
                  body: body, targets: ["a"], broadcast_id: "bcast:empty",
                  now: NoticeBroadcastSpecHelper.now
                ) do |_delivery|
                  calls += 1
                  AdmissionOutcome.accepted
                end
              end
              ex.code.should eq("invalid_body")
            end
            invalid_utf8 = String.new(Bytes[0xff_u8, 0xfe_u8])
            ex = expect_raises(ValidationError) do
              broadcaster.emit(
                body: invalid_utf8, targets: ["a"], broadcast_id: "bcast:bad-utf8",
                now: NoticeBroadcastSpecHelper.now
              ) do |_delivery|
                calls += 1
                AdmissionOutcome.accepted
              end
            end
            ex.code.should eq("invalid_body")

            ["", "has space", "a" * 129, "-leading"].each do |id|
              ex = expect_raises(ValidationError) do
                broadcaster.emit(
                  body: "ok", targets: ["a"], broadcast_id: id,
                  now: NoticeBroadcastSpecHelper.now
                ) { |_d| calls += 1; AdmissionOutcome.accepted }
              end
              ex.code.should eq("invalid_broadcast_id")
            end
            ex = expect_raises(ValidationError) do
              broadcaster.emit(
                body: "ok", targets: ["a"], broadcast_id: "bcast:bad-sev", severity: "fatal",
                now: NoticeBroadcastSpecHelper.now
              ) { |_d| calls += 1; AdmissionOutcome.accepted }
            end
            ex.code.should eq("invalid_severity")
            ex = expect_raises(ValidationError) do
              broadcaster.emit(
                body: "ok", targets: ["a"], broadcast_id: "bcast:bad-kind", kind: "Bad Kind",
                now: NoticeBroadcastSpecHelper.now
              ) { |_d| calls += 1; AdmissionOutcome.accepted }
            end
            ex.code.should eq("invalid_kind")
            ex = expect_raises(ValidationError) do
              broadcaster.emit(
                body: "ok", targets: ["a"], broadcast_id: "bcast:bad-source", source: "Bad Source",
                now: NoticeBroadcastSpecHelper.now
              ) { |_d| calls += 1; AdmissionOutcome.accepted }
            end
            ex.code.should eq("invalid_source")
            ex = expect_raises(ValidationError) do
              broadcaster.emit(
                body: "ok", targets: ["bad agent"], broadcast_id: "bcast:bad-target",
                now: NoticeBroadcastSpecHelper.now
              ) { |_d| calls += 1; AdmissionOutcome.accepted }
            end
            ex.code.should eq("invalid_target")

            title_ok = "t" * 256
            ok = broadcaster.emit(
              body: "12345678", targets: ["b", "a"], broadcast_id: "bcast:boundary",
              title: title_ok, kind: "account.health", severity: "critical",
              source: "supervisor", now: NoticeBroadcastSpecHelper.now
            ) { |_d| calls += 1; AdmissionOutcome.accepted }
            ok.accepted.should eq(2)
            ex = expect_raises(ValidationError) do
              broadcaster.emit(
                body: "ok", targets: ["a"], broadcast_id: "bcast:title",
                title: "t" * 257, now: NoticeBroadcastSpecHelper.now
              ) { |_d| calls += 1; AdmissionOutcome.accepted }
            end
            ex.code.should eq("title_too_long")
            ex = expect_raises(ValidationError) do
              broadcaster.emit(
                body: "ok", targets: ["a"], broadcast_id: "bcast:created",
                created_at: "", now: NoticeBroadcastSpecHelper.now
              ) { |_d| calls += 1; AdmissionOutcome.accepted }
            end
            ex.code.should eq("invalid_created_at")
            expect_raises(ValidationError) do
              Broadcaster.new(store, Limits.new(max_targets: 0))
            end
            expect_raises(ValidationError) do
              Broadcaster.new(store, Limits.new(max_body_bytes: 0))
            end

            store.broadcast_count.should eq(1)
            store.delivery_count("bcast:boundary").should eq(2)
            store.delivery_count.should eq(2)
            calls.should eq(2)
          ensure
            store.close
            FileUtils.rm_rf(path.parent)
          end
        end

        it "E2 无自动重试：部分失败后仅重读/重启不产生新回调或新广播行" do
          store, path = NoticeBroadcastSpecHelper.store("no-auto-retry")
          begin
            calls = 0
            broadcaster = Broadcaster.new(store)
            receipt = broadcaster.emit(
              body: "no retry", targets: ["a", "b"], broadcast_id: "bcast:no-auto-retry",
              now: NoticeBroadcastSpecHelper.now
            ) do |delivery|
              calls += 1
              delivery.agent_id == "a" ? AdmissionOutcome.accepted : AdmissionOutcome.rejected
            end
            receipt.accepted.should eq(1)
            receipt.rejected.size.should eq(1)
            calls.should eq(2)
            store.close

            reopened = ::Sebas::Platform::Store::Store.new(path)
            begin
              reopened.broadcast_count.should eq(1)
              reopened.delivery_count("bcast:no-auto-retry").should eq(2)
              reopened.delivery("bcast:no-auto-retry", "a").status.should eq("accepted")
              reopened.delivery("bcast:no-auto-retry", "b").status.should eq("rejected")
              calls.should eq(2)
            ensure
              reopened.close
            end
          ensure
            FileUtils.rm_rf(path.parent)
          end
        end

        it "admission 回调简写（Bool/Symbol）与类入口均规范化，skipped 原因闭集" do
          store, path = NoticeBroadcastSpecHelper.store("callback-shorthand")
          begin
            request = Broadcast.new(
              "bcast:short", "operator", "info", nil, "short body", "operator",
              NoticeBroadcastSpecHelper.now.to_rfc3339, ["b", "a", "c"]
            )
            receipt = Broadcaster.emit(store, request) do |delivery|
              delivery.agent_id == "b" ? false : (delivery.agent_id == "a" ? true : :unknown_agent)
            end
            receipt.total.should eq(3)
            receipt.accepted.should eq(1)
            receipt.rejected.should eq([AgentReason.new("b", "admission_rejected")])
            receipt.skipped.should eq([AgentReason.new("c", "unknown_agent")])
            receipt.consistent?.should be_true
            store.delivery("bcast:short", "a").status.should eq("accepted")
            store.delivery("bcast:short", "a").reason.should be_nil
            store.delivery("bcast:short", "b").reason.should eq("admission_rejected")
            store.delivery("bcast:short", "c").reason.should eq("unknown_agent")

            request2 = Broadcast.new(
              "bcast:short-2", "operator", "info", nil, "short body 2", "operator",
              NoticeBroadcastSpecHelper.now.to_rfc3339, ["a"]
            )
            cb = ->(_delivery : BroadcastDelivery) { "accepted" }
            receipt2 = Broadcaster.new(store).emit(request2, cb)
            receipt2.accepted.should eq(1)
            store.delivery("bcast:short-2", "a").status.should eq("accepted")

            receipt3 = Broadcaster.new(store).emit(
              body: "keyword admit", targets: ["a"], broadcast_id: "bcast:short-3",
              admit: ->(_delivery : BroadcastDelivery) { true }
            )
            receipt3.accepted.should eq(1)
            store.delivery("bcast:short-3", "a").status.should eq("accepted")
          ensure
            store.close
            FileUtils.rm_rf(path.parent)
          end
        end
      end
    end
  end
end
