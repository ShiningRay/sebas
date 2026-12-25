require "socket"
require "openssl"
require "../../log"
require "./mime"

# email 渠道（M0-WP4）：最小 IMAP4rev1 客户端 + IDLE（RFC 2177）。
# 范围：LOGIN/SELECT/IDLE/DONE/NOOP/UID SEARCH/FETCH(整封 PEEK)/LOGOUT。
# IDLE 每 ≤29 分钟重发（渠道笔记 c1）：底层 socket read_timeout 兜底，超时返回 nil
# 由调用方重发 IDLE（NAT 掐空闲 TCP 的应用层心跳等价物）。
module Sebas
  module Channels
    module Email
      class ImapError < ::Exception; end

      # 读超时（IDLE 等待窗口耗尽）——不破坏连接，可继续发命令
      class ImapTimeout < ::Exception; end

      # 兼容包装：uid 是 IMAP 定位符，其余字段由 Mime::ParsedMail 投影；adapter
      # 只消费 parsed（新解析器），旧调用方可继续读 from/subject/body。
      record MailSummary, uid : String, from : String, subject : String, body : String,
        parsed : Mime::ParsedMail? = nil,
        raw : String? = nil

      class ImapClient
        Log = Sebas::Log.for("channels.email.imap")

        @io : ::IO

        # 底层 TCP socket：IDLE 需要按剩余窗口动态调读超时（整体 deadline 与
        # 收尾期限分离），TLS 包装层的 read_timeout 不能单独表达「读完这一段」。
        @socket : ::TCPSocket

        # 连接是否仍可复用：收尾超时/服务端拒绝 IDLE 后置 false，调用方必须重连
        # 而不是在原连接上重发 IDLE（否则会卡在半收尾的协议状态里）。
        @usable : Bool = true

        getter? usable : Bool

        getter last_uidvalidity : String?

        # SELECT 响应里的 UIDNEXT：下一个将要分配的 UID。调用方用它跳过既有邮件历史
        # （RFC 3501 §7.3.1），否则从 0 起步会把整个 INBOX 当新邮件重放。
        getter last_uidnext : Int64?

        # 单批拉取上限：超过时调用方须继续取下一批，否则新邮件会被积压挤住。
        FETCH_BATCH = 10
        # 原件留存体积上限缺省值（与 InboundRawConfig::DEFAULT_MESSAGE_BYTES 同口径）。
        DEFAULT_MAX_MESSAGE_BYTES = 26_214_400
        HEADER_FIELDS             = "BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE MESSAGE-ID IN-REPLY-TO)]"

        # 取信预检上限（M12.3-WP3 #1040）：每个 UID 先取 RFC822.SIZE，超过上限
        # 时不发 BODY.PEEK[]（enabled 与否都生效），只取必需头部产头部占位。
        property max_message_bytes : Int32 = DEFAULT_MAX_MESSAGE_BYTES

        def initialize(host : String, port : Int32, user : String, password : String,
                       tls : Bool = true, connect_timeout : Time::Span = 15.seconds,
                       read_timeout : Time::Span = 30.minutes,
                       max_message_bytes : Int32 = DEFAULT_MAX_MESSAGE_BYTES)
          @user = user
          @password = password
          @tls = tls
          @last_uidvalidity = nil
          @last_uidnext = nil
          @next_tag = 0
          @max_message_bytes = max_message_bytes
          @socket, @io = ImapClient.dial_pair(host, port, tls, connect_timeout, read_timeout)
        end

        def self.dial_pair(host : String, port : Int32, tls : Bool,
                           connect_timeout : Time::Span, read_timeout : Time::Span) : Tuple(::TCPSocket, ::IO)
          socket : TCPSocket? = nil
          begin
            socket = TCPSocket.new(host, port, connect_timeout)
            socket.read_timeout = read_timeout
            socket.sync = true
            io = tls ? OpenSSL::SSL::Socket::Client.new(socket, hostname: host).as(::IO) : socket.as(::IO)
            greeting = read_line_io(io)
            raise ImapError.new("imap greeting not OK: #{greeting}") unless greeting.includes?("OK")
            Log.debug { "imap greeting: #{greeting}" }
            {socket, io}
          rescue ex : ::Exception
            # 握手/问候阶段失败同样要关 socket：半开连接若不关，上层每轮重连
            # 都会泄漏一个 fd（TLS 升级失败时只能关原始 socket）。
            socket.try(&.close) rescue nil
            raise ImapError.new("imap connect failed: #{ex.message}")
          end
        end

        def self.read_line_io(io : ::IO) : String
          line = io.gets
          raise ImapError.new("imap connection closed") if line.nil?
          line.chomp
        rescue IO::TimeoutError
          raise ImapTimeout.new("imap read timeout")
        end

        def login : Nil
          resp = run("LOGIN \"#{@user}\" \"#{@password}\"")
          raise ImapError.new("imap login rejected: #{resp["status"]}") unless resp["status"].to_s.includes?("OK")
        end

        def select(mailbox : String = "INBOX") : Nil
          resp = run("SELECT #{mailbox}")
          raise ImapError.new("imap select failed: #{resp["status"]}") unless resp["status"].to_s.includes?("OK")
          @last_uidvalidity = resp["uidvalidity"]?.try(&.to_s)
          @last_uidnext = resp["uidnext"]?.try(&.to_s.to_i64?)
        end

        # 一轮 IDLE 的结果（§5.4 差距表第 1–3 项）：
        # - event：触发退出的未标记事件行（EXISTS/EXPUNGE/FLAGS）；到点无事件为 nil
        # - responsive：窗口内是否收到过任何服务端行（含 DONE 的 tagged 应答）。
        #   零响应即「假活」——Gmail 静默失效时连接看着正常、却再也不推任何东西
        # - finish_ok：DONE 收尾是否在期限内拿到 tagged 应答；false 表示连接不可再用
        record IdleOutcome, event : String?, responsive : Bool, finish_ok : Bool

        # 收尾期限与整体 deadline 分离：DONE 之后服务端可能同样装死，
        # 不能无限 read_line 把整个会话卡在收尾阶段。
        IDLE_FINISH_TIMEOUT = 30.seconds

        # 进入 IDLE：从发出 IDLE 到 DONE 收尾完成全程受 deadline 约束（§5.4：
        # ≤29 分钟）。返回事件行；到点无事件返回 event=nil，由调用方按届重发。
        def idle(deadline : Time::Span = 29.minutes,
                 finish_timeout : Time::Span = IDLE_FINISH_TIMEOUT) : IdleOutcome
          tag = "I#{next_tag}"
          write_command("#{tag} IDLE")
          line = read_line
          unless line.starts_with?("+") # 服务端拒绝 idling：连接状态已不可信
            @usable = false
            return IdleOutcome.new(nil, true, false)
          end
          started = Time.instant
          untagged_seen = false
          loop do
            remaining = deadline - (Time.instant - started)
            if remaining <= Time::Span.zero
              ok = finish_idle(tag, finish_timeout)
              return IdleOutcome.new(nil, untagged_seen || ok, ok)
            end
            set_read_timeout(remaining)
            begin
              untagged = read_line
            rescue ImapTimeout
              # 窗口读超时：可能整窗零响应（假活），也可能只是没邮件。
              # DONE 的 tagged 应答算一次响应——正常无邮件时它总会回来。
              ok = finish_idle(tag, finish_timeout)
              return IdleOutcome.new(nil, untagged_seen || ok, ok)
            end
            untagged_seen = true
            if untagged.includes?("EXISTS") || untagged.includes?("EXPUNGE") || untagged.includes?("FLAGS")
              return IdleOutcome.new(untagged, true, finish_idle(tag, finish_timeout))
            end
          end
        end

        # 有界收尾：DONE 后只在 finish_timeout 内等 tagged 应答。
        # 超时/异常一律置连接不可用并返回 false——调用方重连，不在原连接重发 IDLE
        # （旧实现 abort_idle 静默吞异常，调用方以为连接还好，继续在上面 IDLE）。
        private def finish_idle(tag : String, finish_timeout : Time::Span) : Bool
          set_read_timeout(finish_timeout)
          write_command("DONE")
          loop do
            line = read_line
            return true if line.starts_with?(tag)
          end
        rescue ::Exception
          Log.error { "imap idle finish failed: no tagged response within #{finish_timeout}" }
          @usable = false
          false
        end

        # IDLE 读超时按「剩余窗口」逐次设定：整体 deadline 由调用方传入，
        # 这里只负责让每次 read 不超过剩余时间。
        private def set_read_timeout(span : Time::Span) : Nil
          @socket.read_timeout = span > Time::Span.zero ? span : 1.milliseconds
        end

        # 拉取 uid > since_uid 的整封邮件（BODY.PEEK[] 不动 \Seen）
        def fetch_since(since_uid : String, max_messages : Int32 = 10) : Array(MailSummary)
          resp = run("UID SEARCH UID #{since_uid}:*")
          status = resp["status"].to_s
          raise ImapError.new("imap search failed: #{status}") unless status.includes?("OK")
          uids = resp["uids"].as?(Array(String)) || [] of String
          fetched = [] of MailSummary
          uids.map(&.to_i64).sort!.each do |uid|
            next unless uid > since_uid.to_i64
            break if fetched.size >= max_messages
            mail = fetch_uid(uid.to_s)
            fetched << mail if mail
          end
          fetched.compact
        end

        # M12.3-WP3 #1040：先读 RFC822.SIZE 再决定是否完整取信。
        # - 超限（> max_message_bytes）：只取头部字段并产出头部占位 MailSummary
        #   （raw=nil，adapter 不写原件/不建索引）；不发送 BODY.PEEK[]。
        # - 上限内：维持原完整 BODY.PEEK[] 路径。
        # - 缺 RFC822.SIZE：保守不整封读入，改走头部占位路径；若服务端在 SIZE
        #   查询里异常附带完整字面量（旧 FakeImapServer 口径），直接复用该响应，
        #   不再发第二次 FETCH。
        def fetch_uid(uid : String) : MailSummary?
          size_resp = run("UID FETCH #{uid} (RFC822.SIZE UID)")
          size = parse_fetch_size(size_resp)
          unexpected_raw = size_resp["body"].to_s
          if size.nil? && !unexpected_raw.empty?
            return full_mail(uid, unexpected_raw)
          end
          limit = @max_message_bytes
          if size && size > limit
            headers = fetch_headers(uid)
            return placeholder_mail(uid, headers, size, limit)
          end
          if size.nil?
            headers = fetch_headers(uid)
            return placeholder_mail(uid, headers, nil, limit)
          end
          full_raw = fetch_full_body(uid)
          return if full_raw.empty?
          full_mail(uid, full_raw)
        end

        private def fetch_full_body(uid : String) : String
          resp = run("UID FETCH #{uid} (BODY.PEEK[] UID)")
          resp["body"].to_s
        end

        private def fetch_headers(uid : String) : String
          resp = run("UID FETCH #{uid} (#{HEADER_FIELDS} UID)")
          resp["body"].to_s
        end

        private def full_mail(uid : String, raw : String) : MailSummary
          parsed = parse_message(raw, uid)
          MailSummary.new(uid, parsed.from, parsed.subject, Mime.render_body(parsed), parsed, raw)
        end

        private def parse_fetch_size(resp : Hash(String, String | Array(String))) : Int64?
          if value = resp["size"]?.try(&.to_s)
            parsed = value.to_i64?
            return parsed if parsed
          end
          text = "#{resp["untagged"]?}\n#{resp["status"]?}"
          if match = text.match(/RFC822\.SIZE\s+(\d+)/i)
            return match[1].to_i64?
          end
          nil
        end

        # 头部占位：复用 WP1 头解码（RFC 2047/规范化）产出合法 UTF-8 的
        # ParsedMail；正文说明原大小/上限与未下载原因，raw=nil。
        private def placeholder_mail(uid : String, headers : String, size : Int64?, limit : Int32) : MailSummary
          header_raw = headers.empty? ? "" : headers
          if !header_raw.empty? && !header_raw.includes?("\r\n\r\n") && !header_raw.includes?("\n\n")
            header_raw += "\r\n\r\n"
          end
          decoded = parse_message(header_raw, uid)
          size_text = size ? "#{size} bytes" : "unknown (RFC822.SIZE missing)"
          text = String.build do |io|
            io << "[mail size precheck] original size: #{size_text}; limit: #{limit} bytes; " \
                  "body and attachments were not downloaded（正文与附件未下载）"
            io << "\nFrom: #{decoded.from}" unless decoded.from.empty?
            io << "\nSubject: #{decoded.subject}" unless decoded.subject.empty?
          end
          placeholder = Mime::ParsedMail.new(
            from: decoded.from,
            from_display: decoded.from_display,
            subject: decoded.subject,
            date: decoded.date,
            message_id: decoded.message_id,
            in_reply_to: decoded.in_reply_to,
            references: decoded.references,
            text: text,
            html: "",
            attachments: [] of Mime::Attachment,
            warnings: decoded.warnings,
          )
          MailSummary.new(uid, placeholder.from, placeholder.subject,
            Mime.render_body(placeholder), placeholder, nil)
        end

        def noop : Nil
          run("NOOP")
        end

        # 收尾尽力而为，永不抛出：调用方在 ensure 里紧跟 close，任何异常都会
        # 在 close 之前中断 ensure，把正常收尾变成连接泄漏。服务端先行断开、
        # 写入被重置都属预期（logout 之后本就要关连接）。
        def logout : Nil
          run("LOGOUT")
        rescue ::Exception
          nil
        end

        def close : Nil
          @io.close
        rescue ::Exception
          nil
        end

        private def run(command : String) : Hash(String, String | Array(String))
          tag = "A#{next_tag}"
          write_command("#{tag} #{command}")
          read_response(tag)
        end

        # 命令行尾必须是 CRLF（RFC 3501 §2.2）：Gmail/Qq/Outlook 对只有 LF 的
        # 命令行不响应，表现为读超时（IO#puts 写单个 "\n"）。
        private def write_command(line : String) : Nil
          @io.print(line, "\r\n")
          @io.flush
        end

        private def read_response(tag : String) : Hash(String, String | Array(String))
          result = Hash(String, String | Array(String)).new
          untagged = [] of String
          buffer = IO::Memory.new
          loop do
            line = read_line
            if line.starts_with?(tag)
              result["status"] = line.sub(tag, "").strip
              result["untagged"] = untagged.join("\n")
              result["body"] = buffer.to_s
              parse_extras(untagged, result)
              return result
            end
            if literal_size = literal_pending?(line)
              chunk = read_exact(literal_size)
              buffer << chunk
              untagged << line
            else
              untagged << line
            end
          end
        end

        private def parse_extras(untagged : Array(String), result : Hash(String, String | Array(String))) : Nil
          untagged.each do |line|
            if uid_list = line.match(/^\* SEARCH(.*)$/)
              result["uids"] = uid_list[1].split(" ").reject(&.empty?)
            elsif uv = line.match(/UIDVALIDITY (\d+)/)
              result["uidvalidity"] = uv[1]
            elsif un = line.match(/UIDNEXT (\d+)/)
              result["uidnext"] = un[1]
            elsif sz = line.match(/RFC822\.SIZE (\d+)/i)
              result["size"] = sz[1]
            end
          end
        end

        private def literal_pending?(line : String) : Int32?
          m = line.match(/\{(\d+)\}\r?$/)
          m.try(&.[1].to_i)
        end

        private def read_exact(size : Int32) : String
          String.build(size) do |builder|
            buffer = Bytes.new(4096)
            remaining = size
            while remaining > 0
              n = @io.read(buffer[0, Math.min(buffer.size, remaining)])
              raise ImapError.new("imap closed inside literal") if n.zero?
              builder.write(buffer[0, n])
              remaining -= n
            end
          end
        rescue IO::TimeoutError
          raise ImapTimeout.new("imap read timeout inside literal")
        end

        private def read_line : String
          ImapClient.read_line_io(@io)
        end

        @next_tag = 0

        private def next_tag : Int32
          @next_tag += 1
          @next_tag
        end

        # M12.3-WP1 #1038：`ImapClient#parse_message` 改用纯 Mime 解析器并返回
        # ParsedMail（不再读顶层 CTE、不再按 boundary 字符串切段、不再 chr 解码）。
        # uid 参数仅为兼容旧内部调用保留，不进入 ParsedMail。
        def parse_message(raw : String, _uid : String = "") : Mime::ParsedMail
          Mime.parse(raw)
        end
      end
    end
  end
end
