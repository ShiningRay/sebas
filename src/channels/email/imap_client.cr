require "socket"
require "openssl"
require "../../log"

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

      record MailSummary, uid : String, from : String, subject : String, body : String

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

        def initialize(host : String, port : Int32, user : String, password : String,
                       tls : Bool = true, connect_timeout : Time::Span = 15.seconds,
                       read_timeout : Time::Span = 30.minutes)
          @user = user
          @password = password
          @tls = tls
          @last_uidvalidity = nil
          @last_uidnext = nil
          @next_tag = 0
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

        def fetch_uid(uid : String) : MailSummary?
          resp = run("UID FETCH #{uid} (BODY.PEEK[] UID)")
          raw = resp["body"].to_s
          return if raw.empty?
          parse_message(raw, uid)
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

        # ---- 极简 MIME：拆头部/正文，text/plain 直用，multipart 取首个 text/plain ----
        private def parse_message(raw : String, uid : String) : MailSummary
          header_end = raw.index("\r\n\r\n") || raw.index("\n\n") || 0
          header_part = raw[0...header_end]
          body_part = raw[header_end..].lstrip("\r\n")
          headers = Hash(String, String).new
          last_key = ""
          header_part.each_line do |line|
            if m = line.match(/^([A-Za-z0-9-]+):\s*(.*)$/)
              headers[m[1].downcase] = m[2]
              last_key = m[1].downcase
            elsif !last_key.empty? && line.starts_with?(" ")
              headers[last_key] += " #{line.strip}" # 折叠续行
            end
          end
          from = extract_address(headers["from"]? || "")
          subject = headers["subject"]? || ""
          body = extract_body(headers, body_part).rstrip("\r\n")
          MailSummary.new(uid, from, subject, body)
        end

        private def extract_address(header : String) : String
          if m = header.match(/<([^>]+)>/)
            m[1]
          else
            header.strip
          end
        end

        private def extract_body(headers : Hash(String, String), body : String) : String
          content_type = headers["content-type"]? || ""
          encoding = (headers["content-transfer-encoding"]? || "").downcase
          if content_type.includes?("boundary=")
            boundary = content_type[/boundary="?([^";]+)"?/, 1]
            part = first_text_part(body, boundary)
            return decode_body(part, encoding) if part
            return body
          end
          decode_body(body, encoding)
        end

        private def first_text_part(body : String, boundary : String) : String?
          body.split("--#{boundary}").find(&.includes?("text/plain")).try do |part|
            content = part.split("\r\n\r\n", 2)
            content[1]? || content[0]?
          end
        end

        private def decode_body(body : String, encoding : String) : String
          case encoding
          when "base64" then Base64.decode_string(body.gsub(/\s+/m, ""))
          when "quoted-printable"
            body.gsub(/=\r?\n/, "").gsub(/=([0-9A-Fa-f]{2})/) { |_, match| match[1].to_i(16).chr.to_s }
          else
            body
          end
        end
      end
    end
  end
end
