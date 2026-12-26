# frozen_string_literal: true

require "json"
require "digest/sha256"
require "./contract"
require "./turn_runtime"
require "./turn_audit_verify"
require "../../providers/providers"
require "../../platform/store/store"

# 规范化上下文审计与重放（M12.7-WP4 #1157，契约 §8 / §11 E11）：
# - 按 (session_key, turn_id, round) 落快照：消息引用+内容 hash、摘要 hash、
#   插件版本快照、token 估算、builder/fallback 元数据；审计视图（audit_json）
#   不含消息正文/摘要正文/凭据，快照正文仅在 snapshot_json 供重放；
# - 重放只读持久快照，不调用 ContextBuilder/检索/插件；校验 snapshot_hash、
#   provider 消息 hash 与 audit_json 一致性，不一致 fail-closed（source_mismatch）；
# - 记录幂等：同键同快照 hash 返回既有行，不同 hash 拒绝。
module Sebas
  module Context
    module TurnAudit
      extend self
      SNAPSHOT_VERSION     = 1
      TOPIC_SUMMARY_HEADER = "以下是本会话近期的话题摘要"

      def record(store : ::Sebas::Platform::Store::Store, runtime : TurnRuntime,
                 built : BuiltRound, turn_id : String? = nil) \
         : ::Sebas::Platform::Store::ContextTurnAuditRecord
          explicit = turn_id.try(&.strip)
          turn_key = explicit && !explicit.empty? ? explicit : (runtime.scope.turn_id || "").strip
          if turn_key.empty?
            raise ContractError.new(ERROR_INVALID_SCOPE, "turn_id required for context audit")
          end
          payload = build_snapshot(runtime, built, turn_key)
          snapshot_json = payload.to_json
          snapshot_hash = Digest::SHA256.hexdigest(snapshot_json)
          audit = audit_metadata(payload, snapshot_hash)
          audit_json = audit.to_json
          record = ::Sebas::Platform::Store::ContextTurnAuditRecord.new(
            session_key: runtime.scope.session_key,
            turn_id: turn_key,
            round: built.round,
            status: "ok",
            builder_id: runtime.snapshot.id,
            builder_version: runtime.snapshot.version,
            used_builder_id: built.used_builder,
            used_builder_version: built.used_version,
            fallback_used: built.fallback_used?,
            model_provider: runtime.model.provider,
            model: runtime.model.model,
            plugin_snapshot: payload["plugin_snapshot"].to_json,
            summary_hash: payload["summary_hash"].as_s?,
            summary_hashes: payload["summary_hashes"].to_json,
            message_refs: payload["message_refs"].to_json,
            snapshot_hash: snapshot_hash,
            snapshot_json: snapshot_json,
            token_estimate: payload["token_estimate"].as_i.to_i32,
            budget_tokens: payload["budget_tokens"].as_i.to_i32,
            audit_json: audit_json,
            created_at: "",
          )
          store.record_context_turn_audit(record)
      rescue ex : ::Sebas::Platform::Store::ContextAuditConflictError
        raise ContractError.new(ERROR_SOURCE_MISMATCH, ex.message || "context audit hash conflict")
        end

      def build_snapshot(runtime : TurnRuntime, built : BuiltRound,
                         turn_id : String) : Hash(String, JSON::Any)
        plugin_snapshot = plugin_snapshot_hash(runtime, built)
        message_refs = message_refs_for(built)
        summary_messages = built.context_messages.select { |message| summary_message?(message) }
        summary_entries = summary_hashes_for(built.context_messages)
        summary_hash = if summary_messages.empty?
                         nil
                       elsif summary_messages.size == 1
                         Digest::SHA256.hexdigest(summary_messages.first.content)
                       else
                         Digest::SHA256.hexdigest(summary_messages.map(&.content).join("\n"))
                       end
        messages = built.messages.map do |message|
          JSON::Any.new({"role"    => JSON::Any.new(message.role),
                         "content" => JSON::Any.new(message.content)} of String => JSON::Any)
        end
        provider_hashes = built.messages.map do |message|
          JSON::Any.new(Digest::SHA256.hexdigest(message.content))
        end
        context_messages = built.context_messages.map do |message|
          JSON::Any.new({
            "role"               => JSON::Any.new(message.role),
            "content"            => JSON::Any.new(message.content),
            "message_id"         => nullable(message.message_id),
            "source_message_ids" => JSON::Any.new(message.source_message_ids.map { |id| JSON::Any.new(id) }),
            "mandatory"          => JSON::Any.new(message.mandatory?),
            "segment"            => nullable(message.segment),
          } of String => JSON::Any)
        end
        token_estimate = TokenEstimate.clamp_int32(
          built.messages.sum { |message| TokenEstimate.estimate(message.content) })
        audit_base = {
          "event"                => JSON::Any.new("context_turn_audit"),
          "snapshot_version"     => JSON::Any.new(SNAPSHOT_VERSION.to_i64),
          "session_key"          => JSON::Any.new(runtime.scope.session_key),
          "agent_id"             => JSON::Any.new(runtime.scope.agent_id),
          "account_id"           => nullable(runtime.scope.account_id),
          "turn_id"              => JSON::Any.new(turn_id),
          "round"                => JSON::Any.new(built.round.to_i64),
          "status"               => JSON::Any.new("ok"),
          "builder_id"           => JSON::Any.new(runtime.snapshot.id),
          "builder_version"      => nullable(runtime.snapshot.version),
          "used_builder_id"      => JSON::Any.new(built.used_builder),
          "used_builder_version" => nullable(built.used_version),
          "fallback_used"        => JSON::Any.new(built.fallback_used?),
          "error_code"           => nullable(built.error_code),
          "plugin_snapshot"      => JSON::Any.new(plugin_snapshot),
          "model"                => JSON::Any.new({
            "provider" => nullable(runtime.model.provider),
            "model"    => JSON::Any.new(runtime.model.model),
          } of String => JSON::Any),
          "history_window"     => JSON::Any.new(runtime.history_window.to_i64),
          "mandatory_segments" => JSON::Any.new(runtime.mandatory_segments.map do |segment|
            JSON::Any.new({
              "kind"         => JSON::Any.new(segment.kind),
              "message_id"   => nullable(segment.message_id),
              "content_hash" => JSON::Any.new(Digest::SHA256.hexdigest(segment.content)),
            } of String => JSON::Any)
          end),
          "summary_hash"            => nullable(summary_hash),
          "summary_hashes"          => JSON::Any.new(summary_entries),
          "message_refs"            => JSON::Any.new(message_refs),
          "provider_message_hashes" => JSON::Any.new(provider_hashes),
          "token_estimate"          => JSON::Any.new(token_estimate.to_i64),
          "budget_tokens"           => JSON::Any.new(runtime.settings.budget_tokens.to_i64),
          "context_audit"           => JSON.parse(built.audit.to_json),
        } of String => JSON::Any
        {
          "snapshot_version"        => JSON::Any.new(SNAPSHOT_VERSION.to_i64),
          "session_key"             => JSON::Any.new(runtime.scope.session_key),
          "turn_id"                 => JSON::Any.new(turn_id),
          "round"                   => JSON::Any.new(built.round.to_i64),
          "plugin_snapshot"         => JSON::Any.new(plugin_snapshot),
          "summary_hash"            => nullable(summary_hash),
          "summary_hashes"          => JSON::Any.new(summary_entries),
          "message_refs"            => JSON::Any.new(message_refs),
          "provider_message_hashes" => JSON::Any.new(provider_hashes),
          "messages"                => JSON::Any.new(messages),
          "context_messages"        => JSON::Any.new(context_messages),
          "token_estimate"          => JSON::Any.new(token_estimate.to_i64),
          "budget_tokens"           => JSON::Any.new(runtime.settings.budget_tokens.to_i64),
          "audit"                   => JSON::Any.new(audit_base),
        } of String => JSON::Any
      end

      def verify!(record : ::Sebas::Platform::Store::ContextTurnAuditRecord) \
         : Hash(String, JSON::Any)
          computed = Digest::SHA256.hexdigest(record.snapshot_json)
          unless computed == record.snapshot_hash
            raise ContractError.new(ERROR_SOURCE_MISMATCH,
              "context audit snapshot hash mismatch (stored=#{record.snapshot_hash} computed=#{computed})")
          end
          payload = JSON.parse(record.snapshot_json).as_h? || TurnAuditVerification.mismatch!("snapshot is not an object")
          unless payload["session_key"]?.try(&.as_s?) == record.session_key &&
                 payload["turn_id"]?.try(&.as_s?) == record.turn_id &&
                 payload["round"]?.try(&.as_i64?) == record.round.to_i64
            TurnAuditVerification.mismatch!("snapshot identity does not match audit row")
          end
          TurnAuditVerification.verify_messages!(payload)
          TurnAuditVerification.verify_context_messages!(payload)
          TurnAuditVerification.verify_audit!(payload, record)
          payload
        end

      def replay_round(store : ::Sebas::Platform::Store::Store, session_key : String,
                       turn_id : String, round : Int32) : BuiltRound
        record = store.context_turn_audit(session_key, turn_id, round)
        unless record
          raise ContractError.new(ERROR_CONTRACT_UNAVAILABLE,
            "context audit snapshot not found (session=#{session_key} turn=#{turn_id} round=#{round})")
        end
        replay_record(record)
      end

      def replay_messages(store : ::Sebas::Platform::Store::Store, session_key : String,
                          turn_id : String, round : Int32) : Array(Providers::Message)
        replay_round(store, session_key, turn_id, round).messages
      end

      def replay_turn(store : ::Sebas::Platform::Store::Store, session_key : String,
                      turn_id : String) : Array(BuiltRound)
        store.context_turn_audits(session_key, turn_id).map { |record| replay_record(record) }
      end

      def replay_record(record : ::Sebas::Platform::Store::ContextTurnAuditRecord) : BuiltRound
        payload = verify!(record)
        unless record.status == "ok"
          code = record.audit_parsed["error_code"]?.try(&.as_s?) || ERROR_CONTRACT_UNAVAILABLE
          snapshot = BuilderSnapshot.unavailable(record.builder_id)
          return BuiltRound.failure(record.round, code, record.audit_parsed.as_h, snapshot)
        end
        messages = payload["messages"].as_a.map do |message|
          table = message.as_h
          Providers::Message.new(table["role"].as_s, table["content"].as_s)
        end
        audit_hash = record.audit_parsed.as_h
        context_messages = TurnAuditVerification.reconstruct_context_messages(payload)
        BuiltRound.new(messages, nil, nil, audit_hash, record.round, nil,
          record.builder_id, record.builder_version, record.used_builder_id,
          record.used_builder_version, record.fallback_used, true, context_messages)
      end

      private def audit_metadata(payload : Hash(String, JSON::Any),
                                 snapshot_hash : String) : Hash(String, JSON::Any)
        base = payload["audit"].as_h
        base["snapshot_hash"] = JSON::Any.new(snapshot_hash)
        base
      end

      private def plugin_snapshot_hash(runtime : TurnRuntime, built : BuiltRound) \
         : Hash(String, JSON::Any)
          {
            "builder" => JSON::Any.new({
              "id"        => JSON::Any.new(runtime.snapshot.id),
              "version"   => nullable(runtime.snapshot.version),
              "plugin_id" => nullable(runtime.snapshot.plugin_id),
              "builtin"   => JSON::Any.new(runtime.snapshot.builtin?),
            } of String => JSON::Any),
            "used_builder" => JSON::Any.new({
              "id"      => JSON::Any.new(built.used_builder),
              "version" => nullable(built.used_version),
            } of String => JSON::Any),
            "compactor"     => JSON::Any.new(runtime.settings.compactor),
            "on_error"      => JSON::Any.new(runtime.settings.on_error),
            "budget_tokens" => JSON::Any.new(runtime.settings.budget_tokens.to_i64),
          } of String => JSON::Any
        end

      private def message_refs_for(built : BuiltRound) : Array(JSON::Any)
        source = built.context_messages
        if source.empty?
          return built.messages.map_with_index do |message, index|
            JSON::Any.new({
              "index"              => JSON::Any.new(index.to_i64),
              "role"               => JSON::Any.new(message.role),
              "message_id"         => JSON::Any.new(nil),
              "segment"            => JSON::Any.new(nil),
              "mandatory"          => JSON::Any.new(false),
              "source_message_ids" => JSON::Any.new([] of JSON::Any),
              "content_hash"       => JSON::Any.new(Digest::SHA256.hexdigest(message.content)),
              "content_bytes"      => JSON::Any.new(message.content.bytesize.to_i64),
            } of String => JSON::Any)
          end
        end
        source.map_with_index do |message, index|
          JSON::Any.new({
            "index"              => JSON::Any.new(index.to_i64),
            "role"               => JSON::Any.new(message.role),
            "message_id"         => nullable(message.message_id),
            "segment"            => nullable(message.segment),
            "mandatory"          => JSON::Any.new(message.mandatory?),
            "source_message_ids" => JSON::Any.new(message.source_message_ids.map { |id| JSON::Any.new(id) }),
            "content_hash"       => JSON::Any.new(Digest::SHA256.hexdigest(message.content)),
            "content_bytes"      => JSON::Any.new(message.content.bytesize.to_i64),
          } of String => JSON::Any)
        end
      end

      private def summary_hashes_for(messages : Array(ContextMessage)) : Array(JSON::Any)
        entries = [] of JSON::Any
        messages.each_with_index do |message, index|
          if summary_message?(message)
            entries << JSON::Any.new({
              "index"        => JSON::Any.new(index.to_i64),
              "message_id"   => nullable(message.message_id),
              "content_hash" => JSON::Any.new(Digest::SHA256.hexdigest(message.content)),
            } of String => JSON::Any)
          end
        end
        entries
      end

      private def summary_message?(message : ContextMessage) : Bool
        id = message.message_id
        return true if id && id.downcase.includes?("summary")
        message.content.starts_with?(TOPIC_SUMMARY_HEADER)
      end

      private def nullable(value : String?) : JSON::Any
        value ? JSON::Any.new(value) : JSON::Any.new(nil)
      end
    end

    # 规范化上下文重放入口（不重跑 builder/检索/插件）。
    module Replay
      extend self

      def round(store : ::Sebas::Platform::Store::Store, session_key : String,
                turn_id : String, round : Int32) : BuiltRound
        TurnAudit.replay_round(store, session_key, turn_id, round)
      end

      def messages(store : ::Sebas::Platform::Store::Store, session_key : String,
                   turn_id : String, round : Int32) : Array(Providers::Message)
        TurnAudit.replay_messages(store, session_key, turn_id, round)
      end

      def turn(store : ::Sebas::Platform::Store::Store, session_key : String,
               turn_id : String) : Array(BuiltRound)
        TurnAudit.replay_turn(store, session_key, turn_id)
      end

      def replay_round(store : ::Sebas::Platform::Store::Store, session_key : String,
                       turn_id : String, round : Int32) : BuiltRound
        TurnAudit.replay_round(store, session_key, turn_id, round)
      end

      def replay_messages(store : ::Sebas::Platform::Store::Store, session_key : String,
                          turn_id : String, round : Int32) : Array(Providers::Message)
        TurnAudit.replay_messages(store, session_key, turn_id, round)
      end

      def replay_turn(store : ::Sebas::Platform::Store::Store, session_key : String,
                      turn_id : String) : Array(BuiltRound)
        TurnAudit.replay_turn(store, session_key, turn_id)
      end
    end
  end
end
