require "../../platform/bus/bus"
require "../base"
require "./imap_client"
require "./mime"
require "./smtp_client"
require "./reconnect_backoff"
require "../common/token_provider"
require "../common/markdown"
require "../../platform/config/schema"
require "../../platform/store/store"

# email 渠道适配器（M0-WP4）：IMAP IDLE 收信 → InboundMessage 入总线；SMTP 出站。
# fiber-per-account（§4.1）；IDLE ≤29min 重发；UIDVALIDITY 变化全量重扫口径留 M1 补。
module Sebas
  module Channels
    module Email
      class EmailChannelAdapter < ChannelAdapter
        Log = Sebas::Log.for("channels.email")

        getter health : String

        # 收信游标（进程内）：与记录它时的 UIDVALIDITY 绑定。UID 只在同一
        # UIDVALIDITY 下跨会话可比（RFC 3501 §2.3.1.1），服务端一旦换命名空间，
        # 旧游标会屏蔽新编号的邮件，必须作废重建。
        # - 首次连接：以 SELECT 的 UIDNEXT - 1 为基线，跳过既有历史——否则整个
        #   INBOX 会被逐封当新邮件重放进总线并逐封回信。
        # - 同 UIDVALIDITY 重连：沿用已推进的游标补收，断线窗口内的邮件不丢。
        # - UIDVALIDITY 变化：游标作废，重新以新命名空间的 UIDNEXT 为基线。
        # 进程重启后基线重新建立，停机期间收到的邮件不补投（持久化游标待 M1）。
        @last_uid : Int64? = nil
        @cursor_uidvalidity : String? = nil
        # 重连退避（§5.4）：5s→10s→20s→40s→60s 封顶，±20% 抖动，SELECT 成功后重置。
        # 认证失败（NO AUTHENTICATIONFAILED 等）也走同一退避——坏凭据下每 5 秒
        # 重试一次既没收益又刷日志；封顶 60s 后仍持续重试，凭据修复后自动恢复。
        @backoff : ReconnectBackoff
        # 原件留存快照（启动/热更新/账号新建或轮换三路径传入同一 Config 值对象）；
        # 热更新只替换快照引用，下一次收信生效。
        property inbound_raw : Platform::Config::InboundRawConfig
        @store : Platform::Store::Store?
        @raw_data_dir : Path?

        def initialize(account : Platform::Config::EmailAccount, @bus : Platform::Bus::Bus,
                       provider : Common::TokenProvider? = nil, idle_poll : Time::Span = 29.minutes,
                       imap_host : String? = nil, imap_port : Int32 = 993, imap_tls : Bool = true,
                       smtp_host : String? = nil, smtp_port : Int32? = nil, smtp_tls : String? = nil,
                       backoff : Time::Span = 5.seconds, max_backoff : Time::Span = 60.seconds,
                       backoff_jitter : Float64 = 0.2,
                       sleeper : Proc(Time::Span, Nil)? = nil,
                       idle_finish_timeout : Time::Span = 30.seconds,
                       poll_interval : Time::Span = 5.minutes,
                       enable_poll : Bool = true,
                       inbound_raw : Platform::Config::InboundRawConfig = Platform::Config::InboundRawConfig.new,
                       data_dir : String | Path? = nil,
                       store : Platform::Store::Store? = nil,
                       config : Platform::Config::Config? = nil)
          super("email", account.id)
          @account = account
          @provider = provider || Common::StaticTokenProvider.new(account.credentials["password"]? || "")
          @idle_poll = idle_poll
          @idle_finish_timeout = idle_finish_timeout
          @poll_interval = poll_interval
          @enable_poll = enable_poll
          # 游标由 IDLE 会话与兜底轮询两路并发读写，必须串行化：
          # 同时 drain 会把同一封邮件投两遍。
          @cursor_mutex = Mutex.new
          @backoff = ReconnectBackoff.new(initial: backoff, max: max_backoff, jitter: backoff_jitter)
          # 默认退避可被 stop 打断（否则 60s 退避期间 stop 要等满才退出）
          @sleeper = sleeper || ->(delay : Time::Span) { interruptible_sleep(delay) }
          @imap_host = imap_host || account.platform || ""
          @imap_port = imap_port
          @imap_tls = imap_tls
          @smtp_host = resolve_smtp_host(smtp_host, account)
          @smtp_port = smtp_port || account.smtp.try(&.port) || 465
          @smtp_tls = smtp_tls || account.smtp.try(&.tls) || "implicit"
          @running = Atomic(Bool).new(false)
          @health = "offline"
          @inbound_raw = config ? config.inbound_raw : inbound_raw
          @store = store
          @raw_data_dir = data_dir ? Path[data_dir] : store.try(&.path.parent)
          @client_mutex = Mutex.new
          @current_client = nil.as(ImapClient?)
        end

        # SMTP 主机解析：显式参数 → `smtp.host` → `platform`（§5.4 主机与端口约束）。
        # 单独成方法是为了不在 initialize 里堆分支（Metrics/CyclomaticComplexity）。
        private def resolve_smtp_host(smtp_host : String?, account : Platform::Config::EmailAccount) : String
          smtp_host || account.smtp.try(&.host) || account.platform || ""
        end

        # 显式标注：initialize 里经辅助方法赋值，Crystal 无法仅凭调用点推断。
        @smtp_host : String

        # 启动收信循环（幂等防御重复 start）
        def start : Nil
          return if @running.swap(true)
          spawn(name: "sebas-account:email:#{@account.id}") do
            receive_loop
          end
          if @enable_poll
            spawn(name: "sebas-account:email-poll:#{@account.id}") do
              poll_loop
            end
          end
        end

        # 收尾必须显式关闭在途连接：receive_loop 的 fiber 常阻塞在 socket read
        # （IDLE 等 EXISTS）上，只置 @running=false 唤不醒它——stop 返回后它仍
        # 持着连接继续 I/O，进程退出时会在别的 fiber 里炸成「异常终止」。
        # 关闭句柄让阻塞读立刻抛错退出，且多个实例反复 start/stop 不再累积遗留 fiber。
        def stop : Nil
          @running.set(false)
          @client_mutex.synchronize { @current_client }.try(&.close)
        end

        # 出站：markdown → text/plain（A8），SMTP 465/587
        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          smtp = smtp_client
          begin
            smtp.send_mail(smtp_from, peer, "Sebas", Common.markdown_to_text(content))
            Log.info { "email sent to #{peer} (account=#{@account.id}, user=#{@account.masked_user}, key=#{idempotency_key || "none"})" }
            record_event("send", true)
            SendResult.success
          ensure
            smtp.close
          end
        rescue ex : SmtpError | ::Socket::Error | IO::Error
          Log.error { "email send failed: #{ex.message}" }
          # 喂环只留类型级摘要：SMTP 错误文本可能回显服务器问候，不进事件环。
          record_event("send", false, "smtp send failed")
          SendResult.error(ex.message || ex.class.to_s)
        end

        # token 只读快照（M8.8-WP2 #847）：email 默认 StaticTokenProvider →
        # not_applicable；spec 注入缓存型 provider 时透传其真实状态。
        def token_snapshot : Common::TokenSnapshot
          @provider.snapshot
        end

        # 连接信息（收发地址）
        def smtp_from : String
          @account.credentials["user"]? || ""
        end

        private def receive_loop : Nil
          while @running.get
            client = connect
            next unless client
            @client_mutex.synchronize { @current_client = client }
            begin
              idle_session(client)
            rescue ex : ImapError | ::Socket::Error | IO::Error
              # stop 关闭连接引发的读错误属正常收尾：不进退避、不记 error
              break unless @running.get
              wait_after_failure("imap session error (account=#{@account.id}, user=#{@account.masked_user}): #{ex.message}")
            rescue ex : ::Exception
              # 非预期异常（NoMethodError / TypeCastError 等编程缺陷）：仍退避
              # 重试以保持账号可用——逃出 fiber 即账号永久停收，且 supervisor
              # 只观察 health、不重启 fiber。但按 error 记录异常类，让缺陷不被
              # 当成普通网络抖动静默掩盖。
              break unless @running.get
              wait_after_failure(
                "imap session crashed (account=#{@account.id}, user=#{@account.masked_user}, #{ex.class}): #{ex.message}", as_error: true)
            ensure
              @client_mutex.synchronize { @current_client = nil }
            end
          end
        end

        private def connect : ImapClient?
          account = @account
          client = ImapClient.new(
            @imap_host, @imap_port,
            account.credentials["user"]? || "", @provider.token.value,
            tls: @imap_tls, read_timeout: @idle_poll + 1.minutes,
            max_message_bytes: @inbound_raw.max_message_bytes
          )
          begin
            client.login
            client.select
          rescue ex : ::Exception
            # 半开连接必须显式关闭：登录被拒时每轮重试都会新开 TCP/TLS，
            # 不关会持续泄漏连接（Gmail 每账号 15 连接上限）。
            client.close
            raise ex
          end
          @health = "online"
          @backoff.reset # SELECT 成功即视为连接已恢复（§5.4）
          client
        rescue ex : ImapError | ::Socket::Error | IO::Error
          wait_after_failure("imap connect failed (account=#{@account.id}, user=#{@account.masked_user}): #{ex.message}", as_error: true)
          nil
        rescue ex : ::Exception
          # 同 receive_loop：非预期异常按 error 记录异常类后继续退避重试
          wait_after_failure(
            "imap connect crashed (account=#{@account.id}, user=#{@account.masked_user}, #{ex.class}): #{ex.message}", as_error: true)
          nil
        end

        # 连接失败/会话异常后的统一退避：健康置 backoff，按指数退避休眠。
        # 日志写本次实际等待（含抖动），便于对照 5s→60s 的递增曲线。
        private def wait_after_failure(message : String, as_error : Bool = false) : Nil
          delay = @backoff.next_delay
          if as_error
            Log.error { "#{message}; backoff #{delay}" }
          else
            Log.warn { "#{message}; backoff #{delay}" }
          end
          @health = "backoff"
          @sleeper.call(delay)
        end

        # 分片睡：stop 置 false 后最多再等一个分片就退出，不必等满当前退避
        private def interruptible_sleep(delay : Time::Span) : Nil
          slice = 500.milliseconds
          remaining = delay
          while remaining > 0.seconds && @running.get
            step = remaining > slice ? slice : remaining
            sleep step
            remaining -= step
          end
        end

        # IDLE 会话主循环：整体 deadline + 有界收尾 + 假活判定（§5.4 差距表 1–3）。
        private def idle_session(client : ImapClient) : Nil
          establish_baseline(client)
          # 先把断线窗口里到的邮件补收掉，再进 IDLE——IDLE 只在邮件数变化时
          # 推 EXISTS（RFC 2177），不保证重发 SELECT 已通报的状态，光等
          # EXISTS 会让「断线期间到信、重连后不再到信」永久漏收。
          drain_inbox(client)
          # 窗口里预留收尾时间，保证「IDLE → DONE」整体不超 @idle_poll；
          # idle_poll 比收尾期限还短时（测试常见）不预扣，否则窗口为负、空转重连。
          window = @idle_poll - @idle_finish_timeout
          window = @idle_poll if window < 1.second
          while @running.get
            outcome = client.idle(
              deadline: window,
              finish_timeout: @idle_finish_timeout
            )
            unless outcome.finish_ok
              unless outcome.responsive
                # 整窗零响应（无未标记事件、DONE 也换不回 tagged 应答）：假活。
                # 不等 TCP 层失败，主动断开让外层按指数退避重连。
                @health = "backoff"
                raise ImapError.new("idle fake-alive (zero responses in window, account=#{@account.id}, user=#{@account.masked_user})")
              end
              # 收尾超时：连接协议状态已不可信，必须重连，不能原连接重发 IDLE
              raise ImapError.new("idle finish timeout (account=#{@account.id}, user=#{@account.masked_user})")
            end
            event = outcome.event
            next unless event
            next unless event.includes?("EXISTS")
            drain_inbox(client)
          end
        ensure
          # logout 永不抛出（见 ImapClient#logout）：这里必须保证 close 执行，
          # 否则会话失败路径每轮泄漏一条连接。
          client.logout
          client.close
        end

        # 兜底轮询（§5.4 差距表第 4 项）：IDLE 静默失效时，独立 watchdog 每
        # @poll_interval 用短连接 SELECT 比对 UIDNEXT，有新增即补收一次。
        # 不复用 IDLE 那条连接——它可能正假活着，要靠上面的判定收掉。
        private def poll_loop : Nil
          while @running.get
            interruptible_sleep(@poll_interval)
            break unless @running.get
            poll_once
          end
        end

        private def poll_once : Nil
          user = @account.credentials["user"]?
          if user.nil? || user.empty?
            return
          end
          client = ImapClient.new(@imap_host, @imap_port, user, @provider.token.value,
            tls: @imap_tls, read_timeout: 30.seconds,
            max_message_bytes: @inbound_raw.max_message_bytes)
          begin
            client.login
            client.select
            if (next_uid = client.last_uidnext) && (last = @cursor_mutex.synchronize { @last_uid }) &&
               next_uid > last + 1
              drain_inbox(client)
            end
          ensure
            client.logout
            client.close
          end
        rescue ex : ::Exception
          # 轮询失败不改变 health、也不占 IDLE 会话的重连退避：
          # 它只是兜底，主链路仍按自己的节奏重连。
          Log.debug { "idle watchdog poll failed (account=#{@account.id}, user=#{@account.masked_user}): #{ex.message}" }
        end

        # 定基线：首连或 UIDVALIDITY 变化时以 UIDNEXT - 1 起算（历史视为已读），
        # 否则沿用游标补收。UIDVALIDITY 不同则旧游标不可比，必须作废。
        # 没有 UIDNEXT 就建立不了可靠基线：此时宁可本次会话不投递，也不能退回
        # UID 0 —— 那会把整个历史分批当新件重放（RFC 3501 §6.3.1 要求 SELECT
        # 必带 UIDNEXT；真缺了说明服务端不规范，按不可用处理）。
        private def establish_baseline(client : ImapClient) : Nil
          @cursor_mutex.synchronize { establish_baseline_locked(client) }
        end

        private def establish_baseline_locked(client : ImapClient) : Nil
          uidvalidity = client.last_uidvalidity
          uidnext = client.last_uidnext
          if @cursor_uidvalidity != uidvalidity
            if uidvalidity && @cursor_uidvalidity
              Log.warn { "uidvalidity changed (#{@cursor_uidvalidity} -> #{uidvalidity}); resetting cursor (account=#{@account.id}, user=#{@account.masked_user})" }
            end
            @cursor_uidvalidity = uidvalidity
            @last_uid = uidnext.try(&.-(1_i64))
            return
          end
          # 同命名空间：保留已推进的游标；首次连接（游标仍空）才取基线
          @last_uid ||= uidnext.try(&.-(1_i64))
        end

        # 循环取批直到没有新邮件：单批 FETCH_BATCH 上限之上还要继续，否则
        # 积压超过一批时新邮件永远排在老邮件后面取不到。
        private def drain_inbox(client : ImapClient) : Nil
          @cursor_mutex.synchronize do
            drain_inbox_locked(client)
          end
        end

        private def drain_inbox_locked(client : ImapClient) : Nil
          loop do
            # 每轮重读游标：循环内 advance_cursor 会推进它，用快照会把同一封
            # 重复投递，直到耗尽 FETCH_BATCH 上限才停。
            current = @last_uid
            if current.nil?
              Log.warn { "no UIDNEXT baseline; skip fetch this session (account=#{@account.id}, user=#{@account.masked_user})" }
              return
            end
            mails = client.fetch_since(current.to_s, ImapClient::FETCH_BATCH)
            break if mails.empty?
            mails.each do |mail|
              parsed = mail.parsed || Mime::ParsedMail.new(
                from: mail.from, subject: mail.subject, text: mail.body)
              if self_sent?(parsed.from)
                # 自己发出的信被 IMAP 收回：不落原件、不投总线，游标照常推进。
                Log.info { "skip self-sent mail (account=#{@account.id}, user=#{@account.masked_user}, uid=#{mail.uid}, subject=#{parsed.subject})" }
                advance_cursor(mail.uid.to_i64)
                next
              end
              # 顺序契约（§5.3）：event_id 派生 → 写原件 → 推进游标 → 发布；
              # 写原件失败只告警，绝不阻断解码正文投递与游标推进。
              event_id = event_id_for(mail.uid)
              retained = retain_raw(event_id, mail.raw)
              advance_cursor(mail.uid.to_i64)
              publish_inbound(mail.uid, parsed, event_id, retained)
            end
          end
        end

        # 游标只前进不后退（服务端 UID 单调递增，回退意味着数据异常）
        private def advance_cursor(uid : Int64) : Nil
          current = @last_uid
          @last_uid = uid if current.nil? || uid > current
        end

        # M12.3-WP1 #1038：adapter 只消费 ParsedMail（MailSummary 仅是兼容包装，
        # 旧构造方的字段在 drain 边界投影为最小 ParsedMail）。
        private def publish_inbound(uid : String, parsed : Mime::ParsedMail,
                                    event_id : String? = nil, retained : Bool = false) : Nil
          from = parsed.from
          subject = parsed.subject
          body = Mime.render_body(parsed)
          from_display = parsed.from_display
          eid = event_id || event_id_for(uid)
          body = append_raw_hint(body, eid) if retained
          target = Platform::Bus::ConversationTarget.new(
            channel_type: "email",
            account_id: @account.id,
            conversation_type: "p2p",
            conversation_id: from,
            sender_id: from,
          )
          @bus.publish(target.to_inbound(
            event_id: eid,
            content: body,
            subject: subject,
            sender_name: from_display,
          ))
          @health = "online"
        end

        # event_id 必须带上 UIDVALIDITY：换命名空间后 UID 会从头复用，只按
        # 「账号 + UID」编号会与已投递事件撞主键（intents.id / session_inputs.event_id），
        # 新邮件被当成重复投递丢弃。无 UIDVALIDITY 时退化为旧格式。
        private def event_id_for(uid : String) : String
          if namespace = @cursor_uidvalidity
            return "email:#{@account.id}:#{namespace}:#{uid}"
          end
          "email:#{@account.id}:#{uid}"
        end

        # 原件写盘：仅 enabled 且不超过 max_message_bytes 时写；失败只告警（含
        # event_id，不含正文/秘密）并返回 false，正文与游标不受影响。
        private def retain_raw(event_id : String, raw : String?) : Bool
          cfg = @inbound_raw
          return false unless cfg.enabled?
          raw_bytes = raw.try(&.to_slice)
          return false unless raw_bytes
          if raw_bytes.size > cfg.max_message_bytes
            Log.warn { "inbound raw skipped: exceeds max_message_bytes (event=#{event_id}, bytes=#{raw_bytes.size}, limit=#{cfg.max_message_bytes})" }
            return false
          end
          if store = @store
            store.write_inbound_raw_file(event_id, raw_bytes)
          elsif dir = @raw_data_dir
            Platform::Store::InboundRawFiles.new(dir).write(event_id, raw_bytes)
          else
            Log.warn { "inbound raw skipped: no data_dir/store configured (event=#{event_id})" }
            return false
          end
          true
        rescue ex : ::Exception
          Log.warn { "inbound raw write failed (event=#{event_id}): #{ex.class}" }
          false
        end

        private def append_raw_hint(body : String, event_id : String) : String
          "#{body}\n\n[mail raw retained: event_id=#{event_id}; use message.raw to read it]"
        end

        # 发件人是否就是本账号（大小写不敏感；角括号与显示名由 from_address 归一）
        private def self_sent?(from : String) : Bool
          mine = smtp_from.strip.downcase
          return false if mine.empty?
          from_address(from).downcase == mine
        end

        private def from_address(from : String) : String
          if start = from.index('<')
            finish = from.index('>', start)
            return from[(start + 1)...finish] if finish
          end
          from.strip
        end

        private def smtp_client : SmtpClient
          SmtpClient.new(@smtp_host, @smtp_port, smtp_from, @provider.token.value, tls_mode: @smtp_tls)
        end
      end
    end
  end
end
