# frozen_string_literal: true

require "json"

# 归档会话段视图与 v2 信封解析（M12.10-WP2 #1169，契约 session-segment-view.md §5）。
#
# 归档格式：
# - v1：顶层 JSON 数组（旧裸数组，每项 {created_at, role, content[, source]}），无段行；
# - v2：顶层对象 {schema_version: 2, session_key, transcripts, segments}（GC 导出）。
#
# `SessionArchive.replay` 保持既有返回形状（entries 的 JSON 文本数组，v1/v2 兼容）；
# `SessionArchive.read_archive` 提供段视图：段摘要 + 按 [first_transcript_id,
# last_transcript_id] 定位的段范围原文；v1 / 空 segments 显式标记无段信息。
module Sebas
  module Admin
    module IPC
      class ArchiveUnavailable < ::Exception
      end

      record ArchiveSegment,
        segment_id : String,
        seq : Int32,
        status : String,
        first_transcript_id : Int64,
        last_transcript_id : Int64,
        summary_text : String?,
        summary_tokens : Int32?,
        topic_title : String?,
        has_open_items : Bool,
        model : String?,
        created_at : String,
        sealed_at : String? do
        def sealed? : Bool
          status == "sealed"
        end

        def open? : Bool
          status == "open"
        end

        def covers?(id : Int64) : Bool
          return false if id < first_transcript_id
          sealed? ? id <= last_transcript_id : true
        end

        def to_h : Hash(String, JSON::Any)
          summary = summary_text
          tokens = summary_tokens
          title = topic_title
          model_name = model
          sealed = sealed_at
          {
            "segment_id"          => JSON::Any.new(segment_id),
            "seq"                 => JSON::Any.new(seq.to_i64),
            "status"              => JSON::Any.new(status),
            "first_transcript_id" => JSON::Any.new(first_transcript_id),
            "last_transcript_id"  => JSON::Any.new(last_transcript_id),
            "summary_text"        => summary ? JSON::Any.new(summary) : JSON::Any.new(nil),
            "summary_tokens"      => tokens ? JSON::Any.new(tokens.to_i64) : JSON::Any.new(nil),
            "topic_title"         => title ? JSON::Any.new(title) : JSON::Any.new(nil),
            "has_open_items"      => JSON::Any.new(has_open_items),
            "model"               => model_name ? JSON::Any.new(model_name) : JSON::Any.new(nil),
            "created_at"          => JSON::Any.new(created_at),
            "sealed_at"           => sealed ? JSON::Any.new(sealed) : JSON::Any.new(nil),
          }
        end
      end

      record ArchiveTranscript, id : Int64?, entry : ::JSON::Any

      class ArchiveSegmentView
        getter segment : ArchiveSegment
        getter entries : Array(::JSON::Any)

        def initialize(@segment : ArchiveSegment, @entries : Array(::JSON::Any))
        end

        def seq : Int32
          @segment.seq
        end

        def summary_text : String?
          @segment.summary_text
        end

        def status : String
          @segment.status
        end

        def first_transcript_id : Int64
          @segment.first_transcript_id
        end

        def last_transcript_id : Int64
          @segment.last_transcript_id
        end

        def to_h : Hash(String, JSON::Any)
          hash = @segment.to_h
          hash["entries"] = JSON::Any.new(@entries.map { |entry| ::JSON.parse(entry.as_s) })
          hash
        end

        def to_json : String
          JSON::Any.new(to_h).to_json
        end
      end

      # 归档文档视图：v1 与 v2 统一承载 entries；v2 另带 segments 与段范围原文定位。
      class ArchiveDocument
        getter schema_version : Int32
        getter session_key : String?
        getter entries : Array(::JSON::Any)
        getter segments : Array(ArchiveSegment)
        getter transcripts : Array(ArchiveTranscript)

        def initialize(@schema_version : Int32, @session_key : String?,
                       @transcripts : Array(ArchiveTranscript), @segments : Array(ArchiveSegment))
          @entries = @transcripts.map(&.entry)
        end

        def legacy? : Bool
          @schema_version == 1
        end

        def v2? : Bool
          @schema_version == 2
        end

        def has_segment_info? : Bool
          !@segments.empty?
        end

        def no_segment_info? : Bool
          @segments.empty?
        end

        def segment_view? : Bool
          v2? && !@segments.empty?
        end

        def open_segment : ArchiveSegment?
          @segments.find(&.open?)
        end

        def sealed_segments : Array(ArchiveSegment)
          @segments.select(&.sealed?)
        end

        # v2 段视图优先：按 seq 升序逐段取段范围原文（按 transcripts.id 精确定位），
        # 未落入任何段范围的条目仍按原顺序保留（不丢行）。
        def ordered_transcripts : Array(ArchiveTranscript)
          return @transcripts unless segment_view?
          ordered = [] of ArchiveTranscript
          used = Array(Bool).new(@transcripts.size, false)
          @segments.each do |segment|
            matched = [] of {Int64, Int32, ArchiveTranscript}
            @transcripts.each_with_index do |transcript, index|
              next if used[index]
              id = transcript.id
              next unless id && segment.covers?(id)
              matched << {id, index, transcript}
            end
            matched.sort_by! { |item| item[0] }
            matched.each do |item|
              used[item[1]] = true
              ordered << item[2]
            end
          end
          @transcripts.each_with_index do |transcript, index|
            ordered << transcript unless used[index]
          end
          ordered
        end

        def replay_entries : Array(::JSON::Any)
          ordered_transcripts.map(&.entry)
        end

        def entries_for_segment(segment : ArchiveSegment) : Array(::JSON::Any)
          matched = [] of {Int64, Int32, ::JSON::Any}
          @transcripts.each_with_index do |transcript, index|
            id = transcript.id
            next unless id && segment.covers?(id)
            matched << {id, index, transcript.entry}
          end
          matched.sort_by! { |item| {item[0], item[1]} }
          matched.map { |item| item[2] }
        end

        def entries_for_seq(seq : Int32) : Array(::JSON::Any)?
          segment = @segments.find { |item| item.seq == seq }
          return unless segment
          entries_for_segment(segment)
        end

        def segment_views : Array(ArchiveSegmentView)
          @segments.map { |segment| ArchiveSegmentView.new(segment, entries_for_segment(segment)) }
        end

        def segment_view_for(seq : Int32) : ArchiveSegmentView?
          segment = @segments.find { |item| item.seq == seq }
          return unless segment
          ArchiveSegmentView.new(segment, entries_for_segment(segment))
        end

        def to_h : Hash(String, JSON::Any)
          open = open_segment
          segments_json = segment_views.map { |view| JSON::Any.new(view.to_h) }
          entries_json = @entries.map { |entry| ::JSON.parse(entry.as_s) }
          {
            "schema_version"   => JSON::Any.new(@schema_version.to_i64),
            "session_key"      => @session_key ? JSON::Any.new(@session_key) : JSON::Any.new(nil),
            "legacy"           => JSON::Any.new(legacy?),
            "segment_view"     => JSON::Any.new(segment_view?),
            "has_segment_info" => JSON::Any.new(has_segment_info?),
            "no_segment_info"  => JSON::Any.new(no_segment_info?),
            "has_open_segment" => JSON::Any.new(!open.nil?),
            "open_segment"     => open ? JSON::Any.new(open.to_h) : JSON::Any.new(nil),
            "segments"         => JSON::Any.new(segments_json),
            "entries"          => JSON::Any.new(entries_json),
          }
        end

        def []?(key : String) : JSON::Any?
          to_h[key]?
        end

        def [](key : String) : JSON::Any
          to_h[key]
        end

        def to_json : String
          JSON::Any.new(to_h).to_json
        end
      end

      module ArchiveCodec
        REQUIRED_SEGMENT_KEYS = %w[segment_id seq status first_transcript_id last_transcript_id created_at]
        OPTIONAL_SEGMENT_KEYS = %w[summary_text summary_tokens topic_title has_open_items model sealed_at]
        SEGMENT_KEYS          = REQUIRED_SEGMENT_KEYS + OPTIONAL_SEGMENT_KEYS

        def self.missing_message(archived_path : String) : String
          "archive file missing or corrupted: #{archived_path}"
        end

        def self.parse(content : String, archived_path : String) : ArchiveDocument
          parsed = ::JSON.parse(content)
          if array = parsed.as_a?
            parse_v1(array, archived_path)
          elsif object = parsed.as_h?
            parse_v2(object, archived_path)
          else
            raise invalid(archived_path)
          end
        end

        private def self.parse_v1(array : Array(::JSON::Any), archived_path : String) : ArchiveDocument
          raw = parse_transcripts(array, archived_path)
          transcripts = raw.map_with_index do |pair, index|
            ArchiveTranscript.new(pair[0] || (index.to_i64 + 1), pair[1])
          end
          ArchiveDocument.new(1, nil, transcripts, [] of ArchiveSegment)
        end

        private def self.parse_v2(object : Hash(String, ::JSON::Any), archived_path : String) : ArchiveDocument
          schema = object["schema_version"]?.try(&.raw.as?(Int64))
          raise invalid(archived_path) unless schema == 2_i64
          session_key = object["session_key"]?.try(&.as_s?)
          raise invalid(archived_path) if session_key.nil?
          raise invalid(archived_path) if session_key.strip.empty?
          transcripts_array = object["transcripts"]?.try(&.as_a?)
          raise invalid(archived_path) unless transcripts_array
          segments_array = object["segments"]?.try(&.as_a?)
          raise invalid(archived_path) unless segments_array
          raw = parse_transcripts(transcripts_array, archived_path)
          segments = parse_segments(segments_array, archived_path)
          # 若夹具未带 transcript id：按首段 first 或 1 为基准的连续序号补出定位 id，
          # 使段范围仍可定位；GC 导出自身总会写 id。
          base = segments.min_of?(&.first_transcript_id) || 1_i64
          transcripts = raw.map_with_index do |pair, index|
            ArchiveTranscript.new(pair[0] || (base + index.to_i64), pair[1])
          end
          ArchiveDocument.new(2, session_key, transcripts, segments)
        end

        private def self.parse_transcripts(array : Array(::JSON::Any),
                                           archived_path : String) : Array({Int64?, ::JSON::Any})
          result = [] of {Int64?, ::JSON::Any}
          array.each do |item|
            object = item.as_h? || raise invalid(archived_path)
            created_at = object["created_at"]?.try(&.as_s?)
            role = object["role"]?.try(&.as_s?)
            body = object["content"]?.try(&.as_s?)
            raise invalid(archived_path) unless created_at && role && body
            id = optional_transcript_id(object, archived_path)
            entry = {created_at: created_at, role: role, content: body}
            if source = object["source"]?
              entry = entry.merge({source: source, sender: sender_projection(source)})
            end
            result << {id, ::JSON::Any.new(entry.to_json)}
          end
          result
        end

        private def self.optional_transcript_id(object : Hash(String, ::JSON::Any),
                                                archived_path : String) : Int64?
          return unless object.has_key?("id")
          raw = object["id"]?
          return if raw.nil? || raw.raw.nil?
          value = raw.raw.as?(Int64)
          raise invalid(archived_path) unless value && value >= 1
          value
        end

        private def self.parse_segments(array : Array(::JSON::Any),
                                        archived_path : String) : Array(ArchiveSegment)
          segments = [] of ArchiveSegment
          seen_seqs = [] of Int32
          seen_ids = [] of String
          array.each do |item|
            object = item.as_h? || raise invalid(archived_path)
            raise invalid(archived_path) unless REQUIRED_SEGMENT_KEYS.all? { |key| object.has_key?(key) }
            raise invalid(archived_path) unless (object.keys - SEGMENT_KEYS).empty?
            segment = parse_segment(object, archived_path)
            raise invalid(archived_path) if seen_seqs.includes?(segment.seq) || seen_ids.includes?(segment.segment_id)
            seen_seqs << segment.seq
            seen_ids << segment.segment_id
            segments << segment
          end
          segments.sort_by!(&.seq)
          segments
        end

        private def self.parse_segment(object : Hash(String, ::JSON::Any),
                                       archived_path : String) : ArchiveSegment
          segment_id = required_string(object, "segment_id", archived_path)
          seq_raw = required_int(object, "seq", 1_i64, Int32::MAX.to_i64, archived_path)
          status_value = required_status(object, archived_path)
          first = required_int(object, "first_transcript_id", 1_i64, Int64::MAX, archived_path)
          last = required_int(object, "last_transcript_id", 0_i64, Int64::MAX, archived_path)
          raise invalid(archived_path) if status_value == "sealed" && last < first - 1
          created_at = required_string(object, "created_at", archived_path)
          summary_text = nullable_string(object, "summary_text", archived_path)
          summary_tokens = nullable_int(object, "summary_tokens", archived_path)
          topic_title = nullable_string(object, "topic_title", archived_path)
          has_open_items = nullable_bool(object, "has_open_items", archived_path)
          model = nullable_string(object, "model", archived_path)
          sealed_at = nullable_string(object, "sealed_at", archived_path)
          ArchiveSegment.new(segment_id, seq_raw.to_i32, status_value, first, last,
            summary_text, summary_tokens, topic_title, has_open_items, model, created_at, sealed_at)
        end

        private def self.required_string(object : Hash(String, ::JSON::Any), key : String,
                                         archived_path : String) : String
          value = object[key]?.try(&.as_s?)
          raise invalid(archived_path) if value.nil? || value.strip.empty?
          value
        end

        private def self.required_int(object : Hash(String, ::JSON::Any), key : String,
                                      min : Int64, max : Int64, archived_path : String) : Int64
          value = object[key]?.try(&.raw.as?(Int64))
          raise invalid(archived_path) if value.nil? || value < min || value > max
          value
        end

        private def self.required_status(object : Hash(String, ::JSON::Any),
                                         archived_path : String) : String
          value = object["status"]?.try(&.as_s?)
          raise invalid(archived_path) if value.nil? || (value != "sealed" && value != "open")
          value
        end

        private def self.nullable_string(object : Hash(String, ::JSON::Any), key : String,
                                         archived_path : String) : String?
          raw = object[key]?
          return if raw.nil? || raw.raw.nil?
          value = raw.as_s?
          raise invalid(archived_path) unless value
          value
        end

        private def self.nullable_int(object : Hash(String, ::JSON::Any), key : String,
                                      archived_path : String) : Int32?
          raw = object[key]?
          return if raw.nil? || raw.raw.nil?
          value = raw.raw.as?(Int64)
          raise invalid(archived_path) unless value && value >= Int32::MIN && value <= Int32::MAX
          value.to_i32
        end

        private def self.nullable_bool(object : Hash(String, ::JSON::Any), key : String,
                                       archived_path : String) : Bool
          raw = object[key]?
          return false if raw.nil? || raw.raw.nil?
          value = raw.raw.as?(Bool)
          raise invalid(archived_path) if value.nil?
          value
        end

        private def self.sender_projection(source : ::JSON::Any) : ::JSON::Any
          sender_id = source["sender_id"]?.try(&.as_s?) || source["sender"]?.try(&.as_s?)
          ::JSON::Any.new({
            "id"           => ::JSON::Any.new(sender_id),
            "display_name" => ::JSON::Any.new(nil),
          })
        end

        private def self.invalid(archived_path : String) : ArchiveUnavailable
          ArchiveUnavailable.new(missing_message(archived_path))
        end
      end
    end
  end
end
