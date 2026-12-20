require "json"
require "../platform/store/store"

# recoveries 只读投影（M10-WP2 #830，unattended-recovery.md §10「只读面提供
# recoveries.list / recoveries.get」）：runs_view.cr 同款双入口视图——IPC/HTTP
# server 挂同一实例。展示原目标、最近 Attempt、checkpoint、稳定错误码、次数、
# 下次时间与状态；不携带任何写动作（写面 resume/retry/skip/cancel 归 WP4）。
#
# 脱敏契约（卡面验收「列表与详情不泄露参数正文或凭据」）：字段白名单由
# recovery_json 硬编码收口——payload 本身按写入口安全构造（见
# RunRecoveryPayload），投影再收一道：任何字段进 JSON 前必经本文件白名单，
# 新增字段必须同时更新泄露 spec 的闭集断言。
module Sebas
  module Orchestration
    class RecoveriesView
      # list 的合法 state 取值：active=四个持久恢复态（缺省，运维待办视角）；
      # all=含用户终态（skipped/superseded）的审计视角。
      STATES        = %w[active all]
      DEFAULT_STATE = "active"

      def self.valid_state?(state : String) : Bool
        STATES.includes?(state)
      end

      def initialize(@store : ::Sebas::Platform::Store::Store)
      end

      # recoveries.list：按 state 过滤，created_at 降序（仓储排序同源）。
      # 非法 state raise（runs_view 同口径）；传输层先行 valid_state? 校验。
      def list(state : String = DEFAULT_STATE) : Array(JSON::Any)
        unless self.class.valid_state?(state)
          raise ArgumentError.new("invalid state: #{state} (allowed: #{STATES.join("/")})")
        end
        @store.run_recoveries(state == "active").map { |row| recovery_json(row) }
      end

      # recoveries.get：单条投影 + Attempt 谱系明细（run_id + 终态，审计口径）。
      def get(id : String) : Hash(String, JSON::Any)?
        row = @store.run_recovery(id)
        return unless row
        json = recovery_json(row).as_h
        detail = @store.attempt_runs(row.payload.original_run_id).map do |run|
          JSON::Any.new({
            "run_id" => JSON::Any.new(run.id),
            "status" => JSON::Any.new(run.status),
          } of String => JSON::Any)
        end
        json["attempts_detail"] = JSON::Any.new(detail)
        json
      end

      # 字段白名单：投影闭集。出现任何非白名单键 = 计划错误（泄露 spec 以
      # 断言收口）。attempt 信息由 tasks 谱系现算（run id `:replay:<n>`
      # 链，attempt_runs 同源），不信任 payload 快照计数。
      # next_action（M10-WP4 #832，§10「下一动作」）：按状态派生的适用操作
      # 闭集——needs_attention→resume/retry/skip/cancel；waiting_user→resume
      # （补凭据后）/cancel；retry_wait→（自动派发中）skip/cancel；
      # reconciling→resume/skip/cancel；claimed→无（Attempt 在途）。
      private def recovery_json(row : ::Sebas::Platform::Store::RunRecoveryRow) : JSON::Any
        payload = row.payload
        attempts = @store.attempt_runs(payload.original_run_id)
        last = attempts.last?
        next_action = case row.state
                      when "needs_attention" then "resume/retry/skip/cancel"
                      when "waiting_user"    then "resume/cancel"
                      when "reconciling"     then "resume/skip/cancel"
                      when "retry_wait"      then "skip/cancel"
                      else                        ""
                      end
        fields = {
          "id"                  => JSON::Any.new(row.id),
          "original_run_id"     => JSON::Any.new(payload.original_run_id),
          "action_id"           => JSON::Any.new(payload.action_id),
          "tool"                => JSON::Any.new(payload.tool),
          "status"              => JSON::Any.new(row.state),
          "error_code"          => JSON::Any.new(payload.error_code),
          "error_category"      => JSON::Any.new(payload.error_category),
          "replay"              => JSON::Any.new(payload.replay),
          "idempotent"          => JSON::Any.new(payload.idempotent?),
          "checkpoint"          => JSON::Any.new(payload.checkpoint),
          "attempts"            => JSON::Any.new(attempts.size.to_i64),
          "last_attempt_id"     => last ? JSON::Any.new(last.as(::Sebas::Platform::Store::RunRow).id) : JSON::Any.new(nil),
          "last_attempt_status" => last ? JSON::Any.new(last.as(::Sebas::Platform::Store::RunRow).status) : JSON::Any.new(nil),
          "next_wake_at"        => JSON::Any.new(row.due_at),
          "deadline_at"         => JSON::Any.new(payload.deadline_at),
          "failed_at"           => JSON::Any.new(payload.failed_at),
          "created_at"          => JSON::Any.new(row.created_at),
          "claimed_by"          => JSON::Any.new(row.claimed_by),
          "claim_expires_at"    => JSON::Any.new(row.claim_expires_at),
          "next_action"         => JSON::Any.new(next_action),
        } of String => JSON::Any
        JSON::Any.new(fields)
      end
    end
  end
end
