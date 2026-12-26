# frozen_string_literal: true

require "json"
require "digest/sha256"
require "./contract"

module Sebas
  module Context
    module TurnAuditVerification
      extend self

      def mismatch!(message : String) : NoReturn
        raise ContractError.new(ERROR_SOURCE_MISMATCH,
          "context audit snapshot integrity failure: #{message}")
      end

      def verify_messages!(payload : Hash(String, JSON::Any)) : Nil
        messages = payload["messages"]?.try(&.as_a?) || mismatch!("messages missing")
        hashes = payload["provider_message_hashes"]?.try(&.as_a?) || mismatch!("message hashes missing")
        mismatch!("message hash count mismatch") unless messages.size == hashes.size
        messages.each_with_index do |message, index|
          table = message.as_h? || mismatch!("message is not an object")
          content = table["content"]?.try(&.as_s?) || mismatch!("message content missing")
          expected = hashes[index].as_s?
          unless expected == Digest::SHA256.hexdigest(content)
            mismatch!("provider message hash mismatch at #{index}")
          end
        end
      end

      def verify_context_messages!(payload : Hash(String, JSON::Any)) : Nil
        context_messages = payload["context_messages"]?.try(&.as_a?)
        return if context_messages.nil? || context_messages.empty?
        refs = payload["message_refs"]?.try(&.as_a?) || mismatch!("message refs missing")
        mismatch!("context message ref count mismatch") unless context_messages.size == refs.size
        context_messages.each_with_index do |message, index|
          table = message.as_h? || mismatch!("context message is not an object")
          content = table["content"]?.try(&.as_s?) || mismatch!("context message content missing")
          ref = refs[index].as_h? || mismatch!("context message ref is not an object")
          unless ref["content_hash"]?.try(&.as_s?) == Digest::SHA256.hexdigest(content) &&
                 ref["role"]?.try(&.as_s?) == table["role"]?.try(&.as_s?) &&
                 ref["content_bytes"]?.try(&.as_i64?) == content.bytesize.to_i64
            mismatch!("context message ref mismatch at #{index}")
          end
        end
      end

      def reconstruct_context_messages(payload : Hash(String, JSON::Any)) : Array(ContextMessage)
        raw = payload["context_messages"]?.try(&.as_a?) || return [] of ContextMessage
        raw.map do |message|
          table = message.as_h? || mismatch!("context message is not an object")
          source_ids = table["source_message_ids"]?.try(&.as_a?) || [] of JSON::Any
          ContextMessage.new(
            table["role"].as_s,
            table["content"].as_s,
            table["message_id"]?.try(&.as_s?),
            source_ids.map(&.as_s),
            table["mandatory"]?.try(&.as_bool?) || false,
            table["segment"]?.try(&.as_s?))
        end
      end

      def verify_audit!(payload : Hash(String, JSON::Any),
                        record : ::Sebas::Platform::Store::ContextTurnAuditRecord) : Nil
        audit_base = payload["audit"]?.try(&.as_h?) || mismatch!("audit metadata missing")
        stored = JSON.parse(record.audit_json).as_h? || mismatch!("stored audit metadata invalid")
        unless stored["snapshot_hash"]?.try(&.as_s?) == record.snapshot_hash
          mismatch!("audit snapshot hash mismatch")
        end
        mismatch!("audit metadata has unexpected keys") unless stored.size == audit_base.size + 1
        audit_base.each do |key, value|
          unless stored[key]? == value
            mismatch!("audit metadata mismatch at #{key}")
          end
        end
        verify_record_fields!(payload, record, audit_base)
      end

      # ameba:disable Metrics/CyclomaticComplexity — 快照/审计行/元数据逐项一致性 fail-closed
      def verify_record_fields!(payload : Hash(String, JSON::Any),
                                record : ::Sebas::Platform::Store::ContextTurnAuditRecord,
                                audit_base : Hash(String, JSON::Any)) : Nil
        unless payload["summary_hash"]? == audit_base["summary_hash"]? &&
               payload["plugin_snapshot"]? == audit_base["plugin_snapshot"]? &&
               payload["token_estimate"]? == audit_base["token_estimate"]? &&
               payload["budget_tokens"]? == audit_base["budget_tokens"]? &&
               payload["message_refs"]? == audit_base["message_refs"]? &&
               payload["summary_hashes"]? == audit_base["summary_hashes"]?
          mismatch!("snapshot metadata inconsistency")
        end
        unless record.summary_hash == payload["summary_hash"]?.try(&.as_s?) &&
               record.token_estimate.to_i64 == payload["token_estimate"]?.try(&.as_i64?) &&
               record.budget_tokens.to_i64 == payload["budget_tokens"]?.try(&.as_i64?) &&
               storage_json_equal?(record.plugin_snapshot, payload["plugin_snapshot"]?) &&
               storage_json_equal?(record.message_refs, payload["message_refs"]?) &&
               storage_json_equal?(record.summary_hashes, payload["summary_hashes"]?)
          mismatch!("audit row metadata mismatch")
        end
        model_meta = audit_base["model"]?.try(&.as_h?)
        model_provider = model_meta ? model_meta["provider"]?.try(&.as_s?) : nil
        unless record.builder_id == audit_base["builder_id"]?.try(&.as_s?) &&
               record.used_builder_id == audit_base["used_builder_id"]?.try(&.as_s?) &&
               record.fallback_used == (audit_base["fallback_used"]?.try(&.as_bool?) || false) &&
               record.model_provider == model_provider
          mismatch!("audit row identity mismatch")
        end
      end

      def storage_json_equal?(stored : String, expected : JSON::Any?) : Bool
        return false unless expected
        JSON.parse(stored) == expected
      rescue ::JSON::ParseException
        false
      end
    end
  end
end
