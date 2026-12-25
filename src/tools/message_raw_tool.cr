# frozen_string_literal: true

require "json"
require "digest/sha256"
require "./registry"
require "../platform/config/schema"
require "../platform/config/reload"
require "../platform/store/store"
require "../channels/email/mime"

# `message.raw` 工具（M12.3-WP2 #1039，契约 email-inbound-normalization.md §5.4）：
# 只按 ToolContext#session_key 读取当前会话的留存原件：无参清单（≤50 条）、
# event_id 结构、part(raw|html|text) 分页、attachment 单个解出。输出恒包
# `[UNTRUSTED_MAIL_RAW ...]...[/UNTRUSTED_MAIL_RAW]`；附件解出才落盘并自记账
# FileWrite，其余调用不污染副作用台账。原件默认保留在 data_dir/inbound_raw/，
# 不把附件内容/base64 回进 prompt，不主动连接 IMAP。
module Sebas
  module Tools
    alias EmailMime = ::Sebas::Channels::Email::Mime
    alias RawRow = ::Sebas::Platform::Store::InboundRawRow

    class MessageRawTool < Tool
      MAX_LIST      =   50
      MAX_CHARS     = 8000
      DEFAULT_CHARS = 4000
      FIELD_MAX     =  200
      PARTS         = ["raw", "html", "text"]
      ALLOWED_KEYS  = ["event_id", "session_key", "part", "offset", "max_chars", "attachment"]
      MY_NAME       = "message.raw"
      SIDE_EFFECT   = SideEffect::FileWrite
      Log           = Sebas::Log.for("tools.message_raw")

      def initialize(@inbound_raw : ::Sebas::Platform::Config::InboundRawConfig? = nil,
                     @clock : Proc(::Time)? = nil)
        super(MY_NAME,
          "Read retained raw email originals for the current session (list, structure, part pages, attachment extraction)",
          ReplaySemantics::Safe, Risk::Low, SIDE_EFFECT)
      end

      def initialize(config : ::Sebas::Platform::Config::Config,
                     @clock : Proc(::Time)? = nil)
        @inbound_raw = config.inbound_raw
        super(MY_NAME,
          "Read retained raw email originals for the current session (list, structure, part pages, attachment extraction)",
          ReplaySemantics::Safe, Risk::Low, SIDE_EFFECT)
      end

      # 自记账：仅实际附件解出时按 FileWrite 记一笔；只读动作不写副作用台账。
      def self_records_effects? : Bool
        true
      end

      def run(args : JSON::Any, ctx : ToolContext) : ToolResult
        hash = args.as_h?
        return fail_code("invalid_args", "arguments must be a JSON object") unless hash
        if scope_result = check_session_scope(hash, ctx)
          return scope_result
        end
        if unknown = hash.keys.find { |key| !ALLOWED_KEYS.includes?(key) }
          return fail_code("invalid_args", "unknown argument: #{unknown}")
        end
        if hash.has_key?("event_id")
          event_id = hash["event_id"].as_s?
          if event_id.nil? || event_id.empty?
            return fail_code("invalid_args", "event_id must be a non-empty string")
          end
          return run_event(event_id, hash, ctx)
        end
        ["part", "offset", "max_chars", "attachment"].each do |key|
          return fail_code("invalid_args", "#{key} requires event_id") if hash.has_key?(key)
        end
        run_list(ctx)
      rescue ex : ::Exception
        Log.warn { "message.raw failed: #{ex.class}" }
        fail_code("raw_unavailable", "raw original could not be read")
      end

      private def check_session_scope(hash : Hash(String, JSON::Any), ctx : ToolContext) : ToolResult?
        return unless hash.has_key?("session_key")
        given = hash["session_key"].as_s?
        return fail_code("invalid_args", "session_key must be a string") unless given
        return fail_code("scope_denied", "message.raw 仅可读取当前会话") unless given == ctx.session_key
        nil
      end

      private def run_list(ctx : ToolContext) : ToolResult
        cfg = current_config
        return fail_code("raw_unavailable", "inbound_raw is disabled; no retained originals") unless cfg.enabled?
        rows = ctx.store.inbound_raw_for_session(ctx.session_key, MAX_LIST)
        lines = rows.map { |row| format_list_row(row, cfg, ctx) }
        content = lines.empty? ? "(no retained messages)" : lines.join("\n")
        ToolResult.success(wrap("kind=list", content))
      end

      private def format_list_row(row : RawRow, cfg : ::Sebas::Platform::Config::InboundRawConfig,
                                  ctx : ToolContext) : String
        prefix = "- event_id=#{escape_field(row.event_id)} received_at=#{escape_field(row.received_at)} " \
                 "bytes=#{row.bytes}"
        bytes = load_row_bytes(row, cfg, ctx)
        return "#{prefix} status=unavailable" unless bytes
        doc = EmailMime.inspect_document(raw_mime_string(bytes))
        parsed = doc.parsed
        "#{prefix} from=#{escape_field(parsed.from)} subject=#{escape_field(parsed.subject)} " \
        "attachments=#{doc.attachments.size} status=available"
      end

      private def run_event(event_id : String, hash : Hash(String, JSON::Any),
                            ctx : ToolContext) : ToolResult
        action, part, offset, max_chars, attachment_spec =
          parse_event_args(event_id, hash)
        return action.as(ToolResult) if action.is_a?(ToolResult)

        cfg = current_config
        return fail_code("raw_unavailable", "inbound_raw is disabled") unless cfg.enabled?
        row = ctx.store.inbound_raw?(event_id)
        if row.nil?
          if ctx.store.inbound_raw_swept?(event_id)
            return fail_code("raw_unavailable", "retained raw was cleaned up")
          end
          return fail_code("not_found", "event not found")
        end
        if row.session_key != ctx.session_key
          return fail_code("not_found", "event not found")
        end
        bytes = load_row_bytes(row, cfg, ctx)
        return fail_code("raw_unavailable", "retained raw is unavailable") unless bytes
        raw_text = raw_mime_string(bytes)
        case
        when part
          read_part(event_id, part, offset, max_chars, raw_text)
        when attachment_spec
          extract_attachment(event_id, attachment_spec, raw_text, ctx)
        else
          read_structure(event_id, raw_text)
        end
      rescue ::Sebas::Platform::Store::StoreError
        fail_code("raw_unavailable", "retained raw is unavailable")
      end

      # 参数闭集解析先于任何存储/文件访问；返回 {action_or_nil, part, offset, max_chars, spec}。
      # ameba:disable Metrics/CyclomaticComplexity — 参数闭集/互斥/分页范围逐项校验
      private def parse_event_args(event_id : String,
                                   hash : Hash(String, JSON::Any)) : Tuple(ToolResult?, String?, Int32, Int32, AttachmentSpec?)
        part : String? = nil
        if hash.has_key?("part")
          part = hash["part"].as_s?
          unless part && PARTS.includes?(part)
            return {fail_code("invalid_args", "part must be raw, html, or text"), nil, 0, 0, nil}
          end
        end
        has_attachment = hash.has_key?("attachment")
        if part && has_attachment
          return {fail_code("invalid_args", "part and attachment are mutually exclusive"), nil, 0, 0, nil}
        end
        offset = 0
        max_chars = DEFAULT_CHARS
        if hash.has_key?("offset") || hash.has_key?("max_chars")
          unless part
            return {fail_code("invalid_args", "offset/max_chars require part"), nil, 0, 0, nil}
          end
          if hash.has_key?("offset")
            value = hash["offset"].as_i?
            unless value && value >= 0
              return {fail_code("invalid_args", "offset must be an integer >= 0"), nil, 0, 0, nil}
            end
            offset = value
          end
          if hash.has_key?("max_chars")
            value = hash["max_chars"].as_i?
            unless value && value >= 1 && value <= MAX_CHARS
              return {fail_code("invalid_args", "max_chars must be an integer in 1..#{MAX_CHARS}"), nil, 0, 0, nil}
            end
            max_chars = value
          end
        end
        spec : AttachmentSpec? = nil
        if has_attachment
          raw = hash["attachment"]
          if index = raw.as_i?
            unless index >= 1
              return {fail_code("invalid_args", "attachment index must be >= 1"), nil, 0, 0, nil}
            end
            spec = AttachmentSpec.index(index)
          elsif name = raw.as_s?
            if name.strip.empty?
              return {fail_code("invalid_args", "attachment name must not be empty"), nil, 0, 0, nil}
            end
            spec = AttachmentSpec.name(name)
          else
            return {fail_code("invalid_args", "attachment must be a 1-based index or filename"), nil, 0, 0, nil}
          end
        end
        {nil, part, offset, max_chars, spec}
      end

      private def read_structure(event_id : String, raw_text : String) : ToolResult
        doc = EmailMime.inspect_document(raw_text)
        lines = [] of String
        lines << "kind=structure"
        append_header_lines(lines, doc.parsed)
        lines << "text_chars=#{doc.text_content.size} html_chars=#{doc.html_content.size}"
        lines << "attachments=#{doc.attachments.size}"
        doc.attachments.each_with_index do |attachment, index|
          lines << "attachment.#{index + 1}=filename=#{escape_field(attachment.filename || "attachment-#{index + 1}.bin")} " \
                   "content_type=#{escape_field(attachment.content_type)} bytes=#{attachment.bytes.size} " \
                   "disposition=#{escape_field(attachment.disposition)}"
        end
        lines << "parts=#{doc.parts.size}"
        doc.parts.each_with_index do |part, index|
          lines << "part.#{index + 1}=depth=#{part.depth} content_type=#{escape_field(part.content_type)} " \
                   "filename=#{escape_field(part.filename || "")} bytes=#{part.bytes} " \
                   "disposition=#{escape_field(part.disposition || "")} children=#{part.children}"
        end
        lines << "warnings=#{doc.parsed.warnings.map { |warning| escape_field(warning) }.join("; ")}" unless doc.parsed.warnings.empty?
        ToolResult.success(wrap("event_id=#{escape_field(event_id)}", lines.join("\n")))
      end

      private def append_header_lines(lines : Array(String), parsed : EmailMime::ParsedMail) : Nil
        lines << "from=#{escape_field(parsed.from)}"
        lines << "from_display=#{escape_field(parsed.from_display || "")}"
        lines << "subject=#{escape_field(parsed.subject)}"
        lines << "date=#{escape_field(parsed.date || "")}"
        lines << "message_id=#{escape_field(parsed.message_id || "")}"
        lines << "in_reply_to=#{escape_field(parsed.in_reply_to || "")}"
        lines << "references=#{escape_field(parsed.references || "")}"
      end

      private def read_part(event_id : String, part : String, offset : Int32,
                            max_chars : Int32, raw_text : String) : ToolResult
        doc = EmailMime.inspect_document(raw_text)
        content = case part
                  when "raw"  then doc.raw_text
                  when "html" then doc.html_content
                  else             doc.text_content
                  end
        if content.empty?
          return fail_code("part_unavailable", "#{part} part is unavailable")
        end
        total = content.size
        chunk = offset >= total ? "" : content[offset, Math.min(max_chars, total - offset)]
        header = "event_id=#{escape_field(event_id)} kind=part part=#{part} offset=#{offset} " \
                 "max_chars=#{max_chars} total_chars=#{total} returned_chars=#{chunk.size}"
        ToolResult.success(wrap(header, chunk))
      end

      private def extract_attachment(event_id : String, spec : AttachmentSpec,
                                     raw_text : String, ctx : ToolContext) : ToolResult
        doc = EmailMime.inspect_document(raw_text)
        matched = resolve_attachment(doc.attachments, spec)
        unless matched
          return fail_code("part_unavailable", "attachment not found")
        end
        index, attachment = matched
        path, sha = ctx.store.write_inbound_raw_attachment(
          event_id, index, attachment.filename, attachment.bytes
        )
        ctx.ledger.try(&.record(MY_NAME, SIDE_EFFECT, path.to_s, sha, ""))
        body = "path=#{escape_field(path.to_s)}\n" \
               "filename=#{escape_field(attachment.filename || "attachment-#{index}.bin")}\n" \
               "mime=#{escape_field(attachment.content_type)}\n" \
               "bytes=#{attachment.bytes.size}\n" \
               "sha256=#{sha}"
        ToolResult.success(wrap("event_id=#{escape_field(event_id)} kind=attachment index=#{index}", body), sha)
      rescue ex : ::Exception
        Log.warn { "message.raw attachment extraction failed: #{ex.class}" }
        fail_code("io_error", "attachment could not be extracted")
      end

      private def resolve_attachment(attachments : Array(EmailMime::AttachmentData),
                                     spec : AttachmentSpec) : {Int32, EmailMime::AttachmentData}?
        if index = spec.index
          return unless index >= 1 && index <= attachments.size
          return {index, attachments[index - 1]}
        end
        name = spec.name || raise "missing attachment name"
        attachments.each_with_index do |attachment, zero_index|
          index = zero_index + 1
          original = attachment.filename
          if original && original == name
            return {index, attachment}
          end
          default_name = "attachment-#{index}.bin"
          sanitized = ::Sebas::Platform::Store::InboundRawFiles.sanitize_attachment_filename(original, index)
          if name == default_name || name == sanitized
            return {index, attachment}
          end
        end
        if parsed = name.to_i?
          return {parsed, attachments[parsed - 1]} if parsed >= 1 && parsed <= attachments.size
        end
        nil
      end

      private def load_row_bytes(row : RawRow, cfg : ::Sebas::Platform::Config::InboundRawConfig,
                                 ctx : ToolContext) : Bytes?
        return if expired?(row, cfg)
        bytes = ctx.store.read_inbound_raw_file(row.path)
        return unless bytes
        return unless bytes.size == row.bytes
        return unless ::Digest::SHA256.hexdigest(bytes) == row.sha256
        bytes
      rescue ::Sebas::Platform::Store::StoreError
        nil
      end

      private def expired?(row : RawRow, cfg : ::Sebas::Platform::Config::InboundRawConfig) : Bool
        received = Time.parse_rfc3339(row.received_at)
        clock = @clock
        now = clock ? clock.call : Time.utc
        received + cfg.retain_days.days <= now
      rescue
        true
      end

      private def current_config : ::Sebas::Platform::Config::InboundRawConfig
        @inbound_raw || ::Sebas::Platform::Config::CURRENT.get.inbound_raw
      end

      private def raw_mime_string(bytes : Bytes) : String
        String.new(bytes)
      end

      private def escape_field(value : String) : String
        clean = value.valid_encoding? ? value : value.scrub
        clean = clean.gsub(/[\r\n\t]+/, " ")
        clean = clean.gsub(/[\[\]]/, " ")
        clean = clean[0, FIELD_MAX] if clean.size > FIELD_MAX
        clean
      end

      # 不可信内容包裹：把内容中任何 [UNTRUSTED_MAIL_RAW 前缀改写，防止伪造结束标记。
      private def wrap(header : String, body : String) : String
        safe_header = header.gsub(/[\r\n]+/, " ").gsub(/(?i:\[\/?UNTRUSTED_MAIL_RAW)/, "[UNTRUSTED_MAIL_RAW_LITERAL")
        safe_body = body.gsub(/(?i:\[\/?UNTRUSTED_MAIL_RAW)/, "[UNTRUSTED_MAIL_RAW_LITERAL")
        String.build do |io|
          io << "[UNTRUSTED_MAIL_RAW " << safe_header << "]\n"
          io << safe_body
          io << "\n" unless safe_body.empty?
          io << "[/UNTRUSTED_MAIL_RAW]"
        end
      end

      private def fail_code(code : String, detail : String) : ToolResult
        ToolResult.fail("#{code}: #{detail}", code, ErrorCategory::Permanent)
      end

      private record AttachmentSpec, index : Int32?, name : String? do
        def self.index(value : Int32) : AttachmentSpec
          new(value, nil)
        end

        def self.name(value : String) : AttachmentSpec
          new(nil, value)
        end
      end
    end
  end
end
