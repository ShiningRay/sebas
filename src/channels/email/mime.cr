# frozen_string_literal: true

require "../../tools/web/extractor"

# email 入站 MIME 解析与正文渲染（M12.3-WP1 #1038，契约 email-inbound-normalization.md §5.2）。
#
# 纯 Crystal、无网络/无磁盘依赖：把 IMAP 取回的 MIME 字节解码为可读文本与合法
# UTF-8；任何畸形输入都不得抛出解析层，坏部件隔离并写入 warnings。charset 旧
# 编码走平台 iconv（Crystal String#encode 路径；本机 Windows/Linux 探针已验证
# GB18030/Big5/Shift_JIS 可用），未知/不可用/非法字节 scrub 为 U+FFFD 并在正文
# 首行加稳定标记。HTML 只经 Tools::Web::Extractor.extract_html，提取为空不回退
# 原始 HTML；附件只输出元数据，不内联二进制/base64。
module Sebas
  module Channels
    module Email
      module Mime
        MAX_DEPTH          =  16
        MAX_PARTS          = 256
        MAX_TEXT_BYTES     = 16 * 1024
        MAX_ATTACHMENTS    = 64
        MAX_CONTENT_BYTES  = 24 * 1024
        MAX_FILENAME_BYTES = 80
        BODY_EMPTY         = "[email body empty]"
        CHARSET_LABEL_MAX  = 32
        TRUNCATION_MARKER  = "body truncated"
        MORE_ATTACHMENTS   = "more attachments"
        CP1252_EXTRA       = {
          0x80 => 0x20AC, 0x82 => 0x201A, 0x83 => 0x0192, 0x84 => 0x201E,
          0x85 => 0x2026, 0x86 => 0x2020, 0x87 => 0x2021, 0x88 => 0x02C6,
          0x89 => 0x2030, 0x8A => 0x0160, 0x8B => 0x2039, 0x8C => 0x0152,
          0x8E => 0x017D, 0x91 => 0x2018, 0x92 => 0x2019, 0x93 => 0x201C,
          0x94 => 0x201D, 0x95 => 0x2022, 0x96 => 0x2013, 0x97 => 0x2014,
          0x98 => 0x02DC, 0x99 => 0x2122, 0x9A => 0x0161, 0x9B => 0x203A,
          0x9C => 0x0153, 0x9E => 0x017E, 0x9F => 0x0178,
        }

        record Attachment,
          filename : String?,
          content_type : String,
          size : Int32,
          disposition : String = "attachment" do
          def mime_type : String
            content_type
          end

          def bytes : Int32
            size
          end

          def inline? : Bool
            disposition == "inline"
          end
        end

        record ParsedMail,
          from : String = "",
          from_display : String? = nil,
          subject : String = "",
          date : String? = nil,
          message_id : String? = nil,
          in_reply_to : String? = nil,
          references : String? = nil,
          text : String = "",
          html : String = "",
          attachments : Array(Attachment) = [] of Attachment,
          warnings : Array(String) = [] of String do
          def render_body : String
            Mime.render_body(self)
          end
        end

        # 原件取证视图（M12.3-WP2 #1039）：message.raw 结构/分页/附件解出共用。
        # attachments 携带解码后的原始字节，但不进渲染正文/提示。
        record AttachmentData,
          filename : String?,
          content_type : String,
          bytes : Bytes,
          disposition : String = "attachment"

        record PartSummary,
          depth : Int32,
          content_type : String,
          filename : String?,
          bytes : Int32,
          disposition : String?,
          children : Int32

        record RawDocument,
          parsed : ParsedMail,
          attachments : Array(AttachmentData),
          parts : Array(PartSummary),
          raw_bytes : Bytes,
          html_content : String = "",
          text_content : String = "" do
          def raw_text : String
            text = String.new(raw_bytes)
            text.valid_encoding? ? text : text.scrub
          end
        end

        # 解析入口：永不抛出；内部异常降级为 warnings 与空字段。
        def self.parse(raw : String) : ParsedMail
          warnings = [] of String
          begin
            Parser.new(warnings).parse(raw)
          rescue ex : ::Exception
            warnings << "parse failed: #{ex.class}"
            ParsedMail.new(warnings: warnings)
          end
        end

        def self.parse_message(raw : String) : ParsedMail
          parse(raw)
        end

        # message.raw 使用的原件文档视图：解析失败不抛异常，返回空字段+warning。
        def self.inspect_document(raw : String) : RawDocument
          warnings = [] of String
          begin
            parser = Parser.new(warnings)
            parsed = parser.parse(raw)
            attachments = (parser.attachment_candidates || [] of AttachmentCandidate).map do |candidate|
              entity = candidate.entity
              AttachmentData.new(entity.filename, entity.content_type, entity.body, candidate.disposition)
            end
            parts = [] of PartSummary
            if root = parser.root_entity
              collect_part_summaries(root, 0, parts)
            end
            html_content = parsed.html
            if html_content.empty? && (root = parser.root_entity)
              if entity = find_text_entity(root, "text/html")
                decoded = Mime.decode_charset(entity.body, entity.charset, warnings)
                html_content = decoded.text
              end
            end
            text_content = parsed.text
            if text_content.empty? && (root = parser.root_entity)
              if entity = find_text_entity(root, "text/plain")
                decoded = Mime.decode_charset(entity.body, entity.charset, warnings)
                plain = Mime.normalize_body_text(decoded.text)
                if marker = decoded.marker
                  text_content = plain.empty? ? marker : "#{marker}\n#{plain}"
                else
                  text_content = plain
                end
              end
            end
            RawDocument.new(parsed, attachments, parts, raw.to_slice, html_content, text_content)
          rescue ex : ::Exception
            warnings << "parse failed: #{ex.class}"
            RawDocument.new(ParsedMail.new(warnings: warnings), [] of AttachmentData,
              [] of PartSummary, raw.to_slice)
          end
        end

        def self.collect_part_summaries(entity : Entity, depth : Int32,
                                        list : Array(PartSummary)) : Nil
          list << PartSummary.new(
            depth, entity.content_type, entity.filename, entity.body.bytesize,
            entity.disposition, entity.children.size
          )
          entity.children.each do |child|
            collect_part_summaries(child, depth + 1, list)
          end
        end

        def self.find_text_entity(entity : Entity, media_type : String) : Entity?
          if entity.children.empty? && entity.content_type == media_type
            return entity
          end
          entity.children.each do |child|
            if found = find_text_entity(child, media_type)
              return found
            end
          end
          nil
        end

        # 正文渲染入口：纯文本 + 末尾附件清单，text ≤16 KiB、清单 ≤64 项、总长 ≤24 KiB。
        def self.render_body(parsed : ParsedMail) : String
          body = normalize_body_text(parsed.text)
          body = truncate_with_marker(body, MAX_TEXT_BYTES) unless body.empty?
          attachments = parsed.attachments
          displayed = attachments.size > MAX_ATTACHMENTS ? MAX_ATTACHMENTS : attachments.size
          block = ""
          content = ""
          loop do
            block = render_attachment_list(attachments, displayed)
            content = compose_body(body, block)
            break if content.bytesize <= MAX_CONTENT_BYTES
            if displayed.positive?
              displayed -= 1
            else
              content = truncate_utf8_bytes(body, MAX_CONTENT_BYTES)
              break
            end
          end
          return BODY_EMPTY if content.empty?
          content
        end

        def self.render(parsed : ParsedMail) : String
          render_body(parsed)
        end

        def self.compose_body(body : String, attachments_block : String) : String
          return body if attachments_block.empty?
          return attachments_block if body.empty?
          "#{body}\n\n#{attachments_block}"
        end

        def self.normalize_body_text(text : String) : String
          safe = text.valid_encoding? ? text : text.scrub
          safe.gsub("\r\n", "\n").gsub('\r', '\n').rstrip("\n")
        end

        def self.render_attachment_list(attachments : Array(Attachment), displayed : Int32) : String
          return "" if displayed <= 0
          lines = [] of String
          displayed.times do |index|
            attachment = attachments[index]
            name = sanitize_attachment_filename(attachment.filename, index)
            name = truncate_utf8_bytes(name, MAX_FILENAME_BYTES)
            name = "attachment-#{index + 1}.bin" if name.empty?
            raw_type = attachment.content_type.valid_encoding? ? attachment.content_type : attachment.content_type.scrub
            content_type = raw_type.empty? ? "application/octet-stream" : raw_type
            disposition = attachment.disposition == "inline" ? "inline" : "attachment"
            lines << "#{index + 1}. #{name} (#{content_type}, #{attachment.size} bytes, #{disposition})"
          end
          omitted = attachments.size - displayed
          lines << "[more attachments: #{omitted}]" if omitted.positive?
          lines.join("\n")
        end

        def self.sanitize_attachment_filename(filename : String?, index : Int32) : String
          raw = filename
          return "attachment-#{index + 1}.bin" if raw.nil? || raw.strip.empty?
          raw = raw.scrub unless raw.valid_encoding?
          cleaned = String.build do |io|
            raw.each_char do |character|
              code = character.ord
              if code < 0x20 || code == 0x7F || (code >= 0x202A && code <= 0x202E) || (code >= 0x2066 && code <= 0x2069)
                io << ' '
              else
                io << character
              end
            end
          end
          cleaned.gsub(/[ \t]+/, " ").strip
        end

        def self.truncate_with_marker(text : String, limit : Int32) : String
          return text if text.bytesize <= limit
          max_marker = "[#{TRUNCATION_MARKER}: #{text.bytesize} bytes omitted]"
          keep_limit = limit - max_marker.bytesize - 1
          keep_limit = 0 if keep_limit < 0
          kept = truncate_utf8_bytes(text, keep_limit)
          omitted = text.bytesize - kept.bytesize
          marker = "[#{TRUNCATION_MARKER}: #{omitted} bytes omitted]"
          kept.empty? ? marker : "#{kept}\n#{marker}"
        end

        def self.truncate_utf8_bytes(text : String, max_bytes : Int32) : String
          return "" if max_bytes <= 0
          return text if text.bytesize <= max_bytes
          String.build do |io|
            used = 0
            text.each_char do |character|
              size = character.to_s.bytesize
              break if used + size > max_bytes
              io << character
              used += size
            end
          end
        end

        def self.whitespace_only?(bytes : Bytes) : Bool
          bytes.each do |byte|
            return false unless byte == 32_u8 || byte == 9_u8 || byte == 13_u8 || byte == 10_u8
          end
          true
        end

        def self.find_byte(bytes : Bytes, needle : UInt8, start : Int32) : Int32?
          i = start
          while i < bytes.size
            return i if bytes[i] == needle
            i += 1
          end
          nil
        end

        def self.bytes_starts_with?(bytes : Bytes, pos : Int32, needle : Bytes) : Bool
          return false if pos + needle.size > bytes.size
          needle.size.times do |i|
            return false if bytes[pos + i] != needle[i]
          end
          true
        end

        def self.trim_bytes(bytes : Bytes, start : Int32, finish : Int32) : Bytes
          a = start
          b = finish
          while a < b && whitespace_byte?(bytes[a])
            a += 1
          end
          while b > a && whitespace_byte?(bytes[b - 1])
            b -= 1
          end
          bytes[a...b]
        end

        def self.whitespace_byte?(byte : UInt8) : Bool
          byte == 32_u8 || byte == 9_u8 || byte == 13_u8 || byte == 10_u8
        end

        def self.ascii_lower(bytes : Bytes) : String
          String.build do |io|
            bytes.each do |byte|
              if byte >= 65_u8 && byte <= 90_u8
                io.write_byte((byte + 32_u8).to_u8)
              else
                io.write_byte(byte)
              end
            end
          end
        end

        def self.header_string(bytes : Bytes) : String
          raw = String.new(bytes)
          raw.valid_encoding? ? raw : raw.scrub
        end

        # 内部解析器：所有字节切分在 Bytes 上进行，避免非法 UTF-8 触发正则/字符异常。
        private class Parser
          getter warnings : Array(String)
          getter root_entity : Entity? = nil
          getter attachment_candidates : Array(AttachmentCandidate)? = nil
          @part_count = 0
          @part_limit_warned = false

          def initialize(@warnings : Array(String))
          end

          def parse(raw : String) : ParsedMail
            bytes = raw.to_slice
            headers, body = split_header_body(bytes)
            root = parse_entity(headers, body, 0)
            selection = select_entity(root)
            text = ""
            html = ""
            if selected = selection.body
              decoded = Mime.decode_charset(selected.body, selected.charset, @warnings)
              if marker = decoded.marker
                @warnings << marker unless @warnings.includes?(marker)
              end
              if selected.content_type == "text/html"
                html = decoded.text
                extracted = ::Sebas::Tools::Web::Extractor.extract_html(html).text
                if extracted.empty?
                  text = ""
                elsif marker = decoded.marker
                  text = "#{marker}\n#{extracted}"
                else
                  text = extracted
                end
              else
                plain = Mime.normalize_body_text(decoded.text)
                if marker = decoded.marker
                  text = plain.empty? ? marker : "#{marker}\n#{plain}"
                else
                  text = plain
                end
              end
            end

            from = ""
            from_display : String? = nil
            if raw_from = headers["from"]?
              from, from_display = parse_from(raw_from.to_slice)
            end
            subject = ""
            if raw_subject = headers["subject"]?
              subject = Mime.decode_rfc2047(Mime.header_string(raw_subject.to_slice), @warnings).strip
            end

            attachments = selection.attachments.map do |candidate|
              entity = candidate.entity
              Attachment.new(entity.filename, entity.content_type, entity.body.bytesize, candidate.disposition)
            end

            parsed = ParsedMail.new(
              from: from,
              from_display: from_display,
              subject: subject,
              date: optional_header(headers, "date"),
              message_id: optional_header(headers, "message-id"),
              in_reply_to: optional_header(headers, "in-reply-to"),
              references: optional_header(headers, "references"),
              text: text,
              html: html,
              attachments: attachments,
              warnings: @warnings,
            )
            @root_entity = root
            @attachment_candidates = selection.attachments
            parsed
          end

          private def optional_header(headers : Hash(String, String), name : String) : String?
            return unless raw = headers[name]?
            value = Mime.header_string(raw.to_slice).strip
            value.empty? ? nil : value
          end

          private def split_header_body(bytes : Bytes) : {Hash(String, String), Bytes}
            if sep = find_header_separator(bytes)
              header_end, body_start = sep
              headers = parse_headers(bytes[0...header_end])
              {headers, bytes[body_start...bytes.size]}
            else
              {({} of String => String), bytes}
            end
          end

          private def find_header_separator(bytes : Bytes) : {Int32, Int32}?
            pos = 0
            while pos < bytes.size
              line_end = Mime.find_byte(bytes, '\n'.ord.to_u8, pos)
              content_end = line_end || bytes.size
              content_end -= 1 if content_end > pos && bytes[content_end - 1] == '\r'.ord.to_u8
              if content_end == pos
                body_start = line_end ? line_end + 1 : bytes.size
                return {pos, body_start}
              end
              break if line_end.nil?
              pos = line_end + 1
            end
            nil
          end

          private def parse_headers(bytes : Bytes) : Hash(String, String)
            headers = {} of String => String
            last_name : String? = nil
            pos = 0
            while pos < bytes.size
              line_end = Mime.find_byte(bytes, '\n'.ord.to_u8, pos) || bytes.size
              content_end = line_end
              content_end -= 1 if content_end > pos && bytes[content_end - 1] == '\r'.ord.to_u8
              line = bytes[pos...content_end]
              if line.empty?
                pos = line_end + 1
                next
              end
              first = line[0]
              if (first == 32_u8 || first == 9_u8) && last_name
                continuation = Mime.header_string(Mime.trim_bytes(line, 0, line.size))
                existing = headers[last_name]?
                if existing
                  headers[last_name] = String.build do |io|
                    io << existing
                    io << ' '
                    io << continuation
                  end
                end
              elsif colon = Mime.find_byte(line, ':'.ord.to_u8, 0)
                name = Mime.ascii_lower(Mime.trim_bytes(line, 0, colon))
                value_bytes = Mime.trim_bytes(line, colon + 1, line.size)
                if name.empty?
                  last_name = nil
                else
                  headers[name] ||= String.new(value_bytes)
                  last_name = name
                end
              else
                @warnings << "malformed header line ignored"
                last_name = nil
              end
              pos = line_end + 1
            end
            headers
          end

          # ameba:disable Metrics/CyclomaticComplexity — MIME 实体字段/CTE/递归边界逐项分派，分支即协议字段本身
          private def parse_entity(headers : Hash(String, String), body : Bytes, depth : Int32) : Entity
            @part_count += 1
            if @part_count > MAX_PARTS
              unless @part_limit_warned
                @warnings << "multipart part limit exceeded"
                @part_limit_warned = true
              end
              return Entity.new(headers, Bytes.empty, "application/octet-stream", {} of String => String, nil, nil, nil, "7bit")
            end

            content_type_raw = headers["content-type"]?
            media_type = "text/plain"
            params = {} of String => String
            if content_type_raw
              parsed_type, parsed_params = Mime.parse_parameterized(content_type_raw)
              params = parsed_params
              unless parsed_type.empty?
                if parsed_type.includes?("/")
                  media_type = parsed_type
                else
                  @warnings << "malformed content-type"
                end
              end
            end
            charset = params["charset"]?
            cte_raw = headers["content-transfer-encoding"]?
            cte = "7bit"
            if cte_raw
              token = Mime.header_string(cte_raw.to_slice).split(';', 2).first.strip.downcase
              cte = token unless token.empty?
            end
            disposition : String? = nil
            filename : String? = nil
            if disposition_raw = headers["content-disposition"]?
              disposition, disp_params = Mime.parse_parameterized(disposition_raw)
              disposition = nil if disposition.empty?
              filename = Mime.decode_filename(disp_params, @warnings)
            end
            if filename.nil? && content_type_raw
              _type, type_params = Mime.parse_parameterized(content_type_raw)
              filename = Mime.decode_filename(type_params, @warnings)
            end

            decoded_body = Mime.decode_cte(body, cte, @warnings)
            if media_type.starts_with?("multipart/")
              boundary = params["boundary"]?
              if boundary.nil? || boundary.empty?
                @warnings << "multipart missing boundary"
                return Entity.new(headers, decoded_body, media_type, params, disposition, filename, charset, cte)
              end
              if depth >= MAX_DEPTH
                @warnings << "multipart depth limit exceeded"
                return Entity.new(headers, decoded_body, media_type, params, disposition, filename, charset, cte)
              end
              part_bytes = Mime.split_multipart(decoded_body, boundary, @warnings)
              children = [] of Entity
              part_bytes.each do |part|
                next if part.empty?
                begin
                  child_headers, child_body = split_header_body(part)
                  children << parse_entity(child_headers, child_body, depth + 1)
                rescue ex : ::Exception
                  @warnings << "malformed part: #{ex.class}"
                end
                break if @part_count > MAX_PARTS
              end
              Entity.new(headers, decoded_body, media_type, params, disposition, filename, charset, cte, children)
            else
              Entity.new(headers, decoded_body, media_type, params, disposition, filename, charset, cte)
            end
          end

          private def parse_from(raw_bytes : Bytes) : {String, String?}
            text = Mime.header_string(raw_bytes)
            bytes = text.to_slice
            lt = Mime.find_byte(bytes, '<'.ord.to_u8, 0)
            if lt
              gt = Mime.find_byte(bytes, '>'.ord.to_u8, lt + 1)
              if gt
                address = Mime.header_string(Mime.trim_bytes(bytes, lt + 1, gt))
                display_raw = Mime.header_string(Mime.trim_bytes(bytes, 0, lt))
                display = Mime.decode_rfc2047(display_raw, @warnings)
                display = strip_outer_quotes(display.strip)
                display = nil if display.empty?
                return {address, display}
              end
            end
            {text.strip, nil}
          end

          private def strip_outer_quotes(text : String) : String
            chars = text.chars
            return text if chars.size < 2
            if chars.first == '"' && chars.last == '"'
              inner = chars[1...-1].join
              return inner.gsub("\\\"", "\"").gsub("\\\\", "\\")
            end
            text
          end

          # ameba:disable Metrics/CyclomaticComplexity — alternative/related/mixed 三种正文选择规则直译
          private def select_entity(entity : Entity) : Selection
            selection = Selection.new
            if entity.content_type.starts_with?("multipart/")
              return selection if entity.children.empty?
              case entity.content_type
              when "multipart/alternative"
                plain_choice : Selection? = nil
                html_choice : Selection? = nil
                entity.children.each do |child|
                  sub = select_entity(child)
                  next unless sub.body
                  if sub.body_html?
                    html_choice ||= sub
                  else
                    plain_choice ||= sub
                  end
                end
                chosen = plain_choice || html_choice
                if chosen
                  selection.body = chosen.body
                  selection.body_html = chosen.body_html?
                  selection.attachments.concat(chosen.attachments)
                end
              when "multipart/related"
                root = entity.children[0]
                sub = select_entity(root)
                selection.body = sub.body
                selection.body_html = sub.body_html?
                selection.attachments.concat(sub.attachments)
                entity.children[1..].each do |child|
                  collect_leaves(child, selection.attachments, "inline")
                end
              else
                entity.children.each do |child|
                  sub = select_entity(child)
                  if selection.body.nil?
                    if body = sub.body
                      selection.body = body
                      selection.body_html = sub.body_html?
                      selection.attachments.concat(sub.attachments)
                    else
                      selection.attachments.concat(sub.attachments)
                    end
                  else
                    if body = sub.body
                      selection.attachments << AttachmentCandidate.new(body, default_attachment_disposition(body))
                    end
                    selection.attachments.concat(sub.attachments)
                  end
                end
              end
              return selection
            end

            if Mime.displayable_text?(entity)
              selection.body = entity
              selection.body_html = entity.content_type == "text/html"
            else
              selection.attachments << AttachmentCandidate.new(entity, default_attachment_disposition(entity))
            end
            selection
          end

          private def collect_leaves(entity : Entity, list : Array(AttachmentCandidate), override : String?) : Nil
            if entity.children.empty?
              disposition = override || default_attachment_disposition(entity)
              list << AttachmentCandidate.new(entity, disposition)
            else
              entity.children.each { |child| collect_leaves(child, list, override) }
            end
          end

          private def default_attachment_disposition(entity : Entity) : String
            if disposition = entity.disposition
              return disposition if disposition == "inline" || disposition == "attachment"
            end
            "attachment"
          end
        end

        class Entity
          getter headers : Hash(String, String)
          getter body : Bytes
          getter content_type : String
          getter params : Hash(String, String)
          getter disposition : String?
          getter filename : String?
          getter charset : String?
          getter cte : String
          getter children : Array(Entity)

          def initialize(@headers, @body, @content_type, @params, @disposition, @filename,
                         @charset, @cte, @children = [] of Entity)
          end
        end

        class Selection
          property body : Entity? = nil
          property? body_html : Bool = false
          getter attachments : Array(AttachmentCandidate) = [] of AttachmentCandidate
        end

        record AttachmentCandidate, entity : Entity, disposition : String

        def self.displayable_text?(entity : Entity) : Bool
          return false unless entity.children.empty?
          if disposition = entity.disposition
            return false unless disposition == "inline"
          end
          entity.content_type == "text/plain" || entity.content_type == "text/html"
        end

        # ameba:disable Metrics/CyclomaticComplexity — 按行扫描 boundary/闭合/尾随空白，分支即 MIME 边界规则
        def self.split_multipart(bytes : Bytes, boundary : String, warnings : Array(String)) : Array(Bytes)
          parts = [] of Bytes
          delim = "--#{boundary}".to_slice
          closing = "--#{boundary}--".to_slice
          pos = 0
          in_part = false
          part_start = 0
          found_any = false
          closed = false
          while pos <= bytes.size
            line_end = Mime.find_byte(bytes, '\n'.ord.to_u8, pos)
            content_end = line_end || bytes.size
            content_end -= 1 if content_end > pos && bytes[content_end - 1] == '\r'.ord.to_u8
            line = bytes[pos...content_end]
            is_closing = Mime.bytes_starts_with?(line, 0, closing) && Mime.whitespace_only?(line[closing.size...line.size])
            is_delim = !is_closing && Mime.bytes_starts_with?(line, 0, delim) && Mime.whitespace_only?(line[delim.size...line.size])
            if is_delim || is_closing
              if in_part
                end_pos = pos
                if end_pos >= part_start + 2 && bytes[end_pos - 2] == '\r'.ord.to_u8 && bytes[end_pos - 1] == '\n'.ord.to_u8
                  end_pos -= 2
                elsif end_pos > part_start && bytes[end_pos - 1] == '\n'.ord.to_u8
                  end_pos -= 1
                end
                parts << bytes[part_start...end_pos] if end_pos > part_start
              end
              found_any = true
              if is_closing
                closed = true
                in_part = false
                break
              end
              in_part = true
              part_start = line_end ? line_end + 1 : bytes.size
            end
            break if line_end.nil?
            pos = line_end + 1
          end
          if found_any
            if in_part && !closed
              parts << bytes[part_start...bytes.size] if bytes.size > part_start
              warnings << "multipart missing closing boundary"
            end
          else
            warnings << "multipart boundary not found"
          end
          parts
        end

        def self.parse_parameterized(raw : String) : {String, Hash(String, String)}
          value = Mime.header_string(raw.to_slice).strip
          parts = [] of String
          current = String::Builder.new
          in_quote = false
          escaped = false
          value.each_char do |character|
            if escaped
              current << character
              escaped = false
              next
            end
            if in_quote
              if character == '\\'
                escaped = true
              elsif character == '"'
                in_quote = false
              else
                current << character
              end
            else
              case character
              when '"'
                in_quote = true
              when ';'
                parts << current.to_s
                current = String::Builder.new
              else
                current << character
              end
            end
          end
          parts << current.to_s
          head = parts[0]?.try(&.strip.downcase) || ""
          params = {} of String => String
          parts[1..].each do |part|
            kv = part.split('=', 2)
            next if kv.size < 2
            key = kv[0].strip.downcase
            next if key.empty?
            params[key] = kv[1].strip
          end
          {head, params}
        end

        def self.decode_filename(params : Hash(String, String), warnings : Array(String)) : String?
          if raw_star = params["filename*"]?
            if decoded = decode_rfc2231_filename(raw_star, warnings)
              return decoded
            end
          end
          raw = params["filename"]? || params["name"]?
          return unless raw
          decoded = Mime.decode_rfc2047(Mime.header_string(raw.to_slice), warnings).strip
          decoded.empty? ? nil : decoded
        end

        def self.decode_rfc2231_filename(raw : String, warnings : Array(String)) : String?
          pieces = raw.split("'", 3)
          return unless pieces.size == 3
          charset = pieces[0].strip
          encoded = pieces[2]
          bytes = percent_decode_bytes(encoded)
          decoded = decode_charset(bytes, charset.empty? ? nil : charset, warnings)
          return if decoded.unsupported
          if marker = decoded.marker
            warnings << marker
          end
          text = decoded.text.strip
          text.empty? ? nil : text
        end

        def self.percent_decode_bytes(text : String) : Bytes
          io = IO::Memory.new
          bytes = text.to_slice
          i = 0
          while i < bytes.size
            byte = bytes[i]
            if byte == '%'.ord.to_u8 && i + 2 < bytes.size
              hi = hex_value(bytes[i + 1])
              lo = hex_value(bytes[i + 2])
              if hi >= 0 && lo >= 0
                io.write_byte(((hi << 4) | lo).to_u8)
                i += 3
                next
              end
            end
            io.write_byte(byte)
            i += 1
          end
          io.to_slice
        end

        def self.hex_value(byte : UInt8) : Int32
          case byte
          when 48_u8..57_u8  then (byte - 48_u8).to_i32
          when 65_u8..70_u8  then (byte - 55_u8).to_i32
          when 97_u8..102_u8 then (byte - 87_u8).to_i32
          else                    -1
          end
        end

        def self.decode_cte(bytes : Bytes, cte : String, warnings : Array(String)) : Bytes
          case cte
          when "", "7bit", "8bit", "binary"
            bytes
          when "base64"
            decoded, invalid = decode_base64_lenient(bytes)
            warnings << "invalid base64 data" if invalid
            decoded
          when "quoted-printable"
            decoded, invalid = decode_quoted_printable(bytes)
            warnings << "invalid quoted-printable data" if invalid
            decoded
          else
            label = Mime.sanitize_label(cte)
            warnings << "unknown content-transfer-encoding: #{label}"
            bytes
          end
        end

        def self.decode_base64_lenient(bytes : Bytes) : {Bytes, Bool}
          io = IO::Memory.new
          buffer = 0_u64
          bits = 0
          invalid = false
          padding = false
          bytes.each do |byte|
            next if byte == 32_u8 || byte == 9_u8 || byte == 13_u8 || byte == 10_u8
            if byte == '='.ord.to_u8
              padding = true
              next
            end
            invalid = true if padding
            value = base64_value(byte)
            if value < 0
              invalid = true
              next
            end
            buffer = (buffer << 6) | value.to_u64
            bits += 6
            while bits >= 8
              bits -= 8
              io.write_byte(((buffer >> bits) & 0xFF_u64).to_u8)
            end
            buffer &= ((1_u64 << bits) - 1) if bits > 0
          end
          invalid = true if bits >= 6
          {io.to_slice, invalid}
        end

        def self.base64_value(byte : UInt8) : Int32
          case byte
          when 65_u8..90_u8  then (byte - 65_u8).to_i32
          when 97_u8..122_u8 then (byte - 71_u8).to_i32
          when 48_u8..57_u8  then (byte + 4_u8).to_i32
          when 43_u8         then 62
          when 47_u8         then 63
          else                    -1
          end
        end

        def self.decode_quoted_printable(bytes : Bytes) : {Bytes, Bool}
          io = IO::Memory.new
          invalid = false
          i = 0
          while i < bytes.size
            byte = bytes[i]
            if byte == '='.ord.to_u8
              if i + 1 < bytes.size && bytes[i + 1] == '\r'.ord.to_u8 &&
                 i + 2 < bytes.size && bytes[i + 2] == '\n'.ord.to_u8
                i += 3
                next
              elsif i + 1 < bytes.size && bytes[i + 1] == '\n'.ord.to_u8
                i += 2
                next
              elsif i + 2 < bytes.size
                hi = hex_value(bytes[i + 1])
                lo = hex_value(bytes[i + 2])
                if hi >= 0 && lo >= 0
                  io.write_byte(((hi << 4) | lo).to_u8)
                  i += 3
                  next
                end
              end
              invalid = true
              io.write_byte(byte)
              i += 1
            else
              io.write_byte(byte)
              i += 1
            end
          end
          {io.to_slice, invalid}
        end

        record DecodedText, text : String, marker : String?, unsupported : Bool

        def self.sanitize_label(raw : String) : String
          cleaned = String.build do |io|
            count = 0
            raw.each_char do |character|
              code = character.ord
              if label_char?(code)
                break if count >= CHARSET_LABEL_MAX
                if code >= 65 && code <= 90
                  io << (code + 32).chr
                else
                  io << character
                end
                count += 1
              end
            end
          end
          cleaned.empty? ? "unknown" : cleaned
        end

        def self.label_char?(code : Int32) : Bool
          (code >= 48 && code <= 57) || (code >= 65 && code <= 90) ||
            (code >= 97 && code <= 122) || code == 46 || code == 95 || code == 45
        end

        # ameba:disable Metrics/CyclomaticComplexity — charset 别名闭集分派，每个 when 即一个编码族
        def self.decode_charset(bytes : Bytes, charset : String?, warnings : Array(String)) : DecodedText
          raw_label = charset.try(&.strip) || ""
          label = raw_label.empty? ? "utf-8" : Mime.sanitize_label(raw_label)
          case label
          when "utf-8", "utf8", "utf_8", "unicode-1-1-utf-8"
            decode_utf8(bytes, label)
          when "us-ascii", "ascii", "ansi_x3.4-1968", "iso-ir-6", "us", "cp367", "csascii"
            decode_ascii(bytes, label)
          when "iso-8859-1", "iso8859-1", "iso_8859-1", "latin1", "latin-1", "l1", "cp819", "ibm819"
            DecodedText.new(decode_latin1(bytes), nil, false)
          when "windows-1252", "cp1252", "win-1252", "x-cp1252", "ms-ansi"
            decode_cp1252(bytes, label)
          when "gb2312", "gbk", "gb18030", "gb_2312-80", "csgb2312", "x-gbk", "cp936", "ms936", "gb2312-80", "chinese"
            decode_legacy(bytes, "GB18030", label, 4)
          when "big5", "big5-hkscs", "cp950", "ms950", "x-x-big5"
            decode_legacy(bytes, "Big5", label, 2)
          when "shift_jis", "shift-jis", "sjis", "x-sjis", "ms_kanji", "csshiftjis", "cp932", "windows-31j"
            decode_legacy(bytes, "Shift_JIS", label, 2)
          when "euc-jp", "x-euc-jp"
            decode_legacy(bytes, "EUC-JP", label, 3)
          when "euc-kr", "ks_c_5601-1987", "cp949", "ms949", "korean"
            decode_legacy(bytes, "EUC-KR", label, 2)
          when "windows-1251", "cp1251"
            decode_legacy(bytes, "Windows-1251", label, 1)
          when "koi8-r", "koi8r"
            decode_legacy(bytes, "KOI8-R", label, 1)
          when "windows-1250", "cp1250"
            decode_legacy(bytes, "Windows-1250", label, 1)
          when "iso-8859-15", "iso8859-15", "latin9"
            decode_legacy(bytes, "ISO-8859-15", label, 1)
          else
            raw = String.new(bytes)
            text = raw.valid_encoding? ? raw : raw.scrub
            marker = "[mail charset unsupported: #{label}; body scrubbed]"
            DecodedText.new(text, marker, true)
          end
        end

        def self.decode_utf8(bytes : Bytes, label : String) : DecodedText
          raw = String.new(bytes)
          if raw.valid_encoding?
            DecodedText.new(raw, nil, false)
          else
            DecodedText.new(raw.scrub, "[mail charset #{label}: invalid bytes replaced]", false)
          end
        end

        def self.decode_ascii(bytes : Bytes, label : String) : DecodedText
          invalid = false
          text = String.build do |io|
            bytes.each do |byte|
              if byte <= 127_u8
                io.write_byte(byte)
              else
                invalid = true
                io << '\uFFFD'
              end
            end
          end
          marker = invalid ? "[mail charset #{label}: invalid bytes replaced]" : nil
          DecodedText.new(text, marker, false)
        end

        def self.decode_latin1(bytes : Bytes) : String
          String.build do |io|
            bytes.each { |byte| io << byte.to_i32.chr }
          end
        end

        def self.decode_cp1252(bytes : Bytes, label : String) : DecodedText
          invalid = false
          text = String.build do |io|
            bytes.each do |byte|
              code = cp1252_codepoint(byte.to_i32)
              if code.nil?
                invalid = true
                io << '\uFFFD'
              else
                io << code.chr
              end
            end
          end
          marker = invalid ? "[mail charset #{label}: invalid bytes replaced]" : nil
          DecodedText.new(text, marker, false)
        end

        def self.cp1252_codepoint(byte : Int32) : Int32?
          return byte if byte < 0x80 || byte >= 0xA0
          CP1252_EXTRA[byte]?
        end

        def self.decode_legacy(bytes : Bytes, encoding : String, label : String, max_unit : Int32) : DecodedText
          if text = strict_convert(bytes, encoding)
            return DecodedText.new(text, nil, false)
          end
          unless iconv_supported?(encoding)
            raw = String.new(bytes)
            text = raw.valid_encoding? ? raw : raw.scrub
            marker = "[mail charset unsupported: #{label}; body scrubbed]"
            return DecodedText.new(text, marker, true)
          end
          text = scrub_legacy(bytes, encoding, max_unit)
          DecodedText.new(text, "[mail charset #{label}: invalid bytes replaced]", false)
        end

        def self.strict_convert(bytes : Bytes, encoding : String) : String?
          String.new(bytes, encoding)
        rescue ::ArgumentError | ::RuntimeError
          nil
        end

        def self.iconv_supported?(encoding : String) : Bool
          !strict_convert(Bytes.empty, encoding).nil?
        end

        def self.scrub_legacy(bytes : Bytes, encoding : String, max_unit : Int32) : String
          String.build do |io|
            i = 0
            while i < bytes.size
              byte = bytes[i]
              if byte < 0x80_u8
                io.write_byte(byte)
                i += 1
                next
              end
              matched = false
              len = 1
              while len <= max_unit && i + len <= bytes.size
                slice = bytes[i, len]
                if text = strict_convert(slice, encoding)
                  io << text
                  i += len
                  matched = true
                  break
                end
                len += 1
              end
              unless matched
                io << '\uFFFD'
                i += 1
              end
            end
          end
        end

        def self.decode_rfc2047(input : String, warnings : Array(String)) : String
          return input unless input.includes?("=?")
          bytes = input.to_slice
          out = String::Builder.new
          last_end = 0
          last_was_encoded = false
          i = 0
          while i < bytes.size
            if bytes[i] == 61_u8 && i + 1 < bytes.size && bytes[i + 1] == 63_u8
              if word = parse_encoded_word(bytes, i, warnings)
                decoded, finish = word
                gap = bytes[last_end...i]
                if decoded
                  unless last_was_encoded && Mime.whitespace_only?(gap)
                    out.write(gap)
                  end
                  out << decoded
                  last_was_encoded = true
                else
                  out.write(gap)
                  out.write(bytes[i...finish])
                  last_was_encoded = false
                end
                last_end = finish
                i = finish
                next
              end
            end
            i += 1
          end
          out.write(bytes[last_end...bytes.size])
          out.to_s
        end

        # ameba:disable Metrics/CyclomaticComplexity — RFC 2047 encoded-word 语法校验 + B/Q 解码 + 坏词原样保留
        def self.parse_encoded_word(bytes : Bytes, start : Int32, warnings : Array(String)) : {String?, Int32}?
          q1 = Mime.find_byte(bytes, '?'.ord.to_u8, start + 2)
          return unless q1
          charset_bytes = bytes[start + 2...q1]
          return if charset_bytes.empty? || has_whitespace?(charset_bytes)
          q2 = Mime.find_byte(bytes, '?'.ord.to_u8, q1 + 1)
          return unless q2
          encoding_bytes = bytes[q1 + 1...q2]
          return unless encoding_bytes.size == 1
          encoding = encoding_bytes[0]
          return unless encoding == 66_u8 || encoding == 98_u8 || encoding == 81_u8 || encoding == 113_u8
          j = q2 + 1
          finish : Int32? = nil
          while j + 1 < bytes.size
            if bytes[j] == 63_u8 && bytes[j + 1] == 61_u8
              finish = j + 2
              break
            end
            j += 1
          end
          finish = finish || return
          encoded = bytes[q2 + 1...(finish - 2)]
          return if has_whitespace?(encoded)
          decoded_bytes = if encoding == 66_u8 || encoding == 98_u8
                            bytes_decoded, invalid = decode_base64_lenient(encoded)
                            return {nil, finish} if invalid
                            bytes_decoded
                          else
                            decode_rfc2047_q(encoded) || return {nil, finish}
                          end
          charset = Mime.header_string(charset_bytes).split('*', 2).first
          decoded = decode_charset(decoded_bytes, charset, warnings)
          return {nil, finish} if decoded.unsupported
          if marker = decoded.marker
            warnings << marker
          end
          {decoded.text, finish}
        end

        def self.has_whitespace?(bytes : Bytes) : Bool
          bytes.each do |byte|
            return true if byte == 32_u8 || byte == 9_u8 || byte == 13_u8 || byte == 10_u8
          end
          false
        end

        def self.decode_rfc2047_q(bytes : Bytes) : Bytes?
          io = IO::Memory.new
          i = 0
          while i < bytes.size
            byte = bytes[i]
            if byte == '_'.ord.to_u8
              io.write_byte(32_u8)
              i += 1
            elsif byte == '='.ord.to_u8
              return if i + 2 >= bytes.size
              hi = hex_value(bytes[i + 1])
              lo = hex_value(bytes[i + 2])
              return if hi < 0 || lo < 0
              io.write_byte(((hi << 4) | lo).to_u8)
              i += 3
            else
              io.write_byte(byte)
              i += 1
            end
          end
          io.to_slice
        end
      end
    end
  end
end
