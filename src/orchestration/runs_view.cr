require "json"
require "../platform/store/store"
require "./ledger"
require "./engine"
require "./fork/join_writer"
require "../log"

# runs 查询视图（M2-WP6，design.md §9.2 编排域）：runs.list / runs.get（事件序回放审计）。
# 双入口共用（IPC/HTTP server 挂同一视图）。
#
# 关联投影（运行记录 → 归属会话 / 触发事件 / fork 谱系）：关联数据本就落在库里，
# 本视图只负责读出，不写任何状态。
#   - session：tasks.payload 的 `session` 键——engine.start / engine.replay 落库的
#     run 归属会话（cron 为 `agent:<agent>:engine:orchestration`，webhook 为
#     `agent:<agent>:hooks:webhook:<name>`）。旧 run 或 run_sync 测试路径的 payload
#     没有该键 → 显式 null（契约「没有」与「未暴露」不混同）。
#   - workflow / trigger_event_id：run_id 形状 run:<workflow>:<trigger_event_id>，
#     重放 run 尾缀 :replay:<n> 经 Engine.trigger_scope_for 剥离（同一解析单点）。
#   - forks：expectations.parent_task_id = run_id（engine 的 fork 动作把 run_id
#     当父任务传入），成员会话键经 Fork.member_session_key 派生（与 JoinWriter 同点）。
module Sebas
  module Orchestration
    class RunsView
      Log = Sebas::Log.for("orchestration.runs")

      # run_id 形状：run:<workflow>:<trigger event id>；workflow 段不含冒号
      # （与 RunReplayWriter / resume_interrupted 的 split 口径一致）。
      RUN_ID_PATTERN = /^run:([^:]+):(.+)$/

      def initialize(@store : ::Sebas::Platform::Store::Store, @ledger : Ledger)
      end

      # runs.list 的合法 state 取值（M9.2-WP4 #711，契约 §3.8）
      STATES        = %w[unfinished terminal all]
      DEFAULT_STATE = "unfinished"

      def self.valid_state?(state : String) : Bool
        STATES.includes?(state)
      end

      # runs.list：按 state 过滤（默认 unfinished，向后兼容旧调用）
      #   unfinished：workflow_run intents（id + 状态），旧口径
      #   terminal  ：kind='run' 且终态（done/failed/stopped/cancelled/interrupted）
      #   all       ：两段并集（run 行任意状态），按 updated_at 倒序
      # 三态条目都另带 workflow / trigger_event_id / session；fork 明细只在
      # runs.get（列表不逐行展开成员）。
      def list(state : String = DEFAULT_STATE) : Array(JSON::Any)
        case state
        when "unfinished"
          # 口径仍以 intents 为准；session 从同名 run task 的 payload 补读——
          # 尚未落 task 的纯 intent run 只有 id/status，其余字段显式 null。
          @store.unfinished_intents.select { |i| i.kind == "workflow_run" }.map do |intent|
            fields = {
              "run_id" => JSON::Any.new(intent.id),
              "status" => JSON::Any.new(intent.status),
            } of String => JSON::Any
            with_identity(fields, intent.id, payload_hash(@store.task_payload(intent.id)))
          end
        when "terminal"
          @store.runs_with_payload(::Sebas::Platform::Store::TERMINAL_RUN_STATUSES).map { |row| run_row_json(row) }
        when "all"
          @store.runs_with_payload(nil).map { |row| run_row_json(row) }
        else
          raise ArgumentError.new("invalid state: #{state} (allowed: #{STATES.join("/")})")
        end
      end

      private def run_row_json(row : ::Sebas::Platform::Store::RunRowWithPayload) : JSON::Any
        fields = {
          "run_id"     => JSON::Any.new(row.id),
          "status"     => JSON::Any.new(row.status),
          "updated_at" => JSON::Any.new(row.updated_at),
        } of String => JSON::Any
        with_identity(fields, row.id, payload_hash(row.payload))
      end

      # runs.get：run 概要 + 关联投影（session / 触发事件 / fork 谱系）+ ledger
      # 事件序回放（审计口径：按 id 单调重排展示）
      def get(run_id : String) : Hash(String, JSON::Any)?
        intent = @store.intents_with_prefix(run_id).find { |i| i.id == run_id }
        task_status = @store.task_status?(run_id) # run task 可能不存在（intent-only）
        return if intent.nil? && task_status.nil?

        data = payload_hash(@store.task_payload(run_id))
        events = @ledger.replay(run_id).map do |row|
          JSON::Any.new({
            "ts" => row.ts, "kind" => row.kind,
            "payload" => row.payload.empty? ? JSON::Any.new("") : begin
              JSON.parse(row.payload)
            rescue ::Exception
              JSON::Any.new(row.payload)
            end,
          }.to_json)
        end
        replay_of = data["replay_of"]?.try(&.as_s?)
        attempt = data["attempt"]?.try(&.as_i64?)
        fields = {
          "run_id"      => JSON::Any.new(run_id),
          "intent"      => JSON::Any.new(intent ? intent.status : "unknown"),
          "task_status" => JSON::Any.new(task_status || "unknown"),
          # 重放谱系（engine.replay 写 payload.replay_of / attempt；tasks.parent_id
          # 同源）。非重放 run 显式 null。
          "replay_of"   => replay_of ? JSON::Any.new(replay_of) : JSON::Any.new(nil),
          "attempt"     => attempt ? JSON::Any.new(attempt) : JSON::Any.new(nil),
          "forks"       => JSON::Any.new(forks_json(run_id)),
          "events"      => JSON::Any.new(events),
          "event_count" => JSON::Any.new(events.size.to_i64),
        } of String => JSON::Any
        with_identity(fields, run_id, data).as_h
      end

      # 关联字段合并：workflow / trigger_event_id 从 run_id 解析（非 run: 形状的
      # 历史任务 id 显式 null），session 取 payload 的 session 键。
      private def with_identity(fields : Hash(String, JSON::Any), run_id : String,
                                data : Hash(String, JSON::Any)) : JSON::Any
        workflow, scope = split_run_id(run_id)
        session = data["session"]?.try(&.as_s?)
        fields["workflow"] = workflow ? JSON::Any.new(workflow) : JSON::Any.new(nil)
        fields["trigger_event_id"] = scope ? JSON::Any.new(scope) : JSON::Any.new(nil)
        fields["session"] = session ? JSON::Any.new(session) : JSON::Any.new(nil)
        JSON::Any.new(fields)
      end

      private def split_run_id(run_id : String) : Tuple(String?, String?)
        match = run_id.match(RUN_ID_PATTERN)
        return {nil, nil} unless match
        {match[1], Engine.trigger_scope_for(run_id)}
      end

      # tasks.payload 解析：NULL / 非 JSON / 非对象一律按「未记录」处理（空 Hash），
      # 不把历史脏数据放大成 runs 视图 500。
      private def payload_hash(payload : String?) : Hash(String, JSON::Any)
        raw = payload
        return {} of String => JSON::Any unless raw
        JSON.parse(raw).as_h? || {} of String => JSON::Any
      rescue ::Exception
        {} of String => JSON::Any
      end

      # 本次 run 派生的 fork 谱系：expectations 行（parent_task_id = run_id）+
      # 逐成员任务状态与会话键。成员结论正文不搬运（经 sessions.read 读会话）。
      private def forks_json(run_id : String) : Array(JSON::Any)
        @store.expectations_by_parent_task(run_id).map do |row|
          members = member_ids(row).map do |task_id|
            status = @store.task_status?(task_id)
            JSON::Any.new({
              "task_id"     => JSON::Any.new(task_id),
              "status"      => status ? JSON::Any.new(status) : JSON::Any.new(nil),
              "session_key" => JSON::Any.new(Fork.member_session_key(row.parent_session, row.fork_id, task_id)),
            } of String => JSON::Any)
          end
          JSON::Any.new({
            "fork_id"        => JSON::Any.new(row.fork_id),
            "status"         => JSON::Any.new(row.status),
            "mode"           => JSON::Any.new(row.mode),
            "deadline"       => JSON::Any.new(row.deadline),
            "settled_count"  => JSON::Any.new(row.settled_count.to_i64),
            "result"         => row.result ? JSON::Any.new(row.result) : JSON::Any.new(nil),
            "parent_session" => JSON::Any.new(row.parent_session),
            "members"        => JSON::Any.new(members),
          } of String => JSON::Any)
        end
      end

      private def member_ids(row : ::Sebas::Orchestration::Fork::ExpectationRow) : Array(String)
        Array(String).from_json(row.members)
      rescue ::Exception
        [] of String
      end
    end
  end
end
